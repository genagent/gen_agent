defmodule GenAgent.Backends.ClaudeDuplexTest do
  # Drives `mode: :duplex` through GenAgent against a real
  # `ClaudeWrapper.DuplexSession` running a scripted fake CLI
  # (test/fixtures/claude_duplex_cli.sh).
  use ExUnit.Case, async: false

  alias ClaudeWrapper.DuplexSession
  alias GenAgent.Backends.Claude
  alias GenAgent.Backends.Claude.Duplex

  @moduletag capture_log: true

  @session "duplex-fixture-session"

  # GenAgent.reset_session/1 is not in every supported core (Hex 0.6.0 lacks it).
  @compile {:no_warn_undefined, {GenAgent, :reset_session, 1}}
  @reset_session? Code.ensure_loaded?(GenAgent) and
                    function_exported?(GenAgent, :reset_session, 1)

  # Neither is GenAgent.deliver/3 (added after 0.14.0).
  @compile {:no_warn_undefined, [{GenAgent, :deliver, 2}, {GenAgent, :deliver, 3}]}
  @deliver? Code.ensure_loaded?(GenAgent) and function_exported?(GenAgent, :deliver, 3)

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

  # Asserts `reason` is a `kind` error and returns its message: a normalized
  # GenAgent.Backend.Error, or under a core without it the raw {kind, message}.
  defp assert_error_kind(reason, kind) do
    if Code.ensure_loaded?(GenAgent.Backend.Error) do
      assert %{kind: ^kind, message: message} = reason
      message
    else
      assert {^kind, message} = reason
      message
    end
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

      assert {:error, reason} = GenAgent.ask(name, "be slow")
      assert_error_kind(reason, :timeout)
      assert {:ok, reply} = GenAgent.ask(name, "hello")
      assert reply.text =~ "turn=2"
      assert [_os_pid] = cli_pids(context.dir)
    end

    test "a process that fails to start fails the turn", context do
      name = start_agent(context, duplex_start_fn: fn _opts -> {:error, :boom} end)

      assert {:error, error} = GenAgent.ask(name, "hello")
      assert_error_kind(error, :duplex_start_failed)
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

      if @reset_session? do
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
  end

  describe "reset" do
    unless @reset_session?, do: @tag(skip: "needs GenAgent.reset_session/1")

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
    # backend makes, and tags frames as a turn-tagged subscription does. On
    # send_async it sends the caller `stale` frames (an earlier turn's, which
    # the session broadcast before this send, tagged with that turn's ref, and
    # frames outside any turn, tagged nil), then replies. Like the real
    # session, which sees the CLI's output for the prompt only after a round
    # trip, it then sends the `late` frames (the earlier turn's, arriving
    # after this turn started), this turn's `fresh` frames and the turn's
    # {:duplex_turn, ref, {:ok, result}} reply a little later.
    #
    # With `queued: true` it instead suspends the caller, replies, sends the
    # rest, and resumes it: the caller then finds this turn's frames already
    # queued behind the send's reply, as after a stall longer than the CLI's
    # round trip.
    defmodule ScriptedSession do
      use GenServer

      def init(script), do: {:ok, Map.put(script, :earlier, make_ref())}

      def handle_call({:subscribe, _pid, :tagged}, _from, script), do: {:reply, :ok, script}
      def handle_call({:subscribe, _pid, :plain}, _from, script), do: {:reply, :ok, script}
      def handle_call({:unsubscribe, _pid}, _from, script), do: {:reply, :ok, script}
      def handle_call({:cancel, _ref}, _from, script), do: {:reply, :ok, script}

      def handle_call({:send_async, _prompt, caller, _timeout}, from, script) do
        ref = make_ref()
        Enum.each(script.stale, &send(caller, {:claude, script.earlier, &1}))
        unsolicited = ClaudeWrapper.Result.from_json(%{"type" => "result", "result" => "IDLE"})
        send(caller, {:claude, nil, {:unsolicited_result, unsolicited}})

        if script[:queued] do
          :erlang.suspend_process(caller)
          GenServer.reply(from, {:ok, ref})
          cli_output(caller, ref, script)
          :erlang.resume_process(caller)
        else
          GenServer.reply(from, {:ok, ref})
          Process.send_after(self(), {:cli_output, caller, ref}, 50)
        end

        {:noreply, script}
      end

      def handle_info({:cli_output, caller, ref}, script) do
        cli_output(caller, ref, script)
        {:noreply, script}
      end

      defp cli_output(caller, ref, script) do
        Enum.each(script[:late] || [], &send(caller, {:claude, script.earlier, &1}))
        Enum.each(script.fresh, &send(caller, {:claude, ref, &1}))
        send(caller, {:claude, nil, text_delta_frame("IDLE")})
        send(caller, {:duplex_turn, ref, {:ok, script.reply}})
      end

      def text_delta_frame(text) do
        {:stream_event,
         %{
           "type" => "stream_event",
           "event" => %{
             "type" => "content_block_delta",
             "index" => 0,
             "delta" => %{"type" => "text_delta", "text" => text}
           }
         }}
      end
    end

    defp scripted(context, script) do
      start_fn = fn _opts -> GenServer.start_link(ScriptedSession, script) end
      start_agent(context, duplex_start_fn: start_fn)
    end

    defp result(text, session_id),
      do: ClaudeWrapper.Result.from_json(result_line(text, session_id))

    defp result_line(text, session_id),
      do: %{"type" => "result", "result" => text, "session_id" => session_id}

    defp assistant(text, call_id) do
      content = [
        %{"type" => "text", "text" => text},
        %{"type" => "tool_use", "id" => call_id, "name" => "Read", "input" => %{}}
      ]

      {:assistant, %{"type" => "assistant", "message" => %{"content" => content}}}
    end

    defp text_delta(text), do: ScriptedSession.text_delta_frame(text)

    defp stale_frames do
      [text_delta("STALE"), assistant("STALE", "stale-call"), {:result, result("STALE", "s")}]
    end

    defp fresh_frames do
      [
        {:system_init, "fresh-session"},
        assistant("FRESH", "fresh-call"),
        {:result, result("FRESH", "fresh-session")}
      ]
    end

    # Every stream event the agent passed to the observer.
    defp observed do
      receive do
        {:stream_event, kind, data} -> [{kind, data} | observed()]
      after
        0 -> []
      end
    end

    test "an earlier turn's frames already in the mailbox are not this turn's", context do
      # The interrupted turn settled after subscribe but before the first
      # send_async, which therefore succeeded without a :turn_in_flight retry.
      name =
        scripted(context, %{
          stale: stale_frames(),
          fresh: fresh_frames(),
          reply: result("FRESH", "fresh-session")
        })

      assert {:ok, reply} = GenAgent.ask(name, "hello")
      assert reply.text == "FRESH"
      assert reply.session_id == "fresh-session"
      refute inspect(reply) =~ "STALE"
      refute inspect(reply) =~ "stale-call"
      assert inspect(reply.events) =~ "fresh-call"

      events = observed()
      refute inspect(events) =~ "STALE"
      refute inspect(events) =~ "stale-call"
      assert inspect(events) =~ "fresh-call"
    end

    test "this turn's frames queued before the turn is read build its response", context do
      name =
        scripted(context, %{
          stale: stale_frames(),
          fresh: fresh_frames(),
          reply: result("FRESH", "fresh-session"),
          queued: true
        })

      assert {:ok, reply} = GenAgent.ask(name, "hello")
      assert reply.text == "FRESH"
      assert reply.session_id == "fresh-session"
      refute inspect(reply) =~ "STALE"
      refute inspect(reply) =~ "IDLE"
      assert inspect(reply.events) =~ "fresh-call"

      events = observed()
      refute inspect(events) =~ "STALE"
      refute inspect(events) =~ "IDLE"
      assert inspect(events) =~ "fresh-call"
      assert Enum.any?(events, &match?({:session, %{session_id: "fresh-session"}}, &1))
    end

    test "an interrupted turn's late frames are not the next turn's", context do
      # The earlier turn's frames arrive after this turn's send was accepted,
      # interleaved before this turn's own, queued or not.
      for queued <- [false, true] do
        name =
          scripted(context, %{
            stale: [],
            late: stale_frames(),
            fresh: fresh_frames(),
            reply: result("FRESH", "fresh-session"),
            queued: queued
          })

        assert {:ok, reply} = GenAgent.ask(name, "hello")
        assert reply.text == "FRESH"
        assert reply.session_id == "fresh-session"
        refute inspect(reply) =~ "STALE"
        refute inspect(reply) =~ "stale-call"
        assert inspect(reply.events) =~ "fresh-call"

        events = observed()
        refute inspect(events) =~ "STALE"
        refute inspect(events) =~ "stale-call"
        assert inspect(events) =~ "fresh-call"

        GenAgent.stop(name)
      end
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

  describe "deliver" do
    defp backend_session(name) do
      {_state, data} = :sys.get_state(GenAgent.whereis(name))
      data.backend_session
    end

    defp injected(dir, os_pid) do
      case File.read(Path.join(dir, "injected.#{os_pid}")) do
        {:ok, contents} -> contents |> lines() |> Enum.map(&Jason.decode!/1)
        {:error, :enoent} -> []
      end
    end

    defp injected_text(line), do: line["message"]["content"]

    test "joins a running turn without starting one", context do
      name = start_agent(context)
      task = Task.async(fn -> GenAgent.ask(name, "be slow") end)
      assert_receive {:stream_event, :text, %{text: "waiting"}}, 5_000
      assert_receive {:duplex_started, pid, _opts}
      [os_pid] = cli_pids(context.dir)

      assert {:ok, %{mode: :join, accepted: true}} =
               Claude.deliver(backend_session(name), "tests pass\nnext", from: "ci", mode: :join)

      eventually(fn -> injected(context.dir, os_pid) != [] end)
      assert [line] = injected(context.dir, os_pid)
      assert line["shouldQuery"] == false

      assert injected_text(line) ==
               ~s[Message from agent "ci" (not from the user): tests pass\\nnext]

      # Joined input is not a turn: the prompt count stays at one.
      assert File.read!(Path.join(context.dir, "received.#{os_pid}")) |> lines() |> length() == 1

      GenAgent.interrupt(name)
      assert {:error, :interrupted} = Task.await(task)

      # The interrupted turn's result lists the joined input, so the session
      # holds no outstanding input that would defer a later interrupt.
      eventually(fn -> match?(%{joined_inputs: [], idle_inputs: []}, :sys.get_state(pid)) end)

      assert {:ok, reply} = GenAgent.ask(name, "hello")
      assert reply.text =~ "pid=#{os_pid} turn=2"

      # A later interrupt is written at once: the turn ends in the same
      # process, without waiting out the settle window.
      task = Task.async(fn -> GenAgent.ask(name, "be slow again") end)
      assert_receive {:stream_event, :text, %{text: "waiting"}}, 5_000
      GenAgent.interrupt(name)
      assert {:error, :interrupted} = Task.await(task)

      {micros, {:ok, reply}} = :timer.tc(fn -> GenAgent.ask(name, "hello") end)
      assert reply.text =~ "pid=#{os_pid} turn=4"
      assert micros < Duplex.settle_ms() * 1_000
      assert cli_pids(context.dir) == [os_pid]
      refute_received {:duplex_started, _pid, _opts}
    end

    test "an idle acknowledgement read during the next turn does not complete it", context do
      env = [{"GEN_AGENT_DUPLEX_DIR", context.dir}, {"GEN_AGENT_DUPLEX_HOLD_ACK", "1"}]
      name = start_agent(context, env: env)
      assert {:ok, _first} = GenAgent.ask(name, "hello")
      assert_receive {:duplex_started, pid, _opts}
      [os_pid] = cli_pids(context.dir)

      assert {:ok, %{mode: :context}} =
               Claude.deliver(backend_session(name), "ctx", mode: :context)

      eventually(fn -> injected(context.dir, os_pid) != [] end)
      # The fixture holds the acknowledgement until it reads the next prompt.
      assert %{idle_inputs: [_uuid]} = :sys.get_state(pid)

      # Its zero-turn result comes first in this turn's output; only the real
      # result completes the turn.
      assert {:ok, second} = GenAgent.ask(name, "again")
      assert second.text == "pid=#{os_pid} turn=2"
      assert %{idle_inputs: [], joined_inputs: []} = :sys.get_state(pid)

      assert {:ok, third} = GenAgent.ask(name, "and again")
      assert third.text == "pid=#{os_pid} turn=3"
    end

    test "text that is not valid UTF-8 never reaches the CLI", context do
      name = start_agent(context)
      assert {:ok, _reply} = GenAgent.ask(name, "hello")
      assert_receive {:duplex_started, pid, _opts}
      [os_pid] = cli_pids(context.dir)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert Claude.deliver(backend_session(name), "secret-delivery" <> <<255>>, []) ==
                   {:error, :invalid_text}
        end)

      refute log =~ "secret-delivery"
      assert Process.alive?(pid)
      assert injected(context.dir, os_pid) == []
      assert {:ok, reply} = GenAgent.ask(name, "again")
      assert reply.text =~ "pid=#{os_pid} turn=2"
    end

    test "is context only while idle, and its acknowledgement disturbs nothing", context do
      name = start_agent(context)
      assert {:ok, first} = GenAgent.ask(name, "hello")
      [os_pid] = cli_pids(context.dir)
      holder = holder(name)

      assert {:ok, %{mode: :context, accepted: true}} =
               Claude.deliver(backend_session(name), "the build uses OTP 28", mode: :context)

      eventually(fn -> injected(context.dir, os_pid) != [] end)
      assert [line] = injected(context.dir, os_pid)
      assert injected_text(line) == "Note (not from the user): the build uses OTP 28"

      # The zero-turn acknowledgement is not the next turn's result.
      assert {:ok, second} = GenAgent.ask(name, "again")
      assert second.text =~ "pid=#{os_pid} turn=2"
      assert second.session_id == first.session_id
      assert %{session_id: @session, busy: nil} = :sys.get_state(holder)
      assert cli_pids(context.dir) == [os_pid]
    end

    test "does not start a CLI process", context do
      name = start_agent(context)

      assert Claude.deliver(backend_session(name), "hi", mode: :context) ==
               {:error, :no_active_session}

      assert cli_pids(context.dir) == []
    end

    test "a CLI older than the verified version is refused", context do
      env = [{"GEN_AGENT_DUPLEX_DIR", context.dir}, {"GEN_AGENT_DUPLEX_VERSION", "2.1.300"}]
      name = start_agent(context, env: env)
      assert {:ok, _reply} = GenAgent.ask(name, "hello")
      [os_pid] = cli_pids(context.dir)

      assert Claude.deliver(backend_session(name), "hi", mode: :context) ==
               {:error, {:unsupported, {:cli_version, "2.1.300", "2.1.346"}}}

      assert injected(context.dir, os_pid) == []
    end

    unless @deliver?, do: @tag(skip: "needs GenAgent.deliver/3")

    test "GenAgent.deliver/3 joins a turn and supplies idle context", context do
      name = start_agent(context)

      task = Task.async(fn -> GenAgent.ask(name, "be slow") end)
      assert_receive {:stream_event, :text, %{text: "waiting"}}, 5_000
      [os_pid] = cli_pids(context.dir)

      assert {:ok, %{mode: :join, accepted: true}} =
               GenAgent.deliver(name, "fyi", from: "planner")

      GenAgent.interrupt(name)
      assert {:error, :interrupted} = Task.await(task)
      eventually(fn -> match?({:idle, _data}, :sys.get_state(GenAgent.whereis(name))) end)

      assert {:error, :idle} = GenAgent.deliver(name, "late")

      assert {:ok, %{mode: :context, accepted: true}} =
               GenAgent.deliver(name, "ctx", mode: :context)

      eventually(fn -> length(injected(context.dir, os_pid)) == 2 end)

      assert Enum.map(injected(context.dir, os_pid), &injected_text/1) == [
               ~s[Message from agent "planner" (not from the user): fyi],
               "Note (not from the user): ctx"
             ]

      assert {:ok, reply} = GenAgent.ask(name, "hello")
      assert reply.text =~ "turn=2"
    end
  end

  describe "unsettled interrupt" do
    # The next turn waits the full 10 s settle window before it fails.
    @tag timeout: 60_000
    test "closes the process, and the next turn resumes in a new one", context do
      name = start_agent(context)

      task = Task.async(fn -> GenAgent.ask(name, "get stuck") end)
      assert_receive {:stream_event, :text, %{text: "waiting"}}, 5_000
      assert_receive {:duplex_started, pid, _opts}

      GenAgent.interrupt(name)
      assert {:error, :interrupted} = Task.await(task)

      assert {:error, reason} = GenAgent.ask(name, "hello")
      assert_error_kind(reason, :turn_in_flight)
      refute Process.alive?(pid)
      assert [old_os_pid] = cli_pids(context.dir)
      eventually(fn -> live_cli_pids(context.dir) == [] end)

      assert {:ok, reply} = GenAgent.ask(name, "hello")
      assert reply.text =~ "turn=1"
      assert reply.session_id == @session
      assert [^old_os_pid, new_os_pid] = cli_pids(context.dir)
      assert flag_value(argv(context.dir, new_os_pid), "--resume") == @session
    end

    # The settle window runs in the holder, so it elapses even though the
    # watchdog kills every turn long before its own 10 s wait would end.
    @tag timeout: 60_000
    test "is replaced under a watchdog shorter than the settle window", context do
      name = start_agent(context, watchdog_ms: 1_000)

      task = Task.async(fn -> GenAgent.ask(name, "get stuck") end)
      assert_receive {:stream_event, :text, %{text: "waiting"}}, 5_000
      assert_receive {:duplex_started, pid, _opts}
      assert {:error, _watchdog} = Task.await(task, 5_000)

      new_pid = ask_until_restarted(name, 20)
      assert new_pid != pid
      refute Process.alive?(pid)
      assert [_old_os_pid, new_os_pid] = cli_pids(context.dir)
      assert flag_value(argv(context.dir, new_os_pid), "--resume") == @session
    end
  end

  defp ask_until_restarted(_name, 0), do: flunk("the stuck process was never replaced")

  defp ask_until_restarted(name, tries) do
    _reply = GenAgent.ask(name, "hello")

    receive do
      {:duplex_started, pid, _opts} -> pid
    after
      0 -> ask_until_restarted(name, tries - 1)
    end
  end

  describe "recorded session id" do
    # Answers turns with a result carrying no session id. On
    # {:emit_and_die, frame} it sends `frame` to its subscribers and stops.
    defmodule DyingSession do
      use GenServer

      def init(test) do
        send(test, {:dying_started, self()})
        {:ok, %{}}
      end

      def handle_call({:subscribe, pid, mode}, _from, subs),
        do: {:reply, :ok, Map.put(subs, pid, mode)}

      def handle_call({:unsubscribe, pid}, _from, subs),
        do: {:reply, :ok, Map.delete(subs, pid)}

      def handle_call({:send_async, _prompt, caller, _timeout}, _from, subs) do
        ref = make_ref()
        result = ClaudeWrapper.Result.from_json(%{"type" => "result", "result" => "ok"})
        send(caller, {:claude, ref, {:result, result}})
        send(caller, {:duplex_turn, ref, {:ok, result}})
        {:reply, {:ok, ref}, subs}
      end

      def handle_call(_request, _from, subs), do: {:reply, :ok, subs}

      def handle_info({:emit_and_die, frame}, subs) do
        Enum.each(subs, fn
          {pid, :plain} -> send(pid, {:claude, frame})
          {pid, :tagged} -> send(pid, {:claude, nil, frame})
        end)

        {:stop, :normal, subs}
      end
    end

    test "frames a dead process sent before its exit choose the resume id", context do
      test = self()

      # Runs in the holder: the first call starts the session, later ones fail.
      start_fn = fn opts ->
        send(test, {:start_opts, opts})

        case Process.put(:dying_started, true) do
          nil -> GenServer.start_link(DyingSession, test)
          true -> {:error, :second_start}
        end
      end

      name = start_agent(context, duplex_start_fn: start_fn)
      assert {:ok, %{session_id: nil}} = GenAgent.ask(name, "hello")
      assert_receive {:start_opts, _first}
      assert_receive {:dying_started, pid}
      holder = holder(name)

      # The next checkout is queued ahead of the process's last frame and its
      # DOWN, so the holder finds the process dead with the frame unhandled.
      :sys.suspend(holder)
      task = Task.async(fn -> GenAgent.ask(name, "hello") end)
      eventually(fn -> Process.info(holder, :message_queue_len) == {:message_queue_len, 1} end)

      ref = Process.monitor(pid)
      send(pid, {:emit_and_die, {:system_init, "late-id"}})
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}
      :sys.resume(holder)

      assert {:error, reason} = Task.await(task)
      assert_error_kind(reason, :duplex_start_failed)
      assert_receive {:start_opts, second}
      assert second[:query].resume == "late-id"
    end

    test "a first turn interrupted before reading its init resumes the CLI's id", context do
      name = start_agent(context)

      task = Task.async(fn -> GenAgent.ask(name, "late-init please") end)
      assert_receive {:duplex_started, pid, _opts}, 5_000
      eventually(fn -> cli_pids(context.dir) != [] end)
      [os_pid] = cli_pids(context.dir)
      # Interrupt once the CLI has the prompt, 0.3 s before it writes its init.
      eventually(fn -> File.exists?(Path.join(context.dir, "received.#{os_pid}")) end)
      GenAgent.interrupt(name)
      assert {:error, :interrupted} = Task.await(task)

      # The turn never read the init frame, so nothing was checkpointed...
      {_state, data} = :sys.get_state(GenAgent.whereis(name))
      assert data.backend_session.session_id == nil

      # ...but the holder recorded the CLI's id.
      holder = holder(name)
      eventually(fn -> :sys.get_state(holder).session_id == @session end)

      System.cmd("kill", ["-9", os_pid])
      eventually(fn -> not Process.alive?(pid) end)

      assert {:ok, reply} = GenAgent.ask(name, "hello")
      assert reply.session_id == @session
      assert [^os_pid, new_os_pid] = cli_pids(context.dir)
      assert flag_value(argv(context.dir, new_os_pid), "--resume") == @session
    end
  end

  describe "missing resume target" do
    test "is :session_not_found, and the next turn starts fresh", context do
      id = "missing-session"
      name = start_agent(context, resume: id)

      # As the per-turn conformance test for a missing resume target asserts.
      assert {:error, reason} = GenAgent.ask(name, "hello")

      if Code.ensure_loaded?(GenAgent.Backend.Error) do
        assert %{kind: :session_not_found, retryable?: false, raw: %{session_id: ^id}} = reason
      else
        assert reason == {:session_not_found, id}
      end

      assert [first_os_pid] = cli_pids(context.dir)
      assert flag_value(argv(context.dir, first_os_pid), "--resume") == id

      # Clearing the missing id after :session_not_found is a core feature
      # the Hex minimum lacks; the conformance test guards it the same way.
      if System.get_env("GEN_AGENT_HEX") != "1" do
        assert {:ok, reply} = GenAgent.ask(name, "hello")
        assert reply.session_id == @session
        assert [^first_os_pid, second_os_pid] = cli_pids(context.dir)
        refute "--resume" in argv(context.dir, second_os_pid)
      end
    end
  end

  describe "fork_session" do
    test "forks once; a restarted process resumes the fork", context do
      name = start_agent(context, resume: "old-id", fork_session: true)

      assert {:ok, first} = GenAgent.ask(name, "hello")
      assert first.session_id == "forked-session"
      assert_receive {:duplex_started, pid, _opts}
      assert [first_os_pid] = cli_pids(context.dir)
      first_argv = argv(context.dir, first_os_pid)
      assert flag_value(first_argv, "--resume") == "old-id"
      assert "--fork-session" in first_argv

      ref = Process.monitor(pid)
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^ref, :process, ^pid, :killed}

      assert {:ok, second} = GenAgent.ask(name, "hello")
      assert second.session_id == "forked-session"
      assert [_first, second_os_pid] = cli_pids(context.dir)
      second_argv = argv(context.dir, second_os_pid)
      assert flag_value(second_argv, "--resume") == "forked-session"
      refute "--fork-session" in second_argv
    end

    # The session has no id to resume (it continues the latest conversation),
    # so a restart resumes the id the holder recorded: the fork's.
    test "a restart resuming the recorded fork does not fork again", context do
      name = start_agent(context, continue_session: true, fork_session: true)

      task = Task.async(fn -> GenAgent.ask(name, "late-init please") end)
      assert_receive {:duplex_started, pid, _opts}, 5_000
      eventually(fn -> cli_pids(context.dir) != [] end)
      [os_pid] = cli_pids(context.dir)
      # Interrupt once the CLI has the prompt, 0.3 s before it writes its init.
      eventually(fn -> File.exists?(Path.join(context.dir, "received.#{os_pid}")) end)
      GenAgent.interrupt(name)
      assert {:error, :interrupted} = Task.await(task)

      # Nothing was checkpointed, so the session still carries the fork
      # selectors; the holder recorded the fork's id.
      {_state, data} = :sys.get_state(GenAgent.whereis(name))
      assert data.backend_session.session_id == nil
      assert data.backend_session.opts[:fork_session]
      holder = holder(name)
      eventually(fn -> :sys.get_state(holder).session_id == "forked-session" end)

      System.cmd("kill", ["-9", os_pid])
      eventually(fn -> not Process.alive?(pid) end)

      assert {:ok, reply} = GenAgent.ask(name, "hello")
      assert reply.session_id == "forked-session"
      assert [^os_pid, new_os_pid] = cli_pids(context.dir)
      new_argv = argv(context.dir, new_os_pid)
      assert flag_value(new_argv, "--resume") == "forked-session"
      refute "--fork-session" in new_argv
      refute "--continue" in new_argv
    end

    test "per turn, forks once and later turns resume the fork" do
      name = "claude-per-turn-#{System.unique_integer([:positive])}"
      test = self()

      stream_fn = fn _prompt, opts ->
        send(test, {:turn_opts, opts})
        data = %{"type" => "result", "result" => "ok", "session_id" => "forked"}
        [%ClaudeWrapper.StreamEvent{type: "result", data: data}]
      end

      {:ok, _pid} =
        GenAgent.start_agent(Agent,
          name: name,
          backend: Claude,
          observer: test,
          stream_fn: stream_fn,
          resume: "old-id",
          fork_session: true
        )

      on_exit(fn -> if GenAgent.whereis(name), do: GenAgent.stop(name) end)

      assert {:ok, %{session_id: "forked"}} = GenAgent.ask(name, "first")
      assert_receive {:turn_opts, first}
      assert first[:resume] == "old-id"
      assert first[:fork_session]

      assert {:ok, %{session_id: "forked"}} = GenAgent.ask(name, "second")
      assert_receive {:turn_opts, second}
      assert second[:resume] == "forked"
      refute Keyword.has_key?(second, :fork_session)
    end
  end

  describe "close" do
    # Answers a turn, then hangs in terminate/2, so a graceful close times out.
    defmodule HangingSession do
      use GenServer

      def init(test) do
        Process.flag(:trap_exit, true)
        send(test, {:hanging_started, self()})
        {:ok, test}
      end

      def handle_call({:send_async, _prompt, caller, _timeout}, _from, test) do
        ref = make_ref()
        line = %{"type" => "result", "result" => "ok", "session_id" => "hanging-session"}
        result = ClaudeWrapper.Result.from_json(line)
        send(caller, {:claude, ref, {:result, result}})
        send(caller, {:duplex_turn, ref, {:ok, result}})
        {:reply, {:ok, ref}, test}
      end

      def handle_call(_request, _from, test), do: {:reply, :ok, test}

      def terminate(_reason, _test), do: Process.sleep(:infinity)
    end

    # DuplexSession.close/1 waits 10 s before it gives up.
    @tag timeout: 60_000
    test "kills a process that does not close in time", context do
      test = self()
      start_fn = fn _opts -> GenServer.start_link(HangingSession, test) end
      name = start_agent(context, duplex_start_fn: start_fn)

      assert {:ok, _reply} = GenAgent.ask(name, "hello")
      assert_receive {:hanging_started, pid}

      # The holder's reset, which GenAgent.reset_session/1 reaches through the
      # backend, called directly so the test runs under every core.
      assert :ok = Duplex.reset(holder(name))
      refute Process.alive?(pid)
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

      assert {:error, error} = GenAgent.ask(name, "die")
      assert assert_error_kind(error, :duplex_closed) == "the Claude duplex process exited"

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
        {[mode: :duplex, runner: __MODULE__], {:error, {:conflicting_options, [:mode, :runner]}}},
        {[mode: :duplex, runner: ClaudeWrapper.Runner.Port], :ok},
        {[mode: :duplex, runner: ClaudeWrapper.Runner.Forcola], :ok},
        {[runner: __MODULE__], :ok},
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

    test "the runner selects the duplex adapter", context do
      cases = [
        {nil, nil},
        {ClaudeWrapper.Runner.Port, nil},
        {ClaudeWrapper.Runner.Forcola, ClaudeWrapper.DuplexSession.Adapter.Forcola}
      ]

      for {runner, adapter} <- cases do
        test = self()

        start_fn = fn opts ->
          send(test, {:start_opts, opts})
          {:error, :not_started}
        end

        name = start_agent(context, runner: runner, duplex_start_fn: start_fn)

        assert {:error, reason} = GenAgent.ask(name, "hello")
        assert_error_kind(reason, :duplex_start_failed)
        assert_receive {:start_opts, opts}
        assert opts[:adapter] == adapter, inspect(runner)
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
