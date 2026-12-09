defmodule GenAgent.ResetSessionTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias GenAgent.Backend.Error
  alias GenAgent.Backends.Mock
  alias GenAgent.Event
  alias GenAgent.Support.TestAgent

  defmodule ResetBackend do
    @behaviour GenAgent.Backend

    @impl true
    def start_session(_opts), do: {:ok, %{turns: 0}}

    @impl true
    def resume_session(id, opts), do: {:ok, %{turns: 0, id: id, scripts: opts[:scripts] || []}}

    @impl true
    def prompt(%{id: id, scripts: scripts} = session, prompt) do
      Enum.each(scripts, fn before_error -> before_error.() end)
      kind = if prompt == "other error", do: :provider_error, else: :session_not_found
      reason = Error.new(:codex, kind, %{session_id: id})
      {:ok, [Event.new(:error, %{reason: reason})], session}
    end

    def prompt(session, _prompt) do
      event = Event.new(:result, %{text: Integer.to_string(session.turns)})
      {:ok, [event], %{session | turns: session.turns + 1}}
    end

    @impl true
    def reset_session(%{id: "unresettable"}), do: {:error, "private reset details"}
    def reset_session(%{id: "raising"}), do: raise("private reset details")
    def reset_session(_session), do: start_session([])

    @impl true
    def terminate_session(_session), do: :ok
  end

  defmodule UnsupportedResetBackend do
    @behaviour GenAgent.Backend

    @impl true
    defdelegate start_session(opts), to: ResetBackend
    @impl true
    defdelegate resume_session(id, opts), to: ResetBackend
    @impl true
    defdelegate prompt(session, prompt), to: ResetBackend
    @impl true
    defdelegate terminate_session(session), to: ResetBackend
  end

  setup do
    name = "reset-session-#{System.unique_integer([:positive])}"

    on_exit(fn ->
      if GenAgent.whereis(name), do: GenAgent.stop(name)
    end)

    %{name: name}
  end

  test "reset replaces backend context while keeping callback state", %{name: name} do
    assert {:ok, _pid} = GenAgent.start_agent(TestAgent, name: name, backend: ResetBackend)

    assert {:ok, %{text: "0"}} = GenAgent.ask(name, "one")
    assert {:ok, %{text: "1"}} = GenAgent.ask(name, "two")
    assert :ok = GenAgent.reset_session(name)
    assert {:ok, %{text: "0"}} = GenAgent.ask(name, "three")
    assert length(GenAgent.status(name).agent_state.responses) == 3
  end

  test "a missing resume session resets backend context after reporting the failure", %{
    name: name
  } do
    assert {:ok, _pid} =
             GenAgent.start_agent(TestAgent, name: name, backend: ResetBackend, resume: "gone")

    assert {:error,
            %Error{kind: :session_not_found, retryable?: false, raw: %{session_id: "gone"}}} =
             GenAgent.ask(name, "one")

    assert {:ok, %{text: "0"}} = GenAgent.ask(name, "two")
    assert length(GenAgent.status(name).agent_state.responses) == 1
  end

  test "queued prompts and an error callback retry use the fresh session", %{name: name} do
    owner = self()

    hold = fn ->
      send(owner, {:waiting, self()})

      receive do
        :release -> :ok
      end
    end

    assert {:ok, _pid} =
             GenAgent.start_agent(TestAgent,
               name: name,
               backend: ResetBackend,
               resume: "gone",
               scripts: [hold],
               error_handler: fn _, %Error{kind: :session_not_found}, state ->
                 {:prompt, "explicit retry", state}
               end
             )

    assert {:ok, first} = GenAgent.tell_with_completion(name, "first")
    assert_receive {:waiting, task}
    assert {:ok, queued} = GenAgent.tell_with_completion(name, "queued")
    send(task, :release)

    assert_receive {:gen_agent, :completion, ^name, ^first, {:ok, %{text: "0"}}}
    assert_receive {:gen_agent, :completion, ^name, ^queued, {:ok, %{text: "1"}}}
  end

  test "other errors preserve the current backend session", %{name: name} do
    assert {:ok, _pid} =
             GenAgent.start_agent(TestAgent, name: name, backend: ResetBackend, resume: "gone")

    assert {:error, %Error{kind: :provider_error}} = GenAgent.ask(name, "other error")
    assert {:error, %Error{kind: :session_not_found}} = GenAgent.ask(name, "still resumed")
    assert {:ok, %{text: "0"}} = GenAgent.ask(name, "now fresh")
  end

  for {backend, id, category} <- [
        {ResetBackend, "unresettable", "failed"},
        {ResetBackend, "raising", "failed"},
        {UnsupportedResetBackend, "gone", "unsupported"}
      ] do
    @tag backend: backend, resume_id: id, category: category
    test "a #{id} reset on #{inspect(backend)} logs a warning and preserves the turn error",
         context do
      %{name: name, backend: backend, resume_id: id, category: category} = context

      assert {:ok, _pid} =
               GenAgent.start_agent(TestAgent, name: name, backend: backend, resume: id)

      log =
        capture_log([level: :warning], fn ->
          for prompt <- ["first", "second"] do
            assert {:error, %Error{kind: :session_not_found, raw: %{session_id: ^id}}} =
                     GenAgent.ask(name, prompt)
          end
        end)

      assert log =~ "after session_not_found (#{category})"
      refute log =~ "private reset details"
    end
  end

  test "unsupported and active resets leave the current session alone", %{name: name} do
    scripts = [Mock.gate(:active, [Event.new(:result, %{text: "done"})])]

    assert {:ok, _pid} =
             GenAgent.start_agent(TestAgent, name: name, backend: Mock, scripts: scripts)

    assert {:error, :unsupported} = GenAgent.reset_session(name)
    assert {:ok, ref} = GenAgent.tell_with_completion(name, "go")
    assert_receive {:mock_blocked, :active, task_pid}
    assert {:error, :busy} = GenAgent.reset_session(name)
    send(task_pid, {:mock_release, :active})
    assert_receive {:gen_agent, :completion, ^name, ^ref, {:ok, %{text: "done"}}}
  end

  test "Client.reset_session/2 resets the exact PID", %{name: name} do
    assert {:ok, pid} = GenAgent.start_agent(TestAgent, name: name, backend: ResetBackend)

    assert {:ok, %{text: "0"}} = GenAgent.ask(name, "one")
    assert :ok = GenAgent.Client.reset_session(pid)
    assert {:ok, %{text: "0"}} = GenAgent.ask(name, "two")

    assert_raise ArgumentError, fn -> GenAgent.Client.reset_session(name) end
    :ok = GenAgent.stop(name)
    assert {:noproc, _} = catch_exit(GenAgent.Client.reset_session(pid))
  end

  test "missing agents return not_found" do
    assert {:error, :not_found} = GenAgent.reset_session("missing-reset-agent")
  end
end
