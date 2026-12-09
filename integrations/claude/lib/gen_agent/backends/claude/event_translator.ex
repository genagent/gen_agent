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
      `modelUsage` counters, which include subagent calls. Subagent calls
      (with a `parent_tool_use_id`) have their own context.
    * `:context_window` -- `contextWindow` from the terminal `modelUsage`
      entry for that call's model, or from the only entry when there is one.

  Either key is omitted when the CLI does not report it.

  When an envelope has a `parent_tool_use_id`, normalized text and tool
  events carry it as `:parent_tool_use_id` in their data. This lets callers
  attribute interleaved subagent output to the tool invocation that started it.

  ## Translation rules

    * `"system"` init -- emits `:session` with model, permission mode, and tools.
      Other system subtypes are filtered out.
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
      session ID, cost and usage. Claude reports cost as
      `total_cost_usd`; we normalize it to `:cost_usd`.
      Success `:result` data also carries the raw result map under `:raw`
      (`structured_output`, `stop_reason`, `permission_denials`, ...). An
      empty or absent result omits `:text`, so `GenAgent.Response` assembles
      the turn's emitted assistant text. Failure `:message` is the non-empty
      `result`, else joined `errors`, else `error`; `:errors` and `:num_turns`
      are kept on the reason.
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

  def translate(%StreamEvent{type: "result", data: data}), do: result_events(data)

  def translate(%StreamEvent{type: "error", data: data}) do
    reason = data["error"] || data["message"] || :unknown
    [Event.new(:error, %{reason: backend_error(reason), data: data})]
  end

  def translate(%StreamEvent{}), do: []

  defp result_events(data) do
    usage_event =
      case extract_usage(data) do
        nil -> []
        usage -> [Event.new(:usage, usage)]
      end

    terminal =
      if failed_result?(data), do: error_result_event(data), else: success_result_event(data)

    usage_event ++ [terminal]
  end

  defp success_result_event(data) do
    event_data = %{
      text: nonempty_string(data["result"]),
      session_id: data["session_id"],
      cost_usd: data["total_cost_usd"] || data["cost_usd"],
      duration_ms: data["duration_ms"],
      num_turns: data["num_turns"],
      is_error: data["is_error"] || false,
      raw: data
    }

    Event.new(:result, drop_nil_values(event_data))
  end

  defp error_result_event(data) do
    reason = %{
      provider: :claude,
      subtype: data["subtype"],
      message: error_message(data),
      errors: nonempty_list(data["errors"]),
      num_turns: data["num_turns"],
      session_id: data["session_id"],
      cost_usd: data["total_cost_usd"] || data["cost_usd"],
      usage: extract_usage(data)
    }

    Event.new(:error, %{reason: backend_error(drop_nil_values(reason)), data: data})
  end

  defp backend_error(reason) do
    if Code.ensure_loaded?(Error),
      do: Error.normalize(:claude, reason),
      else: reason
  end

  @doc """
  Translate an enumerable of `StreamEvent` values into an enumerable of
  `GenAgent.Event` values, flattening empty translations.
  """
  @spec translate_stream(Enumerable.t()) :: Enumerable.t()
  def translate_stream(stream) do
    initial = %{
      partial_text_by_parent: %{},
      seen_calls: MapSet.new(),
      model: nil,
      last_call: nil
    }

    Stream.transform(stream, initial, fn raw, state ->
      model = model_for(raw, state.model)
      last_call = last_call_for(raw, state.last_call)
      events = raw |> translate_with_model(model) |> put_context(raw, last_call)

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
         partial_text_by_parent: partial_text_by_parent,
         seen_calls: seen_calls,
         model: model,
         last_call: last_call
       }}
    end)
  end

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

  defp translate_with_model(%StreamEvent{type: "result"} = raw, model) when is_binary(model),
    do: Enum.map(translate(raw), &put_terminal_model(&1, model))

  defp translate_with_model(raw, _model), do: translate(raw)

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

  defp extract_usage(data) do
    counters =
      case model_token_totals(data["modelUsage"]) do
        totals when map_size(totals) > 0 -> totals
        _ -> result_token_counters(data["usage"])
      end

    values =
      counters
      |> put_inclusive_input()
      |> Map.put(:cost_usd, data["total_cost_usd"] || data["cost_usd"])
      |> drop_nil_values()

    if map_size(values) == 0, do: nil, else: values
  end

  defp model_token_totals(%{} = model_usage) do
    models = Enum.filter(Map.values(model_usage), &is_map/1)

    fields = [
      input_tokens: "inputTokens",
      output_tokens: "outputTokens",
      cached_input_tokens: "cacheReadInputTokens",
      cache_write_input_tokens: "cacheCreationInputTokens",
      reasoning_output_tokens: "thinkingTokens"
    ]

    for {field, key} <- fields,
        counts = Enum.filter(Enum.map(models, & &1[key]), &is_integer/1),
        counts != [],
        field != :input_tokens or length(counts) == length(models),
        into: %{} do
      {field, Enum.sum(counts)}
    end
  end

  defp model_token_totals(_), do: %{}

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
