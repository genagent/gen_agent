defmodule GenAgent.Backends.CodexExecutableConformanceTest do
  use GenAgent.Test.BackendConformance, async: false, lifecycle: true

  alias CodexWrapper.Runner.{Forcola, Port}
  alias GenAgent.Backends.Codex
  alias GenAgent.CodexTranscripts, as: Transcripts

  @moduletag capture_log: true

  defp conformance_setup(context) do
    %{
      backend: GenAgent.Backends.Codex,
      agent_opts: [binary: context.binary, working_dir: context.directory, runner: Port],
      first_prompt: "first prompt",
      second_prompt: "follow-up prompt",
      error_prompt: "replay:failure",
      hold_prompt: "hold",
      assert_error: fn reason ->
        assert reason == Transcripts.expected_error(Transcripts.failure())
      end,
      assert_threaded: fn first, _second ->
        resume_args = args(context.directory, :resume)
        assert Enum.take(resume_args, 2) == ["exec", "resume"]
        assert first.session_id in resume_args
        assert File.read!(Path.join(context.directory, "resume.prompt")) == "follow-up prompt"
        assert first.session_id == Transcripts.thread_id("resume-initial")
      end
    }
  end

  setup do
    directory =
      Path.join(System.tmp_dir!(), "gen-agent-codex-cli-#{System.unique_integer([:positive])}")

    File.mkdir_p!(directory)
    binary = Path.join(directory, "codex-fixture")
    File.cp!(Path.expand("../../fixtures/codex_cli.sh", __DIR__), binary)
    File.chmod!(binary, 0o755)
    File.mkdir_p!(Path.join(directory, "codex"))
    File.cp_r!(Transcripts.directory(), Path.join(directory, "codex/0.157.1"))

    on_exit(fn -> File.rm_rf!(directory) end)

    %{binary: binary, directory: directory}
  end

  test "config isolation reaches both CLI calls; profile applies only to fresh", context do
    name = start_agent(context, ignore_user_config: true, profile: "fixture-profile")

    assert {:ok, _first} = GenAgent.ask(name, "first prompt")
    fresh_args = args(context.directory, :fresh)
    assert "--ignore-user-config" in fresh_args

    assert Enum.chunk_every(fresh_args, 2, 1, :discard)
           |> Enum.member?(["--profile", "fixture-profile"])

    assert {:ok, _second} = GenAgent.ask(name, "follow-up prompt")
    resume_args = args(context.directory, :resume)
    assert "--ignore-user-config" in resume_args
    refute "--profile" in resume_args
  end

  defp start_agent(context, opts \\ []) do
    name = "codex-executable-#{System.unique_integer([:positive])}"

    agent_opts =
      Keyword.merge(
        [
          name: name,
          backend: GenAgent.Backends.Codex,
          observer: self(),
          binary: context.binary,
          working_dir: context.directory,
          runner: Port
        ],
        opts
      )

    assert {:ok, _pid} = GenAgent.start_agent(GenAgent.Test.BackendConformance.Agent, agent_opts)

    on_exit(fn ->
      if GenAgent.whereis(name), do: GenAgent.stop(name)
    end)

    name
  end

  test "real wrapper and Port runner preserve arguments, events, and native identity on resume",
       context do
    name =
      start_agent(context,
        model: "fixture-model",
        sandbox: :read_only,
        approval_policy: :never,
        config_overrides: ["mcp_servers.fixture.enabled=false"],
        enabled_features: ["fixture_feature"],
        disabled_features: ["other_feature"],
        images: ["/fixture/image.png"],
        output_schema: "/fixture/response.json",
        env: [{"GEN_AGENT_FIXTURE", "configured"}]
      )

    assert {:ok, first} = GenAgent.ask(name, "first prompt")
    assert first.text == "ok"
    assert first.session_id == Transcripts.thread_id("resume-initial")
    Transcripts.assert_events(first.events, "resume-initial", nil, "fixture-model")

    fresh_args = args(context.directory, :fresh)
    assert hd(fresh_args) == "exec"
    assert "--json" in fresh_args
    assert "fixture-model" in fresh_args
    assert "read-only" in fresh_args
    assert List.last(fresh_args) == "-"
    assert File.read!(Path.join(context.directory, "fresh.prompt")) == "first prompt"

    assert Enum.chunk_every(fresh_args, 2, 1, :discard)
           |> Enum.member?(["--output-schema", "/fixture/response.json"])

    assert File.read!(Path.join(context.directory, "fresh.env")) == "configured\n"

    assert {:ok, second} = GenAgent.ask(name, "follow-up prompt")
    assert second.text == "42"

    Transcripts.assert_events(
      second.events,
      "resume-followup",
      %{
        input_tokens: 14_982,
        cached_input_tokens: 12_160,
        cache_write_input_tokens: 0,
        output_tokens: 5,
        reasoning_output_tokens: 0
      },
      "fixture-model"
    )

    assert second.session_id == first.session_id

    resume_args = args(context.directory, :resume)
    assert Enum.take(resume_args, 2) == ["exec", "resume"]
    assert first.session_id in resume_args
    assert "fixture-model" in resume_args
    assert "fixture_feature" in resume_args
    assert "other_feature" in resume_args
    assert "/fixture/image.png" in resume_args

    assert Enum.chunk_every(resume_args, 2, 1, :discard)
           |> Enum.member?(["--output-schema", "/fixture/response.json"])

    assert List.last(resume_args) == "-"
    assert File.read!(Path.join(context.directory, "resume.prompt")) == "follow-up prompt"
    assert Enum.any?(resume_args, &String.contains?(&1, "approval_policy"))
    assert Enum.any?(resume_args, &String.contains?(&1, "mcp_servers.fixture.enabled=false"))
    assert File.read!(Path.join(context.directory, "resume.env")) == "configured\n"
  end

  test "response_text: :final_message selects the last message and never reaches the CLI",
       context do
    name = start_agent(context, response_text: :final_message)

    assert {:ok, response} = GenAgent.ask(name, "replay:command")
    assert response.text == "```text\ncodex-fixture\n```"

    assert Enum.map(response.events, & &1.kind) == [
             :session,
             :text,
             :tool_use,
             :tool_result,
             :text,
             :usage,
             :result
           ]

    assert Enum.at(response.events, 1).data.text == "I’ll run the command and report its output."

    fresh_args = args(context.directory, :fresh)
    assert List.last(fresh_args) == "-"
    assert File.read!(Path.join(context.directory, "fresh.prompt")) == "replay:command"
    refute Enum.any?(fresh_args, &String.contains?(&1, ["response_text", "final_message"]))

    assert {:ok, second} = GenAgent.ask(name, "follow-up prompt")
    assert second.text == "42"
    resume_args = args(context.directory, :resume)
    assert Enum.take(resume_args, 2) == ["exec", "resume"]
    refute Enum.any?(resume_args, &String.contains?(&1, ["response_text", "final_message"]))
  end

  for {runner, missing_reason} <- [
        {Port, {:exit_status, 127}},
        {Forcola, {:spawn, :executable_not_found}}
      ] do
    @tag runner: runner, missing_reason: missing_reason
    test "#{inspect(runner)} reports a missing executable", context do
      missing = Path.join(context.directory, "missing-codex")
      name = start_agent(context, binary: missing, runner: context.runner)

      reason = Transcripts.expected_error(context.missing_reason)
      assert {:error, ^reason} = GenAgent.ask(name, "first prompt")
      assert_receive {:failed, _ref, ^reason}
    end

    @tag runner: runner
    test "#{inspect(runner)} reports an invalid working directory", context do
      missing = Path.join(context.directory, "missing-directory")
      name = start_agent(context, working_dir: missing, runner: context.runner)

      assert {:error, reason} = GenAgent.ask(name, "first prompt")

      case context.runner do
        Port ->
          assert reason == Transcripts.expected_error({:exit_status, 2})

        Forcola ->
          assert match?({:spawn, _}, reason) or match?(%{raw: {:spawn, _}}, reason)
      end
    end

    @tag runner: runner
    test "#{inspect(runner)} reports a nonzero exit without a protocol terminal", context do
      write_cli(context.binary, [~s({"type":"turn.started"})], "exit 23")
      name = start_agent(context, runner: context.runner)

      reason = Transcripts.expected_error({:exit_status, 23})
      assert {:error, ^reason} = GenAgent.ask(name, "first prompt")
      assert_receive {:failed, _ref, ^reason}
    end

    @tag runner: runner
    test "#{inspect(runner)} retains 401 Unauthorized before a nonzero exit", context do
      write_cli(
        context.binary,
        [
          ~s({"type":"error","message":"earlier notification"}),
          ~s({"type":"error","message":"401 Unauthorized"})
        ],
        "exit 1"
      )

      name = start_agent(context, runner: context.runner)
      reason = Transcripts.expected_error("401 Unauthorized")
      assert {:error, ^reason} = GenAgent.ask(name, "first prompt")
    end
  end

  for {json, kind} <- [
        {~s({"type":"turn.failed","error":"provider failure"}), :error},
        {~s({"type":"turn.completed"}), :result}
      ] do
    @tag json: json, terminal_kind: kind
    test "Codex.prompt/2 emits one #{kind} terminal even after a nonzero exit", context do
      write_cli(context.binary, [context.json], "exit 1")
      assert {:ok, session} = Codex.start_session(binary: context.binary, runner: Port)
      assert {:ok, stream, _session} = Codex.prompt(session, "first prompt")
      assert [%{kind: kind} = event] = Enum.to_list(stream)
      assert kind == context.terminal_kind

      if kind == :error do
        assert event.data.reason == Transcripts.expected_error("provider failure")
      end
    end
  end

  test "Forcola reports a signal and retains a protocol error when present", context do
    assert {:ok, session} = Codex.start_session(binary: context.binary, runner: Forcola)

    write_cli(context.binary, [], ~S(kill -TERM "$$"))
    assert {:ok, stream, _session} = Codex.prompt(session, "first prompt")
    assert [%{kind: :error, data: %{reason: reason}}] = Enum.to_list(stream)
    assert reason == Transcripts.expected_error({:signal, 15})

    write_cli(
      context.binary,
      [~s({"type":"error","message":"401 Unauthorized"})],
      ~S(kill -TERM "$$")
    )

    assert {:ok, stream, _session} = Codex.prompt(session, "first prompt")
    assert [%{kind: :error, data: %{reason: reason}}] = Enum.to_list(stream)
    assert reason == Transcripts.expected_error("401 Unauthorized")
  end

  defp write_cli(binary, lines, termination) do
    output = Enum.map(lines, &["printf '%s\\n' '", &1, "'\n"])
    File.write!(binary, ["#!/bin/sh\n", output, termination, "\n"])
  end

  test "release environment is scrubbed by default and can be inherited", context do
    parent_env = %{
      "RELEASE_ROOT" => context.directory,
      "RELEASE_NODE" => "fixture-node",
      "GEN_AGENT_FIXTURE" => "inherited"
    }

    previous_env = Map.new(parent_env, fn {key, _value} -> {key, System.get_env(key)} end)

    on_exit(fn ->
      Enum.each(previous_env, fn
        {key, nil} -> System.delete_env(key)
        {key, value} -> System.put_env(key, value)
      end)
    end)

    System.put_env(parent_env)

    scrubbed = start_agent(context, env: %{~c"GEN_AGENT_FIXTURE" => false})
    assert {:ok, _response} = GenAgent.ask(scrubbed, "first prompt")
    assert File.read!(Path.join(context.directory, "fresh.env")) == "unset\n"
    assert File.read!(Path.join(context.directory, "fresh.release_env")) == "unset\n"

    inherited = start_agent(context, release_env: :inherit)
    assert {:ok, _response} = GenAgent.ask(inherited, "first prompt")
    assert File.read!(Path.join(context.directory, "fresh.env")) == "inherited\n"
    assert File.read!(Path.join(context.directory, "fresh.release_env")) == "fixture-node\n"
    assert System.get_env("RELEASE_NODE") == "fixture-node"
  end

  test "interrupt stops the task and executable with the Forcola runner", context do
    pid_file = Path.join(context.directory, "process.pid")

    File.write!(context.binary, ~S"""
    #!/bin/sh
    cat >/dev/null
    printf '%s' "$$" > "$FIXTURE_PID_FILE"
    printf '%s\n' '{"type":"item.completed","item":{"type":"agent_message","text":"running"}}'
    exec sleep 30
    """)

    name = start_agent(context, runner: Forcola, env: %{"FIXTURE_PID_FILE" => pid_file})
    assert {:ok, ref} = GenAgent.tell(name, "hold")
    assert_receive {:stream_event, :text, task_pid}, 2_000
    task_monitor = Process.monitor(task_pid)
    pid = File.read!(pid_file)
    assert os_alive?(pid)

    assert :ok = GenAgent.interrupt(name)
    assert_receive {:failed, ^ref, :interrupted}
    assert {:error, :interrupted} = GenAgent.poll(name, ref)
    GenAgent.TestDownAssertions.assert_killed_or_gone(task_monitor, task_pid, 1_000)
    assert_os_exited(pid, System.monotonic_time(:millisecond) + 5_000)
  end

  defp os_alive?(pid) do
    {_output, status} = System.cmd("kill", ["-0", pid], stderr_to_stdout: true)
    status == 0
  end

  defp assert_os_exited(pid, deadline) do
    cond do
      not os_alive?(pid) ->
        :ok

      System.monotonic_time(:millisecond) >= deadline ->
        flunk("fixture process still alive: #{pid}")

      true ->
        Process.sleep(20)
        assert_os_exited(pid, deadline)
    end
  end

  test "a quiet CLI turn reports the configured idle timeout", context do
    name = start_agent(context, idle_timeout_ms: 200, timeout: 5_000)

    reason = Transcripts.expected_error({:idle_timeout, 200})
    assert {:error, ^reason} = GenAgent.ask(name, "hold")
    assert_receive {:failed, _ref, ^reason}
  end

  test "the whole-turn deadline is distinct from the idle timeout", context do
    name = start_agent(context, idle_timeout_ms: nil, timeout: 200)

    reason = Transcripts.expected_error({:timeout, 200})
    assert {:error, ^reason} = GenAgent.ask(name, "hold")
    assert_receive {:failed, _ref, ^reason}
  end

  test "a completed turn keeps its buffered terminal event after slow consumption", context do
    exec_fn = fn prompt, session ->
      stream =
        prompt
        |> CodexWrapper.Exec.new()
        |> CodexWrapper.Exec.stream(session.config)
        |> Stream.transform(false, fn event, paused? ->
          unless paused?, do: Process.sleep(350)
          {[event], true}
        end)

      {:ok, stream}
    end

    name = start_agent(context, timeout: 200, idle_timeout_ms: nil, exec_fn: exec_fn)

    assert {:ok, response} = GenAgent.ask(name, "first prompt")
    assert response.session_id == Transcripts.thread_id("resume-initial")
  end

  test "an oversized CLI JSONL event fails the turn instead of losing its text", context do
    output_path = Path.join(context.directory, "oversized.jsonl")

    oversized =
      Jason.encode!(%{
        "type" => "item.completed",
        "item" => %{"type" => "agent_message", "text" => String.duplicate("x", 1_048_600)}
      })

    File.write!(output_path, oversized <> "\n" <> ~s({"type":"turn.completed"}) <> "\n")
    File.write!(context.binary, "#!/bin/sh\ncat \"$GEN_AGENT_OUTPUT\"\n")

    name = start_agent(context, env: [{"GEN_AGENT_OUTPUT", output_path}])

    reason = Transcripts.expected_error({:line_too_long, 1_048_576})
    assert {:error, ^reason} = GenAgent.ask(name, "oversized")
    assert_receive {:failed, _ref, ^reason}
  end

  for recording <- Transcripts.names() do
    @tag recording: recording
    test "replays #{recording} through the wrapper and Port runner", context do
      recording = context.recording
      Transcripts.load(recording)
      name = start_agent(context)

      if recording == "failure" do
        assert Transcripts.manifest()["scenarios"][recording]["exit_status"] != 0
        reason = Transcripts.expected_error(Transcripts.failure())
        assert {:error, ^reason} = GenAgent.ask(name, "replay:#{recording}")
        assert GenAgent.status(name).agent_state.errors == [reason]
        assert_receive {:stream_event, :session, _}
        assert_receive {:stream_event, :tool_result, _}
        assert_receive {:stream_event, :error, _}
        refute_receive {:stream_event, _, _}
      else
        assert {:ok, response} = GenAgent.ask(name, "replay:#{recording}")
        Transcripts.assert_events(response.events, recording)
        assert response.text == Transcripts.text(recording)
      end
    end

    @tag recording: recording
    test "fixture preserves #{recording} stdout and exit status", context do
      recording = context.recording
      {stdout, status} = System.cmd(context.binary, ["exec", "replay:#{recording}"])
      assert stdout == File.read!(Path.join(Transcripts.directory(), "#{recording}.jsonl"))
      assert status == Transcripts.manifest()["scenarios"][recording]["exit_status"]
    end
  end

  defp args(directory, mode) do
    directory
    |> Path.join("#{mode}.args")
    |> File.read!()
    |> String.split("\n", trim: true)
  end
end
