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
  # prompt task only calls `checkout/3` and `retire/2`, so its death cannot
  # affect the process.
  #
  # The holder also subscribes to each process it starts and records the
  # latest session id the CLI reports. A turn killed before it read the init
  # frame never checkpoints that id on the session, so a process started after
  # that turn resumes the recorded id. `reset/1` clears it.

  use GenServer

  alias ClaudeWrapper.{DuplexSession, Result}

  @call_timeout 30_000
  # How long a close waits for the process to exit after killing it.
  @kill_wait_ms 5_000

  @doc false
  def start(agent, start_fn) when is_pid(agent) and is_function(start_fn, 1) do
    GenServer.start(__MODULE__, {agent, start_fn})
  end

  @doc false
  # Returns `{:ok, pid, :reused}` for the live duplex process, or starts one
  # and returns `{:ok, pid, {:started, resume_id}}`. The new process resumes
  # `resume_id` (the caller's, else the recorded one, else nil) with the
  # options `build.(resume_id)` returns. The caller builds them from the current
  # session each turn, so the holder keeps no options a reset could leave stale.
  def checkout(holder, resume_id, build) when is_function(build, 1) do
    GenServer.call(holder, {:checkout, resume_id, build}, @call_timeout)
  catch
    :exit, _reason -> {:error, :holder_down}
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
  def current(holder) do
    GenServer.call(holder, :current, @call_timeout)
  catch
    :exit, _reason -> nil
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
  def init({agent, start_fn}) do
    # The duplex process is started linked to the holder; its exit must not
    # take the holder down.
    Process.flag(:trap_exit, true)

    {:ok,
     %{
       agent_ref: Process.monitor(agent),
       start_fn: start_fn,
       pid: nil,
       pid_ref: nil,
       session_id: nil
     }}
  end

  @impl GenServer
  def handle_call({:checkout, resume_id, build}, _from, state) do
    if is_pid(state.pid) and Process.alive?(state.pid) do
      {:reply, {:ok, state.pid, :reused}, state}
    else
      state = forget(state)
      resume_id = resume_id || state.session_id

      case start_duplex(state, build, resume_id) do
        {:ok, pid, ref} ->
          {:reply, {:ok, pid, {:started, resume_id}}, %{state | pid: pid, pid_ref: ref}}

        {:error, _reason} = error ->
          {:reply, error, state}
      end
    end
  end

  def handle_call({:retire, pid}, _from, %{pid: pid} = state) when is_pid(pid),
    do: {:reply, :ok, close(state)}

  def handle_call({:retire, _pid}, _from, state), do: {:reply, :ok, state}

  def handle_call(:current, _from, state), do: {:reply, state.pid, state}

  def handle_call(:reset, _from, state) do
    state = close(state)
    # close/1 waited for the process to exit, so every frame it sent is
    # already here. Drop them so none records the old conversation's id.
    drop_frames()
    {:reply, :ok, %{state | session_id: nil}}
  end

  @impl GenServer
  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{agent_ref: ref} = state),
    do: {:stop, :normal, state}

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{pid_ref: ref} = state),
    do: {:noreply, %{state | pid: nil, pid_ref: nil}}

  def handle_info({:claude, frame}, state) do
    case frame_session_id(frame) do
      nil -> {:noreply, state}
      session_id -> {:noreply, %{state | session_id: session_id}}
    end
  end

  def handle_info(_message, state), do: {:noreply, state}

  @impl GenServer
  def terminate(_reason, state) do
    close(state)
    :ok
  end

  defp frame_session_id({:system_init, session_id}) when is_binary(session_id), do: session_id

  defp frame_session_id({tag, %Result{session_id: session_id}})
       when tag in [:result, :unsolicited_result] and is_binary(session_id),
       do: session_id

  defp frame_session_id(_frame), do: nil

  defp start_duplex(state, build, resume_id) do
    case state.start_fn.(build.(resume_id) ++ [owner: self()]) do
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
  # live processes. A process that does not close in time is killed, and the
  # wait after that is bounded too.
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

    state
  end

  defp close(state), do: state

  defp forget(%{pid_ref: ref} = state) do
    if ref, do: Process.demonitor(ref, [:flush])
    %{state | pid: nil, pid_ref: nil}
  end

  defp drop_frames do
    receive do
      {:claude, _frame} -> drop_frames()
    after
      0 -> :ok
    end
  end
end
