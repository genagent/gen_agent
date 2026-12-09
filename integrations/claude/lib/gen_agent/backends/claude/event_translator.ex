defmodule GenAgent.Backends.Claude.EventTranslator do
  @moduledoc """
  Translates `ClaudeWrapper.StreamEvent` values into `GenAgent.Event` values.

  The Claude CLI's `stream-json` output surfaces a variety of event types
  ("system", "assistant", "content_block_delta", "tool_use", "tool_result",
  "result", "error", etc). The GenAgent state machine only cares about a
  small normalized set (`:session`, `:text`, `:tool_use`, `:tool_result`, `:usage`,
  `:result`, `:error`).

  `translate/1` maps a single raw event. `translate_stream/1` additionally
  carries the model reported by session init through to the terminal event,
  deduplicates streamed text and tool calls, and adds context measurements to
  the turn's `:usage` event:

    * `:context_tokens` -- the prompt size of the turn's last top-level model
      call: its `input_tokens + cache_read_input_tokens +
      cache_creation_input_tokens`. Turn totals prefer the terminal
      `model_usage_since_last_result` counters, which include subagent calls.
      Subagent calls (with a `parent_tool_use_id`) have their own context.
    * `:context_window` -- `contextWindow` from the terminal `modelUsage`
      entry for that call's model, or from the only entry when there is one.

  Either key is omitted when the CLI does not report it.

  When an envelope has a `parent_tool_use_id`, normalized text and tool
  events carry it as `:parent_tool_use_id` in their data. This lets callers
  attribute interleaved subagent output to the tool invocation that started it.

  ## Translation rules

    * `"system"` init -- emits `:session` with session ID, model, permission
      mode, and tools, so the ID is known before the turn ends. Other system subtypes are filtered out.
    * `"assistant"` -- ordered text and tool-use content blocks become
      `:text` and `:tool_use` events. Adjacent text blocks are joined.
    * `"user"` -- tool-result content blocks become `:tool_result` events.
    * `"stream_event"` -- wrapped text deltas become immediate `:text`
      events. A later completed assistant message contributes only text
      that was not already streamed.
    * `"content_block_delta"` -- emits a `:text` event with the delta's text.
    * `"tool_use"` -- emits a `:tool_use` event carrying the raw data map.
    * `"tool_result"` -- emits a `:tool_result` event carrying the raw data map.
    * `"result"` -- emits `:usage` when token counts or cost are present, then
      terminal `:result` on success or `:error` when `is_error` or an
      error subtype is reported. Failure reason keeps subtype, message,
      session ID, cost and usage. Per-turn cost is normalized to `:cost_usd`.
      Success `:result` data also carries the raw result map under `:raw`
      (`structured_output`, `stop_reason`, `permission_denials`, ...). An
      empty or absent result omits `:text`, so `GenAgent.Response` assembles
      the turn's emitted assistant text. Failure `:message` is the non-empty
      `result`, else joined `errors`, else `error`; `:errors` and `:num_turns`
      are kept on the reason.
      API failures are marked by `terminal_reason: "api_error"` or
      `api_error_type`/`api_error_status` (the CLI still reports them as
      subtype `"success"` with `is_error: true`); they are an `:error` classified
      from the status (401/403 `:authentication`, 400/404 `:invalid_request`,
      429 `:rate_limited`, 5xx `:server_error`; the last two retryable), with
      `:api_error_type`, `:api_error_status` and `:terminal_reason` in `:raw`.
      A result with subtype `"success"`, `is_error: true`, a non-empty `result`,
      `errors` list whose every entry is a recognized nonfatal notice
      (`[auto_mode_unchecked]`), no API error marker and `terminal_reason`
      `"completed"` (or absent) is a completed turn with warnings: it is a
      `:result` that keeps `is_error: true` and `:errors`. Any other
      `is_error` result is an `:error` whose `:raw` carries the non-empty
      `result` text under `:result`.
    * `"error"` -- emits a terminal `:error` event with `:reason` extracted
      from `data["error"]` or `data["message"]`.
    * Unknown types -- filtered out.
  """

  alias ClaudeWrapper.StreamEvent
  alias GenAgent.Backend.Error
  alias GenAgent.Event
  @compile {:no_warn_undefined, Error}

  @doc """
  Translate a single `StreamEvent` into zero or more `GenAgent.Event` values.
  """
  @spec translate(StreamEvent.t()) :: [Event.t()]
  def translate(%StreamEvent{type: "system", data: %{"subtype" => "init"} = data}) do
    session =
      %{
        session_id: nonempty_string(data["session_id"]),
        model: nonempty_string(data["model"]),
        permission_mode: data["permissionMode"],
        tools: data["tools"]
      }
      |> drop_nil_values()

    [Event.new(:session, session)]
  end

  def translate(%StreamEvent{type: "system"}), do: []

  def translate(%StreamEvent{type: "assistant", data: data}) do
    data |> content_events() |> with_parent(data)
  end

  def translate(%StreamEvent{type: "user", data: data}) do
    data |> content_events() |> Enum.filter(&(&1.kind == :tool_result)) |> with_parent(data)
  end

  def translate(%StreamEvent{type: "stream_event", data: data} = event) do
    case StreamEvent.partial_message(event) do
      {:block_delta, _index, {:text, text}} ->
        with_parent([Event.new(:text, %{text: text})], data)

      _ ->
        []
    end
  end

  def translate(%StreamEvent{
        type: "content_block_delta",
        data: %{"delta" => %{"text" => text}} = data
      })
      when is_binary(text) do
    with_parent([Event.new(:text, %{text: text})], data)
  end

  def translate(%StreamEvent{type: "content_block_delta"}), do: []

  def translate(%StreamEvent{type: "tool_use", data: data}) do
    with_parent([Event.new(:tool_use, data)], data)
  end

  def translate(%StreamEvent{type: "tool_result", data: data}) do
    with_parent([Event.new(:tool_result, data)], data)
  end

  def translate(%StreamEvent{type: "result", data: data}), do: result_events(data, :fresh)

  def translate(%StreamEvent{type: "error", data: data}) do
    reason = data["error"] || data["message"] || :unknown
    [Event.new(:error, %{reason: backend_error(reason), data: data})]
  end

  def translate(%StreamEvent{}), do: []

  defp result_events(data, baseline) do
    usage = extract_usage(data, baseline)
    cost = usage && usage[:cost_usd]

    usage_event =
      case usage do
        nil -> []
        usage -> [Event.new(:usage, usage)]
      end

    terminal =
      cond do
        api_error?(data) -> api_error_event(data, usage, cost)
        completed_with_warnings?(data) -> success_result_event(data, cost)
        failed_result?(data) -> error_result_event(data, usage, cost)
        true -> success_result_event(data, cost)
      end

    usage_event ++ [terminal]
  end

  defp success_result_event(data, cost) do
    event_data = %{
      text: nonempty_string(data["result"]),
      session_id: data["session_id"],
      cost_usd: cost,
      duration_ms: data["duration_ms"],
      num_turns: data["num_turns"],
      is_error: data["is_error"] || false,
      errors: if(data["is_error"] == true, do: nonempty_list(data["errors"])),
      raw: data
    }

    Event.new(:result, drop_nil_values(event_data))
  end

  defp error_result_event(data, usage, cost) do
    reason = %{
      provider: :claude,
      subtype: data["subtype"],
      message: error_message(data),
      errors: nonempty_list(data["errors"]),
      result: nonempty_string(data["result"]),
      num_turns: data["num_turns"],
      session_id: data["session_id"],
      cost_usd: cost,
      usage: usage
    }

    Event.new(:error, %{reason: backend_error(drop_nil_values(reason)), data: data})
  end

  defp api_error_event(data, usage, cost) do
    status = if is_integer(data["api_error_status"]), do: data["api_error_status"]

    reason =
      drop_nil_values(%{
        provider: :claude,
        subtype: data["subtype"],
        message: error_message(data),
        api_error_type: nonempty_string(data["api_error_type"]),
        api_error_status: status,
        terminal_reason: nonempty_string(data["terminal_reason"]),
        errors: nonempty_list(data["errors"]),
        result: nonempty_string(data["result"]),
        num_turns: data["num_turns"],
        session_id: data["session_id"],
        cost_usd: cost,
        usage: usage
      })

    Event.new(:error, %{reason: api_backend_error(reason, status), data: data})
  end

  defp api_backend_error(reason, status) do
    cond do
      not Code.ensure_loaded?(Error) ->
        reason

      is_integer(status) ->
        Error.http(:claude, status, reason.message, %{}, reason)

      true ->
        kind = api_kind(reason[:api_error_type])

        Error.new(:claude, kind, reason,
          message: reason.message,
          retryable?: kind in [:rate_limited, :server_error]
        )
    end
  end

  defp api_kind("authentication_error"), do: :authentication
  defp api_kind("permission_error"), do: :authentication
  defp api_kind("rate_limit_error"), do: :rate_limited
  defp api_kind("overloaded_error"), do: :server_error
  defp api_kind("api_error"), do: :server_error
  defp api_kind("not_found_error"), do: :invalid_request
  defp api_kind("invalid_request_error"), do: :invalid_request
  defp api_kind(_), do: :provider_error

  # The CLI reports API failures (invalid model, bad key, overload) as
  # subtype "success" + is_error true, but marks them explicitly.
  defp api_error?(data) do
    data["terminal_reason"] == "api_error" or
      nonempty_string(data["api_error_type"]) != nil or
      not is_nil(data["api_error_status"])
  end

  # A turn that finished and produced an answer, but the CLI flagged it (for
  # example blocked actions in auto mode).
  defp completed_with_warnings?(data) do
    data["subtype"] == "success" and data["is_error"] == true and
      nonempty_string(data["result"]) != nil and nonfatal_errors?(data["errors"]) and
      data["terminal_reason"] in [nil, "completed"]
  end

  # Notices that mean the turn completed but some actions did not run. Every
  # entry must match; unknown, null or mixed entries keep the result an error.
  @nonfatal_notices ["[auto_mode_unchecked]"]

  defp nonfatal_errors?([_ | _] = errors), do: Enum.all?(errors, &nonfatal_notice?/1)
  defp nonfatal_errors?(_), do: false

  defp nonfatal_notice?(error) when is_binary(error),
    do: Enum.any?(@nonfatal_notices, &String.contains?(error, &1))

  defp nonfatal_notice?(_), do: false

  defp backend_error(reason) do
    if Code.ensure_loaded?(Error),
      do: Error.normalize(:claude, reason),
      else: reason
  end

  defp translate_turn(
         %StreamEvent{
           type: "result",
           data: %{
             "subtype" => "error_during_execution",
             "is_error" => true,
             "errors" => errors
           }
         } = raw,
         %{initialized?: false, resume_id: id} = state
       )
       when is_binary(id) and id != "" and is_list(errors) do
    if is_nil(raw.data["result"]) and ("No conversation found with session ID: " <> id) in errors do
      reason =
        if Code.ensure_loaded?(Error),
          do: Error.new(:claude, :session_not_found, %{session_id: id}),
          else: {:session_not_found, id}

      [Event.new(:error, %{reason: reason})]
    else
      translate_with_model(raw, state.model, state.usage_baseline)
    end
  end

  defp translate_turn(raw, state),
    do: translate_with_model(raw, state.model, state.usage_baseline)

  defp init_event?(%StreamEvent{type: "system", data: %{"subtype" => "init"}}), do: true
  defp init_event?(_), do: false

  @doc """
  Translate an enumerable of `StreamEvent` values into an enumerable of
  `GenAgent.Event` values, flattening empty translations.

  Pass `:usage_baseline` from the previous result, or `nil` when resuming
  without one. Pass `:resume_id` for an explicit resume target. By default
  the stream is treated as a fresh turn.
  """
  @spec translate_stream(Enumerable.t(), keyword()) :: Enumerable.t()
  def translate_stream(stream, opts \\ []) do
    baseline = Keyword.get(opts, :usage_baseline, :fresh)

    initial = %{
      partial_text_by_parent: %{},
      seen_calls: MapSet.new(),
      model: nil,
      initialized?: false,
      resume_id: Keyword.get(opts, :resume_id),
      last_call: nil,
      usage_baseline: baseline
    }

    Stream.transform(stream, initial, fn raw, state ->
      model = model_for(raw, state.model)
      last_call = last_call_for(raw, state.last_call)

      state = %{state | model: model, initialized?: state.initialized? or init_event?(raw)}
      events = raw |> translate_turn(state) |> put_context(raw, last_call)

      parent = parent_tool_use_id(raw.data)
      partial_text = Map.get(state.partial_text_by_parent, parent, "")

      events =
        if raw.type == "assistant" and partial_text != "" do
          drop_streamed_text(events, partial_text)
        else
          events
        end

      {events, seen_calls} = dedupe_calls(events, state.seen_calls)

      partial_text_by_parent =
        case StreamEvent.partial_message(raw) do
          {:block_delta, _index, {:text, text}} ->
            Map.put(state.partial_text_by_parent, parent, partial_text <> text)

          _ when raw.type == "assistant" ->
            Map.delete(state.partial_text_by_parent, parent)

          _ ->
            state.partial_text_by_parent
        end

      {events,
       %{
         state
         | partial_text_by_parent: partial_text_by_parent,
           seen_calls: seen_calls,
           last_call: last_call,
           usage_baseline: next_baseline(raw, state.usage_baseline)
       }}
    end)
  end

  defp next_baseline(%StreamEvent{type: "result", data: data}, _previous), do: usage_total(data)
  defp next_baseline(_raw, previous), do: previous

  # The last top-level assistant message carries the usage of the turn's most
  # recent model call, which is the current conversation size.
  defp last_call_for(%StreamEvent{type: "assistant", data: data}, previous) do
    with nil <- parent_tool_use_id(data),
         %{"usage" => %{} = usage} = message <- data["message"],
         tokens when is_integer(tokens) <- prompt_tokens(usage) do
      %{tokens: tokens, model: nonempty_string(message["model"])}
    else
      _ -> previous
    end
  end

  defp last_call_for(_raw, previous), do: previous

  defp prompt_tokens(usage) do
    counts =
      for key <- ["input_tokens", "cache_read_input_tokens", "cache_creation_input_tokens"],
          is_integer(usage[key]),
          do: usage[key]

    if counts == [], do: nil, else: Enum.sum(counts)
  end

  defp put_context(events, %StreamEvent{type: "result", data: data}, last_call) do
    context =
      %{
        context_tokens: last_call && last_call.tokens,
        context_window: context_window(data["modelUsage"], last_call && last_call.model)
      }
      |> drop_nil_values()

    cond do
      context == %{} ->
        events

      Enum.any?(events, &(&1.kind == :usage)) ->
        Enum.map(events, fn
          %Event{kind: :usage} = event -> %{event | data: Map.merge(event.data, context)}
          event -> event
        end)

      true ->
        [Event.new(:usage, context) | events]
    end
  end

  defp put_context(events, _raw, _last_call), do: events

  defp context_window(%{} = model_usage, model) do
    entry =
      case {Map.get(model_usage, model), Map.values(model_usage)} do
        {%{} = entry, _} -> entry
        {_, [%{} = only]} -> only
        _ -> nil
      end

    case entry do
      %{"contextWindow" => window} when is_integer(window) and window > 0 -> window
      _ -> nil
    end
  end

  defp context_window(_model_usage, _model), do: nil

  # ---------------------------------------------------------------------------
  # Helpers
  # ---------------------------------------------------------------------------

  defp model_for(%StreamEvent{type: "system", data: %{"subtype" => "init"} = data}, previous),
    do: nonempty_string(data["model"]) || previous

  defp model_for(_raw, previous), do: previous

  defp translate_with_model(%StreamEvent{type: "result", data: data}, model, baseline) do
    events = result_events(data, baseline)
    if is_binary(model), do: Enum.map(events, &put_terminal_model(&1, model)), else: events
  end

  defp translate_with_model(raw, _model, _baseline), do: translate(raw)

  defp put_terminal_model(%Event{kind: kind} = event, model) when kind in [:result, :error],
    do: %{event | data: Map.put(event.data, :model, model)}

  defp put_terminal_model(event, _model), do: event

  defp content_events(%{"message" => %{} = message}), do: content_events(message)

  defp content_events(%{"content" => content}) when is_list(content) do
    {events, text} =
      Enum.reduce(content, {[], ""}, fn
        %{"type" => "tool_use"} = block, {events, text} ->
          {events ++ text_event(text) ++ [Event.new(:tool_use, block)], ""}

        %{"type" => "tool_result"} = block, {events, text} ->
          {events ++ text_event(text) ++ [Event.new(:tool_result, block)], ""}

        %{"text" => part}, {events, text} when is_binary(part) ->
          {events, text <> part}

        _block, acc ->
          acc
      end)

    events ++ text_event(text)
  end

  defp content_events(%{"content" => content}) when is_binary(content),
    do: [Event.new(:text, %{text: content})]

  defp content_events(_), do: []

  defp text_event(""), do: []
  defp text_event(text), do: [Event.new(:text, %{text: text})]

  defp with_parent(events, data) do
    case parent_tool_use_id(data) do
      nil -> events
      parent -> Enum.map(events, &%{&1 | data: Map.put(&1.data, :parent_tool_use_id, parent)})
    end
  end

  defp parent_tool_use_id(%{"parent_tool_use_id" => parent})
       when is_binary(parent) and parent != "",
       do: parent

  defp parent_tool_use_id(_), do: nil

  defp error_message(data) do
    nonempty_string(data["result"]) ||
      errors_message(data["errors"]) ||
      nonempty_string(data["error"]) ||
      :unknown
  end

  defp errors_message(errors) do
    case nonempty_list(errors) do
      nil -> nil
      list -> Enum.map_join(list, "; ", &error_text/1)
    end
  end

  defp error_text(error) when is_binary(error), do: error
  defp error_text(%{"message" => message}) when is_binary(message), do: message
  defp error_text(error), do: inspect(error)

  defp nonempty_list([_ | _] = list), do: list
  defp nonempty_list(_), do: nil

  defp nonempty_string(value) when is_binary(value) and value != "", do: value
  defp nonempty_string(_), do: nil

  defp failed_result?(data) do
    subtype = data["subtype"]

    data["is_error"] == true or
      (is_binary(subtype) and (subtype == "error" or String.starts_with?(subtype, "error_")))
  end

  defp drop_streamed_text(events, partial_text) do
    {kept, _remaining} =
      Enum.reduce(events, {[], partial_text}, fn
        %Event{kind: :text, data: %{text: text}} = event, {kept, remaining}
        when remaining != "" ->
          cond do
            String.starts_with?(remaining, text) ->
              {kept, String.replace_prefix(remaining, text, "")}

            String.starts_with?(text, remaining) ->
              rest = String.replace_prefix(text, remaining, "")
              {kept ++ text_suffix_event(event, rest), ""}

            true ->
              {kept ++ [event], ""}
          end

        event, {kept, remaining} ->
          {kept ++ [event], remaining}
      end)

    kept
  end

  defp text_suffix_event(_event, ""), do: []
  defp text_suffix_event(event, text), do: [%{event | data: %{event.data | text: text}}]

  defp dedupe_calls(events, seen_calls) do
    Enum.reduce(events, {[], seen_calls}, fn event, {kept, seen} ->
      id = event.data["id"] || event.data["tool_use_id"]
      key = {event.kind, event.data[:parent_tool_use_id], id}

      if event.kind in [:tool_use, :tool_result] and is_binary(id) and MapSet.member?(seen, key) do
        {kept, seen}
      else
        {[event | kept], if(is_binary(id), do: MapSet.put(seen, key), else: seen)}
      end
    end)
    |> then(fn {kept, seen} -> {Enum.reverse(kept), seen} end)
  end

  defp drop_nil_values(map) do
    map
    |> Enum.reject(fn {_k, v} -> is_nil(v) end)
    |> Map.new()
  end

  @doc false
  def usage_total(data) do
    models = data["modelUsage"]

    %{
      models: models,
      cost:
        numeric_cost(data["total_cost_usd"]) || model_cost(models) ||
          numeric_cost(data["cost_usd"])
    }
  end

  defp numeric_cost(cost) when is_number(cost), do: cost
  defp numeric_cost(_cost), do: nil

  defp model_cost(models) when is_map(models) and map_size(models) > 0 do
    costs = for {_, %{"costUSD" => cost}} <- models, is_number(cost), do: cost
    if length(costs) == map_size(models), do: Enum.sum(costs)
  end

  defp model_cost(_), do: nil

  defp extract_usage(data, baseline) do
    {counters, cost} = turn_usage(data, baseline)
    counters = if counters == %{}, do: result_token_counters(data["usage"]), else: counters

    values =
      counters
      |> put_inclusive_input()
      |> Map.put(:cost_usd, cost)
      |> drop_nil_values()

    if map_size(values) == 0, do: nil, else: values
  end

  defp turn_usage(%{"model_usage_since_last_result" => %{} = models}, _baseline) do
    {model_token_totals(models, %{}), model_cost(models)}
  end

  defp turn_usage(data, :fresh) do
    total = usage_total(data)
    {model_token_totals(total.models, %{}), total.cost}
  end

  defp turn_usage(data, %{models: previous, cost: previous_cost}) do
    total = usage_total(data)

    if decreased?(total.cost, previous_cost) or models_decreased?(total.models, previous) do
      {%{}, nil}
    else
      {model_token_totals(total.models, previous), cost_delta(total.cost, previous_cost)}
    end
  end

  defp turn_usage(_data, nil), do: {%{}, nil}

  defp cost_delta(cost, previous) when is_number(cost) and is_number(previous),
    do: cost - previous

  defp cost_delta(_cost, _previous), do: nil

  @model_token_fields [
    input_tokens: "inputTokens",
    output_tokens: "outputTokens",
    cached_input_tokens: "cacheReadInputTokens",
    cache_write_input_tokens: "cacheCreationInputTokens",
    reasoning_output_tokens: "thinkingTokens"
  ]

  defp models_decreased?(models, previous) when is_map(models) and is_map(previous) do
    keys = [
      "costUSD",
      "webSearchRequests",
      "cacheCreationEphemeral5mInputTokens",
      "cacheCreationEphemeral1hInputTokens"
      | Keyword.values(@model_token_fields)
    ]

    Enum.any?(models, fn
      {model, %{} = entry} ->
        prior = Map.get(previous, model)

        is_map(prior) and Enum.any?(keys, &decreased?(entry[&1], prior[&1]))

      _ ->
        false
    end)
  end

  defp models_decreased?(_models, _previous), do: false

  defp decreased?(current, previous),
    do: is_number(current) and is_number(previous) and current < previous

  defp model_token_totals(models, previous) when is_map(models) and is_map(previous) do
    models = Enum.filter(models, fn {_model, entry} -> is_map(entry) end)

    for {field, key} <- @model_token_fields,
        counts = model_counts(models, previous, key),
        counts != [],
        field != :input_tokens or length(counts) == length(models),
        into: %{} do
      {field, Enum.sum(counts)}
    end
  end

  defp model_token_totals(_models, _baseline), do: %{}

  defp model_counts(models, previous, key) do
    for {model, entry} <- models, is_integer(entry[key]) do
      prior = Map.get(previous, model)
      previous_count = is_map(prior) && prior[key]
      previous_count = if is_integer(previous_count), do: previous_count, else: 0
      entry[key] - previous_count
    end
  end

  defp result_token_counters(%{} = usage) do
    %{
      input_tokens: usage["input_tokens"],
      output_tokens: usage["output_tokens"],
      cached_input_tokens: usage["cache_read_input_tokens"],
      cache_write_input_tokens: usage["cache_creation_input_tokens"],
      reasoning_output_tokens: get_in(usage, ["output_tokens_details", "thinking_tokens"])
    }
    |> drop_nil_values()
  end

  defp result_token_counters(_), do: %{}

  defp put_inclusive_input(%{input_tokens: input} = counters) when is_integer(input) do
    cached = Map.get(counters, :cached_input_tokens, 0)
    writes = Map.get(counters, :cache_write_input_tokens, 0)
    %{counters | input_tokens: input + cached + writes}
  end

  defp put_inclusive_input(counters), do: Map.delete(counters, :input_tokens)
end
