defmodule GenAgent.Backends.ClaudeDuplexTest do
  # Drives `mode: :duplex` through GenAgent against a real
  # `ClaudeWrapper.DuplexSession` running a scripted fake CLI
  # (test/fixtures/claude_duplex_cli.sh).
  use ExUnit.Case, async: false

  alias ClaudeWrapper.DuplexSession
  alias GenAgent.Backends.Claude

  @moduletag capture_log: true

  @session "duplex-fixture-session"

  defmodule Agent do
    use GenAgent

    @impl true
    def init_agent(opts) do
      {observer, backend_opts} = Keyword.pop!(opts, :observer)
      {:ok, backend_opts, %{observer: observer}}
    end

    @impl true
    def handle_stream_event(event, state) do
      send(state.observer, {:stream_event, event.kind, event.data})
      state
    end

    @impl true
    def handle_response(_ref, _response, state), do: {:noreply, state}
  end

  setup do
    dir = Path.join(System.tmp_dir!(), "gen-agent-duplex-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    binary = Path.join(dir, "claude-duplex-fixture")
    File.cp!(Path.expand("../../fixtures/claude_duplex_cli.sh", __DIR__), binary)
    File.chmod!(binary, 0o755)

    on_exit(fn ->
      Enum.each(live_cli_pids(dir), &System.cmd("kill", ["-9", &1]))
      File.rm_rf!(dir)
    end)

    %{dir: dir, binary: binary}
  end

  defp start_agent(context, opts \\ []) do
    name = "claude-duplex-#{System.unique_integer([:positive])}"
    test = self()

    start_fn = fn start_opts ->
      result = DuplexSession.start_link(start_opts)
      with {:ok, pid} <- result, do: send(test, {:duplex_started, pid, start_opts})
      result
    end

    agent_opts =
      [
        name: name,
        backend: Claude,
        observer: test,
        mode: :duplex,
        binary: context.binary,
        env: [{"GEN_AGENT_DUPLEX_DIR", context.dir}],
        duplex_start_fn: start_fn
      ]
      |> Keyword.merge(opts)

    {:ok, _pid} = GenAgent.start_agent(Agent, agent_opts)

    on_exit(fn ->
      if GenAgent.whereis(name), do: GenAgent.stop(name)
    end)

    name
  end

  # Every fake CLI started in this test, oldest first, as OS pid strings.
  defp cli_pids(dir) do
    case File.read(Path.join(dir, "pids")) do
      {:ok, contents} -> String.split(contents, "\n", trim: true)
      {:error, :enoent} -> []
    end
  end

  defp live_cli_pids(dir) do
    Enum.filter(cli_pids(dir), fn pid ->
      {_output, status} = System.cmd("kill", ["-0", pid], stderr_to_stdout: true)
      status == 0
    end)
  end

  defp argv(dir, os_pid), do: dir |> Path.join("argv.#{os_pid}") |> File.read!() |> lines()
  defp lines(contents), do: String.split(contents, "\n", trim: true)

  defp flag_value(argv, flag) do
    argv |> Enum.drop_while(&(&1 != flag)) |> Enum.at(1)
  end

  defp holder(name) do
    {_state, data} = :sys.get_state(GenAgent.whereis(name))
    data.backend_session.duplex
  end

  defp eventually(fun, timeout \\ 5_000) do
    deadline = System.monotonic_time(:millisecond) + timeout
    do_eventually(fun, deadline)
  end

  defp do_eventually(fun, deadline) do
    cond do
      fun.() ->
        true

      System.monotonic_time(:millisecond) > deadline ->
        flunk("condition not met in time")

      true ->
        Process.sleep(25)
        do_eventually(fun, deadline)
    end
  end

  describe "turns" do
    test "reuse one CLI process and its conversation", context do
      name = start_agent(context)

      assert {:ok, first} = GenAgent.ask(name, "hello")
      assert_receive {:duplex_started, pid, start_opts}
      assert [os_pid] = cli_pids(context.dir)
      assert first.text =~ "pid=#{os_pid} turn=1"
      assert first.session_id == @session
      assert_received {:stream_event, :session, %{session_id: @session}}

      assert {:ok, second} = GenAgent.ask(name, "again")
      assert second.text =~ "pid=#{os_pid} turn=2"
      assert second.session_id == @session
      refute_received {:duplex_started, _pid, _opts}
      assert Process.alive?(pid)

      argv = argv(context.dir, os_pid)
      assert flag_value(argv, "--input-format") == "stream-json"
      refute "--resume" in argv

      assert start_opts[:cancel_on_caller_exit]
      assert start_opts[:adapter_opts][:max_line_bytes] == 64 * 1024 * 1024
      assert start_opts[:owner] == holder(name)
    end

    test "a turn deadline fails the turn and the next turn waits for it to settle",
         context do
      name = start_agent(context, timeout: 300)

      assert {:error, %{kind: :timeout}} = GenAgent.ask(name, "be slow")
      assert {:ok, reply} = GenAgent.ask(name, "hello")
      assert reply.text =~ "turn=2"
      assert [_os_pid] = cli_pids(context.dir)
    end

    test "a process that fails to start fails the turn", context do
      name = start_agent(context, duplex_start_fn: fn _opts -> {:error, :boom} end)

      assert {:error, %{kind: :duplex_start_failed} = error} = GenAgent.ask(name, "hello")
      refute inspect(error) =~ "boom"
    end
  end

  describe "interrupt" do
    test "an interrupted first turn keeps its process for the next turn", context do
      name = start_agent(context)

      task = Task.async(fn -> GenAgent.ask(name, "be slow") end)
      assert_receive {:stream_event, :text, %{text: "waiting"}}, 5_000
      assert_receive {:duplex_started, pid, _opts}

      GenAgent.interrupt(name)
      assert {:error, :interrupted} = Task.await(task)

      # Sent while the interrupted turn is still waiting for its result, which
      # must not be taken as this turn's.
      assert {:ok, reply} = GenAgent.ask(name, "hello")
      assert [os_pid] = live_cli_pids(context.dir)
      assert reply.text =~ "pid=#{os_pid} turn=2"
      refute reply.text =~ "interrupted"
      assert reply.session_id == @session

      refute_received {:duplex_started, _pid, _opts}
      assert Process.alive?(pid)
      assert cli_pids(context.dir) == [os_pid]

      assert :ok = GenAgent.reset_session(name)
      refute Process.alive?(pid)
      eventually(fn -> live_cli_pids(context.dir) == [] end)

      # The next turn starts a fresh conversation, without --resume.
      assert {:ok, _reply} = GenAgent.ask(name, "hello")
      assert_receive {:duplex_started, _pid, _opts}
      assert [_old, new_os_pid] = cli_pids(context.dir)
      refute "--resume" in argv(context.dir, new_os_pid)
    end
  end

  describe "reset" do
    test "drops a resumed conversation from the next process's options", context do
      name = start_agent(context, resume: "old-id")

      assert {:ok, first} = GenAgent.ask(name, "hello")
      assert first.session_id == "old-id"
      assert [first_os_pid] = cli_pids(context.dir)
      assert flag_value(argv(context.dir, first_os_pid), "--resume") == "old-id"

      assert :ok = GenAgent.reset_session(name)

      assert {:ok, second} = GenAgent.ask(name, "hello")
      assert second.session_id == @session
      assert [_first, second_os_pid] = cli_pids(context.dir)
      refute "--resume" in argv(context.dir, second_os_pid)
    end
  end

  describe "earlier turns' frames" do
    # Stands in for ClaudeWrapper.DuplexSession, answering the calls the
    # backend makes. On send_async it sends the caller `stale` frames (an
    # earlier turn's, which the session broadcast before this send), then
    # replies. Like the real session, which sees the CLI's output for the
    # prompt only after a round trip, it sends the `fresh` frames and then the
    # turn's {:duplex_turn, ref, {:ok, result}} reply a little later.
    defmodule ScriptedSession do
      use GenServer

      def init(script), do: {:ok, script}

      def handle_call({:subscribe, _pid}, _from, script), do: {:reply, :ok, script}
      def handle_call({:unsubscribe, _pid}, _from, script), do: {:reply, :ok, script}
      def handle_call({:cancel, _ref}, _from, script), do: {:reply, :ok, script}

      def handle_call({:send_async, _prompt, caller, _timeout}, from, script) do
        ref = make_ref()
        Enum.each(script.stale, &send(caller, {:claude, &1}))
        GenServer.reply(from, {:ok, ref})
        Process.send_after(self(), {:cli_output, caller, ref}, 50)
        {:noreply, script}
      end

      def handle_info({:cli_output, caller, ref}, script) do
        Enum.each(script.fresh, &send(caller, {:claude, &1}))
        send(caller, {:duplex_turn, ref, {:ok, script.reply}})
        {:noreply, script}
      end
    end

    defp scripted(context, script) do
      start_fn = fn _opts -> GenServer.start_link(ScriptedSession, script) end
      start_agent(context, duplex_start_fn: start_fn)
    end

    defp result(text, session_id),
      do: %ClaudeWrapper.Result{result: text, session_id: session_id}

    test "a result already in the mailbox when the send succeeds is not this turn's",
         context do
      # The interrupted turn settled after subscribe but before the first
      # send_async, which therefore succeeded without a :turn_in_flight retry.
      name =
        scripted(context, %{
          stale: [
            {:system_init, "fresh-session"},
            {:assistant, %{"type" => "assistant", "message" => %{"content" => []}}},
            {:result, result("stale", "fresh-session")}
          ],
          fresh: [
            {:system_init, "fresh-session"},
            {:result, result("fresh", "fresh-session")}
          ],
          reply: result("fresh", "fresh-session")
        })

      assert {:ok, reply} = GenAgent.ask(name, "hello")
      assert reply.text == "fresh"
      assert reply.session_id == "fresh-session"
    end

    test "the turn's reply completes the turn when its result frame is missing", context do
      name =
        scripted(context, %{
          stale: [],
          fresh: [],
          reply: result("from-reply", "reply-session")
        })

      assert {:ok, reply} = GenAgent.ask(name, "hello")
      assert reply.text == "from-reply"
      assert reply.session_id == "reply-session"
    end
  end

  describe "process exit" do
    test "a killed process is restarted with --resume on the next turn", context do
      name = start_agent(context)

      assert {:ok, _first} = GenAgent.ask(name, "hello")
      assert_receive {:duplex_started, pid, _opts}
      ref = Process.monitor(pid)
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^ref, :process, ^pid, :killed}

      assert {:ok, second} = GenAgent.ask(name, "hello")
      assert_receive {:duplex_started, new_pid, _opts}
      assert new_pid != pid
      assert second.text =~ "turn=1"
      assert second.session_id == @session

      assert [_old, new_os_pid] = cli_pids(context.dir)
      assert flag_value(argv(context.dir, new_os_pid), "--resume") == @session
      eventually(fn -> live_cli_pids(context.dir) == [new_os_pid] end)
    end

    test "a CLI exit mid-turn fails the turn and the next turn resumes", context do
      name = start_agent(context)

      assert {:error, %{kind: :duplex_closed} = error} = GenAgent.ask(name, "die")
      assert error.message == "the Claude duplex process exited"

      assert {:ok, reply} = GenAgent.ask(name, "hello")
      assert reply.session_id == @session
      assert [_old, new_os_pid] = cli_pids(context.dir)
      assert flag_value(argv(context.dir, new_os_pid), "--resume") == @session
    end
  end

  describe "lifecycle" do
    test "stopping the agent closes the process", context do
      name = start_agent(context)

      assert {:ok, _reply} = GenAgent.ask(name, "hello")
      assert_receive {:duplex_started, pid, _opts}
      holder = holder(name)

      :ok = GenAgent.stop(name)
      refute Process.alive?(holder)
      refute Process.alive?(pid)
      eventually(fn -> live_cli_pids(context.dir) == [] end)
    end

    test "killing the agent closes the process", context do
      name = start_agent(context)

      assert {:ok, _reply} = GenAgent.ask(name, "hello")
      assert_receive {:duplex_started, pid, _opts}
      ref = Process.monitor(pid)

      Process.exit(GenAgent.whereis(name), :kill)
      assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 5_000
      eventually(fn -> live_cli_pids(context.dir) == [] end)
    end
  end

  describe "options" do
    defp stream(_prompt, _opts), do: []

    test "check_options/1 rejects what duplex mode cannot honor" do
      start_fn = fn _opts -> {:error, :unused} end

      cases = [
        {[mode: :duplex, runner_options: [kill_grace_ms: 1]],
         {:error, {:conflicting_options, [:mode, :runner_options]}}},
        {[mode: :duplex, stream_fn: &stream/2],
         {:error, {:conflicting_options, [:mode, :stream_fn]}}},
        {[mode: :duplex, idle_timeout_ms: 5],
         {:error, {:conflicting_options, [:mode, :idle_timeout_ms]}}},
        {[duplex_start_fn: start_fn],
         {:error, {:conflicting_options, [:mode, :duplex_start_fn]}}},
        {[mode: :per_turn, duplex_start_fn: start_fn],
         {:error, {:conflicting_options, [:mode, :duplex_start_fn]}}},
        {[mode: :duplex, duplex_start_fn: &stream/2],
         {:error, {:invalid_option, :duplex_start_fn, &stream/2}}},
        {[mode: :bogus], {:error, {:invalid_option, :mode, :bogus}}},
        {[mode: :duplex, runner_options: [], timeout: 1_000, duplex_start_fn: start_fn], :ok},
        {[mode: :duplex, stream_fn: nil], {:error, {:invalid_option, :stream_fn, nil}}},
        {[mode: nil], :ok}
      ]

      for {opts, expected} <- cases do
        assert Claude.check_options(opts) == expected, inspect(opts)

        case Claude.start_session(opts) do
          {:ok, session} -> Claude.terminate_session(session)
          error -> assert error == expected, inspect(opts)
        end
      end
    end

    test "the schema describes mode and the duplex seam" do
      schema = Claude.options_schema()

      assert %{type: :atom, values: [:per_turn, :duplex], nullable: true, internal: false} =
               schema[:mode]

      assert %{type: :any, nullable: false, internal: true} = schema[:duplex_start_fn]
    end

    test "start_session/1 starts a holder only in duplex mode" do
      assert {:ok, %Claude{mode: :per_turn, duplex: nil}} = Claude.start_session([])

      assert {:ok, %Claude{mode: :duplex, duplex: holder} = session} =
               Claude.start_session(mode: :duplex)

      assert Process.alive?(holder)
      refute Keyword.has_key?(session.opts, :mode)
      assert :ok = Claude.terminate_session(session)
      refute Process.alive?(holder)
      assert :ok = Claude.terminate_session(session)
    end
  end
end
