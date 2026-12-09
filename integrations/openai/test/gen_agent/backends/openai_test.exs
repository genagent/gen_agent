defmodule GenAgent.Backends.OpenAITest do
  use ExUnit.Case, async: false

  alias GenAgent.Backends.OpenAI
  alias GenAgent.Event
  alias GenAgent.Test.BackendErrorAssertions, as: Errors

  defp ok_response(text, opts \\ []) do
    fn _req ->
      {:ok,
       %{
         "id" => Keyword.get(opts, :id, "resp_01abc"),
         "object" => "response",
         "model" => Keyword.get(opts, :model, "gpt-5"),
         "status" => Keyword.get(opts, :status, "completed"),
         "store" => true,
         "output" => Keyword.get(opts, :output, default_output(text)),
         "usage" => Keyword.get(opts, :usage, default_usage(opts))
       }}
    end
  end

  defp default_output(text) do
    [
      %{
        "id" => "msg_01",
        "type" => "message",
        "role" => "assistant",
        "status" => "completed",
        "content" => [%{"type" => "output_text", "text" => text}]
      }
    ]
  end

  defp default_usage(opts) do
    input = Keyword.get(opts, :input_tokens, 10)
    output = Keyword.get(opts, :output_tokens, 5)

    base = %{
      "input_tokens" => input,
      "output_tokens" => output,
      "total_tokens" => input + output
    }

    case Keyword.get(opts, :reasoning_tokens) do
      nil -> base
      rt -> Map.put(base, "output_tokens_details", %{"reasoning_tokens" => rt})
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
    {:ok, session} = OpenAI.start_session(http_fn: recording_fn(ref, ok_response("hi")))
    assert {:ok, _events, _session} = OpenAI.prompt(session, "ping")
    assert_receive {^ref, request}
    assert request.body.model == "gpt-5.6-sol"
    refute Map.has_key?(request.body, :max_output_tokens)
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

      {:ok, session} = OpenAI.start_session(Keyword.put(opts, limit, 64))
      assert {:ok, _events, _session} = OpenAI.prompt(session, "ping")
      assert_receive {^ref, request}
      assert request.body.model == "caller-model"
      assert request.body.max_output_tokens == 64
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
                 OpenAI.start_session(finch: finch, http_fn: ok_response("ok"))
      end

      assert {:error, {:conflicting_options, [:finch, :connect_timeout]}} =
               OpenAI.start_session(
                 finch: [name: MyFinch],
                 connect_timeout: 2_000,
                 http_fn: ok_response("ok")
               )

      assert {:error, {:invalid_option, :connect_timeout, -1}} =
               OpenAI.start_session(connect_timeout: -1, http_fn: ok_response("ok"))
    end

    test "Inspect shows session metadata without credentials or conversation content" do
      {:ok, session} =
        OpenAI.start_session(
          api_key: "sk-test-SECRET-123",
          instructions: "SYSTEM-SENTINEL",
          model: "gpt-test-model",
          http_fn: ok_response("REPLY-SENTINEL")
        )

      {:ok, _events, session} = OpenAI.prompt(session, "PROMPT-SENTINEL")
      session = OpenAI.update_session(session, %{response_id: "RESPONSE-ID-SENTINEL"})

      for rendered <- [
            inspect(session),
            inspect(session, limit: :infinity),
            inspect(session, pretty: true),
            "#{inspect(session)}"
          ] do
        assert rendered =~ "#GenAgent.Backends.OpenAI<"
        assert rendered =~ "model: \"gpt-test-model\""
        refute rendered =~ "sk-test-SECRET-123"
        refute rendered =~ "SYSTEM-SENTINEL"
        refute rendered =~ "PROMPT-SENTINEL"
        refute rendered =~ "REPLY-SENTINEL"
        refute rendered =~ "RESPONSE-ID-SENTINEL"
        refute rendered =~ "http_fn"
        refute rendered =~ "api_key"
      end

      assert session.api_key == "sk-test-SECRET-123"
    end

    test "reads api_key from opts" do
      {:ok, session} =
        OpenAI.start_session(api_key: "sk-test", http_fn: ok_response("hi"))

      assert session.api_key == "sk-test"
    end

    test "fails without a key when the default transport is used" do
      previous = System.get_env("OPENAI_API_KEY")
      System.delete_env("OPENAI_API_KEY")

      try do
        assert {:error, :missing_api_key} = OpenAI.start_session([])
        assert {:error, :missing_api_key} = OpenAI.start_session(api_key: "")
        assert {:error, :missing_api_key} = OpenAI.start_session(api_key: "   ")

        assert {:error, {:invalid_option, :http_fn, nil}} = OpenAI.start_session(http_fn: nil)

        assert {:error, {:invalid_option, :http_fn, :invalid}} =
                 OpenAI.start_session(http_fn: :invalid)

        System.put_env("OPENAI_API_KEY", "")
        assert {:error, :missing_api_key} = OpenAI.start_session([])
      after
        if previous,
          do: System.put_env("OPENAI_API_KEY", previous),
          else: System.delete_env("OPENAI_API_KEY")
      end
    end

    test "starts without a key when :http_fn replaces the transport" do
      previous = System.get_env("OPENAI_API_KEY")
      System.delete_env("OPENAI_API_KEY")

      try do
        assert {:ok, session} = OpenAI.start_session(http_fn: ok_response("hi"))
        assert session.api_key == nil
      after
        if previous, do: System.put_env("OPENAI_API_KEY", previous)
      end
    end

    test "falls back to OPENAI_API_KEY env var" do
      previous = System.get_env("OPENAI_API_KEY")
      System.put_env("OPENAI_API_KEY", "env-key")

      try do
        {:ok, session} = OpenAI.start_session(http_fn: ok_response("hi"))
        assert session.api_key == "env-key"
      after
        if previous,
          do: System.put_env("OPENAI_API_KEY", previous),
          else: System.delete_env("OPENAI_API_KEY")
      end
    end

    test "starts with nil previous_response_id and a generated client_session_id" do
      {:ok, session} = OpenAI.start_session(http_fn: ok_response("hi"))
      assert session.previous_response_id == nil
      assert is_binary(session.client_session_id)
      assert String.starts_with?(session.client_session_id, "openai-")
    end

    test "uses default model" do
      {:ok, session} = OpenAI.start_session(http_fn: ok_response("hi"))
      assert session.model == "gpt-5.6-sol"
      assert session.store == true
    end

    test "accepts boolean store and rejects other values" do
      for store <- [true, false] do
        assert {:ok, %{store: ^store}} =
                 OpenAI.start_session(store: store, http_fn: ok_response("hi"))
      end

      for store <- [nil, "false", 0] do
        assert {:error, {:invalid_option, :store, ^store}} =
                 OpenAI.start_session(store: store, http_fn: ok_response("hi"))
      end
    end

    test "receive_timeout defaults to 180_000 and connect_timeout uses Req's default" do
      {:ok, session} = OpenAI.start_session(http_fn: ok_response("hi"))
      assert session.receive_timeout == 180_000
      assert session.connect_timeout == nil
    end

    test "accepts explicit receive and connect timeouts" do
      {:ok, session} =
        OpenAI.start_session(
          receive_timeout: 180_000,
          connect_timeout: 5_000,
          http_fn: ok_response("hi")
        )

      assert session.receive_timeout == 180_000
      assert session.connect_timeout == 5_000
    end

    test "accepts all options" do
      {:ok, session} =
        OpenAI.start_session(
          http_fn: ok_response("hi"),
          instructions: "Be terse.",
          model: "gpt-5-mini",
          max_output_tokens: 256,
          truncation: "auto",
          reasoning_effort: :medium
        )

      assert session.instructions == "Be terse."
      assert session.model == "gpt-5-mini"
      assert session.max_output_tokens == 256
      assert session.truncation == "auto"
      assert session.reasoning_effort == :medium
    end

    test "accepts shared names and forwards them in the request" do
      ref = make_ref()

      {:ok, session} =
        OpenAI.start_session(
          http_fn: recording_fn(ref, ok_response("hi")),
          system_prompt: "Be terse.",
          max_output_tokens: 256
        )

      assert session.instructions == "Be terse."
      {:ok, _, _} = OpenAI.prompt(session, "hello")
      assert_receive {^ref, %{body: %{instructions: "Be terse.", max_output_tokens: 256}}}
    end

    test "custom request options preserve stored and stateless continuation" do
      for store <- [true, false] do
        ref = make_ref()

        {:ok, session} =
          OpenAI.start_session(
            api_key: "secret-key",
            base_url: "https://proxy.example/api/v1/",
            headers: %{"X-Tenant" => "team-a"},
            request_fields: %{temperature: 0.2, metadata: %{source: "agent"}},
            store: store,
            http_fn: recording_fn(ref, ok_response("answer"))
          )

        {:ok, events, session} = OpenAI.prompt(session, "first")
        assert_receive {^ref, first}
        assert first.url == "https://proxy.example/api/v1/responses"

        assert Map.new(first.headers) == %{
                 "authorization" => "Bearer secret-key",
                 "content-type" => "application/json",
                 "x-tenant" => "team-a"
               }

        assert first.body["temperature"] == 0.2
        assert first.body["metadata"] == %{source: "agent"}
        assert first.body.store == store

        %{data: result} = Enum.find(events, &(&1.kind == :result))
        session = OpenAI.update_session(session, result)
        {:ok, _, _} = OpenAI.prompt(session, "second")
        assert_receive {^ref, second}
        assert second.body["temperature"] == 0.2
        assert second.body["metadata"] == %{source: "agent"}

        if store do
          assert second.body.previous_response_id == result.response_id
          assert second.body.input == [%{role: "user", content: "second"}]
        else
          refute Map.has_key?(second.body, :previous_response_id)
          assert second.body.include == ["reasoning.encrypted_content"]
          assert length(second.body.input) == 3
        end

        refute inspect(session) =~ "secret-key"
        refute inspect(session) =~ "team-a"
      end
    end

    test "rejects unsafe request customization at session startup" do
      for url <- [
            "http://proxy.example/v1",
            "https://user:pass@proxy.example/v1",
            "https://proxy.example/v1#fragment",
            "not a URL"
          ] do
        assert {:error, {:invalid_option, :base_url, :invalid}} =
                 OpenAI.start_session(base_url: url, http_fn: ok_response("ok"))
      end

      for headers <- [
            %{"Authorization" => "replacement"},
            [{"X-Tenant", "a"}, {"x-tenant", "b"}],
            %{"X-Tenant" => "value\r\nInjected: bad"},
            %{"X-Tenant" => "café"},
            %{"X-Tenant" => <<1>>},
            %{"X-Tenant" => <<255>>}
          ] do
        assert {:error, {:invalid_option, :headers, :invalid}} =
                 OpenAI.start_session(headers: headers, http_fn: ok_response("ok"))
      end

      assert {:ok, _} =
               OpenAI.start_session(
                 headers: %{"X-Tenant" => "team a\tb"},
                 http_fn: ok_response("ok")
               )

      for fields <- [
            %{input: []},
            %{"store" => false},
            %{include: []},
            %{"temperature" => 0.4, temperature: 0.2},
            %{metadata: %{1 => "bad"}},
            %{temperature: fn -> :bad end}
          ] do
        assert {:error, {:invalid_option, :request_fields, :invalid}} =
                 OpenAI.start_session(request_fields: fields, http_fn: ok_response("ok"))
      end
    end

    test "rejects unknown and malformed options before credential lookup" do
      assert {:error, {:unknown_option, :modle}} = OpenAI.start_session(modle: "wrong")

      assert {:error, {:invalid_options, %{model: "wrong"}}} =
               OpenAI.start_session(%{model: "wrong"})

      assert {:error, {:invalid_option, :truncation, "automatic"}} =
               OpenAI.start_session(truncation: "automatic")
    end

    test "warns for legacy names and rejects conflicting prompt values" do
      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:ok, session} =
                   OpenAI.start_session(
                     http_fn: ok_response("hi"),
                     instructions: "old",
                     max_tokens: 128
                   )

          assert session.instructions == "old"
          assert session.max_output_tokens == 128
        end)

      assert log =~ ":instructions is deprecated"
      assert log =~ ":max_tokens is deprecated"

      assert {:error, {:conflicting_options, [:system_prompt, :instructions]}} =
               OpenAI.start_session(system_prompt: "new", instructions: "old")
    end
  end

  describe "prompt/2 request shape" do
    test "passes explicit timeouts to custom HTTP functions" do
      ref = make_ref()

      {:ok, session} =
        OpenAI.start_session(
          receive_timeout: 120_000,
          connect_timeout: 5_000,
          http_fn: recording_fn(ref, ok_response("pong"))
        )

      {:ok, _events, _session} = OpenAI.prompt(session, "ping")

      assert_receive {^ref, request}
      assert request.receive_timeout == 120_000
      assert request.connect_timeout == 5_000
    end

    test "passes default timeout values to custom HTTP functions" do
      ref = make_ref()

      {:ok, session} =
        OpenAI.start_session(http_fn: recording_fn(ref, ok_response("pong")))

      {:ok, _events, _session} = OpenAI.prompt(session, "ping")

      assert_receive {^ref, request}
      assert request.receive_timeout == 180_000
      assert request.connect_timeout == nil
    end

    test "sends input as a single-element array of {role, content}" do
      ref = make_ref()

      {:ok, session} =
        OpenAI.start_session(
          api_key: "sk-test",
          http_fn: recording_fn(ref, ok_response("pong"))
        )

      {:ok, _events, _session} = OpenAI.prompt(session, "ping")

      assert_receive {^ref, request}
      assert request.body.input == [%{role: "user", content: "ping"}]
    end

    test "sends Bearer auth header" do
      ref = make_ref()

      {:ok, session} =
        OpenAI.start_session(
          api_key: "sk-test-xyz",
          http_fn: recording_fn(ref, ok_response("x"))
        )

      {:ok, _events, _session} = OpenAI.prompt(session, "hi")

      assert_receive {^ref, request}
      headers = Map.new(request.headers)
      assert headers["authorization"] == "Bearer sk-test-xyz"
      assert headers["content-type"] == "application/json"
    end

    test "includes instructions when set" do
      ref = make_ref()

      {:ok, session} =
        OpenAI.start_session(
          api_key: "sk-test",
          instructions: "Be brief.",
          http_fn: recording_fn(ref, ok_response("k"))
        )

      {:ok, _events, _session} = OpenAI.prompt(session, "hello")

      assert_receive {^ref, request}
      assert request.body.instructions == "Be brief."
    end

    test "omits instructions when not set" do
      ref = make_ref()

      {:ok, session} =
        OpenAI.start_session(
          api_key: "sk-test",
          http_fn: recording_fn(ref, ok_response("k"))
        )

      {:ok, _events, _session} = OpenAI.prompt(session, "hello")

      assert_receive {^ref, request}
      refute Map.has_key?(request.body, :instructions)
    end

    test "omits previous_response_id on the first turn" do
      ref = make_ref()

      {:ok, session} =
        OpenAI.start_session(
          api_key: "sk-test",
          http_fn: recording_fn(ref, ok_response("k"))
        )

      {:ok, _events, _session} = OpenAI.prompt(session, "hello")

      assert_receive {^ref, request}
      refute Map.has_key?(request.body, :previous_response_id)
    end

    test "sends store: true by default and when explicit" do
      for opts <- [[], [store: true]] do
        ref = make_ref()

        {:ok, session} =
          OpenAI.start_session(
            api_key: "sk-test",
            http_fn: recording_fn(ref, ok_response("k")),
            store: Keyword.get(opts, :store, true)
          )

        {:ok, _events, _session} = OpenAI.prompt(session, "hi")

        assert_receive {^ref, request}
        assert request.body.store == true
        refute Map.has_key?(request.body, :include)
      end
    end

    test "store: false sends local history, requests encrypted reasoning, and never sends a response id" do
      ref = make_ref()

      output = [
        %{"type" => "reasoning", "encrypted_content" => "encrypted-state"},
        hd(default_output("first answer"))
      ]

      {:ok, session} =
        OpenAI.start_session(
          store: false,
          system_prompt: "Be brief.",
          http_fn: recording_fn(ref, ok_response("first answer", output: output))
        )

      {:ok, events, session} = OpenAI.prompt(session, "first question")
      assert_receive {^ref, %{body: first}}
      assert first.store == false
      assert first.input == [%{role: "user", content: "first question"}]
      assert first.include == ["reasoning.encrypted_content"]
      refute Map.has_key?(first, :previous_response_id)

      %{data: result} = Enum.find(events, &(&1.kind == :result))
      session = OpenAI.update_session(session, result)
      assert session.previous_response_id == nil
      assert session.history == first.input ++ output

      {:ok, _events, _session} = OpenAI.prompt(session, "second question")
      assert_receive {^ref, %{body: second}}
      assert second.store == false
      assert second.instructions == "Be brief."

      assert second.input ==
               first.input ++ output ++ [%{role: "user", content: "second question"}]

      refute Map.has_key?(second, :previous_response_id)

      {:ok, reset} = OpenAI.reset_session(session)
      assert reset.history == []
      {:ok, _events, _session} = OpenAI.prompt(reset, "fresh question")
      assert_receive {^ref, %{body: fresh}}
      assert fresh.input == [%{role: "user", content: "fresh question"}]
    end

    test "store: false ignores response IDs even if a stale one is present" do
      ref = make_ref()

      {:ok, session} =
        OpenAI.start_session(store: false, http_fn: recording_fn(ref, ok_response("ok")))

      session = %{session | previous_response_id: "stale-id"}
      {:ok, events, session} = OpenAI.prompt(session, "hi")
      assert_receive {^ref, %{body: body}}
      refute Map.has_key?(body, :previous_response_id)
      %{data: result} = Enum.find(events, &(&1.kind == :result))
      assert OpenAI.update_session(session, result).previous_response_id == nil
    end

    test "store: false does not add failed responses to local history" do
      response = ok_response("ignored", status: "failed")
      {:ok, session} = OpenAI.start_session(store: false, http_fn: response)
      {:ok, events, session} = OpenAI.prompt(session, "failed question")
      assert Enum.any?(events, &(&1.kind == :error))
      assert session.history == []
      assert session.pending_turn == nil
    end

    test "passes truncation through only when configured" do
      for truncation <- ["auto", "disabled"] do
        ref = make_ref()

        {:ok, session} =
          OpenAI.start_session(
            truncation: truncation,
            http_fn: recording_fn(ref, ok_response("ok"))
          )

        assert {:ok, _, _} = OpenAI.prompt(session, "hi")
        assert_receive {^ref, %{body: %{truncation: ^truncation}}}
      end

      ref = make_ref()
      {:ok, session} = OpenAI.start_session(http_fn: recording_fn(ref, ok_response("ok")))
      assert {:ok, _, _} = OpenAI.prompt(session, "hi")
      assert_receive {^ref, %{body: body}}
      refute Map.has_key?(body, :truncation)
    end

    test "includes reasoning effort when set" do
      ref = make_ref()

      {:ok, session} =
        OpenAI.start_session(
          api_key: "sk-test",
          reasoning_effort: :high,
          http_fn: recording_fn(ref, ok_response("k"))
        )

      {:ok, _events, _session} = OpenAI.prompt(session, "hi")

      assert_receive {^ref, request}
      assert request.body.reasoning == %{effort: :high}
    end

    test "passes any reasoning effort value through unchanged" do
      for effort <- [:minimal, "xhigh"] do
        ref = make_ref()

        {:ok, session} =
          OpenAI.start_session(
            api_key: "sk-test",
            reasoning_effort: effort,
            http_fn: recording_fn(ref, ok_response("k"))
          )

        {:ok, _events, _session} = OpenAI.prompt(session, "hi")

        assert_receive {^ref, request}
        assert request.body.reasoning == %{effort: effort}
      end
    end

    test "includes max_output_tokens when set" do
      ref = make_ref()

      {:ok, session} =
        OpenAI.start_session(
          api_key: "sk-test",
          max_output_tokens: 128,
          http_fn: recording_fn(ref, ok_response("k"))
        )

      {:ok, _events, _session} = OpenAI.prompt(session, "hi")

      assert_receive {^ref, request}
      assert request.body.max_output_tokens == 128
    end
  end

  describe "prompt/2 response parsing" do
    test "resets only recognized chain errors on a stored conversation" do
      for code <- [
            "previous_response_not_found",
            "context_length_exceeded",
            "context_window_exceeded"
          ] do
        body = %{"error" => %{"code" => code}}
        http_fn = fn _request -> {:error, {:http_error, 400, body}} end
        {:ok, fresh} = OpenAI.start_session(http_fn: http_fn)
        session = OpenAI.update_session(fresh, %{response_id: "resp_old"})

        assert {:ok, [%Event{kind: :error, data: %{reason: reason}}], reset} =
                 OpenAI.prompt(session, "next")

        Errors.assert_error(reason, :openai, {:conversation_lost, body})

        assert reset.previous_response_id == nil
        assert reset.client_session_id == session.client_session_id

        assert {:error, reason} = OpenAI.prompt(fresh, "first")
        Errors.assert_error(reason, :openai, {:http_error, 400, body})
      end

      for {status, code} <- [{400, "invalid_request_error"}, {429, "context_length_exceeded"}] do
        body = %{"error" => %{"code" => code}}
        http_fn = fn _request -> {:error, {:http_error, status, body}} end
        {:ok, fresh} = OpenAI.start_session(http_fn: http_fn)
        session = OpenAI.update_session(fresh, %{response_id: "resp_old"})

        assert {:error, reason} = OpenAI.prompt(session, "next")
        Errors.assert_error(reason, :openai, {:http_error, status, body})

        assert session.previous_response_id == "resp_old"
      end
    end

    test "extracts text from the message item in output[]" do
      {:ok, session} =
        OpenAI.start_session(
          api_key: "sk-test",
          http_fn: ok_response("hello world")
        )

      {:ok, events, _} = OpenAI.prompt(session, "hi")

      [_usage, %Event{kind: :result, data: data}] = Enum.to_list(events)
      assert data.text == "hello world"
    end

    test "ignores reasoning items when extracting text" do
      output = [
        %{
          "id" => "rs_01",
          "type" => "reasoning",
          "summary" => [],
          "encrypted_content" => "opaque"
        },
        %{
          "id" => "msg_01",
          "type" => "message",
          "role" => "assistant",
          "status" => "completed",
          "content" => [%{"type" => "output_text", "text" => "the answer"}]
        }
      ]

      {:ok, session} =
        OpenAI.start_session(
          api_key: "sk-test",
          http_fn: ok_response("unused", output: output)
        )

      {:ok, events, _} = OpenAI.prompt(session, "hi")

      [_usage, %Event{kind: :result, data: data}] = Enum.to_list(events)
      assert data.text == "the answer"
    end

    test "concatenates multiple output_text parts within one message" do
      output = [
        %{
          "id" => "msg_01",
          "type" => "message",
          "role" => "assistant",
          "status" => "completed",
          "content" => [
            %{"type" => "output_text", "text" => "part one "},
            %{"type" => "output_text", "text" => "part two"}
          ]
        }
      ]

      {:ok, session} =
        OpenAI.start_session(
          api_key: "sk-test",
          http_fn: ok_response("unused", output: output)
        )

      {:ok, events, _} = OpenAI.prompt(session, "hi")

      [_usage, %Event{kind: :result, data: data}] = Enum.to_list(events)
      assert data.text == "part one part two"
    end

    test "emits :usage and :result events in that order" do
      {:ok, session} =
        OpenAI.start_session(
          api_key: "sk-test",
          http_fn: ok_response("pong", input_tokens: 12, output_tokens: 3)
        )

      {:ok, events, _} = OpenAI.prompt(session, "ping")
      events_list = Enum.to_list(events)

      assert [
               %Event{kind: :usage, data: usage},
               %Event{kind: :result, data: result}
             ] = events_list

      assert usage.input_tokens == 12
      assert usage.output_tokens == 3
      assert usage.total_tokens == 15
      assert result.text == "pong"
      assert result.stop_reason == "completed"
      assert result.response_id == "resp_01abc"
      assert is_binary(result.session_id)
    end

    test "surfaces reasoning_output_tokens in the :usage event when present" do
      {:ok, session} =
        OpenAI.start_session(
          api_key: "sk-test",
          http_fn:
            ok_response("pong", input_tokens: 10, output_tokens: 148, reasoning_tokens: 128)
        )

      {:ok, events, _} = OpenAI.prompt(session, "hi")
      [usage_event, _] = Enum.to_list(events)

      assert usage_event.data.reasoning_output_tokens == 128
      assert usage_event.data.output_tokens == 148
    end

    test "reports cached input tokens when the API includes them" do
      http_fn = fn _request ->
        {:ok, response} = ok_response("ok").(nil)

        {:ok,
         put_in(response["usage"]["input_tokens_details"], %{
           "cached_tokens" => 7
         })}
      end

      {:ok, session} = OpenAI.start_session(http_fn: http_fn)

      assert {:ok, [%Event{kind: :usage, data: usage}, %Event{kind: :result}], _} =
               OpenAI.prompt(session, "hello")

      assert usage.input_tokens == 10
      assert usage.cached_input_tokens == 7
      assert usage.total_tokens == 15
    end

    test "omits reasoning_output_tokens when the field is absent" do
      {:ok, session} =
        OpenAI.start_session(
          api_key: "sk-test",
          http_fn: ok_response("pong")
        )

      {:ok, events, _} = OpenAI.prompt(session, "hi")
      [usage_event, _] = Enum.to_list(events)

      refute Map.has_key?(usage_event.data, :reasoning_output_tokens)
    end

    test "failed responses emit a terminal error with the API error" do
      api_error = %{"code" => "server_error", "message" => "generation failed"}

      http_fn = fn _req ->
        {:ok,
         ok_response("", id: "resp_failed").(nil)
         |> elem(1)
         |> Map.merge(%{"status" => "failed", "error" => api_error})}
      end

      {:ok, session} = OpenAI.start_session(http_fn: http_fn)
      {:ok, events, _} = OpenAI.prompt(session, "hi")

      assert [%Event{kind: :usage}, %Event{kind: :error, data: data}] = events
      Errors.assert_error(data.reason, :openai, {:response_failed, api_error})
      assert data.response_id == "resp_failed"
      assert data.status == "failed"
    end

    test "incomplete responses emit a terminal error even when partial text exists" do
      details = %{"reason" => "max_output_tokens"}

      http_fn = fn _req ->
        {:ok,
         ok_response("partial answer", id: "resp_incomplete").(nil)
         |> elem(1)
         |> Map.merge(%{"status" => "incomplete", "incomplete_details" => details})}
      end

      {:ok, session} = OpenAI.start_session(http_fn: http_fn)
      {:ok, events, _} = OpenAI.prompt(session, "hi")

      assert [%Event{kind: :usage}, %Event{kind: :error, data: data}] = events
      Errors.assert_error(data.reason, :openai, {:response_incomplete, details})
      assert data.status == "incomplete"
    end

    test "refusal content emits a terminal error instead of an empty result" do
      output = [
        %{
          "type" => "message",
          "content" => [%{"type" => "refusal", "refusal" => "I cannot help with that."}]
        }
      ]

      {:ok, session} = OpenAI.start_session(http_fn: ok_response("", output: output))
      {:ok, events, _} = OpenAI.prompt(session, "hi")

      assert [%Event{kind: :usage}, %Event{kind: :error, data: data}] = events
      Errors.assert_error(data.reason, :openai, {:refusal, "I cannot help with that."})
      assert data.status == "completed"
    end

    test "nonterminal response statuses cannot become successful turns" do
      {:ok, session} = OpenAI.start_session(http_fn: ok_response("", status: "queued"))
      {:ok, events, _} = OpenAI.prompt(session, "hi")

      assert [%Event{kind: :usage}, %Event{kind: :error, data: data}] = events
      Errors.assert_error(data.reason, :openai, {:unexpected_response_status, "queued"})
    end

    test "propagates HTTP errors" do
      failing = fn _req -> {:error, {:http_error, 429, %{"error" => "rate_limit"}}} end
      {:ok, session} = OpenAI.start_session(api_key: "sk-test", http_fn: failing)

      assert {:error, reason} = OpenAI.prompt(session, "hi")
      Errors.assert_error(reason, :openai, {:http_error, 429, %{"error" => "rate_limit"}})
    end

    test "wraps a raising http_fn" do
      raising = fn _req -> raise "boom" end
      {:ok, session} = OpenAI.start_session(api_key: "sk-test", http_fn: raising)

      assert {:error, reason} = OpenAI.prompt(session, "hi")
      Errors.assert_error(reason, :openai, {:http_fn_raised, "boom"})
    end
  end

  describe "update_session/2" do
    test "stores response_id as previous_response_id" do
      {:ok, session} = OpenAI.start_session(api_key: "sk-test", http_fn: ok_response("x"))

      session = OpenAI.update_session(session, %{response_id: "resp_42"})
      assert session.previous_response_id == "resp_42"
    end

    test "ignores data without response_id" do
      {:ok, session} = OpenAI.start_session(api_key: "sk-test", http_fn: ok_response("x"))
      session = %{session | previous_response_id: "resp_prev"}

      session = OpenAI.update_session(session, %{text: "hello"})
      assert session.previous_response_id == "resp_prev"
    end

    test "ignores empty response_id" do
      {:ok, session} = OpenAI.start_session(api_key: "sk-test", http_fn: ok_response("x"))

      session = OpenAI.update_session(session, %{response_id: ""})
      assert session.previous_response_id == nil
    end
  end

  describe "terminate_session/1" do
    test "is a no-op" do
      {:ok, session} = OpenAI.start_session(api_key: "sk-test", http_fn: ok_response("x"))
      assert :ok = OpenAI.terminate_session(session)
    end
  end

  describe "end-to-end through prompt -> update_session -> prompt" do
    test "the second turn sends previous_response_id from the first terminal event" do
      ref = make_ref()

      turns = [
        ok_response("reply 1", id: "resp_001").(nil),
        ok_response("reply 2", id: "resp_002").(nil)
      ]

      {:ok, agent_pid} = Agent.start_link(fn -> turns end)

      http_fn = fn req ->
        test_pid = self()
        send(test_pid, {ref, req})

        Agent.get_and_update(agent_pid, fn
          [next | rest] -> {next, rest}
          [] -> {{:error, :out_of_turns}, []}
        end)
      end

      {:ok, session} = OpenAI.start_session(api_key: "sk-test", http_fn: http_fn)

      # Turn 1
      {:ok, events1, session} = OpenAI.prompt(session, "first")
      %{data: data1} = Enum.find(events1, &(&1.kind == :result))
      session = OpenAI.update_session(session, data1)

      assert session.previous_response_id == "resp_001"
      assert data1.text == "reply 1"

      # Turn 2
      {:ok, events2, session} = OpenAI.prompt(session, "second")
      %{data: data2} = Enum.find(events2, &(&1.kind == :result))
      session = OpenAI.update_session(session, data2)

      assert session.previous_response_id == "resp_002"
      assert data2.text == "reply 2"

      # Verify the second request carried previous_response_id: "resp_001"
      assert_receive {^ref, %{body: %{input: [%{content: "first"}]} = body1}}
      refute Map.has_key?(body1, :previous_response_id)

      assert_receive {^ref, %{body: %{input: [%{content: "second"}]} = body2}}
      assert body2.previous_response_id == "resp_001"
    end

    test "instructions are resent on every turn" do
      ref = make_ref()

      turns = [
        ok_response("r1", id: "resp_001").(nil),
        ok_response("r2", id: "resp_002").(nil)
      ]

      {:ok, agent_pid} = Agent.start_link(fn -> turns end)
      test_pid = self()

      http_fn = fn req ->
        send(test_pid, {ref, req})

        Agent.get_and_update(agent_pid, fn
          [next | rest] -> {next, rest}
          [] -> {{:error, :out_of_turns}, []}
        end)
      end

      {:ok, session} =
        OpenAI.start_session(
          api_key: "sk-test",
          system_prompt: "Always be terse.",
          http_fn: http_fn
        )

      {:ok, events1, session} = OpenAI.prompt(session, "first")
      %{data: data1} = Enum.find(events1, &(&1.kind == :result))
      session = OpenAI.update_session(session, data1)

      {:ok, _events2, _session} = OpenAI.prompt(session, "second")

      assert_receive {^ref, %{body: %{instructions: "Always be terse."}}}
      assert_receive {^ref, %{body: %{instructions: "Always be terse."}}}
    end
  end
end
