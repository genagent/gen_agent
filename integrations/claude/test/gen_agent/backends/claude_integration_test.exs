defmodule GenAgent.Backends.ClaudeIntegrationTest do
  @moduledoc """
  End-to-end tests that drive a real `GenAgent` process with the
  `GenAgent.Backends.Claude` backend, but with the `ClaudeWrapper`
  subprocess stubbed out via an injected `stream_fn`.

  These tests exercise the full state-machine path:
  `GenAgent.start_agent/2` -> `GenAgent.ask/2` -> `Claude.prompt/2` ->
  fake stream -> `EventTranslator` -> back into the state machine and
  delivered as a `GenAgent.Response`.

  They are the second consumer of `GenAgent.Backend`, after the in-tree
  mock. If either end of that contract drifts, these break.
  """

  use ExUnit.Case, async: true

  alias ClaudeWrapper.StreamEvent
  alias GenAgent.Backends.Claude.EventTranslator

  # GenAgent.reset_session/1 is guarded at its call; Hex core 0.6.0 lacks it.
  @compile {:no_warn_undefined, {GenAgent, :reset_session, 1}}

  defmodule ClaudeAgent do
    use GenAgent

    defmodule State do
      defstruct responses: [], errors: [], stream_events: [], observer: nil
    end

    @impl true
    def init_agent(opts) do
      backend_opts =
        Keyword.take(opts, [
          :stream_fn,
          :working_dir,
          :cwd,
          :model,
          :system_prompt,
          :permission_mode,
          :from_pr,
          :json_schema,
          # Cores before the portable :resume option pass it through here.
          :resume
        ])

      {:ok, backend_opts, %State{observer: opts[:observer]}}
    end

    @impl true
    def handle_response(_ref, response, %State{} = state) do
      {:noreply, %{state | responses: state.responses ++ [response]}}
    end

    @impl true
    def handle_error(_ref, reason, %State{} = state) do
      {:noreply, %{state | errors: state.errors ++ [reason]}}
    end

    @impl true
    def handle_stream_event(event, %State{} = state) do
      if state.observer, do: send(state.observer, {:stream_event, event})
      %{state | stream_events: state.stream_events ++ [event]}
    end
  end

  defp stream_event(type, data), do: %StreamEvent{type: type, data: data, raw: ""}

  defp unique_name(prefix) do
    "#{prefix}-#{System.unique_integer([:positive])}"
  end

  defp start_claude_agent(stream_fn, extra_opts \\ []) do
    name = unique_name("claude")

    {:ok, _pid} =
      GenAgent.start_agent(
        ClaudeAgent,
        [
          name: name,
          backend: GenAgent.Backends.Claude,
          stream_fn: stream_fn
        ] ++ extra_opts
      )

    on_exit(fn ->
      case GenAgent.whereis(name) do
        nil -> :ok
        _ -> GenAgent.stop(name)
      end
    end)

    name
  end

  describe "recorded Claude 2.1.340 usage" do
    test "reports turn totals on fresh, in-process resumed, and reset turns" do
      fresh = usage_recording("fresh")
      resumed = usage_recording("resumed")
      name = start_claude_agent(fn _, opts -> if opts[:resume], do: resumed, else: fresh end)

      assert {:ok, first} = GenAgent.ask(name, "first")
      assert first.usage.input_tokens == 28_322
      assert first.usage.output_tokens == 4
      assert_in_delta first.usage.cost_usd, 0.0056662, 1.0e-10

      assert {:ok, second} = GenAgent.ask(name, "second")
      assert second.usage.input_tokens == 29_280
      assert second.usage.output_tokens == 4
      assert second.usage.cached_input_tokens == 27_462
      assert second.usage.cache_write_input_tokens == 1816
      assert second.usage.context_tokens == 29_280
      assert second.usage.context_window == 1_000_000
      assert_in_delta second.usage.cost_usd, 0.00064002, 1.0e-10
      assert second.terminal.data.cost_usd == second.usage.cost_usd
      assert second.terminal.data.raw["modelUsage"]["claude-haiku-5-5"]["outputTokens"] == 8

      # GenAgent.reset_session/1 is not in every supported core.
      if Code.ensure_loaded?(GenAgent) and function_exported?(GenAgent, :reset_session, 1) do
        assert :ok = GenAgent.reset_session(name)
        assert {:ok, reset} = GenAgent.ask(name, "after reset")
        assert reset.usage == first.usage
      end
    end

    test "a cold resume uses the native per-result totals" do
      resumed = usage_recording("resumed")
      session_id = List.last(resumed).data["session_id"]

      name =
        start_claude_agent(
          fn _, opts ->
            assert opts[:resume] == session_id
            resumed
          end,
          resume: session_id
        )

      assert {:ok, response} = GenAgent.ask(name, "cold resume")
      assert response.usage.input_tokens == 29_280
      assert response.usage.output_tokens == 4
      assert_in_delta response.usage.cost_usd, 0.00064002, 1.0e-10
      assert response.terminal.data.cost_usd == response.usage.cost_usd
    end

    test "a pull request resume falls back to top-level usage, then saves a baseline" do
      resumed = usage_recording("resumed", native_usage: false)
      third = usage_recording("third", native_usage: false)
      session_id = List.last(resumed).data["session_id"]

      name =
        start_claude_agent(
          fn
            "pull request", opts ->
              assert opts[:from_pr] == "12"
              resumed

            "known baseline", opts ->
              assert opts[:resume] == session_id
              refute Keyword.has_key?(opts, :from_pr)
              third
          end,
          from_pr: "12"
        )

      assert {:ok, cold} = GenAgent.ask(name, "pull request")
      assert cold.usage.input_tokens == 29_280
      assert cold.usage.output_tokens == 4
      refute Map.has_key?(cold.usage, :cost_usd)
      refute Map.has_key?(cold.terminal.data, :cost_usd)

      assert {:ok, next} = GenAgent.ask(name, "known baseline")
      assert next.usage.input_tokens == 79_702
      assert next.usage.output_tokens == 3
      assert_in_delta next.usage.cost_usd, 0.01055805, 1.0e-10
    end

    test "native usage accounts for both the error and the following turn" do
      name = start_claude_agent(fn turn, _ -> usage_recording(turn) end)
      assert {:ok, _} = GenAgent.ask(name, "third")
      assert {:error, reason} = GenAgent.ask(name, "error")

      error = GenAgent.ClaudeErrors.raw(reason)
      assert error.subtype == "error_max_budget_usd"
      assert error.usage.input_tokens == 83_255
      assert error.usage.output_tokens == 71
      assert_in_delta error.cost_usd, 0.01156542, 1.0e-10

      assert {:ok, next} = GenAgent.ask(name, "after-error")
      assert next.usage.input_tokens == 133_695
      assert next.usage.output_tokens == 3
      assert_in_delta next.usage.cost_usd, 0.1080971, 1.0e-10
    end

    test "legacy results retain the last successful baseline across an error" do
      name =
        start_claude_agent(fn turn, _ -> usage_recording(turn, native_usage: false) end)

      assert {:ok, _} = GenAgent.ask(name, "third")
      assert {:error, _} = GenAgent.ask(name, "error")
      assert {:ok, next} = GenAgent.ask(name, "after-error")
      assert next.usage.input_tokens == 216_950
      assert next.usage.output_tokens == 74
      assert_in_delta next.usage.cost_usd, 0.11966252, 1.0e-10
    end

    test "legacy results within one stream advance the baseline even on errors" do
      usage =
        ["third", "error", "after-error"]
        |> Enum.flat_map(&usage_recording(&1, native_usage: false))
        |> EventTranslator.translate_stream()
        |> Enum.filter(&(&1.kind == :usage))

      assert [_, error, next] = usage
      assert error.data.output_tokens == 71
      assert next.data.output_tokens == 3
      assert_in_delta next.data.cost_usd, 0.1080971, 1.0e-10
    end
  end

  # The recordings retain assistant and result envelopes from one haiku session.
  defp usage_recording(turn, opts \\ []) do
    "../../fixtures/claude/2.1.340/#{turn}.jsonl"
    |> Path.expand(__DIR__)
    |> File.stream!()
    |> Enum.map(fn line ->
      assert {:ok, event} = StreamEvent.parse(line)

      if Keyword.get(opts, :native_usage, true) do
        event
      else
        %{event | data: Map.delete(event.data, "model_usage_since_last_result")}
      end
    end)
  end

  describe "round trip through GenAgent.ask/2" do
    test "assembles a Response from the translated stream" do
      stream_fn = fn _prompt, _opts ->
        [
          stream_event("system", %{"info" => "init"}),
          stream_event("assistant", %{
            "content" => [%{"type" => "text", "text" => "the answer is 42"}]
          }),
          stream_event("result", %{
            "result" => "the answer is 42",
            "session_id" => "sess-abc",
            "cost_usd" => 0.001,
            "duration_ms" => 123
          })
        ]
      end

      name = start_claude_agent(stream_fn)

      assert {:ok, response} = GenAgent.ask(name, "what is the answer?")
      assert response.text == "the answer is 42"
      assert response.session_id == "sess-abc"
      assert response.usage == %{cost_usd: 0.001}
      assert Enum.map(response.events, & &1.kind) == [:text, :usage, :result]
    end

    test "threads session_id across multiple turns via --resume" do
      test_pid = self()

      stream_fn = fn prompt, opts ->
        send(test_pid, {:claude_call, prompt, Keyword.get(opts, :resume)})

        [
          stream_event("result", %{
            "result" => "ack: #{prompt}",
            "session_id" => "sess-persist"
          })
        ]
      end

      name = start_claude_agent(stream_fn)

      {:ok, _} = GenAgent.ask(name, "turn 1")
      assert_receive {:claude_call, "turn 1", nil}

      {:ok, _} = GenAgent.ask(name, "turn 2")
      assert_receive {:claude_call, "turn 2", "sess-persist"}

      {:ok, _} = GenAgent.ask(name, "turn 3")
      assert_receive {:claude_call, "turn 3", "sess-persist"}
    end

    test "a resumed turn reports the ID the CLI supplies and the next turn uses it" do
      observer = self()

      stream_fn = fn prompt, opts ->
        send(observer, {:claude_call, prompt, Keyword.get(opts, :resume)})

        [
          stream_event("system", %{"subtype" => "init", "session_id" => "forked-session"}),
          stream_event("result", %{"result" => "ok", "session_id" => "forked-session"})
        ]
      end

      name = start_claude_agent(stream_fn, resume: "source-session", observer: observer)
      assert {:ok, response} = GenAgent.ask(name, "first")
      assert_receive {:claude_call, "first", "source-session"}
      assert_receive {:stream_event, %{kind: :session, data: %{session_id: "forked-session"}}}
      assert response.session_id == "forked-session"

      assert {:ok, _} = GenAgent.ask(name, "second")
      assert_receive {:claude_call, "second", "forked-session"}
    end

    test "resumes after a failed Claude result using its raw session ID" do
      observer = self()

      stream_fn = fn prompt, opts ->
        send(observer, {:claude_call, prompt, Keyword.get(opts, :resume)})

        if prompt == "fail" do
          [
            stream_event("system", %{"session_id" => "failed-session"}),
            stream_event("result", %{
              "is_error" => true,
              "subtype" => "error_max_turns",
              "result" => "turn limit reached",
              "session_id" => "failed-session"
            })
          ]
        else
          [stream_event("result", %{"result" => "continued", "session_id" => "failed-session"})]
        end
      end

      name = start_claude_agent(stream_fn)
      assert {:error, reason} = GenAgent.ask(name, "fail")
      assert %{subtype: "error_max_turns"} = GenAgent.ClaudeErrors.raw(reason)
      assert_receive {:claude_call, "fail", nil}
      assert {:ok, response} = GenAgent.ask(name, "next")
      assert_receive {:claude_call, "next", "failed-session"}
      assert response.text == "continued"
    end

    test "the host learns the session ID of a turn interrupted before its result" do
      init =
        "../../fixtures/claude/2.1.284/text.jsonl"
        |> Path.expand(__DIR__)
        |> File.stream!()
        |> Enum.find_value(fn line ->
          case StreamEvent.parse(line) do
            {:ok, %{data: %{"subtype" => "init"}} = event} -> event
            _ -> nil
          end
        end)

      session_id = init.data["session_id"]

      stream_fn = fn _prompt, _opts ->
        Stream.concat(
          [init],
          Stream.map([:wait], fn _ ->
            Process.sleep(30_000)
            stream_event("result", %{"result" => "late"})
          end)
        )
      end

      name = start_claude_agent(stream_fn, observer: self())
      assert {:ok, ref} = GenAgent.tell(name, "hold")
      assert_receive {:stream_event, %{kind: :session, data: %{session_id: ^session_id}}}
      assert {:ok, :accepted} = GenAgent.interrupt_request(name, ref)
      assert {:error, :interrupted} = GenAgent.poll(name, ref)
    end

    test "an interrupted Claude stream retains its session ID and last successful baseline" do
      observer = self()
      fresh = usage_recording("fresh", native_usage: false)
      resumed = usage_recording("resumed", native_usage: false)
      session_id = List.last(fresh).data["session_id"]

      stream_fn = fn
        "first", _opts ->
          fresh

        "hold", _opts ->
          Stream.concat(
            [stream_event("system", %{"session_id" => session_id})],
            Stream.map([:wait], fn _ ->
              send(observer, :claude_waiting)
              Process.sleep(30_000)
              stream_event("result", %{"result" => "late"})
            end)
          )

        "next", opts ->
          send(observer, {:claude_resume, opts[:resume]})
          resumed
      end

      name = start_claude_agent(stream_fn)
      assert {:ok, first} = GenAgent.ask(name, "first")
      assert first.usage.cost_usd > 0
      assert {:ok, ref} = GenAgent.tell(name, "hold")
      assert_receive :claude_waiting
      assert {:ok, :accepted} = GenAgent.interrupt_request(name, ref)
      assert {:error, :interrupted} = GenAgent.poll(name, ref)
      assert {:ok, next} = GenAgent.ask(name, "next")
      assert_receive {:claude_resume, ^session_id}
      assert next.usage.input_tokens == 29_280
      assert_in_delta next.usage.cost_usd, 0.00064002, 1.0e-10
    end

    # The rejected checkpoint raises in the prompt task, which logs its crash.
    @tag capture_log: true
    test "conflicting raw Claude IDs fail the turn without replacing the first ID" do
      stream_fn = fn _prompt, _opts ->
        [
          stream_event("system", %{"session_id" => "first-id"}),
          stream_event("result", %{"result" => "done", "session_id" => "different-id"})
        ]
      end

      name = start_claude_agent(stream_fn)
      assert {:error, :conflicting_session_id} = GenAgent.ask(name, "go")
      session = :gen_statem.call(GenAgent.whereis(name), :get_backend_session)
      assert session.session_id == "first-id"
    end

    test "resumes after compacting more than 1,000 Claude text deltas" do
      test_pid = self()

      delta =
        stream_event("stream_event", %{
          "event" => %{
            "type" => "content_block_delta",
            "index" => 0,
            "delta" => %{"type" => "text_delta", "text" => "x"}
          }
        })

      stream_fn = fn prompt, opts ->
        send(test_pid, {:claude_call, prompt, Keyword.get(opts, :resume)})

        if prompt == "long" do
          List.duplicate(delta, 1_001) ++
            [stream_event("result", %{"result" => "complete", "session_id" => "sess-long"})]
        else
          [stream_event("result", %{"result" => "continued", "session_id" => "sess-long"})]
        end
      end

      name = start_claude_agent(stream_fn)

      assert {:ok, response} = GenAgent.ask(name, "long")
      assert_receive {:claude_call, "long", nil}
      assert response.text == "complete"
      assert response.session_id == "sess-long"
      assert response.event_coverage.mode == :compact
      assert response.event_coverage.observed_events == 1_002
      assert response.event_coverage.retained_events == 1_000
      assert response.terminal.kind == :result

      assert {:ok, next_response} = GenAgent.ask(name, "next")
      assert_receive {:claude_call, "next", "sess-long"}
      assert next_response.text == "continued"
    end

    test "forwards init_agent opts (model, system_prompt) to the stream_fn" do
      test_pid = self()

      stream_fn = fn _prompt, opts ->
        send(test_pid, {:claude_opts, opts})
        [stream_event("result", %{"result" => "ok"})]
      end

      name =
        start_claude_agent(stream_fn,
          model: "sonnet",
          system_prompt: "You are a test agent.",
          cwd: "/tmp/test"
        )

      {:ok, _} = GenAgent.ask(name, "hello")

      assert_receive {:claude_opts, opts}
      assert opts[:model] == "sonnet"
      assert opts[:system_prompt] == "You are a test agent."
      assert opts[:working_dir] == "/tmp/test"
    end

    test "delivers a :no_terminal_event error when the stream ends without a result" do
      stream_fn = fn _prompt, _opts ->
        [stream_event("assistant", %{"content" => [%{"type" => "text", "text" => "partial"}]})]
      end

      name = start_claude_agent(stream_fn)

      assert {:error, :no_terminal_event} = GenAgent.ask(name, "go")
    end

    test "delivers an error terminal event through the state machine" do
      stream_fn = fn _prompt, _opts ->
        [
          stream_event("error", %{"error" => "rate limited"})
        ]
      end

      name = start_claude_agent(stream_fn)

      assert {:error, reason} = GenAgent.ask(name, "boom")
      assert reason == GenAgent.ClaudeErrors.expected("rate limited")
    end

    test "empty or absent result text falls back to assistant text after ExitPlanMode" do
      for result <- [%{"result" => ""}, %{}] do
        stream_fn = fn _prompt, _opts ->
          [
            stream_event("assistant", %{
              "message" => %{"content" => [%{"type" => "text", "text" => "Here is the plan"}]}
            }),
            stream_event("assistant", %{
              "message" => %{
                "content" => [
                  %{
                    "type" => "tool_use",
                    "id" => "tu_1",
                    "name" => "ExitPlanMode",
                    "input" => %{"plan" => "1. do x"}
                  }
                ]
              }
            }),
            stream_event("result", Map.merge(%{"session_id" => "s"}, result))
          ]
        end

        name = start_claude_agent(stream_fn, permission_mode: :plan)

        assert {:ok, response} = GenAgent.ask(name, "plan it")
        assert response.text == "Here is the plan"
        assert Enum.map(response.events, & &1.kind) == [:text, :tool_use, :result]
      end
    end

    test "tool-only plan turn keeps empty text and exposes the plan on the tool event" do
      stream_fn = fn _prompt, _opts ->
        [
          stream_event("assistant", %{
            "message" => %{
              "content" => [
                %{
                  "type" => "tool_use",
                  "id" => "tu_1",
                  "name" => "ExitPlanMode",
                  "input" => %{"plan" => "1. do x"}
                }
              ]
            }
          }),
          stream_event("result", %{"result" => "", "session_id" => "s"})
        ]
      end

      name = start_claude_agent(stream_fn, permission_mode: :plan)

      assert {:ok, response} = GenAgent.ask(name, "plan it")
      assert response.text == ""

      assert %{data: %{"input" => %{"plan" => "1. do x"}}} =
               Enum.find(response.events, &(&1.kind == :tool_use))
    end

    test "nonempty result text wins over assistant text" do
      stream_fn = fn _prompt, _opts ->
        [
          stream_event("assistant", %{"content" => [%{"type" => "text", "text" => "draft"}]}),
          stream_event("result", %{"result" => "final", "session_id" => "s"})
        ]
      end

      name = start_claude_agent(stream_fn)
      assert {:ok, %{text: "final"}} = GenAgent.ask(name, "q")
    end

    test "structured output and extended fields reach the terminal :result event" do
      stream_fn = fn _prompt, _opts ->
        [
          stream_event("result", %{
            "result" => "",
            "session_id" => "s",
            "structured_output" => %{"answer" => 42},
            "stop_reason" => "end_turn",
            "permission_denials" => [%{"tool_name" => "Bash"}]
          })
        ]
      end

      name = start_claude_agent(stream_fn, json_schema: ~s({"type":"object"}))

      assert {:ok, response} = GenAgent.ask(name, "q")
      result = Enum.find(response.events, &(&1.kind == :result))
      assert result.data.raw["structured_output"] == %{"answer" => 42}
      assert result.data.raw["stop_reason"] == "end_turn"
      assert result.data.raw["permission_denials"] == [%{"tool_name" => "Bash"}]
    end

    test "errors-array failure reaches ask callers and handle_error with a message" do
      failure =
        stream_event("result", %{
          "subtype" => "error_during_execution",
          "is_error" => true,
          "errors" => ["something broke"],
          "num_turns" => 2,
          "session_id" => "s"
        })

      name = start_claude_agent(fn _prompt, _opts -> [failure] end)

      assert {:error, reason} = GenAgent.ask(name, "q")
      assert reason.message == "something broke"

      assert %{errors: ["something broke"], num_turns: 2} =
               GenAgent.ClaudeErrors.raw(reason)

      assert [%{message: "something broke"}] = GenAgent.status(name).agent_state.errors
    end

    test "failed Claude result reaches handle_error for ask and poll" do
      failure =
        stream_event("result", %{
          "subtype" => "error_max_turns",
          "is_error" => true,
          "result" => "Turn limit reached",
          "session_id" => "s-failed",
          "usage" => %{"input_tokens" => 4, "output_tokens" => 1}
        })

      name = start_claude_agent(fn _prompt, _opts -> [failure] end)

      assert {:error, reason} = GenAgent.ask(name, "first")

      assert %{subtype: "error_max_turns", session_id: "s-failed"} =
               GenAgent.ClaudeErrors.raw(reason)

      {:ok, ref} = GenAgent.tell(name, "second")

      result =
        Enum.reduce_while(1..100, nil, fn _, _ ->
          case GenAgent.poll(name, ref) do
            {:ok, :pending} ->
              Process.sleep(10)
              {:cont, nil}

            result ->
              {:halt, result}
          end
        end)

      assert {:error, reason} = result
      assert %{subtype: "error_max_turns"} = GenAgent.ClaudeErrors.raw(reason)

      state = GenAgent.status(name).agent_state
      assert length(state.errors) == 2
      assert state.responses == []
    end

    test "parsed partial text and MCP call/return reach stream callbacks once" do
      lines = [
        ~s({"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"Found it"}}}),
        ~s({"type":"assistant","message":{"content":[{"type":"text","text":"Found it"},{"type":"tool_use","id":"call-1","name":"mcp__fixture__read","input":{"path":"README.md"}}]}}),
        ~s({"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"call-1","content":"contents","is_error":false}]}}),
        ~s({"type":"result","result":"Found it","session_id":"s-1"})
      ]

      stream_fn = fn _prompt, _opts ->
        Enum.map(lines, fn line ->
          {:ok, event} = StreamEvent.parse(line)
          event
        end)
      end

      name = start_claude_agent(stream_fn)
      assert {:ok, response} = GenAgent.ask(name, "read")
      assert response.text == "Found it"
      assert Enum.map(response.events, & &1.kind) == [:text, :tool_use, :tool_result, :result]

      assert Enum.map(GenAgent.status(name).agent_state.stream_events, & &1.kind) ==
               [:text, :tool_use, :tool_result, :result]
    end
  end
end
