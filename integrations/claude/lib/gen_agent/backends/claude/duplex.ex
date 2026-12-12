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
  def start(agent, start_fn) when is_pid(agent) and is_function(start_fn, 1) do
    GenServer.start(__MODULE__, {agent, start_fn})
  end

  @doc false
  # Returns the live duplex pid, or starts one with `start_opts` if there is
  # none. The caller builds `start_opts` from the current session each turn,
  # so the holder keeps no options that a reset could leave stale. `:started`
  # tells the caller the process is new.
  def checkout(holder, start_opts) when is_list(start_opts) do
    GenServer.call(holder, {:checkout, start_opts}, @call_timeout)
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
  def init({agent, start_fn}) do
    # The duplex process is started linked to the holder; its exit must not
    # take the holder down.
    Process.flag(:trap_exit, true)

    {:ok, %{agent_ref: Process.monitor(agent), start_fn: start_fn, pid: nil, pid_ref: nil}}
  end

  @impl GenServer
  def handle_call({:checkout, start_opts}, _from, state) do
    if is_pid(state.pid) and Process.alive?(state.pid) do
      {:reply, {:ok, state.pid, :reused}, state}
    else
      state = forget(state)

      case start_duplex(state, start_opts) do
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

  defp start_duplex(state, start_opts) do
    case state.start_fn.(start_opts ++ [owner: self()]) do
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
