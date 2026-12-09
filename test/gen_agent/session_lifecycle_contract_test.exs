defmodule GenAgent.SessionLifecycleContractTest do
  use ExUnit.Case, async: true

  alias GenAgent.Event

  defmodule Agent do
    use GenAgent

    @impl true
    def init_agent(opts), do: {:ok, opts, %{}}

    @impl true
    def handle_response(_ref, _response, state), do: {:noreply, state}
  end

  defmodule Backend do
    @behaviour GenAgent.Backend

    @impl true
    def start_session(opts) do
      observer = Keyword.fetch!(opts, :observer)
      send(observer, {:started, opts})
      {:ok, %{observer: observer, turns: 0}}
    end

    @impl true
    def prompt(session, prompt) do
      send(session.observer, {:prompt, prompt, session.turns})
      {:ok, [Event.new(:result, %{text: prompt})], %{session | turns: session.turns + 1}}
    end

    @impl true
    def terminate_session(session) do
      send(session.observer, {:terminated, session.turns})
      :ok
    end
  end

  defmodule ResumableBackend do
    @behaviour GenAgent.Backend

    @impl true
    defdelegate start_session(opts), to: Backend

    @impl true
    def resume_session(session_id, opts) do
      observer = Keyword.fetch!(opts, :observer)
      send(observer, {:resumed, session_id, opts})
      Keyword.get(opts, :resume_reply, {:ok, %{observer: observer, turns: 3}})
    end

    @impl true
    defdelegate prompt(session, prompt), to: Backend

    @impl true
    def reset_session(session), do: {:ok, %{session | turns: 0}}

    @impl true
    defdelegate terminate_session(session), to: Backend
  end

  test "resume uses the stored session on the first turn and forwards only backend options" do
    name = {:session_lifecycle, make_ref()}
    observer = self()

    assert {:ok, pid} =
             GenAgent.start_agent(Agent,
               name: name,
               backend: ResumableBackend,
               resume: "stored-session",
               observer: observer
             )

    on_exit(fn -> if Process.alive?(pid), do: GenAgent.stop(name) end)

    assert_receive {:resumed, "stored-session", [observer: ^observer]}
    refute_received {:started, _opts}
    assert {:ok, %{text: "continued"}} = GenAgent.ask(name, "continued")
    assert_receive {:prompt, "continued", 3}
  end

  test "resume fails startup when the backend does not support it" do
    name = {:session_lifecycle, make_ref()}

    assert {:error, {:backend_start_failed, {:resume_unsupported, Backend}}} =
             GenAgent.start_agent(Agent,
               name: name,
               backend: Backend,
               resume: "stored-session",
               observer: self()
             )

    refute_received {:started, _opts}
  end

  test "resume rejects invalid session IDs before backend startup" do
    for resume <- ["", false, 123] do
      assert {:error, {:init_failed, :error, ArgumentError}} =
               GenAgent.start_agent(Agent,
                 name: {:session_lifecycle, make_ref()},
                 backend: ResumableBackend,
                 observer: self(),
                 resume: resume
               )
    end

    refute_received {:started, _opts}
    refute_received {:resumed, _id, _opts}
  end

  test "resume wraps backend errors and malformed replies as startup failures" do
    for {reply, reason} <- [
          {{:error, :session_missing}, :session_missing},
          {:malformed, :malformed}
        ] do
      assert {:error, {:backend_start_failed, ^reason}} =
               GenAgent.start_agent(Agent,
                 name: {:session_lifecycle, make_ref()},
                 backend: ResumableBackend,
                 observer: self(),
                 resume: "stored-session",
                 resume_reply: reply
               )
    end

    refute_received {:started, _opts}
  end

  test "a resumable backend starts a fresh session when resume is absent or nil" do
    observer = self()

    for resume_opts <- [[], [resume: nil]] do
      name = {:session_lifecycle, make_ref()}
      opts = [name: name, backend: ResumableBackend, observer: observer] ++ resume_opts

      assert {:ok, pid} = GenAgent.start_agent(Agent, opts)
      on_exit(fn -> if Process.alive?(pid), do: GenAgent.stop(name) end)

      assert_receive {:started, [observer: ^observer]}
      refute_received {:resumed, _id, _opts}
    end
  end

  test "a caller-owned child spec resumes and the session can then be reset" do
    name = {:session_lifecycle, make_ref()}
    observer = self()
    task_supervisor = start_supervised!(Task.Supervisor)

    spec =
      GenAgent.child_spec(Agent,
        name: name,
        backend: ResumableBackend,
        task_supervisor: task_supervisor,
        observer: observer,
        resume: "stored-session"
      )

    start_supervised!(spec)
    assert_receive {:resumed, "stored-session", [observer: ^observer]}
    refute_received {:started, _opts}
    assert {:ok, %{text: "continued"}} = GenAgent.ask(name, "continued")
    assert_receive {:prompt, "continued", 3}
    assert :ok = GenAgent.reset_session(name)
    assert {:ok, %{text: "fresh"}} = GenAgent.ask(name, "fresh")
    assert_receive {:prompt, "fresh", 0}
  end

  test "the updated backend session is reused and passed to termination" do
    name = {:session_lifecycle, make_ref()}
    observer = self()
    {:ok, pid} = GenAgent.start_agent(Agent, name: name, backend: Backend, observer: observer)
    on_exit(fn -> if Process.alive?(pid), do: GenAgent.stop(name) end)

    assert_receive {:started, [observer: ^observer]}
    assert {:ok, %{text: "one"}} = GenAgent.ask(name, "one")
    assert_receive {:prompt, "one", 0}

    assert {:ok, %{text: "two"}} = GenAgent.ask(name, "two")
    assert_receive {:prompt, "two", 1}

    assert :ok = GenAgent.stop(name)
    assert_receive {:terminated, 2}
  end
end
