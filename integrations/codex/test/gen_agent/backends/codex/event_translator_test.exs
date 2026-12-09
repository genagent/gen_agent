defmodule GenAgent.Backends.Codex.EventTranslatorTest do
  use ExUnit.Case, async: true

  alias CodexWrapper.JsonLineEvent
  alias GenAgent.Backends.Codex.EventTranslator
  alias GenAgent.CodexTranscripts, as: Transcripts
  alias GenAgent.Event
  alias GenAgent.Response

  defp event(type, data), do: %JsonLineEvent{event_type: type, data: data, raw: ""}

  for recording <- Transcripts.names() do
    @tag recording: recording
    test "translates recorded #{recording} exactly", %{recording: recording} do
      recording
      |> Transcripts.load()
      |> EventTranslator.translate()
      |> Transcripts.assert_events(recording)
    end
  end

  test "a saved notification does not hide prompt-file or launch failures" do
    notification = event("error", %{"message" => "401 Unauthorized"})

    for reason <- [{:stdin_file, {:create, 1}}, {:spawn, :executable_not_found}] do
      assert [%Event{kind: :error, data: %{reason: actual}}] =
               EventTranslator.translate([
                 notification,
                 %CodexWrapper.StreamError{reason: reason}
               ])

      assert actual == Transcripts.expected_error(reason)
    end
  end

  test "recorded CLI output falls back to requested model when JSONL omits it" do
    events = Transcripts.load("success")
    assert Enum.all?(events, &(not Map.has_key?(&1.data, "model")))

    translated = EventTranslator.translate(events, requested_model: "gpt-6.1-sol")

    assert %Event{kind: :result, data: %{model: "gpt-6.1-sol", model_source: :requested}} =
             List.last(translated)

    unknown = EventTranslator.translate(events)
    refute Map.has_key?(List.last(unknown).data, :model)
  end

  test "reported model takes precedence over a requested fallback" do
    translated =
      EventTranslator.translate(
        [
          event("thread.started", %{"thread_id" => "t-1", "model" => "actual-model"}),
          event("turn.completed", %{})
        ],
        requested_model: "requested-model"
      )

    assert %Event{data: %{model: "actual-model", model_source: :reported}} = List.last(translated)
  end

  test "recorded command lifecycle emits a small start marker and one full completion" do
    events = Transcripts.load("command")
    started = Enum.at(events, 3)
    completed = Enum.at(events, 4)
    assert started.event_type == "item.started"
    assert started.data["item"]["status"] == "in_progress"
    assert started.data["item"]["aggregated_output"] == ""
    assert started.data["item"]["exit_code"] == nil
    assert completed.event_type == "item.completed"
    assert completed.data["item"]["id"] == started.data["item"]["id"]

    assert [%Event{kind: :tool_use, data: %{"id" => "item_1", "type" => "command_execution"}}] =
             EventTranslator.translate([started])

    assert [%Event{kind: :tool_result, data: item}] = EventTranslator.translate([completed])
    assert item == completed.data["item"]
  end

  test "recorded error item and notification do not terminate before turn.failed" do
    events = Transcripts.load("failure")

    assert Enum.map(events, & &1.event_type) ==
             ["thread.started", "item.completed", "turn.started", "error", "turn.failed"]

    assert Enum.at(events, 1).data["item"]["type"] == "error"

    assert [%Event{kind: :session}, %Event{kind: :tool_result, data: %{"type" => "error"}}] =
             EventTranslator.translate(Enum.take(events, 3))

    observer = self()

    stream =
      Stream.map(events, fn event ->
        if event.event_type == "turn.failed", do: send(observer, :reached_turn_failed)
        event
      end)

    assert [%Event{kind: :session}, %Event{kind: :tool_result}, terminal] =
             EventTranslator.translate_stream(stream) |> Enum.to_list()

    assert_receive :reached_turn_failed
    assert terminal.kind == :error

    assert terminal.data ==
             %{
               reason: Transcripts.expected_error(Transcripts.failure()),
               data: List.last(events).data
             }
  end

  describe "thread_id capture" do
    test "injects thread_id from thread.started into the :result event as session_id" do
      events = [
        event("thread.started", %{"thread_id" => "thread-abc", "type" => "thread.started"}),
        event("turn.started", %{"type" => "turn.started"}),
        event("item.completed", %{
          "type" => "item.completed",
          "item" => %{"type" => "agent_message", "text" => "hi"}
        }),
        event("turn.completed", %{
          "type" => "turn.completed",
          "usage" => %{"input_tokens" => 10, "output_tokens" => 2}
        })
      ]

      translated = EventTranslator.translate(events)

      assert [
               %Event{kind: :session, data: %{session_id: "thread-abc"}},
               %Event{kind: :text, data: %{text: "hi"}},
               %Event{kind: :usage, data: %{input_tokens: 10, output_tokens: 2}},
               %Event{kind: :result, data: %{session_id: "thread-abc"}}
             ] = translated
    end

    test "emits the recorded thread ID as soon as thread.started arrives" do
      [started | _] = Transcripts.load("success")
      id = started.data["thread_id"]

      assert [%Event{kind: :session, data: data}] = EventTranslator.translate([started])
      assert data == %{session_id: id}
    end

    test "a valid start followed by an unusable one keeps the valid ID" do
      for bad <- [nil, "", 7] do
        translated =
          EventTranslator.translate([
            event("thread.started", %{"thread_id" => "thread-a"}),
            event("thread.started", %{"thread_id" => bad}),
            event("turn.completed", %{})
          ])

        assert [
                 %Event{kind: :session, data: %{session_id: "thread-a"}},
                 %Event{kind: :result, data: %{session_id: "thread-a"}}
               ] = translated
      end
    end

    test "repeated identical starts emit each and report the same ID on the result" do
      translated =
        EventTranslator.translate([
          event("thread.started", %{"thread_id" => "thread-a"}),
          event("thread.started", %{"thread_id" => "thread-a"}),
          event("turn.completed", %{})
        ])

      assert [
               %Event{kind: :session, data: %{session_id: "thread-a"}},
               %Event{kind: :session, data: %{session_id: "thread-a"}},
               %Event{kind: :result, data: %{session_id: "thread-a"}}
             ] = translated
    end

    test "a distinct second start is emitted and the last ID reaches the result" do
      translated =
        EventTranslator.translate([
          event("thread.started", %{"thread_id" => "thread-a"}),
          event("thread.started", %{"thread_id" => "thread-b"}),
          event("turn.completed", %{})
        ])

      assert [
               %Event{kind: :session, data: %{session_id: "thread-a"}},
               %Event{kind: :session, data: %{session_id: "thread-b"}},
               %Event{kind: :result, data: %{session_id: "thread-b"}}
             ] = translated
    end

    test "a resumed thread reports the ID the CLI supplies, same or different" do
      for reported <- ["thread-prior", "thread-forked"] do
        assert [%Event{kind: :session, data: %{session_id: ^reported}}] =
                 EventTranslator.translate([event("thread.started", %{"thread_id" => reported})])
      end
    end

    test "emits no :session event for a thread.started without a usable ID" do
      for thread_id <- [nil, ""] do
        assert [] =
                 EventTranslator.translate([
                   event("thread.started", %{"thread_id" => thread_id})
                 ])
      end
    end

    test "emits a :result event with nil session_id when thread.started is missing" do
      events = [
        event("turn.completed", %{"usage" => %{"input_tokens" => 1, "output_tokens" => 1}})
      ]

      translated = EventTranslator.translate(events)

      assert [
               %Event{kind: :usage},
               %Event{kind: :result, data: data}
             ] = translated

      refute Map.has_key?(data, :session_id)
    end
  end

  describe "item.completed translation" do
    test "agent_message becomes :text" do
      events = [
        event("item.completed", %{
          "item" => %{"type" => "agent_message", "text" => "hello world"}
        }),
        event("turn.completed", %{})
      ]

      assert [%Event{kind: :text, data: %{text: "hello world"}}, %Event{kind: :result}] =
               EventTranslator.translate(events)
    end

    test "separate completed agent messages stay distinct in the response" do
      events = [
        event("item.completed", %{
          "item" => %{"type" => "agent_message", "text" => "I will inspect the file."}
        }),
        event("item.completed", %{
          "item" => %{"type" => "agent_message", "text" => "The file is correct."}
        }),
        event("turn.completed", %{})
      ]

      translated = EventTranslator.translate(events)
      assert [%Event{kind: :text}, %Event{kind: :text}, %Event{kind: :result}] = translated
      assert Enum.all?(Enum.take(translated, 2), &(&1.data.message_boundary == true))

      assert Response.from_events(translated).text ==
               "I will inspect the file.\n\nThe file is correct."
    end

    test "legacy tool_call and tool_result names outside the exec schema are filtered" do
      events = [
        event("item.completed", %{"item" => %{"type" => "tool_call"}}),
        event("item.completed", %{"item" => %{"type" => "tool_result"}}),
        event("turn.completed", %{})
      ]

      assert [%Event{kind: :result}] = EventTranslator.translate(events)
    end

    test "unknown item types are filtered out" do
      events = [
        event("item.completed", %{"item" => %{"type" => "mystery"}}),
        event("turn.completed", %{})
      ]

      assert [%Event{kind: :result}] = EventTranslator.translate(events)
    end

    test "current action item types keep full completion once and compact start markers" do
      items = [
        %{
          "type" => "mcp_tool_call",
          "id" => "call-2",
          "server" => "fixture",
          "tool" => "read",
          "arguments" => %{},
          "result" => %{"content" => []},
          "status" => "completed"
        },
        %{
          "type" => "command_execution",
          "id" => "cmd-1",
          "command" => "echo fixture",
          "aggregated_output" => "fixture",
          "exit_code" => 0,
          "status" => "completed"
        },
        %{
          "type" => "file_change",
          "id" => "edit-1",
          "changes" => [%{"path" => "fixture.txt", "kind" => "add"}],
          "status" => "failed"
        },
        %{
          "type" => "web_search",
          "id" => "search-1",
          "query" => "example",
          "action" => %{"type" => "search"}
        },
        %{
          "type" => "collab_tool_call",
          "id" => "collab-1",
          "tool" => "wait",
          "sender_thread_id" => "t-1",
          "receiver_thread_ids" => ["t-2"],
          "prompt" => nil,
          "agents_states" => %{},
          "status" => "completed"
        }
      ]

      events =
        [event("thread.started", %{"thread_id" => "t-1"})] ++
          Enum.flat_map(items, fn item ->
            if item["type"] == "file_change" do
              [event("item.completed", %{"item" => item})]
            else
              [
                event("item.started", %{"item" => item}),
                event("item.completed", %{"item" => item})
              ]
            end
          end) ++
          [event("turn.completed", %{})]

      translated = EventTranslator.translate(events)

      assert Enum.map(translated, & &1.kind) ==
               [
                 :session,
                 :tool_use,
                 :tool_result,
                 :tool_use,
                 :tool_result,
                 :tool_result,
                 :tool_use,
                 :tool_result,
                 :tool_use,
                 :tool_result,
                 :result
               ]

      assert Enum.at(translated, 2).data["id"] == "call-2"
      assert Enum.at(translated, 4).data["aggregated_output"] == "fixture"
      assert Enum.at(translated, 5).data["status"] == "failed"
      assert Enum.at(translated, 7).data["query"] == "example"
      assert Enum.at(translated, 9).data["receiver_thread_ids"] == ["t-2"]
      assert List.last(translated).data.session_id == "t-1"
    end

    test "started and updated actions do not duplicate the full completion" do
      item = %{"type" => "mcp_tool_call", "id" => "call-1", "status" => "completed"}

      events = [
        event("item.started", %{"item" => %{item | "status" => "in_progress"}}),
        event("item.updated", %{"item" => %{item | "status" => "in_progress"}}),
        event("item.completed", %{"item" => item})
      ]

      assert [%Event{kind: :tool_use, data: marker}, %Event{kind: :tool_result, data: ^item}] =
               EventTranslator.translate(events)

      assert marker == %{"id" => "call-1", "type" => "mcp_tool_call"}
    end

    test "reasoning, plan, and non-fatal error items remain activity records" do
      items = [
        %{"id" => "reason-1", "type" => "reasoning", "text" => "Checking..."},
        %{
          "id" => "plan-1",
          "type" => "todo_list",
          "items" => [%{"text" => "Check", "completed" => true}]
        },
        %{"id" => "warning-1", "type" => "error", "message" => "Using fallback metadata"}
      ]

      translated =
        Enum.map(items, &event("item.completed", %{"item" => &1}))
        |> Kernel.++([event("turn.completed", %{})])
        |> EventTranslator.translate()

      assert Enum.map(translated, & &1.kind) == [
               :tool_result,
               :tool_result,
               :tool_result,
               :result
             ]

      assert Enum.map(Enum.take(translated, 3), & &1.data) == items
      assert Response.from_events(translated).text == ""
    end
  end

  test "translate_stream emits events before the turn is complete" do
    parent = self()

    raw =
      Stream.resource(
        fn -> 0 end,
        fn
          0 ->
            {[event("thread.started", %{"thread_id" => "t-stream"})], 1}

          1 ->
            {[
               event("item.completed", %{
                 "item" => %{"type" => "agent_message", "text" => "early"}
               })
             ], 2}

          2 ->
            send(parent, :terminal_read)
            {[event("turn.completed", %{})], 3}

          3 ->
            {:halt, 3}
        end,
        fn _ -> :ok end
      )

    [%Event{kind: :session}, first | rest] =
      EventTranslator.translate_stream(raw) |> Enum.to_list()

    assert first.kind == :text
    assert first.data.text == "early"
    assert_receive :terminal_read
    assert [%Event{kind: :result, data: %{session_id: "t-stream"}}] = rest
  end

  describe "turn.completed" do
    test "emits :usage when token counts are present" do
      events = [
        event("turn.completed", %{
          "usage" => %{
            "input_tokens" => 100,
            "output_tokens" => 50,
            "cached_input_tokens" => 80
          }
        })
      ]

      assert [
               %Event{
                 kind: :usage,
                 data: %{input_tokens: 100, output_tokens: 50, cached_input_tokens: 80}
               },
               %Event{kind: :result}
             ] = EventTranslator.translate(events)
    end

    test "skips :usage when no token counts are present" do
      events = [event("turn.completed", %{})]
      assert [%Event{kind: :result, data: data}] = EventTranslator.translate(events)
      assert data.usage_total == %{}
    end
  end

  describe "turn.completed usage" do
    @all_fields %{
      "input_tokens" => 626_594,
      "cached_input_tokens" => 567_936,
      "cache_write_input_tokens" => 7,
      "output_tokens" => 2634,
      "reasoning_output_tokens" => 799
    }

    defp completed(usage), do: [event("turn.completed", %{"usage" => usage})]

    test "first turn preserves inclusive input and normalized usage subsets" do
      total = %{
        input_tokens: 626_594,
        cached_input_tokens: 567_936,
        cache_write_input_tokens: 7,
        output_tokens: 2634,
        reasoning_output_tokens: 799
      }

      usage = Map.put(total, :context_tokens, 626_594)

      events = EventTranslator.translate(completed(@all_fields))

      assert [
               %Event{kind: :usage, data: ^usage},
               %Event{kind: :result, data: %{usage_total: ^total}}
             ] = events

      assert Response.from_events(events, []).usage == usage
    end

    test "resumed turn reports the delta from the previous completed total" do
      baseline = %{
        input_tokens: 14_956,
        cached_input_tokens: 12_160,
        cache_write_input_tokens: 0,
        output_tokens: 5,
        reasoning_output_tokens: 0
      }

      usage = %{
        "input_tokens" => 29_938,
        "cached_input_tokens" => 24_320,
        "cache_write_input_tokens" => 0,
        "output_tokens" => 10,
        "reasoning_output_tokens" => 0
      }

      events = EventTranslator.translate(completed(usage), usage_baseline: baseline)
      assert [%Event{kind: :usage, data: delta}, %Event{kind: :result, data: result}] = events

      assert delta == %{
               input_tokens: 14_982,
               cached_input_tokens: 12_160,
               cache_write_input_tokens: 0,
               output_tokens: 5,
               reasoning_output_tokens: 0,
               context_tokens: 14_982
             }

      assert Response.from_events(events, []).usage == delta

      assert result.usage_total.input_tokens == 29_938
    end

    test "unknown baseline omits usage but still reports the total" do
      assert [%Event{kind: :result, data: %{usage_total: %{input_tokens: 5}}}] =
               EventTranslator.translate(completed(%{"input_tokens" => 5}), usage_baseline: %{})
    end

    test "missing fields produce no delta and no zeros" do
      baseline = %{input_tokens: 10, output_tokens: 2}

      assert [%Event{kind: :usage, data: data}, %Event{kind: :result}] =
               EventTranslator.translate(
                 completed(%{"input_tokens" => 25, "reasoning_output_tokens" => 3}),
                 usage_baseline: baseline
               )

      assert data == %{input_tokens: 15, context_tokens: 15}
    end

    test "maps with only optional counters are kept, including zeros" do
      assert [%Event{kind: :usage, data: %{reasoning_output_tokens: 0}}, %Event{}] =
               EventTranslator.translate(completed(%{"reasoning_output_tokens" => 0}))
    end

    test "decreased counters are suppressed and never negative" do
      baseline = %{input_tokens: 100, output_tokens: 10}

      assert [%Event{kind: :usage, data: data}, %Event{kind: :result, data: result}] =
               EventTranslator.translate(
                 completed(%{"input_tokens" => 40, "output_tokens" => 15}),
                 usage_baseline: baseline
               )

      assert data == %{output_tokens: 5}
      assert result.usage_total == %{input_tokens: 40, output_tokens: 15}

      assert [%Event{kind: :result}] =
               EventTranslator.translate(completed(%{"input_tokens" => 1}),
                 usage_baseline: baseline
               )
    end

    test "non-integer and negative counters are ignored" do
      usage = %{"input_tokens" => "9", "output_tokens" => 4, "cached_input_tokens" => -1}

      assert [%Event{kind: :usage, data: %{output_tokens: 4}}, %Event{}] =
               EventTranslator.translate(completed(usage))
    end
  end

  describe "response_text" do
    defp message(text),
      do: event("item.completed", %{"item" => %{"type" => "agent_message", "text" => text}})

    @commentary "Let me check the file first."
    @final_json ~s({"answer":42,"source":"lib/foo.ex"})

    defp commentary_then_json do
      [
        event("thread.started", %{"thread_id" => "t-json"}),
        message(@commentary),
        event("item.completed", %{"item" => %{"type" => "reasoning", "text" => "..."}}),
        message(@final_json),
        event("turn.completed", %{"usage" => %{"input_tokens" => 7, "output_tokens" => 3}})
      ]
    end

    test "default :all_messages keeps the :result free of :text and joins every message" do
      translated = EventTranslator.translate(commentary_then_json())

      assert Enum.map(translated, &{&1.kind, &1.data}) ==
               Enum.map(
                 EventTranslator.translate(commentary_then_json(), response_text: :all_messages),
                 &{&1.kind, &1.data}
               )

      assert Enum.map(translated, & &1.kind) == [
               :session,
               :text,
               :tool_result,
               :text,
               :usage,
               :result
             ]

      refute Map.has_key?(List.last(translated).data, :text)

      response = Response.from_events(translated)
      assert response.text == @commentary <> "\n\n" <> @final_json
      assert {:error, _} = Jason.decode(response.text)
    end

    test ":final_message reports the last agent_message as :text so JSON after commentary parses" do
      translated =
        EventTranslator.translate(commentary_then_json(), response_text: :final_message)

      assert Enum.map(translated, & &1.kind) == [
               :session,
               :text,
               :tool_result,
               :text,
               :usage,
               :result
             ]

      assert Enum.at(translated, 1).data == %{text: @commentary, message_boundary: true}
      assert Enum.at(translated, 3).data == %{text: @final_json, message_boundary: true}

      assert List.last(translated).data == %{
               session_id: "t-json",
               usage_total: %{input_tokens: 7, output_tokens: 3},
               text: @final_json
             }

      response = Response.from_events(translated)
      assert response.text == @final_json
      assert Jason.decode!(response.text) == %{"answer" => 42, "source" => "lib/foo.ex"}
      assert response.usage == %{input_tokens: 7, output_tokens: 3, context_tokens: 7}
      assert response.session_id == nil
    end

    test ":final_message keeps an empty last message empty" do
      events = [message("draft answer"), message(""), event("turn.completed", %{})]

      assert [%Event{kind: :text}, %Event{kind: :text}, %Event{kind: :result, data: %{text: ""}}] =
               EventTranslator.translate(events, response_text: :final_message)

      assert Response.from_events(
               EventTranslator.translate(events, response_text: :final_message)
             ).text ==
               ""

      assert Response.from_events(EventTranslator.translate(events)).text == "draft answer"
    end

    test ":final_message reports an empty string for a turn without agent messages" do
      events = [
        event("item.completed", %{"item" => %{"type" => "reasoning", "text" => "thinking"}}),
        event("turn.completed", %{})
      ]

      assert [%Event{kind: :tool_result}, %Event{kind: :result, data: %{text: ""}}] =
               EventTranslator.translate(events, response_text: :final_message)

      assert [%Event{kind: :tool_result}, %Event{kind: :result, data: data}] =
               EventTranslator.translate(events)

      refute Map.has_key?(data, :text)
    end

    test ":final_message tracks text per invocation" do
      first = [message("first turn"), event("turn.completed", %{})]
      second = [event("turn.completed", %{})]

      assert [%Event{kind: :text}, %Event{kind: :result, data: %{text: "first turn"}}] =
               EventTranslator.translate(first, response_text: :final_message)

      assert [%Event{kind: :result, data: %{text: ""}}] =
               EventTranslator.translate(second, response_text: :final_message)
    end

    test ":final_message leaves failures and stream errors unchanged" do
      failed = [message("partial"), event("turn.failed", %{"error" => "rate limited"})]

      assert [%Event{kind: :text}, %Event{kind: :error, data: %{reason: reason} = data}] =
               EventTranslator.translate(failed, response_text: :final_message)

      assert reason == Transcripts.expected_error("rate limited")
      refute Map.has_key?(data, :text)

      dangling = [message("partial"), event("error", %{"message" => "network down"})]

      assert [%Event{kind: :text}, %Event{kind: :error, data: %{reason: reason} = data}] =
               EventTranslator.translate(dangling, response_text: :final_message)

      assert reason == Transcripts.expected_error("network down")
      refute Map.has_key?(data, :text)

      timed_out = [message("partial"), %CodexWrapper.StreamError{reason: {:idle_timeout, 5}}]

      assert [%Event{kind: :text}, %Event{kind: :error, data: %{reason: reason}}] =
               EventTranslator.translate(timed_out, response_text: :final_message)

      assert reason == Transcripts.expected_error({:idle_timeout, 5})
    end

    test ":final_message streams every :text event before the terminal event" do
      parent = self()

      raw =
        Stream.resource(
          fn -> 0 end,
          fn
            0 ->
              {[message("early")], 1}

            1 ->
              {[message("late")], 2}

            2 ->
              send(parent, :terminal_read)
              {[event("turn.completed", %{})], 3}

            3 ->
              {:halt, 3}
          end,
          fn _ -> :ok end
        )

      [first, second | rest] =
        EventTranslator.translate_stream(raw, response_text: :final_message) |> Enum.to_list()

      assert {first.kind, first.data.text} == {:text, "early"}
      assert {second.kind, second.data.text} == {:text, "late"}
      assert_receive :terminal_read
      assert [%Event{kind: :result, data: %{text: "late"}}] = rest
    end
  end

  describe "error events" do
    test "turn.failed becomes a terminal :error" do
      events = [
        event("thread.started", %{"thread_id" => "t-1"}),
        event("turn.failed", %{"error" => "rate limited"})
      ]

      assert [%Event{kind: :session}, %Event{kind: :error, data: %{reason: reason}}] =
               EventTranslator.translate(events)

      assert reason == Transcripts.expected_error("rate limited")
    end

    test "error notification followed by completion does not fail the turn" do
      events = [
        event("error", %{"message" => "Reconnecting... 1/5"}),
        event("item.completed", %{"item" => %{"type" => "agent_message", "text" => "done"}}),
        event("turn.completed", %{})
      ]

      assert [%Event{kind: :text, data: %{text: "done"}}, %Event{kind: :result}] =
               EventTranslator.translate(events)
    end

    test "turn.failed preserves a structured error" do
      events = [
        event("error", %{"message" => "Reconnecting... 1/5"}),
        event("turn.failed", %{"error" => %{"message" => "connection lost"}})
      ]

      assert [%Event{kind: :error, data: %{reason: reason}}] =
               EventTranslator.translate(events)

      assert reason == Transcripts.expected_error(%{"message" => "connection lost"})
    end

    test "turn.failed uses the latest notification when it has no reason" do
      events = [
        event("error", %{"message" => "first error"}),
        event("error", %{"message" => "last error"}),
        event("turn.failed", %{})
      ]

      assert [%Event{kind: :error, data: %{reason: reason}}] =
               EventTranslator.translate(events)

      assert reason == Transcripts.expected_error("last error")
    end

    test "error notification at end of stream becomes a terminal error" do
      events = [event("error", %{"message" => "network down"})]

      assert [%Event{kind: :error, data: %{reason: reason}}] =
               EventTranslator.translate(events)

      assert reason == Transcripts.expected_error("network down")
    end

    test "error notification with neither field falls back to :unknown at end of stream" do
      assert [%Event{kind: :error, data: %{reason: reason}}] =
               EventTranslator.translate([event("error", %{})])

      assert reason == Transcripts.expected_error(:unknown)
    end
  end

  describe "filtered events" do
    test "turn.started is filtered" do
      events = [event("turn.started", %{}), event("turn.completed", %{})]
      assert [%Event{kind: :result}] = EventTranslator.translate(events)
    end

    test "unknown event types are filtered" do
      events = [
        event("mystery.event", %{"foo" => "bar"}),
        event("turn.completed", %{})
      ]

      assert [%Event{kind: :result}] = EventTranslator.translate(events)
    end
  end
end
