defmodule GenAgent.Backends.CodexDuplexTest do
  use ExUnit.Case, async: false

  alias CodexWrapper.DuplexSession
  alias CodexWrapper.DuplexSession.TurnResult
  alias GenAgent.Backends.Codex

  import GenAgent.CodexTranscripts, only: [expected_error: 1]

  @compile {:no_warn_undefined, {GenAgent, :reset_session, 1}}

  @moduletag capture_log: true

  defmodule Agent do
    use GenAgent

    @impl true
    def init_agent(opts) do
      {observer, backend_opts} = Keyword.pop!(opts, :observer)
      {:ok, backend_opts, observer}
    end

    @impl true
    def handle_stream_event(event, observer) do
      send(observer, {:stream_event, event.kind, event.data, self()})
      observer
    end

    @impl true
    def handle_response(_ref, _response, observer), do: {:noreply, observer}
  end

  setup do
    dir = Path.join(System.tmp_dir!(), "codex-duplex-test-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    binary = Path.join(dir, "app-server")
    File.cp!(Path.expand("../../fixtures/codex_duplex.py", __DIR__), binary)
    File.chmod!(binary, 0o755)

    on_exit(fn ->
      for pid <- live_pids(dir), do: System.cmd("kill", ["-9", pid], stderr_to_stdout: true)
      File.rm_rf!(dir)
    end)

    %{dir: dir, binary: binary}
  end

  defp start_agent(context, opts \\ []) do
    name = "codex-duplex-#{System.unique_integer([:positive])}"
    observer = self()

    start_fn = fn opts ->
      result = DuplexSession.start_link(opts)
      with {:ok, pid} <- result, do: send(observer, {:duplex_started, pid, opts})
      result
    end

    opts =
      Keyword.merge(
        [
          name: name,
          backend: Codex,
          observer: observer,
          mode: :duplex,
          binary: context.binary,
          env: [{"GEN_AGENT_DUPLEX_DIR", context.dir}],
          duplex_start_fn: start_fn
        ],
        opts
      )

    assert {:ok, pid} = GenAgent.start_agent(Agent, opts)

    on_exit(fn ->
      if Process.alive?(pid), do: GenAgent.stop(name)
    end)

    name
  end

  defp lines(dir, file) do
    case File.read(Path.join(dir, file)) do
      {:ok, data} -> String.split(data, "\n", trim: true)
      {:error, :enoent} -> []
    end
  end

  defp pids(dir), do: lines(dir, "pids")
  defp requests(dir), do: Enum.map(lines(dir, "requests"), &Jason.decode!/1)

  defp live_pids(dir) do
    Enum.filter(pids(dir), fn pid ->
      match?({_, 0}, System.cmd("kill", ["-0", pid], stderr_to_stdout: true))
    end)
  end

  defp eventually(fun, deadline \\ System.monotonic_time(:millisecond) + 5_000) do
    unless fun.() do
      assert System.monotonic_time(:millisecond) < deadline, "condition did not settle"
      Process.sleep(20)
      eventually(fun, deadline)
    end
  end

  defp holder(name) do
    {_state, data} = :sys.get_state(GenAgent.whereis(name))
    data.backend_session.duplex
  end

  test "reuses one process and thread, maps options, and translates events", context do
    schema = %{"type" => "object"}
    File.write!(Path.join(context.dir, "answer.json"), Jason.encode!(schema))

    name =
      start_agent(context,
        working_dir: context.dir,
        approval_policy: :never,
        model: "fixture-model",
        sandbox: :workspace_write,
        images: ["image.png"],
        output_schema: "answer.json",
        config_overrides: ["model_reasoning_effort=low"],
        enabled_features: ["fixture_enabled"],
        disabled_features: ["fixture_disabled"]
      )

    assert pids(context.dir) == []
    assert {:ok, first} = GenAgent.ask(name, "hello")
    assert_receive {:duplex_started, pid, opts}
    assert opts[:owner] == holder(name)

    assert opts[:extra_args] == [
             "--config=model_reasoning_effort=low",
             "--enable=fixture_enabled",
             "--disable=fixture_disabled"
           ]

    assert [os_pid] = pids(context.dir)
    assert first.text == "working\n\npid=#{os_pid} turn=1"
    assert first.session_id == "thread-#{os_pid}"
    assert first.usage.input_tokens == 10
    assert first.usage.output_tokens == 5
    assert_receive {:stream_event, :session, %{session_id: _}, _}
    response_text = "pid=#{os_pid} turn=1"
    assert_receive {:stream_event, :text, %{text: ^response_text}, _}

    for {id, type, raw_type} <- [
          {"command", "command_execution", "commandExecution"},
          {"file", "file_change", "fileChange"},
          {"mcp", "mcp_tool_call", "mcpToolCall"},
          {"search", "web_search", "webSearch"},
          {"collab", "collab_tool_call", "collabAgentToolCall"}
        ] do
      assert_receive {:stream_event, :tool_use,
                      %{"id" => ^id, "type" => ^type, raw: %{"type" => ^raw_type}}, _}
    end

    assert_receive {:stream_event, :tool_result,
                    %{
                      "id" => "command",
                      "exit_code" => 0,
                      "aggregated_output" => "hi",
                      "duration_ms" => 5,
                      raw: %{"exitCode" => 0, "aggregatedOutput" => "hi"}
                    }, _}

    assert_receive {:stream_event, :tool_result, %{"id" => "file", "type" => "file_change"}, _}
    assert_receive {:stream_event, :tool_result, %{"id" => "mcp", "type" => "mcp_tool_call"}, _}
    assert_receive {:stream_event, :tool_result, %{"id" => "search", "type" => "web_search"}, _}

    assert_receive {:stream_event, :tool_result,
                    %{
                      "id" => "collab",
                      "type" => "collab_tool_call",
                      "receiver_thread_ids" => ["other"]
                    }, _}

    for {id, type} <- [
          {"reasoning", "reasoning"},
          {"todos", "todo_list"},
          {"error-item", "error"}
        ] do
      assert_receive {:stream_event, :tool_result, %{"id" => ^id, "type" => ^type, raw: %{}}, _}
      refute_received {:stream_event, :tool_use, %{"id" => ^id}, _}
    end

    assert {:ok, second} = GenAgent.ask(name, "again")
    assert second.session_id == first.session_id
    assert second.text == "working\n\npid=#{os_pid} turn=2"
    assert second.usage.input_tokens == 10
    assert pids(context.dir) == [os_pid]
    assert Process.alive?(pid)
    refute_received {:duplex_started, _, _}

    assert Enum.any?(requests(context.dir), fn
             %{"method" => "thread/start", "params" => params} ->
               params == %{
                 "model" => "fixture-model",
                 "cwd" => context.dir,
                 "approvalPolicy" => "never",
                 "sandbox" => "workspace-write"
               }

             _ ->
               false
           end)

    assert Enum.any?(requests(context.dir), fn
             %{"method" => "turn/start", "params" => params} ->
               params["outputSchema"] == schema and params["model"] == "fixture-model" and
                 params["approvalPolicy"] == "never" and
                 List.last(params["input"]) ==
                   %{"type" => "localImage", "path" => Path.join(context.dir, "image.png")}

             _ ->
               false
           end)
  end

  test "interrupts the first caller and filters late old-turn notifications", context do
    name = start_agent(context)
    task = Task.async(fn -> GenAgent.ask(name, "wait") end)
    assert_receive {:stream_event, :text, %{text: "waiting"}, _}, 5_000
    assert_received {:duplex_started, pid, _}

    GenAgent.interrupt(name)
    assert {:error, :interrupted} = Task.await(task)
    assert {:ok, reply} = GenAgent.ask(name, "hello", 12_000)
    assert [os_pid] = live_pids(context.dir)
    assert pids(context.dir) == [os_pid]
    assert reply.text == "working\n\npid=#{os_pid} turn=2"
    assert reply.session_id == "thread-#{os_pid}"
    assert Process.alive?(pid)
    refute_received {:duplex_started, _, _}
    refute_received {:stream_event, :text, %{text: "stale answer"}, _}
    assert Enum.any?(requests(context.dir), &(&1["method"] == "turn/interrupt"))
  end

  test "recycles an app-server whose interrupted turn never settles", context do
    name = start_agent(context)
    task = Task.async(fn -> GenAgent.ask(name, "ignore interrupt") end)
    assert_receive {:stream_event, :text, %{text: "waiting"}, _}, 5_000
    assert_received {:duplex_started, old_pid, _}
    assert [old_os_pid] = pids(context.dir)
    old_thread = "thread-#{old_os_pid}"

    GenAgent.interrupt(name)
    assert {:error, :interrupted} = Task.await(task)
    settling_timeout = expected_error({:timeout, :duplex_settling})
    assert {:error, ^settling_timeout} = GenAgent.ask(name, "hello", 15_000)
    refute Process.alive?(old_pid)

    assert {:ok, reply} = GenAgent.ask(name, "resume")
    assert_receive {:duplex_started, new_pid, opts}
    assert old_pid != new_pid
    assert opts[:thread_id] == old_thread
    assert reply.session_id == old_thread
    assert_resume(context.dir, old_thread)
    assert [^old_os_pid, new_os_pid] = pids(context.dir)
    eventually(fn -> live_pids(context.dir) == [new_os_pid] end)
  end

  test "the settle window survives repeated one-second watchdogs", context do
    name = start_agent(context, watchdog_ms: 1_000)
    task = Task.async(fn -> GenAgent.ask(name, "never settle") end)
    assert_receive {:stream_event, :text, %{text: "waiting"}, _}, 5_000
    assert_received {:duplex_started, old_pid, _}
    assert [old_os_pid] = pids(context.dir)
    old_thread = "thread-#{old_os_pid}"

    GenAgent.interrupt(name)
    assert {:error, :interrupted} = Task.await(task)

    for _ <- 1..2 do
      assert {:error, :timeout} = GenAgent.ask(name, "hello")
      assert Process.alive?(old_pid)
    end

    settling_timeout = expected_error({:timeout, :duplex_settling})

    result =
      Enum.reduce_while(1..12, nil, fn _, _ ->
        case GenAgent.ask(name, "resume") do
          {:error, :timeout} -> {:cont, nil}
          {:error, ^settling_timeout} -> {:cont, nil}
          result -> {:halt, result}
        end
      end)

    assert {:ok, %{session_id: ^old_thread}} = result
    assert_receive {:duplex_started, new_pid, opts}
    assert new_pid != old_pid
    refute Process.alive?(old_pid)
    assert opts[:thread_id] == old_thread
    assert_resume(context.dir, old_thread)
    assert [^old_os_pid, new_os_pid] = pids(context.dir)
    eventually(fn -> live_pids(context.dir) == [new_os_pid] end)
  end

  test "does not attribute a stale unscoped error to the replacement turn", context do
    name = start_agent(context)
    task = Task.async(fn -> GenAgent.ask(name, "wait") end)
    assert_receive {:stream_event, :text, %{text: "waiting"}, _}, 5_000

    GenAgent.interrupt(name)
    assert {:error, :interrupted} = Task.await(task)
    scoped_failure = expected_error({:turn_failed, :failed})
    assert {:error, ^scoped_failure} = GenAgent.ask(name, "fail after interrupt")

    fallback = expected_error({:turn_failed, %{"message" => "fixture failure"}})
    assert {:error, ^fallback} = GenAgent.ask(name, "fail")
  end

  test "interrupts while turn/start is awaiting its reply", context do
    name = start_agent(context)
    task = Task.async(fn -> GenAgent.ask(name, "wait for acceptance") end)
    eventually(fn -> Enum.any?(requests(context.dir), &(&1["method"] == "turn/start")) end)

    GenAgent.interrupt(name)
    assert {:error, :interrupted} = Task.await(task)
    assert {:ok, reply} = GenAgent.ask(name, "hello", 12_000)
    assert [os_pid] = live_pids(context.dir)
    assert reply.text == "working\n\npid=#{os_pid} turn=2"
  end

  test "ignores a queued wrapper completion for another turn after acceptance", context do
    name = start_agent(context, response_text: :final_message)
    assert {:ok, first} = GenAgent.ask(name, "hello")
    assert [os_pid] = pids(context.dir)

    task = Task.async(fn -> GenAgent.ask(name, "wait to finish") end)
    assert_receive {:stream_event, :text, %{text: "waiting"}, prompt_task}, 5_000

    send(
      prompt_task,
      {:codex,
       {:turn_completed,
        %TurnResult{thread_id: first.session_id, turn_id: "turn-#{os_pid}-1", status: :failed}}}
    )

    File.write!(Path.join(context.dir, "finish"), "\n")
    assert {:ok, reply} = Task.await(task)
    assert reply.text == "finished"
  end

  test "resumes the checkpointed thread when the wrapper dies between turns", context do
    name = start_agent(context, response_text: :final_message)
    assert {:ok, first} = GenAgent.ask(name, "hello")
    assert_receive {:duplex_started, pid, _}
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}

    assert {:ok, second} = GenAgent.ask(name, "resume")
    assert_receive {:duplex_started, new_pid, opts}
    assert new_pid != pid
    assert opts[:thread_id] == first.session_id
    assert second.session_id == first.session_id
    assert [_old, new] = pids(context.dir)
    assert second.text == "pid=#{new} turn=1"
    assert_resume(context.dir, first.session_id)
    eventually(fn -> live_pids(context.dir) == [new] end)
  end

  test "a missing resume target is classified and cleared before the next ask", context do
    File.write!(Path.join(context.dir, "missing_resume"), "")
    id = "019a0000-0000-7000-8000-000000000000"

    if Code.ensure_loaded?(GenAgent.Backend.Error) do
      name = start_agent(context, resume: id)

      assert {:error, %{kind: :session_not_found, raw: %{session_id: ^id}}} =
               GenAgent.ask(name, "missing")

      assert {:ok, reply} = GenAgent.ask(name, "fresh")
      assert_receive {:duplex_started, _pid, opts}
      assert opts[:thread_id] == nil
      assert [_failed, fresh] = pids(context.dir)
      assert reply.session_id == "thread-#{fresh}"
    else
      assert {:ok, session} =
               Codex.resume_session(id,
                 mode: :duplex,
                 binary: context.binary,
                 env: [{"GEN_AGENT_DUPLEX_DIR", context.dir}]
               )

      try do
        assert {:error, {:session_not_found, ^id}} = Codex.prompt(session, "missing")
      after
        Codex.terminate_session(session)
      end
    end

    assert_resume(context.dir, id)
  end

  test "an unreported usage total keeps the last reported baseline", context do
    name = start_agent(context)
    assert {:ok, first} = GenAgent.ask(name, "hello")
    assert first.usage.input_tokens == 10

    assert {:ok, second} = GenAgent.ask(name, "no usage")
    refute Enum.any?(second.events, &(&1.kind == :usage))
    assert %GenAgent.Event{data: result} = Enum.find(second.events, &(&1.kind == :result))
    refute Map.has_key?(result, :usage_total)

    assert {:ok, third} = GenAgent.ask(name, "again")
    assert third.usage.input_tokens == 20
    assert third.usage.output_tokens == 10
  end

  test "completed message text replaces divergent deltas in all_messages mode", context do
    name = start_agent(context)
    assert {:ok, reply} = GenAgent.ask(name, "rewrite text")
    assert [os_pid] = pids(context.dir)
    completed = "pid=#{os_pid} turn=1"
    assert reply.text == "working\n\n#{completed}"

    assert for(event <- reply.events, event.kind == :text, do: event.data.text) ==
             ["working", completed]
  end

  test "an app-server exit on the first turn emits one sanitized error and resumes", context do
    name = start_agent(context)

    error = expected_error({:duplex_closed, {:exit_status, 23}})
    assert {:error, ^error} = GenAgent.ask(name, "die")
    refute inspect(error) =~ "private app-server stderr"
    assert_receive {:stream_event, :error, _, _}
    refute_received {:stream_event, :error, _, _}

    assert [old] = pids(context.dir)
    assert {:ok, reply} = GenAgent.ask(name, "resume")
    assert reply.session_id == "thread-#{old}"
    assert_resume(context.dir, reply.session_id)
  end

  test "uses a thread-level error received after acceptance as a failure fallback", context do
    name = start_agent(context)

    error = expected_error({:turn_failed, %{"message" => "fixture failure"}})
    assert {:error, ^error} = GenAgent.ask(name, "fail")
  end

  defp assert_resume(dir, id) do
    assert Enum.any?(requests(dir), fn
             %{"method" => "thread/resume", "params" => %{"threadId" => ^id}} -> true
             _ -> false
           end)
  end

  test "reset closes the process and starts a fresh thread on the next ask", context do
    name = start_agent(context)
    assert {:ok, first} = GenAgent.ask(name, "hello")
    assert_receive {:duplex_started, pid, _}

    if function_exported?(GenAgent, :reset_session, 1) do
      assert :ok = GenAgent.reset_session(name)
      refute Process.alive?(pid)
      eventually(fn -> live_pids(context.dir) == [] end)

      assert {:ok, second} = GenAgent.ask(name, "again")
      assert_receive {:duplex_started, _pid, opts}
      assert opts[:thread_id] == nil
      refute second.session_id == first.session_id
    end
  end

  for action <- [:stop, :kill] do
    test "#{action} closes the holder, wrapper, and app-server", context do
      name = start_agent(context)
      assert {:ok, _} = GenAgent.tell(name, "wait")
      assert_receive {:stream_event, :text, %{text: "waiting"}, _}, 5_000
      assert_received {:duplex_started, pid, _}
      holder = holder(name)
      holder_ref = Process.monitor(holder)
      wrapper_ref = Process.monitor(pid)

      case unquote(action) do
        :stop -> assert :ok = GenAgent.stop(name)
        :kill -> Process.exit(GenAgent.whereis(name), :kill)
      end

      assert_receive {:DOWN, ^holder_ref, :process, ^holder, _}, 5_000
      assert_receive {:DOWN, ^wrapper_ref, :process, ^pid, _}, 5_000
      eventually(fn -> live_pids(context.dir) == [] end)
    end
  end

  test "rejects incompatible options and validates the mode and test seam" do
    for {key, value} <- [
          runner: :port,
          timeout: 100,
          idle_timeout_ms: :infinity,
          exec_fn: fn _, _ -> :unused end,
          full_auto: true,
          dangerously_bypass_approvals_and_sandbox: true,
          skip_git_repo_check: true,
          ignore_user_config: true,
          profile: "test",
          cd: ".",
          add_dirs: ["."],
          ephemeral: true,
          search: true,
          verbose: true
        ] do
      opts = [{:mode, :duplex}, {key, value}]
      assert Codex.check_options(opts) == {:error, {:conflicting_options, [:mode, key]}}
      assert Codex.start_session(opts) == {:error, {:conflicting_options, [:mode, key]}}
    end

    assert {:error, {:invalid_option, :mode, :invalid}} = Codex.start_session(mode: :invalid)

    assert {:error, {:invalid_option, :duplex_start_fn, :invalid}} =
             Codex.start_session(mode: :duplex, duplex_start_fn: :invalid)

    assert {:error, {:conflicting_options, [:mode, :duplex_start_fn]}} =
             Codex.start_session(duplex_start_fn: &DuplexSession.start_link/1)
  end
end
