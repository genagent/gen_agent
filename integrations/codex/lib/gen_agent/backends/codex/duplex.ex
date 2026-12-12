defmodule GenAgent.Backends.Codex.Duplex do
  @moduledoc false

  use GenServer

  alias CodexWrapper.DuplexSession
  alias CodexWrapper.DuplexSession.TurnResult

  # Older wrapper releases are still supported in per-turn mode.
  @compile {:no_warn_undefined, DuplexSession}
  @settle_ms 10_000
  @request_timeout 30_000
  @call_timeout 40_000

  def start(agent, start_fn), do: GenServer.start(__MODULE__, {agent, start_fn})

  def checkout(holder, start_opts, caller) do
    GenServer.call(holder, {:checkout, start_opts, caller}, @call_timeout)
  catch
    :exit, _reason -> {:error, {:duplex_closed, :holder_down}}
  end

  def busy(holder, pid), do: GenServer.call(holder, {:busy, pid}, @call_timeout)

  def reset(holder), do: GenServer.call(holder, :reset, @call_timeout)

  def stop(holder) do
    GenServer.stop(holder, :normal, @call_timeout)
  catch
    :exit, _reason -> :ok
  end

  def stream(holder, {pid, interrupted?}, prompt, params, thread_id, checkpoint) do
    Stream.resource(
      fn -> {Process.monitor(pid), accept_turn(holder, pid, prompt, params)} end,
      fn
        {ref, :done} ->
          {:halt, {ref, :done}}

        {ref, {:error, reason}} ->
          {[{:error, reason}], {ref, :done}}

        {ref, {:ok, turn_id}} = state ->
          case receive_event(pid, ref, thread_id, turn_id, checkpoint, interrupted?) do
            {events, :open} -> {events, state}
            {events, :done} -> {events, {ref, :done}}
          end
      end,
      fn {ref, _} -> unsubscribe(pid, ref) end
    )
  end

  defp accept_turn(holder, pid, prompt, params) do
    case subscribe_and_start(holder, pid, prompt, params) do
      {:error, {:timeout, stage}} = error when stage in [:duplex_start, :duplex_settling] ->
        GenServer.call(holder, {:recycle, pid}, @call_timeout)
        error

      {:ok, _turn_id} = accepted ->
        GenServer.cast(holder, {:accepted, pid, self()})
        accepted

      error ->
        error
    end
  catch
    :exit, _reason -> {:error, {:duplex_closed, :holder_down}}
  end

  defp subscribe_and_start(holder, pid, prompt, params) do
    with :ok <- DuplexSession.subscribe(pid), do: start_turn(holder, pid, prompt, params, nil)
  catch
    :exit, {:timeout, _} -> {:error, {:timeout, :duplex_start}}
    :exit, _reason -> {:error, {:duplex_closed, :session_down}}
  end

  defp start_turn(holder, pid, prompt, params, deadline) do
    case DuplexSession.start_turn(pid, prompt, params: params, request_timeout: @request_timeout) do
      {:error, :turn_in_progress} ->
        retry_busy_turn(holder, pid, prompt, params, deadline)

      {:error, {:session_exit, reason}} ->
        {:error, {:duplex_closed, reason}}

      {:ok, id} when not is_binary(id) ->
        {:error, {:duplex_start_failed, :missing_turn_id}}

      outcome ->
        outcome
    end
  end

  defp retry_busy_turn(holder, pid, prompt, params, deadline) do
    with {:ok, deadline} <- settle_deadline(holder, pid, deadline) do
      Process.sleep(min(25, max(0, deadline - now())))

      if now() < deadline,
        do: start_turn(holder, pid, prompt, params, deadline),
        else: {:error, {:timeout, :duplex_settling}}
    end
  end

  defp settle_deadline(holder, pid, nil), do: busy(holder, pid)
  defp settle_deadline(_holder, _pid, deadline), do: {:ok, deadline}

  defp now, do: System.monotonic_time(:millisecond)

  defp receive_event(pid, ref, thread_id, turn_id, checkpoint, interrupted?) do
    receive do
      {:codex,
       {:turn_completed,
        %{__struct__: TurnResult, turn_id: ^turn_id, thread_id: ^thread_id} = result}} ->
        {[result], :done}

      {:codex, {:notification, method, params} = event} ->
        id = notification_turn_id(method, params)
        notice_thread = params["threadId"] || get_in(params, ["thread", "id"])

        if is_nil(id) and notice_thread == thread_id, do: checkpoint.(thread_id)

        if notice_thread == thread_id and
             (id == turn_id or (is_nil(id) and method == "error" and not interrupted?)),
           do: {[event], :open},
           else: {[], :open}

      {:codex, {:exit, %{reason: reason}}} ->
        {[{:exit, reason}], :done}

      {:DOWN, ^ref, :process, ^pid, _reason} ->
        {[{:exit, :session_down}], :done}

      {:codex, _other} ->
        {[], :open}
    end
  end

  defp notification_turn_id(method, params) when method in ["turn/started", "turn/completed"],
    do: get_in(params, ["turn", "id"])

  defp notification_turn_id(_method, params), do: params["turnId"]

  defp unsubscribe(pid, ref) do
    Process.demonitor(ref, [:flush])
    DuplexSession.unsubscribe(pid)
  catch
    :exit, _reason -> :ok
  end

  @impl true
  def init({agent, start_fn}) do
    Process.flag(:trap_exit, true)

    {:ok,
     %{
       agent_ref: Process.monitor(agent),
       start_fn: start_fn,
       pid: nil,
       pid_ref: nil,
       caller: nil,
       interrupted?: false,
       settle_deadline: nil
     }}
  end

  @impl true
  def handle_call({:checkout, opts, caller}, _from, state) do
    # A new checkout can reach us before the previous caller's DOWN.
    state =
      if state.settle_deadline && now() >= state.settle_deadline,
        do: close(state),
        else: release_caller(state)

    case ensure_session(state, opts) do
      {:ok, state} ->
        {:reply, {:ok, state.pid, state.interrupted?},
         %{state | caller: {caller, Process.monitor(caller)}}}

      {:error, reason, state} ->
        {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:busy, pid}, _from, %{pid: pid} = state) do
    deadline = state.settle_deadline || now() + @settle_ms
    {:reply, {:ok, deadline}, %{state | settle_deadline: deadline}}
  end

  def handle_call({:busy, _pid}, _from, state),
    do: {:reply, {:error, {:duplex_closed, :session_down}}, state}

  def handle_call(:reset, _from, state), do: {:reply, :ok, close(state)}

  def handle_call({:recycle, pid}, _from, %{pid: pid} = state), do: {:reply, :ok, close(state)}
  def handle_call({:recycle, _pid}, _from, state), do: {:reply, :ok, state}

  @impl true
  def handle_cast({:accepted, pid, caller}, %{pid: pid, caller: {caller, _}} = state),
    do: {:noreply, %{state | interrupted?: false, settle_deadline: nil}}

  def handle_cast({:accepted, _pid, _caller}, state), do: {:noreply, state}

  @impl true
  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{agent_ref: ref} = state),
    do: {:stop, :normal, state}

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{pid_ref: ref} = state),
    do: {:noreply, %{state | pid: nil, pid_ref: nil, interrupted?: false, settle_deadline: nil}}

  def handle_info({:DOWN, ref, :process, pid, _reason}, %{caller: {pid, ref}} = state) do
    {:noreply, %{interrupt(state) | caller: nil}}
  end

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state), do: close(state)

  defp ensure_session(state, opts) do
    if is_pid(state.pid) and Process.alive?(state.pid) do
      {:ok, state}
    else
      state = close(state)

      case start_session(state.start_fn, Keyword.put(opts, :owner, self())) do
        {:ok, pid} -> {:ok, %{state | pid: pid, pid_ref: Process.monitor(pid)}}
        {:error, reason} -> {:error, start_error(reason, opts[:thread_id]), state}
      end
    end
  end

  defp start_error({:rpc_error, %{"code" => -32_600, "message" => message}} = reason, id)
       when is_binary(id) do
    if message == "no rollout found for thread id #{id}",
      do: {:session_not_found, id},
      else: {:duplex_start_failed, reason}
  end

  defp start_error(reason, _id), do: {:duplex_start_failed, reason}

  defp start_session(start_fn, opts) do
    case start_fn.(opts) do
      {:ok, pid} when is_pid(pid) -> {:ok, pid}
      {:error, _} = error -> error
      _ -> {:error, :invalid_start_result}
    end
  rescue
    _ -> {:error, :start_raised}
  catch
    :exit, _ -> {:error, :start_exited}
  end

  defp release_caller(%{caller: {_caller, ref}} = state) do
    # A superseded prompt task may still be exiting. Interrupt is a no-op if
    # its turn already completed.
    Process.demonitor(ref, [:flush])
    %{interrupt(state) | caller: nil}
  end

  defp release_caller(state), do: state

  defp interrupt(%{pid: nil} = state), do: state

  defp interrupt(state) do
    case DuplexSession.interrupt(state.pid, 1_000) do
      {:error, :no_active_turn} -> state
      _ -> %{state | interrupted?: true}
    end
  catch
    :exit, _reason -> %{state | interrupted?: true}
  end

  defp close(state) do
    if state.caller, do: Process.demonitor(elem(state.caller, 1), [:flush])
    if state.pid_ref, do: Process.demonitor(state.pid_ref, [:flush])
    if state.pid, do: close_session(state.pid)
    %{state | pid: nil, pid_ref: nil, caller: nil, interrupted?: false, settle_deadline: nil}
  end

  defp close_session(pid) do
    DuplexSession.stop(pid)
  catch
    :exit, _reason -> :ok
  end
end
