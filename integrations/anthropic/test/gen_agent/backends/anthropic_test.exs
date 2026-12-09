defmodule GenAgent.Backends.AnthropicTest do
  use ExUnit.Case, async: false

  alias GenAgent.Backends.Anthropic
  alias GenAgent.Event
  alias GenAgent.Test.BackendErrorAssertions, as: Errors

  defp ok_response(text, opts \\ []) do
    fn _req ->
      {:ok,
       %{
         "id" => Keyword.get(opts, :id, "msg_01abc"),
         "type" => "message",
         "role" => "assistant",
         "content" => [%{"type" => "text", "text" => text}],
         "model" => Keyword.get(opts, :model, "claude-sonnet-4-5"),
         "stop_reason" => Keyword.get(opts, :stop_reason, "end_turn"),
         "usage" => %{
           "input_tokens" => Keyword.get(opts, :input_tokens, 10),
           "output_tokens" => Keyword.get(opts, :output_tokens, 5)
         }
       }}
    end
  end

  defp recording_fn(ref, response) do
    test_pid = self()

    fn req ->
      send(test_pid, {ref, req})
      response.(req)
    end
  end

  test "implicit defaults reach the request without adding reasoning settings" do
    ref = make_ref()
    {:ok, session} = Anthropic.start_session(http_fn: recording_fn(ref, ok_response("hi")))
    assert {:ok, _events, _session} = Anthropic.prompt(session, "ping")
    assert_receive {^ref, request}
    assert request.body.model == "claude-sonnet-5-5"
    assert request.body.max_tokens == 8192
    assert request.receive_timeout == 180_000
    refute Map.has_key?(request.body, :thinking)
    refute Map.has_key?(request.body, :reasoning)
  end

  test "explicit model, canonical and legacy limits, and timeouts reach requests unchanged" do
    for limit <- [:max_output_tokens, :max_tokens], timeout <- [0, 17, :infinity] do
      ref = make_ref()

      opts = [
        model: "caller-model",
        receive_timeout: timeout,
        http_fn: recording_fn(ref, ok_response("hi"))
      ]

      {:ok, session} = Anthropic.start_session(Keyword.put(opts, limit, 64))
      assert {:ok, _events, _session} = Anthropic.prompt(session, "ping")
      assert_receive {^ref, request}
      assert request.body.model == "caller-model"
      assert request.body.max_tokens == 64
      assert request.receive_timeout == timeout
    end
  end

  describe "start_session/1" do
    test "validates Finch pool options and rejects a named-pool connect timeout" do
      for finch <- [
            MyFinch,
            [name: nil],
            [name: "MyFinch"],
            [name: MyFinch, size: 100],
            [name: MyFinch, count: 2],
            [size: 0],
            [count: -1],
            [pool_timeout: -1],
            [pool_timeout: "later"],
            [size: 10, size: 20],
            [unknown: true]
          ] do
        assert {:error, {:invalid_option, :finch, :invalid}} =
                 Anthropic.start_session(finch: finch, http_fn: ok_response("ok"))
      end

      assert {:error, {:conflicting_options, [:finch, :connect_timeout]}} =
               Anthropic.start_session(
                 finch: [name: MyFinch],
                 connect_timeout: 2_000,
                 http_fn: ok_response("ok")
               )

      assert {:error, {:invalid_option, :connect_timeout, -1}} =
               Anthropic.start_session(connect_timeout: -1, http_fn: ok_response("ok"))
    end

    test "Inspect shows session metadata and a message count without content" do
      {:ok, session} =
        Anthropic.start_session(
          api_key: "sk-test-SECRET-123",
          system: "SYSTEM-SENTINEL",
          model: "claude-test-model",
          http_fn: ok_response("REPLY-SENTINEL")
        )

      {:ok, _events, session} = Anthropic.prompt(session, "PROMPT-SENTINEL")

      for rendered <- [
            inspect(session),
            inspect(session, limit: :infinity),
            inspect(session, pretty: true),
            "#{inspect(session)}"
          ] do
        assert rendered =~ "#GenAgent.Backends.Anthropic<"
        assert rendered =~ "model: \"claude-test-model\""
        assert rendered =~ "messages: 1"
        refute rendered =~ "sk-test-SECRET-123"
        refute rendered =~ "SYSTEM-SENTINEL"
        refute rendered =~ "PROMPT-SENTINEL"
        refute rendered =~ "REPLY-SENTINEL"
        refute rendered =~ "http_fn"
        refute rendered =~ "api_key"
      end

      assert session.api_key == "sk-test-SECRET-123"
    end

    test "reads api_key from opts" do
      {:ok, session} =
        Anthropic.start_session(api_key: "sk-test", http_fn: ok_response("hi"))

      assert session.api_key == "sk-test"
    end

    test "fails without a key when the default transport is used" do
      previous = System.get_env("ANTHROPIC_API_KEY")
      System.delete_env("ANTHROPIC_API_KEY")

      try do
        assert {:error, :missing_api_key} = Anthropic.start_session([])
        assert {:error, :missing_api_key} = Anthropic.start_session(api_key: "")
        assert {:error, :missing_api_key} = Anthropic.start_session(api_key: "   ")

        assert {:error, {:invalid_option, :http_fn, nil}} = Anthropic.start_session(http_fn: nil)

        assert {:error, {:invalid_option, :http_fn, :invalid}} =
                 Anthropic.start_session(http_fn: :invalid)

        System.put_env("ANTHROPIC_API_KEY", "")
        assert {:error, :missing_api_key} = Anthropic.start_session([])
      after
        if previous,
          do: System.put_env("ANTHROPIC_API_KEY", previous),
          else: System.delete_env("ANTHROPIC_API_KEY")
      end
    end

    test "starts without a key when :http_fn replaces the transport" do
      previous = System.get_env("ANTHROPIC_API_KEY")
      System.delete_env("ANTHROPIC_API_KEY")

      try do
        assert {:ok, session} = Anthropic.start_session(http_fn: ok_response("hi"))
        assert session.api_key == nil
      after
        if previous, do: System.put_env("ANTHROPIC_API_KEY", previous)
      end
    end

    test "falls back to ANTHROPIC_API_KEY env var" do
      previous = System.get_env("ANTHROPIC_API_KEY")
      System.put_env("ANTHROPIC_API_KEY", "env-key")

      try do
        {:ok, session} = Anthropic.start_session(http_fn: ok_response("hi"))
        assert session.api_key == "env-key"
      after
        if previous,
          do: System.put_env("ANTHROPIC_API_KEY", previous),
          else: System.delete_env("ANTHROPIC_API_KEY")
      end
    end

    test "starts with empty messages and a generated client_session_id" do
      {:ok, session} = Anthropic.start_session(http_fn: ok_response("hi"))
      assert session.messages == []
      assert is_binary(session.client_session_id)
      assert String.starts_with?(session.client_session_id, "anthropic-")
    end

    test "uses defaults for model and max_tokens" do
      {:ok, session} = Anthropic.start_session(http_fn: ok_response("hi"))
      assert session.model == "claude-sonnet-5-5"
      assert session.max_tokens == 8192
      assert session.cache == false
    end

    test "accepts :system prompt and overrides" do
      {:ok, session} =
        Anthropic.start_session(
          http_fn: ok_response("hi"),
          system: "You are terse.",
          model: "claude-opus-4-6",
          max_tokens: 4096
        )

      assert session.system == "You are terse."
      assert session.model == "claude-opus-4-6"
      assert session.max_tokens == 4096
    end

    test "accepts shared names and forwards them in the request" do
      ref = make_ref()

      {:ok, session} =
        Anthropic.start_session(
          http_fn: recording_fn(ref, ok_response("hi")),
          system_prompt: "Be terse.",
          max_output_tokens: 256
        )

      assert session.system == "Be terse."
      assert session.max_tokens == 256
      {:ok, _, _} = Anthropic.prompt(session, "hello")
      assert_receive {^ref, %{body: %{system: "Be terse.", max_tokens: 256}}}
    end

    test "accepts a proxy URL, API version, extra headers, and request fields" do
      ref = make_ref()

      {:ok, session} =
        Anthropic.start_session(
          api_key: "secret-key",
          base_url: "https://proxy.example/api/v1/",
          api_version: "2023-01-01",
          headers: %{"Anthropic-Beta" => "test-feature", "X-Tenant" => "team-a"},
          request_fields: %{temperature: 0.2},
          http_fn: recording_fn(ref, ok_response("answer"))
        )

      {:ok, events, session} = Anthropic.prompt(session, "first")
      assert_receive {^ref, first}
      assert first.url == "https://proxy.example/api/v1/messages"

      assert Map.new(first.headers) == %{
               "x-api-key" => "secret-key",
               "anthropic-version" => "2023-01-01",
               "content-type" => "application/json",
               "anthropic-beta" => "test-feature",
               "x-tenant" => "team-a"
             }

      assert first.body["temperature"] == 0.2
      assert first.body.messages == [%{role: "user", content: "first"}]

      %{data: result} = Enum.find(events, &(&1.kind == :result))
      session = Anthropic.update_session(session, result)
      {:ok, _, _} = Anthropic.prompt(session, "second")
      assert_receive {^ref, second}
      assert second.body["temperature"] == 0.2
      assert Enum.map(second.body.messages, & &1.role) == ["user", "assistant", "user"]
      refute inspect(session) =~ "secret-key"
      refute inspect(session) =~ "test-feature"
    end

    test "passes a supported extended-thinking configuration" do
      ref = make_ref()

      {:ok, session} =
        Anthropic.start_session(
          api_key: "secret-key",
          max_output_tokens: 2048,
          request_fields: %{thinking: %{type: "enabled", budget_tokens: 1024}},
          http_fn: recording_fn(ref, ok_response("answer"))
        )

      {:ok, _, _} = Anthropic.prompt(session, "first")
      assert_receive {^ref, request}
      assert request.body.max_tokens == 2048
      assert request.body["thinking"] == %{type: "enabled", budget_tokens: 1024}
      refute Map.has_key?(request.body, :temperature)
    end

    test "replays complete thinking blocks on the next turn without exposing them in the result" do
      ref = make_ref()

      content = [
        %{"type" => "thinking", "thinking" => "private reasoning", "signature" => "signed"},
        %{"type" => "redacted_thinking", "data" => "encrypted"},
        %{"type" => "text", "text" => "answer"}
      ]

      test_pid = self()

      http_fn = fn request ->
        send(test_pid, {ref, request})

        {:ok,
         %{
           "id" => "msg_thinking",
           "model" => "claude-sonnet-4-5",
           "stop_reason" => "end_turn",
           "content" => content
         }}
      end

      {:ok, session} =
        Anthropic.start_session(
          api_key: "secret-key",
          max_output_tokens: 2048,
          request_fields: %{thinking: %{type: "enabled", budget_tokens: 1024}},
          http_fn: http_fn
        )

      {:ok, events, session} = Anthropic.prompt(session, "first")
      assert_receive {^ref, _first}
      %{data: result} = Enum.find(events, &(&1.kind == :result))
      assert result.text == "answer"
      refute Map.has_key?(result, :content)

      session = Anthropic.update_session(session, result)
      assert session.pending_content == nil
      assert List.last(session.messages) == %{role: "assistant", content: content}

      {:ok, _, _} = Anthropic.prompt(session, "second")
      assert_receive {^ref, second}
      assert Enum.at(second.body.messages, 1) == %{role: "assistant", content: content}
    end

    test "rejects unsafe request customization at session startup" do
      for url <- [
            "http://proxy.example/v1",
            "https://user:pass@proxy.example/v1",
            "https://proxy.example/v1?x=1",
            "not a URL"
          ] do
        assert {:error, {:invalid_option, :base_url, :invalid}} =
                 Anthropic.start_session(base_url: url, http_fn: ok_response("ok"))
      end

      for version <- ["", "2023-13-01", 20_230_601] do
        assert {:error, {:invalid_option, :api_version, ^version}} =
                 Anthropic.start_session(api_version: version, http_fn: ok_response("ok"))
      end

      for headers <- [
            %{"X-API-KEY" => "replacement"},
            [{"X-Tenant", "a"}, {"x-tenant", "b"}],
            %{"X-Tenant" => "value\r\nInjected: bad"},
            %{"X-Tenant" => "café"},
            %{"X-Tenant" => <<1>>},
            %{"X-Tenant" => <<255>>}
          ] do
        assert {:error, {:invalid_option, :headers, :invalid}} =
                 Anthropic.start_session(headers: headers, http_fn: ok_response("ok"))
      end

      assert {:ok, _} =
               Anthropic.start_session(
                 headers: %{"X-Tenant" => "team a\tb"},
                 http_fn: ok_response("ok")
               )

      for fields <- [
            %{messages: []},
            %{"max_tokens" => 10},
            %{"temperature" => 0.4, temperature: 0.2},
            %{metadata: %{1 => "bad"}},
            %{temperature: fn -> :bad end}
          ] do
        assert {:error, {:invalid_option, :request_fields, :invalid}} =
                 Anthropic.start_session(request_fields: fields, http_fn: ok_response("ok"))
      end
    end

    test "rejects unknown and malformed options before credential lookup" do
      assert {:error, {:unknown_option, :modle}} = Anthropic.start_session(modle: "wrong")

      assert {:error, {:invalid_options, %{model: "wrong"}}} =
               Anthropic.start_session(%{model: "wrong"})

      assert {:error, {:invalid_option, :cache, "yes"}} =
               Anthropic.start_session(cache: "yes")

      assert {:error, {:invalid_option, :max_history_turns, -1}} =
               Anthropic.start_session(max_history_turns: -1)
    end

    test "warns for legacy names and rejects conflicting prompt values" do
      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:ok, session} =
                   Anthropic.start_session(
                     http_fn: ok_response("hi"),
                     system: "old",
                     max_tokens: 128
                   )

          assert session.system == "old"
          assert session.max_tokens == 128
        end)

      assert log =~ ":system is deprecated"
      assert log =~ ":max_tokens is deprecated"

      assert {:error, {:conflicting_options, [:system_prompt, :system]}} =
               Anthropic.start_session(system_prompt: "new", system: "old")
    end

    test "receive_timeout defaults to 180_000" do
      {:ok, session} = Anthropic.start_session(http_fn: ok_response("hi"))
      assert session.receive_timeout == 180_000
    end

    test "accepts explicit :receive_timeout and :connect_timeout" do
      {:ok, session} =
        Anthropic.start_session(
          http_fn: ok_response("hi"),
          receive_timeout: 180_000,
          connect_timeout: 5_000
        )

      assert session.receive_timeout == 180_000
      assert session.connect_timeout == 5_000
    end
  end

  describe "prompt/2" do
    test "automatic caching is opt-in and applied at the request top level" do
      for {enabled, expected} <- [{true, %{type: "ephemeral"}}, {false, nil}] do
        ref = make_ref()

        {:ok, session} =
          Anthropic.start_session(
            cache: enabled,
            http_fn: recording_fn(ref, ok_response("ok"))
          )

        assert {:ok, _, _} = Anthropic.prompt(session, "hello")
        assert_receive {^ref, %{body: body}}
        assert Map.get(body, :cache_control) == expected
      end
    end

    test "appends the user message to session before the call" do
      ref = make_ref()

      {:ok, session} =
        Anthropic.start_session(
          api_key: "sk-test",
          http_fn: recording_fn(ref, ok_response("pong"))
        )

      {:ok, _events, session} = Anthropic.prompt(session, "ping")

      assert_receive {^ref, request}
      assert request.body.messages == [%{role: "user", content: "ping"}]
      assert session.messages == [%{role: "user", content: "ping"}]
    end

    test "includes full history on the second turn" do
      ref = make_ref()

      {:ok, session} =
        Anthropic.start_session(
          api_key: "sk-test",
          http_fn: recording_fn(ref, ok_response("response"))
        )

      {:ok, _events, session} = Anthropic.prompt(session, "first")
      # simulate what the state machine does on :result
      session = Anthropic.update_session(session, %{text: "assistant reply 1"})

      {:ok, _events, session} = Anthropic.prompt(session, "second")

      assert session.messages == [
               %{role: "user", content: "first"},
               %{role: "assistant", content: "assistant reply 1"},
               %{role: "user", content: "second"}
             ]

      # Inspect the most recent request body
      assert_receive {^ref, _first_req}
      assert_receive {^ref, second_req}

      assert second_req.body.messages == [
               %{role: "user", content: "first"},
               %{role: "assistant", content: "assistant reply 1"},
               %{role: "user", content: "second"}
             ]
    end

    test "builds headers with api key and anthropic version" do
      ref = make_ref()

      {:ok, session} =
        Anthropic.start_session(
          api_key: "sk-test-xyz",
          http_fn: recording_fn(ref, ok_response("x"))
        )

      {:ok, _events, _session} = Anthropic.prompt(session, "hi")

      assert_receive {^ref, request}
      headers = Map.new(request.headers)
      assert headers["x-api-key"] == "sk-test-xyz"
      assert headers["anthropic-version"] == "2023-06-01"
      assert headers["content-type"] == "application/json"
    end

    test "request includes receive_timeout and connect_timeout for http_fn" do
      ref = make_ref()

      {:ok, session} =
        Anthropic.start_session(
          api_key: "sk-test",
          receive_timeout: 120_000,
          connect_timeout: 5_000,
          http_fn: recording_fn(ref, ok_response("x"))
        )

      {:ok, _events, _session} = Anthropic.prompt(session, "hi")

      assert_receive {^ref, request}
      assert request.receive_timeout == 120_000
      assert request.connect_timeout == 5_000
    end

    test "request uses default receive_timeout when not overridden" do
      ref = make_ref()

      {:ok, session} =
        Anthropic.start_session(
          api_key: "sk-test",
          http_fn: recording_fn(ref, ok_response("x"))
        )

      {:ok, _events, _session} = Anthropic.prompt(session, "hi")

      assert_receive {^ref, request}
      assert request.receive_timeout == 180_000
      assert request.connect_timeout == nil
    end

    test "includes system prompt in the body when set" do
      ref = make_ref()

      {:ok, session} =
        Anthropic.start_session(
          api_key: "sk-test",
          system: "Be brief.",
          http_fn: recording_fn(ref, ok_response("k"))
        )

      {:ok, _events, _session} = Anthropic.prompt(session, "hello")

      assert_receive {^ref, request}
      assert request.body.system == "Be brief."
    end

    test "translates response into :usage + :result events" do
      {:ok, session} =
        Anthropic.start_session(
          api_key: "sk-test",
          http_fn: ok_response("pong", input_tokens: 12, output_tokens: 3)
        )

      {:ok, events, _} = Anthropic.prompt(session, "ping")
      events_list = Enum.to_list(events)

      assert [
               %Event{kind: :usage, data: %{input_tokens: 12, output_tokens: 3}},
               %Event{kind: :result, data: data}
             ] = events_list

      assert data.text == "pong"
      assert data.stop_reason == "end_turn"
      assert is_binary(data.session_id)
    end

    test "reports inclusive input and normalized cache subsets" do
      http_fn = fn _request ->
        {:ok, response} = ok_response("ok").(nil)

        {:ok,
         put_in(response["usage"], %{
           "input_tokens" => 10,
           "output_tokens" => 5,
           "cache_creation_input_tokens" => 3,
           "cache_read_input_tokens" => 7
         })}
      end

      {:ok, session} = Anthropic.start_session(http_fn: http_fn, cache: true)

      assert {:ok, [%Event{kind: :usage, data: usage}, %Event{kind: :result}], _} =
               Anthropic.prompt(session, "hello")

      assert usage == %{
               input_tokens: 20,
               output_tokens: 5,
               cache_write_input_tokens: 3,
               cached_input_tokens: 7,
               context_tokens: 20
             }
    end

    test "reports reasoning output and omits input total when uncached input is missing" do
      http_fn = fn _request ->
        {:ok, response} = ok_response("ok").(nil)

        {:ok,
         put_in(response["usage"], %{
           "output_tokens" => 50,
           "output_tokens_details" => %{"thinking_tokens" => 40},
           "cache_read_input_tokens" => 7,
           "cache_creation_input_tokens" => 3
         })}
      end

      {:ok, session} = Anthropic.start_session(http_fn: http_fn)

      assert {:ok, [%Event{kind: :usage, data: usage}, %Event{kind: :result}], _} =
               Anthropic.prompt(session, "hello")

      assert usage == %{
               output_tokens: 50,
               reasoning_output_tokens: 40,
               cached_input_tokens: 7,
               cache_write_input_tokens: 3
             }
    end

    test "only completed text stops produce results; rejected stops retain details and usage" do
      for {stop_reason, expected_reason} <- [
            {"refusal", {:refusal, %{"type" => "refusal"}}},
            {"max_tokens",
             {:response_incomplete,
              %{stop_reason: "max_tokens", stop_details: %{"type" => "refusal"}}}},
            {"model_context_window_exceeded",
             {:response_incomplete,
              %{
                stop_reason: "model_context_window_exceeded",
                stop_details: %{"type" => "refusal"}
              }}},
            {"pause_turn", {:unexpected_stop_reason, "pause_turn"}}
          ] do
        http_fn = fn _req ->
          {:ok,
           ok_response("partial", stop_reason: stop_reason).(nil)
           |> elem(1)
           |> Map.put("stop_details", %{"type" => "refusal"})}
        end

        {:ok, session} = Anthropic.start_session(http_fn: http_fn)
        {:ok, events, returned_session} = Anthropic.prompt(session, "unanswered")

        assert [%Event{kind: :usage}, %Event{kind: :error, data: data}] = events
        Errors.assert_error(data.reason, :anthropic, expected_reason)
        assert data.stop_reason == stop_reason
        assert data.stop_details == %{"type" => "refusal"}
        assert data.text == "partial"
        assert returned_session.messages == []
      end
    end

    test "stop_sequence remains a successful terminal result with stop details" do
      details = %{"type" => "stop_sequence"}

      http_fn = fn _req ->
        {:ok,
         ok_response("done", stop_reason: "stop_sequence").(nil)
         |> elem(1)
         |> Map.put("stop_details", details)}
      end

      {:ok, session} = Anthropic.start_session(http_fn: http_fn)

      {:ok, [%Event{kind: :usage}, %Event{kind: :result, data: data}], _session} =
        Anthropic.prompt(session, "prompt")

      assert data.stop_reason == "stop_sequence"
      assert data.stop_details == details
    end

    test "propagates HTTP errors" do
      failing = fn _req -> {:error, {:http_error, 429, %{"type" => "rate_limit"}}} end

      {:ok, session} = Anthropic.start_session(api_key: "sk-test", http_fn: failing)

      assert {:error, reason} = Anthropic.prompt(session, "hi")
      Errors.assert_error(reason, :anthropic, {:http_error, 429, %{"type" => "rate_limit"}})
    end

    test "wraps a raising http_fn" do
      raising = fn _req -> raise "boom" end

      {:ok, session} = Anthropic.start_session(api_key: "sk-test", http_fn: raising)

      assert {:error, reason} = Anthropic.prompt(session, "hi")
      Errors.assert_error(reason, :anthropic, {:http_fn_raised, "boom"})
    end
  end

  describe "update_session/2" do
    test "appends an assistant message when :text is present" do
      {:ok, session} = Anthropic.start_session(api_key: "sk-test", http_fn: ok_response("x"))
      session = %{session | messages: [%{role: "user", content: "hi"}]}

      session = Anthropic.update_session(session, %{text: "hello back"})

      assert session.messages == [
               %{role: "user", content: "hi"},
               %{role: "assistant", content: "hello back"}
             ]
    end

    test "ignores data without text" do
      {:ok, session} = Anthropic.start_session(api_key: "sk-test", http_fn: ok_response("x"))
      initial = session.messages

      session = Anthropic.update_session(session, %{other: "field"})
      assert session.messages == initial
    end

    test "removes the unanswered user message for empty text" do
      {:ok, session} = Anthropic.start_session(api_key: "sk-test", http_fn: ok_response("x"))

      session = %{
        session
        | messages: [
            %{role: "user", content: "first"},
            %{role: "assistant", content: "reply"},
            %{role: "user", content: "unanswered"}
          ]
      }

      session = Anthropic.update_session(session, %{text: ""})

      assert session.messages == [
               %{role: "user", content: "first"},
               %{role: "assistant", content: "reply"}
             ]
    end

    test "treats whitespace-only text as empty and removes the unanswered user turn" do
      {:ok, session} = Anthropic.start_session(api_key: "sk-test", http_fn: ok_response("x"))

      session = %{
        session
        | messages: [
            %{role: "user", content: "first"},
            %{role: "assistant", content: "reply"},
            %{role: "user", content: "unanswered"}
          ]
      }

      for text <- ["\n", "  ", "\t\n "] do
        assert Anthropic.update_session(session, %{text: text}).messages == [
                 %{role: "user", content: "first"},
                 %{role: "assistant", content: "reply"}
               ]
      end
    end
  end

  describe "terminate_session/1" do
    test "is a no-op" do
      {:ok, session} = Anthropic.start_session(api_key: "sk-test", http_fn: ok_response("x"))
      assert :ok = Anthropic.terminate_session(session)
    end
  end

  describe "end-to-end through prompt → update_session → prompt" do
    test "the full round-trip session update pattern accumulates history" do
      ref = make_ref()

      turns = [
        ok_response("reply 1").(nil),
        ok_response("reply 2").(nil),
        ok_response("reply 3").(nil)
      ]

      turn_agent = Agent.start_link(fn -> turns end)
      {:ok, agent_pid} = turn_agent

      http_fn = fn req ->
        send(self(), {ref, req})

        Agent.get_and_update(agent_pid, fn
          [next | rest] -> {next, rest}
          [] -> {{:error, :out_of_turns}, []}
        end)
      end

      {:ok, session} = Anthropic.start_session(api_key: "sk-test", http_fn: http_fn)

      # Simulate what the state machine does: prompt → consume events → update_session
      {session, responses} =
        Enum.reduce(["q1", "q2", "q3"], {session, []}, fn question, {session, responses} ->
          {:ok, events, session} = Anthropic.prompt(session, question)

          result_data =
            events
            |> Enum.find(&(&1.kind == :result))
            |> Map.fetch!(:data)

          session = Anthropic.update_session(session, result_data)
          {session, responses ++ [result_data.text]}
        end)

      assert responses == ["reply 1", "reply 2", "reply 3"]

      assert session.messages == [
               %{role: "user", content: "q1"},
               %{role: "assistant", content: "reply 1"},
               %{role: "user", content: "q2"},
               %{role: "assistant", content: "reply 2"},
               %{role: "user", content: "q3"},
               %{role: "assistant", content: "reply 3"}
             ]
    end
  end
end
