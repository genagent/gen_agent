defmodule GenAgent.Backends.Claude.Duplex do
  @moduledoc false

  # Per-agent holder of the `ClaudeWrapper.DuplexSession` used in `mode: :duplex`.
  #
  # The backend session is a plain value, and GenAgent keeps the session a turn
  # returns only when the prompt task finishes on its own: an interrupted or
  # timed-out turn would lose a pid stored on it. The holder's pid is stored
  # instead. It is started (unlinked) in the agent process, monitors the agent,
  # and owns the duplex process: it starts it on `checkout/3`, notices its death,
  # and closes it on `retire/2`, `reset/1`, `stop/1` or the agent's death. The
  # prompt task only calls `checkout/3`, `busy/2` and `retire/2`, so its death
  # cannot affect the process.
  #
  # The holder also subscribes to each process it starts and records the
  # latest session id the CLI reports. A turn killed before it read the init
  # frame never checkpoints that id on the session, so a process started after
  # that turn resumes the recorded id. `reset/1` clears it.
  #
  # A process whose interrupted turn never settles refuses every prompt. The
  # first turn that finds it busy marks it with `busy/2`; once the mark is older
  # than the settle window, `checkout/3` replaces the process. The mark lives
  # here, not in the turn, because a watchdog shorter than the window kills
  # every turn before it could give up on its own.
  #
  # With `permission_requests: :ask` it also holds the permission requests the
  # CLI is waiting on. `on_permission` runs inside the session process, which
  # the holder calls synchronously, so it only sends the request here and
  # defers. An entry is removed before it is answered, so no id is answered
  # twice. Entries are dropped with the turn (the holder monitors the prompt
  # task, which an interrupt or watchdog kills) and with the process.

  use GenServer

  alias ClaudeWrapper.{DuplexSession, Result}

  @call_timeout 30_000
  # How long a close waits for the process to exit after killing it.
  @kill_wait_ms 5_000
  # How long a dead process's last frames may take to arrive.
  @down_wait_ms 1_000
  # How long an interrupted turn may take to settle.
  @settle_ms 10_000
  @request_timeout_ms 120_000
  @max_requests 16

  @timed_out "the permission request timed out"
  @over_limit "too many pending permission requests"
  @turn_over "the turn was interrupted"

  @doc false
  def settle_ms, do: @settle_ms

  @doc false
  def start(agent, start_fn, request_timeout \\ @request_timeout_ms)
      when is_pid(agent) and is_function(start_fn, 1) and is_integer(request_timeout) do
    GenServer.start(__MODULE__, {agent, start_fn, request_timeout})
  end

  @doc false
  # An `on_permission` handler that leaves every request to the holder.
  def permission_handler(holder) do
    fn tool, input, id ->
      send(holder, {:permission_request, self(), id, tool, input, DateTime.utc_now()})
      :defer
    end
  end

  @doc false
  # The caller's turn was accepted: its death ends the turn.
  def turn_started(holder) do
    GenServer.call(holder, :turn_started, @call_timeout)
  catch
    :exit, _reason -> :ok
  end

  @doc false
  # `:abandoned` when the turn's result has not arrived, so the CLI can still
  # be working on it.
  def turn_ended(holder, outcome) when outcome in [:settled, :abandoned] do
    GenServer.call(holder, {:turn_ended, outcome}, @call_timeout)
  catch
    :exit, _reason -> :ok
  end

  @doc false
  # The pending permission requests, oldest first.
  def pending_requests(holder, timeout), do: request_call(holder, :pending_requests, timeout)

  @doc false
  # Removes the pending request `id` and answers it with `decision`, where
  # plain `:allow` allows the recorded input.
  def respond(holder, id, decision, timeout),
    do: request_call(holder, {:respond, id, decision}, timeout)

  defp request_call(holder, message, timeout) do
    GenServer.call(holder, message, timeout)
  catch
    :exit, {:timeout, _call} -> {:error, :timeout}
    :exit, _reason -> {:error, :no_active_session}
  end

  @doc false
  # Returns `{:ok, pid, :reused}` for the live duplex process, or starts one
  # and returns `{:ok, pid, {:started, resume_id}}`. The new process resumes
  # `resume_id` (the caller's, else the recorded one, else nil) with the
  # options `build.(resume_id, recorded?)` returns. The caller builds them from
  # the current session each turn, so the holder keeps no options a reset could
  # leave stale.
  def checkout(holder, resume_id, build) when is_function(build, 2) do
    GenServer.call(holder, {:checkout, resume_id, build}, @call_timeout)
  catch
    :exit, _reason -> {:error, :holder_down}
  end

  @doc false
  # The live duplex process, without starting one: `{:ok, pid}`, or
  # `{:error, :no_active_session}` when there is none (or the holder is gone),
  # or `{:error, :timeout}` when the holder does not answer within `timeout`
  # (it can be busy closing a process).
  def current(holder, timeout) do
    GenServer.call(holder, :current, timeout)
  catch
    :exit, {:timeout, _call} -> {:error, :timeout}
    :exit, _reason -> {:error, :no_active_session}
  end

  @doc false
  # Marks `pid` as refusing prompts while an interrupted turn settles. Only the
  # first mark for a pid counts.
  def busy(holder, pid) do
    GenServer.call(holder, {:busy, pid}, @call_timeout)
  catch
    :exit, _reason -> :ok
  end

  @doc false
  # Closes `pid` if it is still the current process, keeping the recorded id,
  # so the next checkout starts a new process resuming the same conversation.
  def retire(holder, pid) do
    GenServer.call(holder, {:retire, pid}, @call_timeout)
  catch
    :exit, _reason -> :ok
  end

  @doc false
  def reset(holder) do
    GenServer.call(holder, :reset, @call_timeout)
  catch
    :exit, _reason -> :ok
  end

  @doc false
  def stop(holder) do
    GenServer.stop(holder, :normal, @call_timeout)
  catch
    :exit, _reason -> :ok
  end

  @impl GenServer
  def init({agent, start_fn, request_timeout}) do
    # The duplex process is started linked to the holder; its exit must not
    # take the holder down.
    Process.flag(:trap_exit, true)

    {:ok,
     %{
       agent_ref: Process.monitor(agent),
       start_fn: start_fn,
       pid: nil,
       pid_ref: nil,
       session_id: nil,
       busy: nil,
       request_timeout: request_timeout,
       requests: [],
       turn_ref: nil,
       abandoned: false
     }}
  end

  @impl GenServer
  def handle_call({:checkout, resume_id, build}, _from, state) do
    state = state |> settle_dead() |> replace_stuck()

    if is_pid(state.pid) do
      {:reply, {:ok, state.pid, :reused}, state}
    else
      # The caller's id comes from the session; the recorded one, used when the
      # session has none, comes from a conversation already chosen (and forked).
      recorded? = is_nil(resume_id) and is_binary(state.session_id)
      resume_id = resume_id || state.session_id

      case start_duplex(state, build, resume_id, recorded?) do
        {:ok, pid, ref} ->
          {:reply, {:ok, pid, {:started, resume_id}}, %{state | pid: pid, pid_ref: ref}}

        {:error, _reason} = error ->
          {:reply, error, state}
      end
    end
  end

  # Never waits on a dead process's last frames (settle_dead/1 can): a process
  # that is not alive has nothing to deliver to.
  def handle_call(:current, _from, %{pid: pid} = state) when is_pid(pid) do
    if Process.alive?(pid),
      do: {:reply, {:ok, pid}, state},
      else: {:reply, {:error, :no_active_session}, state}
  end

  def handle_call(:current, _from, state), do: {:reply, {:error, :no_active_session}, state}

  def handle_call({:busy, pid}, _from, %{pid: pid, busy: nil} = state) when is_pid(pid),
    do: {:reply, :ok, %{state | busy: {pid, now()}}}

  def handle_call({:busy, _pid}, _from, state), do: {:reply, :ok, state}

  def handle_call({:retire, pid}, _from, %{pid: pid} = state) when is_pid(pid),
    do: {:reply, :ok, close(state)}

  def handle_call({:retire, _pid}, _from, state), do: {:reply, :ok, state}

  def handle_call(:reset, _from, state) do
    # close/1 has handled every frame the process sent; forget what they said.
    state = close(state)
    {:reply, :ok, %{state | session_id: nil, busy: nil}}
  end

  def handle_call(:turn_started, {task, _tag}, state) do
    state = unmonitor_turn(state)
    {:reply, :ok, %{state | turn_ref: Process.monitor(task), abandoned: false}}
  end

  def handle_call({:turn_ended, :settled}, _from, state),
    do: {:reply, :ok, state |> unmonitor_turn() |> drop_requests()}

  def handle_call({:turn_ended, :abandoned}, _from, state),
    do: {:reply, :ok, abandon(state)}

  def handle_call(:pending_requests, _from, state) do
    if live?(state),
      do: {:reply, {:ok, Enum.map(state.requests, &request_fields/1)}, state},
      else: {:reply, {:error, :no_active_session}, state}
  end

  def handle_call({:respond, id, decision}, from, state) do
    with true <- live?(state),
         {request, rest} <- pop_request(state.requests, &(&1.id == id)) do
      Process.cancel_timer(request.timer)
      decision = if decision == :allow, do: {:allow, request.input}, else: decision
      answer(state.pid, id, decision, from)
      {:noreply, %{state | requests: rest}}
    else
      false -> {:reply, {:error, :no_active_session}, state}
      nil -> {:reply, {:error, :unknown_request}, state}
    end
  end

  @impl GenServer
  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{agent_ref: ref} = state),
    do: {:stop, :normal, state}

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{pid_ref: ref} = state),
    do: {:noreply, gone(state)}

  # The prompt task died before ending its turn: interrupt or watchdog.
  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{turn_ref: ref} = state),
    do: {:noreply, abandon(%{state | turn_ref: nil})}

  # A request from a process that is no longer current is ignored.
  def handle_info({:permission_request, pid, id, tool, input, at}, %{pid: pid} = state),
    do: {:noreply, add_request(state, id, tool, input, at)}

  def handle_info({:permission_expired, key}, state) do
    case pop_request(state.requests, &(&1.key == key)) do
      {request, rest} ->
        answer(state.pid, request.id, {:deny, @timed_out}, nil)
        {:noreply, %{state | requests: rest}}

      nil ->
        {:noreply, state}
    end
  end

  def handle_info({:claude, frame}, state), do: {:noreply, record(state, frame)}

  def handle_info(_message, state), do: {:noreply, state}

  @impl GenServer
  def terminate(_reason, state) do
    close(state)
    :ok
  end

  # The holder subscribes only to its current process, so every frame is that
  # process's. A result ends the interrupted turn a busy mark waits on; an
  # unsolicited result (a turn the CLI started on its own) leaves that turn
  # pending, so it keeps the mark.
  defp record(state, frame) do
    state =
      case frame do
        {:result, %Result{}} ->
          state = state |> unmonitor_turn() |> drop_requests()
          %{state | busy: nil, abandoned: false}

        {:unsolicited_result, %Result{}} ->
          drop_requests(state)

        {:control_cancel, id} ->
          cancel_request(state, id)

        _frame ->
          state
      end

    case frame_session_id(frame) do
      nil -> state
      session_id -> %{state | session_id: session_id}
    end
  end

  defp frame_session_id({:system_init, session_id}) when is_binary(session_id), do: session_id

  defp frame_session_id({tag, %Result{session_id: session_id}})
       when tag in [:result, :unsolicited_result] and is_binary(session_id),
       do: session_id

  defp frame_session_id(_frame), do: nil

  # A process can be dead before the holder has handled its last frames: a
  # checkout queued ahead of them finds it dead first. Its frames all precede
  # its DOWN in this mailbox (one sender's messages arrive in order, and the
  # DOWN is sent after them), so handle them up to the DOWN before a resume id
  # is chosen.
  defp settle_dead(%{pid: pid, pid_ref: ref} = state) when is_pid(pid) do
    if Process.alive?(pid), do: state, else: await_down(state, pid, ref)
  end

  defp settle_dead(state), do: state

  defp await_down(state, pid, ref) do
    receive do
      {:claude, frame} -> await_down(record(state, frame), pid, ref)
      {:DOWN, ^ref, :process, ^pid, _reason} -> gone(state)
    after
      @down_wait_ms -> forget(state)
    end
  end

  # A process busy for longer than the settle window will not settle.
  defp replace_stuck(%{pid: pid, busy: {pid, since}} = state) when is_pid(pid) do
    if now() - since >= @settle_ms, do: close(state), else: state
  end

  defp replace_stuck(state), do: state

  defp start_duplex(state, build, resume_id, recorded?) do
    case state.start_fn.(build.(resume_id, recorded?) ++ [owner: self()]) do
      {:ok, pid} when is_pid(pid) -> subscribe(pid)
      {:error, reason} -> {:error, reason}
      other -> {:error, {:invalid_start_result, other}}
    end
  rescue
    e -> {:error, {:start_raised, Exception.message(e)}}
  catch
    :exit, reason -> {:error, {:start_exited, reason}}
  end

  defp subscribe(pid) do
    ref = Process.monitor(pid)

    try do
      :ok = DuplexSession.subscribe(pid)
      {:ok, pid, ref}
    catch
      :exit, reason ->
        Process.demonitor(ref, [:flush])
        {:error, {:start_exited, reason}}
    end
  end

  # Closes the process and waits for it to exit, so a reset never leaves two
  # live session processes. A process that does not close in time is killed,
  # and the wait after that is bounded too. Then the frames it sent before
  # exiting are handled, so none is mistaken for a later process's.
  defp close(%{pid: pid} = state) when is_pid(pid) do
    state = forget(state)
    ref = Process.monitor(pid)

    try do
      DuplexSession.close(pid)
    catch
      :exit, _reason -> Process.exit(pid, :kill)
    end

    receive do
      {:DOWN, ^ref, :process, ^pid, _reason} -> :ok
    after
      @kill_wait_ms ->
        Process.exit(pid, :kill)
        Process.demonitor(ref, [:flush])
    end

    record_queued_frames(state)
  end

  defp close(state), do: state

  defp record_queued_frames(state) do
    receive do
      {:claude, frame} -> state |> record(frame) |> record_queued_frames()
    after
      0 -> state
    end
  end

  defp forget(%{pid_ref: ref} = state) do
    if ref, do: Process.demonitor(ref, [:flush])
    gone(state)
  end

  # No process, so nothing to answer or wait for.
  defp gone(state),
    do: %{drop_requests(state) | pid: nil, pid_ref: nil, busy: nil, abandoned: false}

  defp live?(%{pid: pid}), do: is_pid(pid) and Process.alive?(pid)

  defp add_request(%{abandoned: true} = state, id, _tool, _input, _at) do
    answer(state.pid, id, {:deny, @turn_over}, nil)
    state
  end

  defp add_request(%{requests: requests} = state, id, _tool, _input, _at)
       when length(requests) >= @max_requests do
    answer(state.pid, id, {:deny, @over_limit}, nil)
    state
  end

  defp add_request(state, id, tool, input, at) do
    key = make_ref()
    timer = Process.send_after(self(), {:permission_expired, key}, state.request_timeout)
    request = %{key: key, timer: timer, id: id, tool: tool, input: input, requested_at: at}
    %{state | requests: state.requests ++ [request]}
  end

  defp request_fields(request), do: Map.take(request, [:id, :tool, :input, :requested_at])

  # `{request, others}` for the first request `match?` accepts, else nil.
  defp pop_request(requests, match?) do
    case Enum.split_while(requests, &(not match?.(&1))) do
      {before, [request | rest]} -> {request, before ++ rest}
      {_all, []} -> nil
    end
  end

  # The CLI withdrew the request.
  defp cancel_request(state, id) do
    case pop_request(state.requests, &(&1.id == id)) do
      {request, rest} ->
        Process.cancel_timer(request.timer)
        %{state | requests: rest}

      nil ->
        state
    end
  end

  defp drop_requests(state) do
    Enum.each(state.requests, &Process.cancel_timer(&1.timer))
    %{state | requests: []}
  end

  # The turn is over here but maybe not in the CLI: deny what it is waiting on,
  # and what it still asks for, so that it can settle.
  defp abandon(state) do
    Enum.each(state.requests, &answer(state.pid, &1.id, {:deny, @turn_over}, nil))
    state = state |> unmonitor_turn() |> drop_requests()
    %{state | abandoned: is_pid(state.pid)}
  end

  defp unmonitor_turn(%{turn_ref: ref} = state) do
    if ref, do: Process.demonitor(ref, [:flush])
    %{state | turn_ref: nil}
  end

  # Answers from a separate process, so a session that does not reply never
  # blocks the holder, and a caller that gives up cannot lose an answer whose
  # entry is already gone. Replies to `from` when there is one.
  defp answer(pid, id, decision, from) do
    spawn(fn ->
      result =
        try do
          DuplexSession.respond_to_permission(pid, id, decision)
        catch
          :exit, _reason -> {:error, :no_active_session}
        end

      if from, do: GenServer.reply(from, answer_result(result))
    end)
  end

  defp answer_result(:ok), do: :ok
  defp answer_result({:error, :no_active_session} = error), do: error

  defp answer_result({:error, %ClaudeWrapper.Error{kind: kind}}),
    do: {:error, {:respond_failed, kind}}

  defp now, do: System.monotonic_time(:millisecond)
end
