defmodule GenAgent.Backends.ClaudeDuplexFaultsTest do
  # Drives the duplex backend and its holder directly (without an agent)
  # against a scripted stand-in for ClaudeWrapper.DuplexSession, to reach the
  # paths a real CLI cannot be made to take on demand.
  use ExUnit.Case, async: true

  alias GenAgent.Backends.Claude
  alias GenAgent.Backends.Claude.Duplex

  @moduletag capture_log: true

  # Answers the calls the backend makes, as `script` says:
  #
  #   * `subscribe: :exit_first | :exit_second` exits instead of answering the
  #     holder's subscribe (the first) or the turn's (the second).
  #   * `send:` answers send_async with `{:error, kind}` (a wrapper error),
  #     `:exit` (no reply), `:die` (accepts, then exits), or
  #     `{:output, frames, outcome}` (accepts, then sends `frames` and, unless
  #     `outcome` is `:none`, the turn's `{:duplex_turn, ref, outcome}`).
  #     Frames are tagged with the turn's ref; `{:other, frame}` is sent tagged
  #     with another turn's ref, and `{nil, frame}` tagged nil.
  #   * `busy: n` answers the first `n` sends with `:turn_in_flight`, each
  #     after sending an earlier turn's frame.
  #
  # A cancel is reported to `script.test`.
  defmodule FakeSession do
    use GenServer

    def init(script), do: {:ok, %{script: script, subscribes: 0, busy: script[:busy] || 0}}

    def handle_call({:subscribe, _pid, _mode}, _from, state) do
      state = %{state | subscribes: state.subscribes + 1}

      case {state.script[:subscribe], state.subscribes} do
        {:exit_first, 1} -> {:stop, :normal, state}
        {:exit_second, 2} -> {:stop, :normal, state}
        _other -> {:reply, :ok, state}
      end
    end

    def handle_call({:send_async, _prompt, caller, _timeout}, _from, %{busy: busy} = state)
        when busy > 0 do
      report_queued_frames(state, caller)
      earlier = %{"type" => "assistant", "message" => %{"content" => [stale_text()]}}
      send(caller, {:claude, make_ref(), {:assistant, earlier}})
      error = %ClaudeWrapper.Error{kind: :turn_in_flight, message: "busy"}
      {:reply, {:error, error}, %{state | busy: busy - 1}}
    end

    def handle_call({:send_async, _prompt, caller, _timeout}, _from, state) do
      report_queued_frames(state, caller)
      ref = make_ref()

      case state.script.send do
        {:error, kind} ->
          {:reply, {:error, %ClaudeWrapper.Error{kind: kind, message: "#{kind}"}}, state}

        :exit ->
          {:stop, :normal, state}

        :die ->
          {:stop, :normal, {:ok, ref}, state}

        {:output, frames, outcome} ->
          Process.send_after(self(), {:output, caller, ref, frames, outcome}, 20)
          {:reply, {:ok, ref}, state}
      end
    end

    def handle_call({:cancel, ref}, _from, state) do
      send(state.script.test, {:cancelled, ref})
      {:reply, :ok, state}
    end

    def handle_call(_request, _from, state), do: {:reply, :ok, state}

    def handle_info({:output, caller, ref, frames, outcome}, state) do
      Enum.each(frames, fn
        {:other, frame} -> send(caller, {:claude, make_ref(), frame})
        {nil, frame} -> send(caller, {:claude, nil, frame})
        frame -> send(caller, {:claude, ref, frame})
      end)

      if outcome != :none, do: send(caller, {:duplex_turn, ref, outcome})
      {:noreply, state}
    end

    def stale_text, do: %{"type" => "text", "text" => "STALE"}

    # With `busy:`, reports how many tagged frames wait in the caller's mailbox
    # when each send arrives.
    defp report_queued_frames(%{script: %{busy: _}} = state, caller) do
      {:messages, messages} = Process.info(caller, :messages)
      queued = Enum.count(messages, &match?({:claude, _turn, _frame}, &1))
      send(state.script.test, {:queued_frames, queued})
    end

    defp report_queued_frames(_state, _caller), do: :ok
  end

  defp session(start_fn) do
    {:ok, session} = Claude.start_session(mode: :duplex, duplex_start_fn: start_fn)
    on_exit(fn -> Claude.terminate_session(session) end)
    session
  end

  defp scripted(script) do
    script = Map.put(script, :test, self())
    session(fn _opts -> GenServer.start_link(FakeSession, script) end)
  end

  defp events(session, prompt \\ "hello") do
    {:ok, stream, _session} = Claude.prompt(session, prompt)
    Enum.to_list(stream)
  end

  defp terminal_error(events) do
    assert %GenAgent.Event{kind: :error, data: %{reason: reason}} = List.last(events)
    reason
  end

  # The normalized error under a core with GenAgent.Backend.Error, else the
  # raw {kind, message} reason.
  defp kind_and_message(%{kind: kind, message: message}), do: {kind, message}
  defp kind_and_message({kind, message}), do: {kind, message}

  defp error_of(session) do
    session |> events() |> terminal_error() |> kind_and_message()
  end

  defp result(text) do
    ClaudeWrapper.Result.from_json(%{
      "type" => "result",
      "result" => text,
      "session_id" => "fault-session"
    })
  end

  describe "a turn's send" do
    test "a closed session fails the turn as :duplex_closed" do
      for kind <- [:duplex_closed, :terminated] do
        assert {:duplex_closed, _message} = error_of(scripted(%{send: {:error, kind}}))
      end
    end

    test "another refusal fails the turn as :duplex_send_failed" do
      assert {:duplex_send_failed, message} = error_of(scripted(%{send: {:error, :bogus}}))
      assert message =~ "bogus"
    end

    test "a session that exits instead of answering fails the turn as :duplex_closed" do
      assert {:duplex_closed, _message} = error_of(scripted(%{send: :exit}))
    end

    test "a session that exits on the turn's subscribe fails the turn as :duplex_closed" do
      session = scripted(%{subscribe: :exit_second, send: {:output, [], :none}})
      assert {:duplex_closed, _message} = error_of(session)
    end

    test "a session that exits after accepting the prompt fails the turn as :duplex_closed" do
      assert {:duplex_closed, message} = error_of(scripted(%{send: :die}))
      assert message == "the Claude duplex process exited"
    end
  end

  describe "a turn's outcome" do
    test "a wrapper error fails the turn as :duplex_turn_failed" do
      error = %ClaudeWrapper.Error{kind: :boom, message: "boom"}
      session = scripted(%{send: {:output, [], {:error, error}}})

      assert {:duplex_turn_failed, message} = error_of(session)
      assert message =~ "boom"
    end

    test "an error of unknown shape fails the turn as :duplex_turn_failed" do
      session = scripted(%{send: {:output, [], {:error, :weird}}})

      assert {:duplex_turn_failed, message} = error_of(session)
      assert message =~ "unknown"
    end

    test "wrapper timeouts and terminations keep their kinds" do
      timeout = %ClaudeWrapper.Error{kind: :timeout, message: "timeout"}
      assert {:timeout, _} = error_of(scripted(%{send: {:output, [], {:error, timeout}}}))

      terminated = %ClaudeWrapper.Error{kind: :terminated, message: "terminated"}

      assert {:duplex_closed, _} =
               error_of(scripted(%{send: {:output, [], {:error, terminated}}}))
    end

    test "a reply that is not a result ends the stream without a terminal event" do
      session = scripted(%{send: {:output, [], {:ok, :not_a_result}}})
      assert events(session) == []
    end

    test "system frames reach the translator and the result ends the turn" do
      status = %{"type" => "system", "subtype" => "status", "session_id" => "fault-session"}
      control = {:control_request, %{"type" => "control_request"}}
      frames = [{:system, "status", status}, control, {:result, result("done")}]

      events = events(scripted(%{send: {:output, frames, :none}}))

      assert %GenAgent.Event{kind: :result, data: %{session_id: "fault-session"}} =
               List.last(events)
    end

    test "frames of other turns and of no turn are ignored and not left queued" do
      stale = %{"type" => "assistant", "message" => %{"content" => [FakeSession.stale_text()]}}

      fresh = %{
        "type" => "assistant",
        "message" => %{"content" => [%{"type" => "text", "text" => "FRESH"}]}
      }

      frames = [
        {:other, {:assistant, stale}},
        {nil, {:assistant, stale}},
        {:assistant, fresh},
        {:other, {:result, result("STALE")}},
        {:result, result("done")},
        {nil, {:unsolicited_result, result("STALE")}}
      ]

      events = events(scripted(%{send: {:output, frames, {:ok, result("done")}}}))

      assert [%GenAgent.Event{kind: :text, data: %{text: "FRESH"}} | _] = events
      assert %GenAgent.Event{kind: :result, data: %{text: "done"}} = List.last(events)
      refute inspect(events) =~ "STALE"
      refute_received {:claude, _turn, _frame}
      refute_received {:duplex_turn, _ref, _outcome}
    end

    test "successive turns leave neither frames nor replies queued" do
      session = scripted(%{send: {:output, [{:result, result("done")}], {:ok, result("done")}}})

      for _turn <- 1..3 do
        assert %GenAgent.Event{kind: :result} = session |> events() |> List.last()
      end

      refute_received {:claude, _turn, _frame}
      refute_received {:duplex_turn, _ref, _outcome}
    end

    test "an earlier turn's frames sent while the session is busy are dropped" do
      session = scripted(%{busy: 2, send: {:output, [{:result, result("done")}], :none}})
      events = events(session)

      assert [%GenAgent.Event{kind: :result, data: %{text: "done"}}] =
               Enum.reject(events, &(&1.kind in [:usage, :session]))

      refute inspect(events) =~ "STALE"
      refute_received {:claude, _turn, _frame}

      # Each send found the frames sent with the refusals before it dropped.
      for _send <- 1..3, do: assert_received({:queued_frames, 0})
    end

    test "the result event carries the CLI's result line" do
      line = %{"type" => "result", "result" => "", "session_id" => "s", "custom" => 1}
      result = ClaudeWrapper.Result.from_json(line)
      events = events(scripted(%{send: {:output, [{:result, result}], :none}}))

      assert %GenAgent.Event{kind: :result, data: %{raw: raw}} = List.last(events)
      assert raw == line
    end

    test "a turn stopped before its outcome is cancelled" do
      assistant = %{
        "type" => "assistant",
        "message" => %{"content" => [%{"type" => "text", "text" => "partial"}]}
      }

      session = scripted(%{send: {:output, [{:assistant, assistant}], :none}})
      {:ok, stream, _session} = Claude.prompt(session, "hello")

      assert [%GenAgent.Event{kind: :text}] = Enum.take(stream, 1)
      assert_receive {:cancelled, ref} when is_reference(ref)
    end
  end

  describe "starting a process" do
    test "a start function's failures fail the turn as :duplex_start_failed" do
      cases = [
        {fn _opts -> :weird end, "the Claude duplex process could not start"},
        {fn _opts -> raise "no binary here" end, "no binary here"},
        {fn _opts -> exit(:boom) end, "the Claude duplex process could not start"},
        {fn _opts -> {:error, %ClaudeWrapper.Error{kind: :spawn_failed, message: "x"}} end,
         "the Claude duplex process could not start (spawn_failed)"}
      ]

      for {start_fn, expected} <- cases do
        assert {:error, reason} = Claude.prompt(session(start_fn), "hello")
        assert {:duplex_start_failed, ^expected} = kind_and_message(reason)
      end
    end

    test "the holder reports why a start failed" do
      {:ok, holder} = Duplex.start(self(), fn _opts -> :weird end)
      build = fn _resume_id, _recorded? -> [] end

      assert {:error, {:invalid_start_result, :weird}} = Duplex.checkout(holder, nil, build)
      Duplex.stop(holder)

      script = %{subscribe: :exit_first, send: :exit, test: self()}
      {:ok, holder} = Duplex.start(self(), fn _opts -> GenServer.start(FakeSession, script) end)

      assert {:error, {:start_exited, _reason}} = Duplex.checkout(holder, nil, build)
      Duplex.stop(holder)
    end
  end

  describe "the holder" do
    test "calls on a stopped holder do not raise" do
      {:ok, holder} = Duplex.start(self(), fn _opts -> {:error, :unused} end)
      Duplex.stop(holder)
      refute Process.alive?(holder)

      assert {:error, :holder_down} = Duplex.checkout(holder, nil, fn _id, _recorded? -> [] end)
      assert :ok = Duplex.busy(holder, self())
      assert :ok = Duplex.retire(holder, self())
      assert :ok = Duplex.reset(holder)
      assert :ok = Duplex.stop(holder)
    end

    test "retire and busy ignore a process that is not the current one" do
      script = %{send: {:output, [], :none}, test: self()}
      {:ok, holder} = Duplex.start(self(), fn _opts -> GenServer.start(FakeSession, script) end)
      on_exit(fn -> Duplex.stop(holder) end)

      assert {:ok, pid, {:started, nil}} =
               Duplex.checkout(holder, nil, fn _id, _recorded? -> [] end)

      stranger = spawn(fn -> :ok end)
      assert :ok = Duplex.retire(holder, stranger)
      assert :ok = Duplex.busy(holder, stranger)
      assert :sys.get_state(holder).busy == nil
      assert {:ok, ^pid, :reused} = Duplex.checkout(holder, nil, fn _id, _recorded? -> [] end)
    end

    test "an unsolicited result does not keep a stuck process, but its id is recorded" do
      script = %{send: {:output, [], :none}, test: self()}
      {:ok, holder} = Duplex.start(self(), fn _opts -> GenServer.start(FakeSession, script) end)
      on_exit(fn -> Duplex.stop(holder) end)
      build = fn _id, _recorded? -> [] end

      assert {:ok, pid, {:started, nil}} = Duplex.checkout(holder, nil, build)
      assert :ok = Duplex.busy(holder, pid)

      # Busy for longer than the settle window.
      :sys.replace_state(holder, fn state ->
        %{state | busy: {pid, System.monotonic_time(:millisecond) - Duplex.settle_ms() - 1}}
      end)

      # A turn the CLI started on its own; the interrupted turn is still pending.
      unsolicited = ClaudeWrapper.Result.from_json(%{"session_id" => "unsolicited-id"})
      send(holder, {:claude, {:unsolicited_result, unsolicited}})

      assert {:ok, new_pid, {:started, "unsolicited-id"}} = Duplex.checkout(holder, nil, build)
      assert new_pid != pid
      refute Process.alive?(pid)

      # The interrupted turn's own result does clear the mark.
      assert :ok = Duplex.busy(holder, new_pid)
      send(holder, {:claude, {:result, unsolicited}})
      assert :sys.get_state(holder).busy == nil
      assert {:ok, ^new_pid, :reused} = Duplex.checkout(holder, nil, build)
    end

    test "stops when its agent exits, closing the process" do
      script = %{send: {:output, [], :none}, test: self()}
      agent = spawn(fn -> Process.sleep(:infinity) end)
      {:ok, holder} = Duplex.start(agent, fn _opts -> GenServer.start(FakeSession, script) end)
      {:ok, pid, _started} = Duplex.checkout(holder, nil, fn _id, _recorded? -> [] end)

      refs = Enum.map([holder, pid], &Process.monitor/1)
      Process.exit(agent, :kill)

      for ref <- refs, do: assert_receive({:DOWN, ^ref, :process, _pid, _reason}, 5_000)
    end
  end
end
