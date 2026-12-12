defmodule GenAgent.Backends.Codex.DuplexEventTranslator do
  @moduledoc false

  alias CodexWrapper.DuplexSession.TurnResult
  alias GenAgent.Backend.Error
  alias GenAgent.Backends.Codex.EventTranslator
  alias GenAgent.Event

  @compile {:no_warn_undefined, Error}

  # The compatibility entries for task lists and errors cover producers
  # that send them as items outside the current v2 schema.
  @item_types %{
    "agentMessage" => "agent_message",
    "commandExecution" => "command_execution",
    "fileChange" => "file_change",
    "mcpToolCall" => "mcp_tool_call",
    "webSearch" => "web_search",
    "collabAgentToolCall" => "collab_tool_call",
    "reasoning" => "reasoning",
    "todoList" => "todo_list",
    "error" => "error"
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
      delta_order: [],
      completed: MapSet.new(),
      usage: nil,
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
         {:notification, "item/agentMessage/delta", %{"itemId" => id, "delta" => text}},
         state,
         _session
       )
       when is_binary(text) and text != "" do
    if MapSet.member?(state.completed, id) do
      {[], state}
    else
      previous = Map.get(state.text, id)
      order = if is_nil(previous), do: [id | state.delta_order], else: state.delta_order
      {[], %{state | text: Map.put(state.text, id, (previous || "") <> text), delta_order: order}}
    end
  end

  defp translate_event({:notification, "item/started", %{"item" => item}}, state, _session)
       when is_map(item) do
    {translate_item(item, &EventTranslator.tool_use_events/1), state}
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

    pending_text =
      for id <- Enum.reverse(state.delta_order), text = state.text[id], do: text

    pending_events =
      Enum.map(pending_text, &Event.new(:text, %{text: &1, message_boundary: true}))

    data = result_data(result, state, session, pending_text)
    usage = EventTranslator.usage_events(state.usage || %{}, session.usage_total)
    {items ++ pending_events ++ usage ++ [Event.new(:result, data)], state}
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

  defp result_data(result, state, session, pending_text) do
    data = %{session_id: result.thread_id, raw: result.turn}
    data = if state.usage, do: Map.put(data, :usage_total, state.usage), else: data

    data =
      cond do
        is_binary(state.model) ->
          Map.merge(data, %{model: state.model, model_source: :reported})

        model = session.exec_opts[:model] ->
          Map.merge(data, %{model: model, model_source: :requested})

        true ->
          data
      end

    if session.response_text == :final_message,
      do:
        Map.put(
          data,
          :text,
          List.last(pending_text) || state.last_text || result.final_response || ""
        ),
      else: data
  end

  defp complete_item(item, state) do
    id = item["id"]

    if MapSet.member?(state.completed, id) do
      {[], state}
    else
      {events, last_text} =
        case item do
          %{"type" => "agentMessage", "text" => text} when is_binary(text) ->
            {translate_item(item, &EventTranslator.translate_item/1), text}

          _ ->
            {translate_item(item, &EventTranslator.translate_item/1), state.last_text}
        end

      {events,
       %{
         state
         | text: Map.delete(state.text, id),
           completed: MapSet.put(state.completed, id),
           last_text: last_text
       }}
    end
  end

  defp translate_item(item, translate) do
    case Map.fetch(@item_types, item["type"]) do
      {:ok, type} ->
        payload = Map.new(item, fn {key, value} -> {Macro.underscore(key), value} end)
        payload |> Map.put("type", type) |> translate.() |> with_raw(item)

      :error ->
        []
    end
  end

  defp with_raw(events, raw),
    do: Enum.map(events, fn event -> %{event | data: Map.put(event.data, :raw, raw)} end)

  defp error_event(reason, raw) do
    reason = if Code.ensure_loaded?(Error), do: Error.normalize(:codex, reason), else: reason
    Event.new(:error, %{reason: reason, raw: raw})
  end
end
