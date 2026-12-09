defmodule GenAgent.Backends.ClaudeExecutableConformanceTest do
  use GenAgent.Test.BackendConformance, async: false, lifecycle: true

  alias GenAgent.Test.BackendConformance.Agent

  import GenAgent.TestDownAssertions

  @moduletag capture_log: true

  defp conformance_setup(context) do
    %{
      backend: GenAgent.Backends.Claude,
      agent_opts: [binary: context.binary, working_dir: context.directory],
      first_prompt: "first prompt",
      second_prompt: "follow-up prompt",
      error_prompt: "fail",
      hold_prompt: "hold",
      assert_error: fn reason ->
        assert match?(
                 %{provider: :claude, subtype: "error_max_turns"},
                 GenAgent.ClaudeErrors.raw(reason)
               )
      end,
      assert_threaded: fn first, _second ->
        assert flag_value(args(context.directory, :resume), "--resume") == first.session_id
      end
    }
  end

  setup do
    previous_runner = Application.get_env(:claude_wrapper, :runner)
    Application.put_env(:claude_wrapper, :runner, ClaudeWrapper.Runner.Port)

    directory =
      Path.join(System.tmp_dir!(), "gen-agent-claude-cli-#{System.unique_integer([:positive])}")

    File.mkdir_p!(directory)
    binary = Path.join(directory, "claude-fixture")
    File.cp!(Path.expand("../../fixtures/claude_cli.sh", __DIR__), binary)
    File.chmod!(binary, 0o755)

    on_exit(fn ->
      if previous_runner do
        Application.put_env(:claude_wrapper, :runner, previous_runner)
      else
        Application.delete_env(:claude_wrapper, :runner)
      end

      File.rm_rf!(directory)
    end)

    %{binary: binary, directory: directory}
  end

  defp start_agent(context, opts \\ []) do
    name = "claude-executable-#{System.unique_integer([:positive])}"

    agent_opts =
      [
        name: name,
        backend: GenAgent.Backends.Claude,
        observer: self(),
        binary: context.binary,
        working_dir: context.directory
      ] ++ opts

    assert {:ok, _pid} = GenAgent.start_agent(Agent, agent_opts)

    on_exit(fn ->
      if GenAgent.whereis(name), do: GenAgent.stop(name)
    end)

    name
  end

  test "a missing resume target fails the turn and the next turn starts fresh", context do
    id = "0b5e6b3c-1111-4222-8333-444455556666"

    File.cp!(
      Path.expand("../../fixtures/claude/2.1.340/missing-resume.jsonl", __DIR__),
      Path.join(context.directory, "missing-resume.jsonl")
    )

    name = start_agent(context, resume: id)

    assert {:error, reason} = GenAgent.ask(name, "failed prompt")

    if Code.ensure_loaded?(GenAgent.Backend.Error) do
      assert %{kind: :session_not_found, retryable?: false, raw: %{session_id: ^id}} = reason
    else
      assert reason == {:session_not_found, id}
    end

    assert flag_value(args(context.directory, :resume), "--resume") == id
    refute File.exists?(Path.join(context.directory, "fresh.args"))

    if System.get_env("GEN_AGENT_HEX") != "1" do
      assert {:ok, %{session_id: "fixture-session"}} = GenAgent.ask(name, "next prompt")
      assert stdin(context.directory, :fresh) == "next prompt"
    end
  end

  test "a later turn detects a missing session learned from a successful turn", context do
    id = "0b5e6b3c-1111-4222-8333-444455556666"

    File.cp!(
      Path.expand("../../fixtures/claude/2.1.340/missing-resume.jsonl", __DIR__),
      Path.join(context.directory, "missing-resume.jsonl")
    )

    name = start_agent(context, env: [{"GEN_AGENT_FRESH_SESSION_ID", id}])
    assert {:ok, %{session_id: ^id}} = GenAgent.ask(name, "first prompt")
    assert {:error, reason} = GenAgent.ask(name, "follow-up prompt")
    assert flag_value(args(context.directory, :resume), "--resume") == id

    if Code.ensure_loaded?(GenAgent.Backend.Error) do
      assert %{kind: :session_not_found, retryable?: false, raw: %{session_id: ^id}} = reason
    else
      assert reason == {:session_not_found, id}
    end

    if System.get_env("GEN_AGENT_HEX") != "1" do
      assert {:ok, _response} = GenAgent.ask(name, "fresh prompt")
      assert stdin(context.directory, :fresh) == "fresh prompt"
    end
  end

  test "real wrapper and Port runner preserve arguments, events, and native identity on resume",
       context do
    assert ClaudeWrapper.Runner.impl() == ClaudeWrapper.Runner.Port

    name =
      start_agent(context,
        model: "fixture-model",
        system_prompt: "fixture system",
        max_turns: 2,
        permission_mode: :plan,
        env: [{"GEN_AGENT_FIXTURE", "configured"}]
      )

    assert {:ok, first} = GenAgent.ask(name, "first prompt")
    assert first.text == "fixture-reply"
    assert first.session_id == "fixture-session"
    assert first.usage == %{input_tokens: 3, output_tokens: 2, cost_usd: 0.001}

    assert Enum.map(first.events, & &1.kind) ==
             [:session, :text, :text, :tool_use, :tool_result, :usage, :result]

    assert Enum.at(first.events, 3).data["id"] == "call-1"
    assert Enum.at(first.events, 4).data["tool_use_id"] == "call-1"

    fresh_args = args(context.directory, :fresh)
    assert "--print" in fresh_args
    assert "--output-format" in fresh_args
    assert "stream-json" in fresh_args
    assert "--include-partial-messages" in fresh_args
    refute "first prompt" in fresh_args
    assert stdin(context.directory, :fresh) == "first prompt"
    refute "--resume" in fresh_args
    assert "fixture-model" in fresh_args
    assert "fixture system" in fresh_args
    assert "2" in fresh_args
    assert "plan" in fresh_args

    assert context.directory |> Path.basename() ==
             context.directory
             |> Path.join("fresh.cwd")
             |> File.read!()
             |> String.trim()
             |> Path.basename()

    assert File.read!(Path.join(context.directory, "fresh.env")) == "configured\n"

    assert {:ok, second} = GenAgent.ask(name, "follow-up prompt")
    assert second.session_id == "fixture-session"
    resume_args = args(context.directory, :resume)
    refute "follow-up prompt" in resume_args
    assert stdin(context.directory, :resume) == "follow-up prompt"

    assert Enum.chunk_every(resume_args, 2, 1, :discard)
           |> Enum.member?(["--resume", "fixture-session"])

    assert File.read!(Path.join(context.directory, "resume.env")) == "configured\n"
  end

  test "real wrapper executes a CLI path containing spaces", context do
    spaced_dir = Path.join(context.directory, "with space")
    File.mkdir_p!(spaced_dir)
    spaced_binary = Path.join(spaced_dir, "claude fixture")
    File.cp!(context.binary, spaced_binary)
    File.chmod!(spaced_binary, 0o755)

    name = start_agent(%{context | binary: spaced_binary})

    assert {:ok, response} = GenAgent.ask(name, "first prompt")
    assert response.text == "fixture-reply"
    assert response.session_id == "fixture-session"
    assert stdin(spaced_dir, :fresh) == "first prompt"
  end

  test "typed CLI failure and truncated stream reach GenAgent as errors", context do
    name = start_agent(context)

    assert {:error, reason} = GenAgent.ask(name, "fail")

    assert %{provider: :claude, subtype: "error_max_turns", session_id: "fixture-session"} =
             GenAgent.ClaudeErrors.raw(reason)

    assert {:error, reason} = GenAgent.ask(name, "truncated")
    assert GenAgent.ClaudeErrors.raw(reason) == "stream_truncated"
    assert length(GenAgent.status(name).agent_state.errors) == 2
  end

  test "session-id applies to the first turn and resume replaces it later", context do
    session_id = "11111111-1111-4111-8111-111111111111"
    name = start_agent(context, session_id: session_id)

    assert {:ok, _} = GenAgent.ask(name, "first prompt")
    fresh_args = args(context.directory, :fresh)
    assert flag_value(fresh_args, "--session-id") == session_id
    refute "--resume" in fresh_args

    assert {:ok, _} = GenAgent.ask(name, "second prompt")
    resume_args = args(context.directory, :resume)
    assert flag_value(resume_args, "--resume") == "fixture-session"
    refute "--session-id" in resume_args
  end

  test "continue applies to the first turn and resume replaces it later", context do
    name = start_agent(context, continue_session: true)

    assert {:ok, _} = GenAgent.ask(name, "first prompt")
    assert "--continue" in args(context.directory, :fresh)

    assert {:ok, _} = GenAgent.ask(name, "second prompt")
    resume_args = args(context.directory, :resume)
    assert flag_value(resume_args, "--resume") == "fixture-session"
    refute "--continue" in resume_args
  end

  test "disabled session persistence is rejected before invoking the CLI", context do
    assert {:error, {:backend_start_failed, {:unsupported_option, :no_session_persistence}}} =
             GenAgent.start_agent(Agent,
               name: "claude-no-persistence-#{System.unique_integer([:positive])}",
               backend: GenAgent.Backends.Claude,
               observer: self(),
               binary: context.binary,
               working_dir: context.directory,
               no_session_persistence: true
             )

    refute File.exists?(Path.join(context.directory, "fresh.args"))
    refute File.exists?(Path.join(context.directory, "resume.args"))
  end

  test "named recordings preserve bytes and recorded exit status", context do
    directory = Path.expand("../../fixtures/claude/2.1.284", __DIR__)
    manifest = directory |> Path.join("manifest.json") |> File.read!() |> Jason.decode!()

    for {scenario, metadata} <- manifest["scenarios"] do
      assert {output, status} =
               System.cmd(context.binary, metadata["argv"],
                 env: [
                   {"GEN_AGENT_RECORDING_DIR", directory},
                   {"GEN_AGENT_RECORDING", scenario},
                   {"GEN_AGENT_RECORDING_EXIT_STATUS", to_string(metadata["exit_status"])}
                 ]
               )

      assert output == File.read!(Path.join(directory, scenario <> ".jsonl"))
      assert status == metadata["exit_status"]

      name =
        start_agent(context,
          env: [
            {"GEN_AGENT_RECORDING_DIR", directory},
            {"GEN_AGENT_RECORDING", scenario},
            {"GEN_AGENT_RECORDING_EXIT_STATUS", to_string(metadata["exit_status"])}
          ]
        )

      recorded_result =
        output
        |> String.split("\n", trim: true)
        |> Enum.map(&Jason.decode!/1)
        |> Enum.find(&(&1["type"] == "result"))

      if metadata["exit_status"] == 0 do
        assert {:ok, response} = GenAgent.ask(name, "replay")
        assert response.session_id == recorded_result["session_id"]
        assert response.text == recorded_result["result"]
      else
        assert {:error, reason} = GenAgent.ask(name, "replay")

        assert %{
                 message: message,
                 errors: errors,
                 subtype: "error_max_turns",
                 session_id: session_id
               } = GenAgent.ClaudeErrors.raw(reason)

        assert errors == recorded_result["errors"]
        assert message == Enum.join(recorded_result["errors"], "; ")
        assert message == "Reached maximum number of turns (1)"
        assert session_id == recorded_result["session_id"]
      end
    end
  end

  test "a tool result line over the wrapper's 1 MiB default completes the turn", context do
    name = start_agent(context)

    assert {:ok, response} = GenAgent.ask(name, "long-line")
    assert response.text == "long-reply"
  end

  test "max_line_bytes bounds a line", context do
    name = start_agent(context, max_line_bytes: 1_048_576)

    assert {:error, reason} = GenAgent.ask(name, "long-line")
    assert GenAgent.ClaudeErrors.raw(reason) == "line_limit"
  end

  test "per-agent runner options keep the adapter's line bound", context do
    name =
      start_agent(context,
        runner: ClaudeWrapper.Runner.Forcola,
        runner_options: [kill_grace_ms: 100],
        # Retain the 2 MiB event so a dropped line would show.
        max_event_bytes_per_turn: 8 * 1_048_576
      )

    assert {:ok, response} = GenAgent.ask(name, "long-line")
    assert response.text == "long-reply"
    assert Enum.any?(response.events, &(&1.kind == :tool_result))
  end

  test "a line dropped on the runner options path fails the turn", context do
    name =
      start_agent(context,
        runner: ClaudeWrapper.Runner.Forcola,
        runner_options: [kill_grace_ms: 100],
        max_line_bytes: 1_048_576
      )

    assert {:error, reason} = GenAgent.ask(name, "long-line")
    assert GenAgent.ClaudeErrors.raw(reason) == "lines_dropped"
  end

  test "the stdin prompt keeps its trailing newline", context do
    name = start_agent(context)

    assert {:ok, _} = GenAgent.ask(name, "first prompt\n")
    assert stdin(context.directory, :fresh) == "first prompt\n"
  end

  test "prompt_input: :argv sends the prompt after the separator", context do
    name = start_agent(context, prompt_input: :argv)

    assert {:error, reason} = GenAgent.ask(name, "fail")
    assert %{subtype: "error_max_turns"} = GenAgent.ClaudeErrors.raw(reason)
    assert ["--", "fail"] == Enum.take(args(context.directory, :fresh), -2)
    assert stdin(context.directory, :fresh) == ""
  end

  test "map env with atom names, nil options and extra args reach the CLI", context do
    name =
      start_agent(context,
        env: %{GEN_AGENT_FIXTURE: "mapped"},
        allowed_tools: nil,
        json_schema: nil,
        release_env: nil,
        extra_args: ["--fixture-flag"]
      )

    assert {:ok, _} = GenAgent.ask(name, "first prompt")
    assert File.read!(Path.join(context.directory, "fresh.env")) == "mapped\n"
    assert "--fixture-flag" in args(context.directory, :fresh)
  end

  for action <- [:interrupt, :watchdog, :stop] do
    @tag action: action
    test "#{action} exits the fixture and child with the Forcola runner", context do
      pid_file = Path.join(context.directory, "process.pids")

      on_exit(fn ->
        if File.exists?(pid_file) do
          for pid <- read_pids(pid_file), os_alive?(pid) do
            System.cmd("kill", ["-KILL", pid], stderr_to_stdout: true)
          end
        end
      end)

      watchdog_ms = if context.action == :watchdog, do: 2_000, else: 10_000
      # Selected per agent; the application env still names the Port runner.
      runner = ClaudeWrapper.Runner.Forcola
      name = start_agent(context, watchdog_ms: watchdog_ms, runner: runner)
      assert {:ok, ref} = GenAgent.tell(name, "process-tree")
      assert_receive {:stream_event, :text, task_pid}, 1_000
      task_monitor = Process.monitor(task_pid)
      pids = read_pids(pid_file)
      assert length(pids) == 2
      assert Enum.all?(pids, &os_alive?/1)

      case context.action do
        :interrupt ->
          assert :ok = GenAgent.interrupt(name)
          assert_receive {:failed, ^ref, :interrupted}, 1_000
          assert {:error, :interrupted} = GenAgent.poll(name, ref)

        :watchdog ->
          assert_receive {:failed, ^ref, :timeout}, 3_000
          assert {:error, :timeout} = GenAgent.poll(name, ref)

        :stop ->
          assert :ok = GenAgent.stop(name)
      end

      assert_killed_or_gone(task_monitor, task_pid, 1_000)
      assert_os_exited(pids, System.monotonic_time(:millisecond) + 5_000)
    end
  end

  defp read_pids(path), do: path |> File.read!() |> String.split("\n", trim: true)

  defp os_alive?(pid) do
    {_output, status} = System.cmd("kill", ["-0", pid], stderr_to_stdout: true)
    status == 0
  end

  defp assert_os_exited(pids, deadline) do
    alive = Enum.filter(pids, &os_alive?/1)

    cond do
      alive == [] ->
        :ok

      System.monotonic_time(:millisecond) >= deadline ->
        flunk("OS processes still alive: #{inspect(alive)}")

      true ->
        Process.sleep(20)
        assert_os_exited(alive, deadline)
    end
  end

  defp stdin(directory, mode), do: File.read!(Path.join(directory, "#{mode}.stdin"))

  defp args(directory, mode) do
    directory
    |> Path.join("#{mode}.args")
    |> File.read!()
    |> String.split("\n", trim: true)
  end

  defp flag_value(args, flag) do
    args
    |> Enum.chunk_every(2, 1, :discard)
    |> Enum.find_value(fn
      [^flag, value] -> value
      _ -> nil
    end)
  end
end
