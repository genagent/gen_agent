defmodule GenAgent.Backends.Claude.Duplex do
  @moduledoc false

  # Per-agent holder of the `ClaudeWrapper.DuplexSession` used in `mode: :duplex`.
  #
  # The backend session is a plain value, and GenAgent keeps the session a turn
  # returns only when the prompt task finishes on its own: an interrupted or
  # timed-out turn would lose a pid stored on it. The holder's pid is stored
  # instead. It is started (unlinked) in the agent process, monitors the agent,
  # and owns the duplex process: it starts it on `checkout/2`, notices its death,
  # and closes it on `reset/1`, `stop/1` or the agent's death. The prompt task
  # only calls `checkout/2`, so its death cannot affect the process.

  use GenServer

  alias ClaudeWrapper.DuplexSession

  @call_timeout 30_000

  @doc false
  def start(agent, build_opts, start_fn)
      when is_pid(agent) and is_function(build_opts, 1) and is_function(start_fn, 1) do
    GenServer.start(__MODULE__, {agent, build_opts, start_fn})
  end

  @doc false
  # Returns the live duplex pid, starting one (resuming `resume_id` when given)
  # if there is none. `:started` tells the caller the process is new.
  def checkout(holder, resume_id) do
    GenServer.call(holder, {:checkout, resume_id}, @call_timeout)
  catch
    :exit, _reason -> {:error, :holder_down}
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
  def init({agent, build_opts, start_fn}) do
    # The duplex process is started linked to the holder; its exit must not
    # take the holder down.
    Process.flag(:trap_exit, true)

    {:ok,
     %{
       agent_ref: Process.monitor(agent),
       build_opts: build_opts,
       start_fn: start_fn,
       pid: nil,
       pid_ref: nil
     }}
  end

  @impl GenServer
  def handle_call({:checkout, resume_id}, _from, state) do
    if is_pid(state.pid) and Process.alive?(state.pid) do
      {:reply, {:ok, state.pid, :reused}, state}
    else
      state = forget(state)

      case start_duplex(state, resume_id) do
        {:ok, pid} ->
          {:reply, {:ok, pid, :started}, %{state | pid: pid, pid_ref: Process.monitor(pid)}}

        {:error, _reason} = error ->
          {:reply, error, state}
      end
    end
  end

  def handle_call(:current, _from, state), do: {:reply, state.pid, state}

  def handle_call(:reset, _from, state), do: {:reply, :ok, close(state)}

  @impl GenServer
  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{agent_ref: ref} = state),
    do: {:stop, :normal, state}

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{pid_ref: ref} = state),
    do: {:noreply, %{state | pid: nil, pid_ref: nil}}

  def handle_info(_message, state), do: {:noreply, state}

  @impl GenServer
  def terminate(_reason, state) do
    close(state)
    :ok
  end

  defp start_duplex(state, resume_id) do
    opts = state.build_opts.(resume_id) ++ [owner: self()]

    case state.start_fn.(opts) do
      {:ok, pid} when is_pid(pid) -> {:ok, pid}
      {:error, reason} -> {:error, reason}
      other -> {:error, {:invalid_start_result, other}}
    end
  rescue
    e -> {:error, {:start_raised, Exception.message(e)}}
  catch
    :exit, reason -> {:error, {:start_exited, reason}}
  end

  defp close(%{pid: pid} = state) when is_pid(pid) do
    state = forget(state)

    try do
      DuplexSession.close(pid)
    catch
      :exit, _reason -> :ok
    end

    state
  end

  defp close(state), do: state

  defp forget(%{pid_ref: ref} = state) do
    if ref, do: Process.demonitor(ref, [:flush])
    %{state | pid: nil, pid_ref: nil}
  end
end
