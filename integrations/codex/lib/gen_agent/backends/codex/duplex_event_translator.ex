defmodule GenAgent.Backends.Codex.DuplexEventTranslator do
  @moduledoc false

  alias CodexWrapper.DuplexSession.TurnResult
  alias GenAgent.Backend.Error
  alias GenAgent.Backends.Codex.EventTranslator
  alias GenAgent.Event

  @compile {:no_warn_undefined, Error}

  @tool_types %{
    "commandExecution" => "command_execution",
    "fileChange" => "file_change",
    "mcpToolCall" => "mcp_tool_call"
  }

  @usage_fields %{
    "inputTokens" => :input_tokens,
    "outputTokens" => :output_tokens,
    "cachedInputTokens" => :cached_input_tokens,
    "cacheWriteInputTokens" => :cache_write_input_tokens,
    "reasoningOutputTokens" => :reasoning_output_tokens
  }

  def translate(events, thread_id, model, session) do
    initial = %{
      text: %{},
      completed: MapSet.new(),
      usage: %{},
      error: nil,
      model: model,
      last_text: nil
    }

    session_data = %{session_id: thread_id}

    session_data =
      if is_binary(model), do: Map.put(session_data, :model, model), else: session_data

    session_event = Event.new(:session, session_data)

    Stream.concat(
      [session_event],
      Stream.transform(events, initial, &translate_event(&1, &2, session))
    )
  end

  defp translate_event(
         {:notification, "item/agentMessage/delta", %{"itemId" => id, "delta" => text} = raw},
         state,
         _session
       )
       when is_binary(text) and text != "" do
    if MapSet.member?(state.completed, id) do
      {[], state}
    else
      previous = Map.get(state.text, id)
      event = Event.new(:text, %{text: text, message_boundary: is_nil(previous), raw: raw})
      message = (previous || "") <> text
      {[event], %{state | text: Map.put(state.text, id, message), last_text: message}}
    end
  end

  defp translate_event({:notification, "item/started", %{"item" => item}}, state, _session)
       when is_map(item) do
    {translate_tool(item, &EventTranslator.tool_use_events/1), state}
  end

  defp translate_event({:notification, "item/completed", %{"item" => item}}, state, _session)
       when is_map(item) do
    complete_item(item, state)
  end

  defp translate_event(
         {:notification, "thread/tokenUsage/updated", %{"tokenUsage" => %{"total" => total}}},
         state,
         _session
       )
       when is_map(total) do
    usage =
      for {key, field} <- @usage_fields,
          value = total[key],
          is_integer(value) and value >= 0,
          into: %{},
          do: {field, value}

    {[], %{state | usage: usage}}
  end

  defp translate_event({:notification, "error", %{"error" => error}}, state, _session),
    do: {[], %{state | error: error}}

  defp translate_event(%{__struct__: TurnResult, status: :completed} = result, state, session) do
    {items, state} =
      Enum.flat_map_reduce(result.items, state, fn
        %{} = item, acc -> complete_item(item, acc)
        _, acc -> {[], acc}
      end)

    data = %{session_id: result.thread_id, usage_total: state.usage, raw: result.turn}

    data =
      cond do
        is_binary(state.model) ->
          Map.merge(data, %{model: state.model, model_source: :reported})

        model = session.exec_opts[:model] ->
          Map.merge(data, %{model: model, model_source: :requested})

        true ->
          data
      end

    data =
      if session.response_text == :final_message,
        do: Map.put(data, :text, state.last_text || result.final_response || ""),
        else: data

    usage = EventTranslator.usage_events(state.usage, session.usage_total)
    {items ++ usage ++ [Event.new(:result, data)], state}
  end

  defp translate_event(%{__struct__: TurnResult} = result, state, _session) do
    kind = if result.status == :interrupted, do: :interrupted, else: :turn_failed
    reason = {kind, result.error || state.error || result.status}
    {[error_event(reason, result.turn)], state}
  end

  defp translate_event({:error, reason}, state, _session),
    do: {[error_event(reason, nil)], state}

  defp translate_event({:exit, reason}, state, _session),
    do: {[error_event({:duplex_closed, reason}, nil)], state}

  defp translate_event(_event, state, _session), do: {[], state}

  defp complete_item(item, state) do
    id = item["id"]

    if MapSet.member?(state.completed, id) do
      {[], state}
    else
      {events, text} = translate_completed_item(item, Map.pop(state.text, id))

      last_text =
        case item do
          %{"type" => "agentMessage", "text" => message} when is_binary(message) -> message
          _ -> state.last_text
        end

      {events,
       %{state | text: text, completed: MapSet.put(state.completed, id), last_text: last_text}}
    end
  end

  defp translate_completed_item(
         %{"type" => "agentMessage", "text" => text} = item,
         {previous, messages}
       )
       when is_binary(text) do
    events =
      cond do
        is_nil(previous) ->
          item
          |> Map.put("type", "agent_message")
          |> EventTranslator.translate_item()
          |> with_raw(item)

        String.starts_with?(text, previous) and text != previous ->
          suffix = binary_part(text, byte_size(previous), byte_size(text) - byte_size(previous))
          [Event.new(:text, %{text: suffix, raw: item})]

        true ->
          []
      end

    {events, messages}
  end

  defp translate_completed_item(item, {_previous, messages}),
    do: {translate_tool(item, &EventTranslator.translate_item/1), messages}

  defp translate_tool(item, translate) do
    case Map.fetch(@tool_types, item["type"]) do
      {:ok, type} -> item |> Map.put("type", type) |> translate.() |> with_raw(item)
      :error -> []
    end
  end

  defp with_raw(events, raw),
    do: Enum.map(events, fn event -> %{event | data: Map.put(event.data, :raw, raw)} end)

  defp error_event(reason, raw) do
    reason = if Code.ensure_loaded?(Error), do: Error.normalize(:codex, reason), else: reason
    Event.new(:error, %{reason: reason, raw: raw})
  end
end
