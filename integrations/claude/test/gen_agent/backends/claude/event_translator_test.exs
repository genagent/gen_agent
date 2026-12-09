defmodule GenAgent.Backends.Claude.EventTranslatorTest do
  use ExUnit.Case, async: true

  alias ClaudeWrapper.StreamEvent
  alias GenAgent.Backends.Claude.EventTranslator
  alias GenAgent.Event

  defp stream_event(type, data) do
    %StreamEvent{type: type, data: data, raw: ""}
  end

  defp error_struct?, do: Code.ensure_loaded?(GenAgent.Backend.Error)

  defp recording(name) do
    "../../../fixtures/claude/2.1.340/#{name}.jsonl"
    |> Path.expand(__DIR__)
    |> File.stream!()
    |> Enum.map(fn line ->
      assert {:ok, event} = StreamEvent.parse(line)
      event
    end)
    |> EventTranslator.translate_stream()
    |> Enum.to_list()
  end

  describe "translate/1 -- system events" do
    test "are filtered out" do
      assert EventTranslator.translate(stream_event("system", %{"info" => "init"})) == []
    end

    test "init exposes model and session capabilities without forwarding the raw envelope" do
      init =
        stream_event("system", %{
          "subtype" => "init",
          "session_id" => "sess-init",
          "model" => "claude-sonnet-4-5",
          "permissionMode" => "default",
          "tools" => ["Read", "Bash"],
          "cwd" => "/private/project"
        })

      assert [%Event{kind: :session, data: data}] = EventTranslator.translate(init)

      assert data == %{
               session_id: "sess-init",
               model: "claude-sonnet-4-5",
               permission_mode: "default",
               tools: ["Read", "Bash"]
             }
    end
  end

  describe "translate/1 -- init session ids" do
    test "an init without a session ID still emits its metadata and omits :session_id" do
      for init_data <- [%{}, %{"session_id" => ""}, %{"session_id" => nil}] do
        init =
          stream_event(
            "system",
            Map.merge(%{"subtype" => "init", "model" => "claude-sonnet-4-5"}, init_data)
          )

        assert [%Event{kind: :session, data: data}] = EventTranslator.translate(init)
        assert data == %{model: "claude-sonnet-4-5"}
      end
    end

    test "a fork reports the new ID the CLI supplies, not the source ID" do
      init =
        stream_event("system", %{
          "subtype" => "init",
          "session_id" => "forked-session",
          "resume" => "source-session"
        })

      assert [%Event{kind: :session, data: %{session_id: "forked-session"} = data}] =
               EventTranslator.translate(init)

      refute Map.has_key?(data, :resume)
    end
  end

  describe "translate/1 -- assistant events" do
    test "with content as a list of text blocks" do
      event =
        stream_event("assistant", %{
          "content" => [
            %{"type" => "text", "text" => "hello"},
            %{"type" => "text", "text" => " world"}
          ]
        })

      assert [%Event{kind: :text, data: %{text: "hello world"}}] =
               EventTranslator.translate(event)
    end

    test "with content as a plain string" do
      event = stream_event("assistant", %{"content" => "just a string"})

      assert [%Event{kind: :text, data: %{text: "just a string"}}] =
               EventTranslator.translate(event)
    end

    test "with a wrapping :message key" do
      event =
        stream_event("assistant", %{
          "message" => %{"content" => [%{"text" => "nested"}]}
        })

      assert [%Event{kind: :text, data: %{text: "nested"}}] =
               EventTranslator.translate(event)
    end

    test "preserves the parent tool ID on text and tool-use blocks" do
      event =
        stream_event("assistant", %{
          "parent_tool_use_id" => "parent-1",
          "message" => %{
            "content" => [
              %{"type" => "text", "text" => "reading"},
              %{"type" => "tool_use", "id" => "call-1", "name" => "Read", "input" => %{}}
            ]
          }
        })

      assert [
               %Event{kind: :text, data: %{text: "reading", parent_tool_use_id: "parent-1"}},
               %Event{kind: :tool_use, data: %{parent_tool_use_id: "parent-1"}}
             ] = EventTranslator.translate(event)
    end

    test "with no text or tool content is filtered out" do
      event = stream_event("assistant", %{"content" => [%{"type" => "image"}]})
      assert EventTranslator.translate(event) == []
    end
  end

  describe "translate/1 -- content_block_delta events" do
    test "with text delta" do
      event = stream_event("content_block_delta", %{"delta" => %{"text" => "chunk"}})

      assert [%Event{kind: :text, data: %{text: "chunk"}}] =
               EventTranslator.translate(event)
    end

    test "preserves the parent tool ID on a text delta" do
      event =
        stream_event("content_block_delta", %{
          "parent_tool_use_id" => "parent-1",
          "delta" => %{"text" => "chunk"}
        })

      assert [%Event{kind: :text, data: %{text: "chunk", parent_tool_use_id: "parent-1"}}] =
               EventTranslator.translate(event)
    end

    test "without text delta is filtered out" do
      event = stream_event("content_block_delta", %{"delta" => %{"other" => "thing"}})
      assert EventTranslator.translate(event) == []
    end
  end

  describe "translate/1 -- tool events" do
    test "tool_use passes data through" do
      data = %{"name" => "bash", "input" => %{"cmd" => "ls"}}
      event = stream_event("tool_use", data)

      assert [%Event{kind: :tool_use, data: ^data}] = EventTranslator.translate(event)
    end

    test "tool_result passes data through" do
      data = %{"tool_use_id" => "abc", "content" => "file1\nfile2"}
      event = stream_event("tool_result", data)

      assert [%Event{kind: :tool_result, data: ^data}] = EventTranslator.translate(event)
    end

    test "preserves the parent tool ID on user tool-result blocks" do
      event =
        stream_event("user", %{
          "parent_tool_use_id" => "parent-1",
          "message" => %{
            "content" => [
              %{"type" => "tool_result", "tool_use_id" => "call-1", "content" => "ok"}
            ]
          }
        })

      assert [%Event{kind: :tool_result, data: %{parent_tool_use_id: "parent-1"}}] =
               EventTranslator.translate(event)
    end
  end

  describe "translate/1 -- result events" do
    test "extracts text, session_id, and metadata" do
      event =
        stream_event("result", %{
          "result" => "all done",
          "session_id" => "sess-123",
          "total_cost_usd" => 0.02,
          "duration_ms" => 1500,
          "num_turns" => 2,
          "is_error" => false
        })

      assert [
               %Event{kind: :usage, data: %{cost_usd: 0.02}},
               %Event{
                 kind: :result,
                 data: %{
                   text: "all done",
                   session_id: "sess-123",
                   cost_usd: 0.02,
                   duration_ms: 1500,
                   num_turns: 2,
                   is_error: false
                 }
               }
             ] = EventTranslator.translate(event)
    end

    test "emits a :usage event ahead of the :result event when token counts are present" do
      event =
        stream_event("result", %{
          "result" => "done",
          "usage" => %{"input_tokens" => 10, "output_tokens" => 3}
        })

      assert [
               %Event{kind: :usage, data: %{input_tokens: 10, output_tokens: 3}},
               %Event{kind: :result}
             ] = EventTranslator.translate(event)
    end

    test "sums per-model counters across models" do
      event =
        stream_event("result", %{
          "usage" => %{"input_tokens" => 1},
          "modelUsage" => %{
            "main" => %{"inputTokens" => 2, "cacheReadInputTokens" => 9, "outputTokens" => 7},
            "helper" => %{
              "inputTokens" => 3,
              "cacheReadInputTokens" => 5,
              "cacheCreationInputTokens" => 4,
              "outputTokens" => 5,
              "thinkingTokens" => 2
            }
          }
        })

      assert [%Event{kind: :usage, data: usage}, %Event{kind: :result}] =
               EventTranslator.translate(event)

      assert usage == %{
               input_tokens: 23,
               cached_input_tokens: 14,
               cache_write_input_tokens: 4,
               output_tokens: 12,
               reasoning_output_tokens: 2
             }
    end

    test "subtracts token baselines per model and falls back to summed model cost" do
      previous = %{
        "modelUsage" => %{
          "main" => %{"inputTokens" => 10, "outputTokens" => 5, "costUSD" => 0.02},
          "old-helper" => %{"inputTokens" => 50, "outputTokens" => 9, "costUSD" => 0.01}
        }
      }

      current = %{
        "modelUsage" => %{
          "main" => %{"inputTokens" => 13, "outputTokens" => 6, "costUSD" => 0.04},
          "new-helper" => %{"inputTokens" => 4, "outputTokens" => 2, "costUSD" => 0.01}
        }
      }

      assert [%Event{kind: :usage, data: usage}, %Event{kind: :result, data: result}] =
               [stream_event("result", current)]
               |> EventTranslator.translate_stream(
                 usage_baseline: EventTranslator.usage_total(previous)
               )
               |> Enum.to_list()

      assert usage.input_tokens == 7
      assert usage.output_tokens == 3
      assert_in_delta usage.cost_usd, 0.02, 1.0e-10
      assert result.cost_usd == usage.cost_usd
    end

    test "uses native counters and costs across models even when cumulative totals decrease" do
      baseline = %{models: %{"main" => %{"outputTokens" => 100}}, cost: 1.0}

      result =
        stream_event("result", %{
          "total_cost_usd" => 0.4,
          "usage" => %{"input_tokens" => 2, "output_tokens" => 1},
          "modelUsage" => %{"main" => %{"outputTokens" => 40}},
          "model_usage_since_last_result" => %{
            "main" => %{"inputTokens" => 2, "outputTokens" => 1, "costUSD" => 0.02},
            "helper" => %{"inputTokens" => 3, "outputTokens" => 4, "costUSD" => 0.01}
          }
        })

      assert [%Event{kind: :usage, data: usage}, %Event{kind: :result, data: terminal}] =
               [result]
               |> EventTranslator.translate_stream(usage_baseline: baseline)
               |> Enum.to_list()

      assert usage.input_tokens == 5
      assert usage.output_tokens == 5
      assert_in_delta usage.cost_usd, 0.03, 1.0e-10
      assert terminal.cost_usd == usage.cost_usd
    end

    test "omits cost when native usage does not give a cost for every model" do
      result =
        stream_event("result", %{
          "total_cost_usd" => 1.0,
          "model_usage_since_last_result" => %{
            "main" => %{"outputTokens" => 1, "costUSD" => 0.01},
            "helper" => %{"outputTokens" => 2}
          }
        })

      assert [%Event{kind: :usage, data: %{output_tokens: 3}}, %Event{kind: :result, data: data}] =
               EventTranslator.translate(result)

      refute Map.has_key?(data, :cost_usd)
    end

    test "a decrease in a counter or cost invalidates the whole legacy baseline" do
      baseline = %{
        models: %{"main" => %{"outputTokens" => 100, "costUSD" => 1.0}},
        cost: 1.0
      }

      for {output, model_cost, total_cost} <- [{40, 1.1, 1.1}, {150, 1.1, 0.4}, {150, 0.4, 1.1}] do
        result =
          stream_event("result", %{
            "total_cost_usd" => total_cost,
            "usage" => %{"input_tokens" => 5, "output_tokens" => 7},
            "modelUsage" => %{"main" => %{"outputTokens" => output, "costUSD" => model_cost}}
          })

        assert [%Event{kind: :usage, data: usage}, %Event{kind: :result, data: terminal}] =
                 [result]
                 |> EventTranslator.translate_stream(usage_baseline: baseline)
                 |> Enum.to_list()

        assert usage == %{input_tokens: 5, output_tokens: 7}
        refute Map.has_key?(terminal, :cost_usd)
      end
    end

    test "omits total input when uncached input is missing" do
      for payload <- [
            %{"usage" => %{"cache_read_input_tokens" => 7, "cache_creation_input_tokens" => 3}},
            %{
              "usage" => %{"input_tokens" => 1},
              "modelUsage" => %{
                "main" => %{"inputTokens" => 1, "cacheReadInputTokens" => 7},
                "helper" => %{"cacheCreationInputTokens" => 3}
              }
            }
          ] do
        assert [%Event{kind: :usage, data: usage}, %Event{kind: :result}] =
                 EventTranslator.translate(stream_event("result", payload))

        assert usage == %{cached_input_tokens: 7, cache_write_input_tokens: 3}
      end
    end

    test "does not emit a :usage event when token counts are absent" do
      event = stream_event("result", %{"result" => "done", "usage" => %{"other" => 1}})
      assert [%Event{kind: :result}] = EventTranslator.translate(event)
    end

    test "drops nil metadata fields" do
      event = stream_event("result", %{"result" => "ok"})

      assert [%Event{kind: :result, data: data}] = EventTranslator.translate(event)
      refute Map.has_key?(data, :session_id)
      refute Map.has_key?(data, :cost_usd)
      assert data.text == "ok"
      assert data.is_error == false
    end

    test "omits :text when the result field is missing or empty" do
      for extra <- [%{}, %{"result" => ""}] do
        event = stream_event("result", Map.put(extra, "session_id", "sess-x"))

        assert [%Event{kind: :result, data: data}] = EventTranslator.translate(event)
        assert data.session_id == "sess-x"
        refute Map.has_key?(data, :text)
        assert data.raw == Map.put(extra, "session_id", "sess-x")
      end
    end

    test "keeps the raw result map on success" do
      data = %{
        "result" => "",
        "structured_output" => %{"answer" => 42},
        "stop_reason" => "end_turn",
        "permission_denials" => [%{"tool_name" => "Bash"}],
        "duration_api_ms" => 9
      }

      assert [%Event{kind: :result, data: %{raw: ^data}}] =
               EventTranslator.translate(stream_event("result", data))
    end

    test "stream leaves :text off the result so Response falls back to text events" do
      for result <- [%{"result" => ""}, %{}] do
        events =
          [
            stream_event("assistant", %{"content" => [%{"type" => "text", "text" => "the plan"}]}),
            stream_event("result", result)
          ]
          |> EventTranslator.translate_stream()
          |> Enum.to_list()

        assert %Event{kind: :result, data: data} = List.last(events)
        refute Map.has_key?(data, :text)
        assert data.raw == result
        assert GenAgent.Response.from_events(events).text == "the plan"
      end
    end

    test "stream keeps a nonempty result over assistant text" do
      events =
        [
          stream_event("assistant", %{"content" => [%{"type" => "text", "text" => "draft"}]}),
          stream_event("result", %{"result" => "final"})
        ]
        |> EventTranslator.translate_stream()
        |> Enum.to_list()

      assert %Event{data: %{text: "final"}} = List.last(events)
    end

    test "failed result message uses errors when result is absent or empty" do
      for extra <- [%{}, %{"result" => ""}] do
        data =
          Map.merge(extra, %{
            "subtype" => "error_during_execution",
            "is_error" => true,
            "errors" => ["something broke", "again"],
            "num_turns" => 2,
            "session_id" => "s"
          })

        assert [%Event{kind: :error, data: %{reason: reason}}] =
                 EventTranslator.translate(stream_event("result", data))

        assert reason.message == "something broke; again"
        assert GenAgent.ClaudeErrors.raw(reason).errors == ["something broke", "again"]
        assert GenAgent.ClaudeErrors.raw(reason).num_turns == 2
      end
    end

    test "failed result prefers result string, then falls back from empty errors" do
      with_result = %{"is_error" => true, "result" => "text", "errors" => ["e"]}

      assert [%Event{data: %{reason: %{message: "text"}}}] =
               EventTranslator.translate(stream_event("result", with_result))

      empty = %{"is_error" => true, "errors" => [], "error" => "plain"}

      assert [%Event{data: %{reason: %{message: "plain"} = reason}}] =
               EventTranslator.translate(stream_event("result", empty))

      refute Map.has_key?(reason, :errors)

      assert [%Event{data: %{reason: reason}}] =
               EventTranslator.translate(stream_event("result", %{"is_error" => true}))

      assert GenAgent.ClaudeErrors.raw(reason).message == :unknown
    end

    # auto-mode-unchecked.jsonl is synthetic: derived from the recorded
    # success-ok.jsonl with the result shape reported in issue #600.
    test "completed turn flagged is_error with warnings is a result" do
      events = recording("auto-mode-unchecked")
      assert %Event{kind: :result, data: data} = List.last(events)
      assert data.text == "Review complete: no issues found."
      assert data.is_error == true
      assert [warning] = data.errors
      assert warning =~ "[auto_mode_unchecked]"
      assert data.raw["errors"] == data.errors
      refute Enum.any?(events, &(&1.kind == :error))
    end

    test "recorded api failures are classified errors" do
      assert %Event{kind: :error, data: %{reason: reason}} =
               "api-error-model" |> recording() |> List.last()

      assert reason.message =~ "issue with the selected model"
      raw = GenAgent.ClaudeErrors.raw(reason)
      assert raw.api_error_type == "not_found_error"
      assert raw.api_error_status == 404
      assert raw.terminal_reason == "api_error"
      assert raw.result == reason.message

      if error_struct?() do
        assert reason.kind == :invalid_request
        assert reason.status == 404
        refute reason.retryable?
      end

      assert %Event{kind: :error, data: %{reason: reason}} =
               "api-error-auth" |> recording() |> List.last()

      assert GenAgent.ClaudeErrors.raw(reason).api_error_type == "authentication_error"

      if error_struct?() do
        assert reason.kind == :authentication
        assert reason.status == 401
      end
    end

    test "api error markers win over warnings, and overload is retryable" do
      data = %{
        "subtype" => "success",
        "is_error" => true,
        "result" => "answer",
        "errors" => ["warn"],
        "api_error_status" => 529,
        "api_error_type" => "overloaded_error"
      }

      assert [%Event{kind: :error, data: %{reason: reason}}] =
               EventTranslator.translate(stream_event("result", data))

      assert GenAgent.ClaudeErrors.raw(reason).api_error_status == 529

      if error_struct?() do
        assert reason.kind == :server_error
        assert reason.retryable?
      end

      typed = Map.delete(data, "api_error_status")

      assert [%Event{kind: :error, data: %{reason: reason}}] =
               EventTranslator.translate(stream_event("result", typed))

      assert GenAgent.ClaudeErrors.raw(reason).api_error_type == "overloaded_error"

      if error_struct?() do
        assert reason.kind == :server_error
        assert reason.retryable?
      end

      by_reason = %{"is_error" => true, "terminal_reason" => "api_error", "result" => "x"}

      assert [%Event{kind: :error}] =
               EventTranslator.translate(stream_event("result", by_reason))
    end

    test "other is_error results stay errors and keep the result text" do
      base = %{"subtype" => "success", "is_error" => true, "result" => "answer"}

      for extra <- [
            %{},
            %{"errors" => []},
            %{"errors" => ["Connection terminated"]},
            %{"errors" => [nil]},
            %{"errors" => ["Auto mode ... [auto_mode_unchecked]", "Connection terminated"]},
            %{"errors" => ["Auto mode ... [auto_mode_unchecked]", nil]},
            %{"errors" => ["warn"], "terminal_reason" => "max_turns"},
            %{"errors" => ["warn"], "result" => ""},
            %{"errors" => ["warn"], "subtype" => "error_during_execution"}
          ] do
        assert [%Event{kind: :error, data: %{reason: reason}}] =
                 EventTranslator.translate(stream_event("result", Map.merge(base, extra)))

        expected = Map.get(extra, "result", "answer")

        assert Map.get(GenAgent.ClaudeErrors.raw(reason), :result) ==
                 if(expected == "", do: nil, else: expected)
      end
    end

    test "falls back to cost_usd when total_cost_usd is absent" do
      event = stream_event("result", %{"result" => "ok", "cost_usd" => 0.05})

      assert [
               %Event{kind: :usage, data: %{cost_usd: 0.05}},
               %Event{kind: :result, data: %{cost_usd: 0.05}}
             ] =
               EventTranslator.translate(event)
    end
  end

  describe "translate/1 -- error events" do
    test "extracts reason from data[\"error\"]" do
      event = stream_event("error", %{"error" => "auth failed", "code" => 401})

      assert [%Event{kind: :error, data: %{reason: reason}}] =
               EventTranslator.translate(event)

      assert reason == GenAgent.ClaudeErrors.expected("auth failed")
    end

    test "falls back to data[\"message\"]" do
      event = stream_event("error", %{"message" => "network unreachable"})

      assert [%Event{kind: :error, data: %{reason: reason}}] =
               EventTranslator.translate(event)

      assert reason == GenAgent.ClaudeErrors.expected("network unreachable")
    end

    test "uses :unknown when neither field is present" do
      event = stream_event("error", %{})
      assert [%Event{kind: :error, data: %{reason: reason}}] = EventTranslator.translate(event)
      assert reason == GenAgent.ClaudeErrors.expected(:unknown)
    end
  end

  describe "translate/1 -- unknown events" do
    test "are filtered out" do
      assert EventTranslator.translate(stream_event("what_even", %{})) == []
      assert EventTranslator.translate(stream_event(nil, %{})) == []
    end
  end

  describe "translate_stream/1 context measurements" do
    defp assistant(model, usage, extra \\ %{}) do
      stream_event(
        "assistant",
        Map.merge(
          %{"message" => %{"model" => model, "usage" => usage, "content" => []}},
          extra
        )
      )
    end

    defp context_usage(raw) do
      raw
      |> EventTranslator.translate_stream()
      |> Enum.find(&(&1.kind == :usage))
      |> Map.fetch!(:data)
    end

    test "uses the last top-level call and ignores subagent calls" do
      usage =
        context_usage([
          assistant("main", %{"input_tokens" => 5, "cache_read_input_tokens" => 100}),
          assistant(
            "sub",
            %{"input_tokens" => 900, "cache_read_input_tokens" => 9_000},
            %{"parent_tool_use_id" => "call-1"}
          ),
          assistant("main", %{
            "input_tokens" => 7,
            "cache_read_input_tokens" => 200,
            "cache_creation_input_tokens" => 30
          }),
          stream_event("result", %{
            "result" => "ok",
            "usage" => %{"input_tokens" => 12, "output_tokens" => 4},
            "modelUsage" => %{
              "main" => %{"contextWindow" => 1_000_000},
              "sub" => %{"contextWindow" => 200_000}
            }
          })
        ])

      assert usage == %{
               input_tokens: 12,
               output_tokens: 4,
               context_tokens: 237,
               context_window: 1_000_000
             }
    end

    test "falls back to a single modelUsage entry and omits unknown values" do
      only =
        context_usage([
          assistant("alias", %{"input_tokens" => 3}),
          stream_event("result", %{
            "usage" => %{"input_tokens" => 3, "output_tokens" => 1},
            "modelUsage" => %{"full-model-id" => %{"contextWindow" => 200_000}}
          })
        ])

      assert only.context_window == 200_000

      none =
        context_usage([
          stream_event("result", %{"usage" => %{"input_tokens" => 3, "output_tokens" => 1}})
        ])

      assert none == %{input_tokens: 3, output_tokens: 1}
    end

    test "reports context without terminal token counts" do
      events =
        [
          assistant("main", %{"input_tokens" => 4}),
          stream_event("result", %{"result" => "ok"})
        ]
        |> EventTranslator.translate_stream()
        |> Enum.to_list()

      assert [%{kind: :usage, data: %{context_tokens: 4}}, %{kind: :result}] = events
    end
  end

  describe "translate_stream/1" do
    test "recorded CLI init model reaches terminal response" do
      fixture = Path.expand("../../../fixtures/claude/2.1.284/json-schema.jsonl", __DIR__)

      events =
        fixture
        |> File.stream!()
        |> Stream.map(fn line ->
          {:ok, event} = StreamEvent.parse(line)
          event
        end)
        |> EventTranslator.translate_stream()
        |> Enum.to_list()

      assert [%Event{kind: :session, data: %{model: "claude-haiku-4-5-20251001"}} | _] = events

      assert %Event{kind: :result, data: %{model: "claude-haiku-4-5-20251001"}} =
               List.last(events)
    end

    test "flattens a mixed stream into a GenAgent.Event stream" do
      inputs = [
        stream_event("system", %{}),
        stream_event("assistant", %{"content" => [%{"text" => "hi"}]}),
        stream_event("tool_use", %{"name" => "bash"}),
        stream_event("result", %{"result" => "done"})
      ]

      outputs = inputs |> EventTranslator.translate_stream() |> Enum.to_list()

      assert Enum.map(outputs, & &1.kind) == [:text, :tool_use, :result]
    end

    test "parses nested tool calls and returns while avoiding streamed text duplication" do
      lines = [
        ~s({"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"Hello"}}}),
        ~s({"type":"assistant","message":{"content":[{"type":"text","text":"Hello"},{"type":"tool_use","id":"call-1","name":"mcp__fixture__read","input":{"path":"README.md"}},{"type":"text","text":" world"}]}}),
        ~s({"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"call-1","content":"ok","is_error":false}]}}),
        ~s({"type":"result","result":"Hello world","session_id":"s-1","usage":{"input_tokens":2,"output_tokens":3}})
      ]

      events =
        lines
        |> Enum.map(fn line ->
          {:ok, event} = StreamEvent.parse(line)
          event
        end)
        |> EventTranslator.translate_stream()
        |> Enum.to_list()

      assert Enum.map(events, & &1.kind) == [
               :text,
               :tool_use,
               :text,
               :tool_result,
               :usage,
               :result
             ]

      assert Enum.at(events, 0).data.text == "Hello"
      assert Enum.at(events, 1).data["input"] == %{"path" => "README.md"}
      assert Enum.at(events, 2).data.text == " world"
      assert Enum.at(events, 3).data["tool_use_id"] == "call-1"
    end

    test "interleaved subagent messages do not reset another parent's text deduplication" do
      inputs = [
        stream_event("stream_event", %{
          "event" => %{
            "type" => "content_block_delta",
            "index" => 0,
            "delta" => %{"type" => "text_delta", "text" => "Hello"}
          }
        }),
        stream_event("assistant", %{
          "parent_tool_use_id" => "parent-1",
          "message" => %{
            "content" => [
              %{"type" => "tool_use", "id" => "sub-call", "name" => "Read", "input" => %{}}
            ]
          }
        }),
        stream_event("assistant", %{
          "message" => %{"content" => [%{"type" => "text", "text" => "Hello world"}]}
        })
      ]

      assert [
               %Event{kind: :text, data: %{text: "Hello"}},
               %Event{
                 kind: :tool_use,
                 data: %{parent_tool_use_id: "parent-1"}
               },
               %Event{kind: :text, data: %{text: " world"}}
             ] = Enum.to_list(EventTranslator.translate_stream(inputs))
    end

    test "deduplicates text and calls within each parent only" do
      delta = fn parent ->
        stream_event("stream_event", %{
          "parent_tool_use_id" => parent,
          "event" => %{
            "type" => "content_block_delta",
            "index" => 0,
            "delta" => %{"type" => "text_delta", "text" => "Hi"}
          }
        })
      end

      assistant = fn parent ->
        stream_event("assistant", %{
          "parent_tool_use_id" => parent,
          "message" => %{
            "content" => [
              %{"type" => "text", "text" => "Hi"},
              %{"type" => "tool_use", "id" => "shared-call", "name" => "Read", "input" => %{}}
            ]
          }
        })
      end

      events =
        [delta.("parent-1"), delta.("parent-2"), assistant.("parent-1"), assistant.("parent-2")]
        |> EventTranslator.translate_stream()
        |> Enum.to_list()

      assert Enum.map(events, & &1.kind) == [:text, :text, :tool_use, :tool_use]

      assert Enum.map(events, & &1.data.parent_tool_use_id) ==
               ["parent-1", "parent-2", "parent-1", "parent-2"]
    end
  end

  test "failed result envelope is terminal error with subtype and usage" do
    {:ok, event} =
      StreamEvent.parse(
        ~s({"type":"result","subtype":"error_max_turns","is_error":true,"result":"Turn limit reached","session_id":"s-2","total_cost_usd":0.02,"usage":{"input_tokens":10,"output_tokens":1}})
      )

    assert [
             %Event{kind: :usage, data: %{input_tokens: 10}},
             %Event{kind: :error, data: %{reason: reason}}
           ] = EventTranslator.translate(event)

    assert GenAgent.ClaudeErrors.raw(reason).subtype == "error_max_turns"
    assert reason.message == "Turn limit reached"
    assert GenAgent.ClaudeErrors.raw(reason).session_id == "s-2"
    assert GenAgent.ClaudeErrors.raw(reason).cost_usd == 0.02
  end

  test "failure subtype remains an error even if is_error is absent" do
    assert [%Event{kind: :error}] =
             EventTranslator.translate(
               stream_event("result", %{"subtype" => "error_max_budget_usd"})
             )
  end
end
