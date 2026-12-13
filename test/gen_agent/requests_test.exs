defmodule GenAgent.RequestsTest do
  use ExUnit.Case, async: true

  @moduletag capture_log: true

  alias GenAgent.Backends.Mock
  alias GenAgent.Event
  alias GenAgent.Request
  alias GenAgent.Support.TestAgent

  # Pending requests live in a process the session points at. Each entry is
  # tied to the turn task that asked, so a request dies with its turn.
  defmodule Backend do
    @behaviour GenAgent.Backend

    @impl true
    def start_session(opts) do
      {:ok, store} = Agent.start_link(fn -> %{} end)
      {:ok, %{observer: opts[:observer], store: store, list: opts[:list]}}
    end

    @impl true
    def prompt(session, "ask:" <> id) do
      request = %Request{
        id: id,
        kind: :tool_permission,
        tool: "secret-tool",
        input: %{"command" => "secret-input"},
        requested_at: DateTime.utc_now()
      }

      task = self()
      Agent.update(session.store, &Map.put(&1, id, {request, task}))
      send(session.observer, {:asked, id, task})

      receive do
        {:decision, decision} ->
          send(session.observer, {:decided, id, decision})
          {:ok, [Event.new(:result, %{text: "done"})], session}
      end
    end

    def prompt(session, text), do: {:ok, [Event.new(:result, %{text: text})], session}

    @impl true
    def pending_requests(%{list: nil} = session) do
      pending =
        for {_, {request, task}} <- Agent.get(session.store, & &1), Process.alive?(task) do
          request
        end

      {:ok, pending}
    end

    def pending_requests(%{list: :slow}), do: Process.sleep(:infinity)
    def pending_requests(%{list: :error}), do: {:error, :offline}
    def pending_requests(%{list: :invalid}), do: {:ok, [%{}]}
    def pending_requests(%{list: :bare}), do: []

    @impl true
    def respond(session, id, decision) do
      send(session.observer, {:respond, id, decision, self()})

      case id do
        "gate" ->
          receive do
            :release -> :ok
          end

        "slow" ->
          Process.sleep(:infinity)

        "raise" ->
          raise "secret-raise"

        "exit" ->
          Process.exit(self(), :kill)

        "invalid" ->
          {:ok, "secret-return"}

        "error" ->
          {:error, {:provider, "secret-error"}}

        _ ->
          answer(session.store, id, decision)
      end
    end

    defp answer(store, id, decision) do
      case Agent.get_and_update(store, &Map.pop(&1, id)) do
        {_request, task} ->
          if Process.alive?(task) do
            send(task, {:decision, decision})
            :ok
          else
            {:error, :unknown_request}
          end

        nil ->
          {:error, :unknown_request}
      end
    end

    @impl true
    def deliver(_session, _text, _opts), do: {:ok, %{}}

    @impl true
    def reset_session(session), do: {:ok, session}

    @impl true
    def terminate_session(_session), do: :ok
  end

  defmodule ListOnly do
    def pending_requests(_session), do: {:ok, []}
  end

  defmodule Host do
    use GenAgent

    @impl true
    def init_agent(opts), do: {:ok, Keyword.take(opts, [:observer, :list]), nil}

    @impl true
    def handle_response(_ref, _response, state), do: {:noreply, state}

    @impl true
    def handle_event(:halt, state), do: {:halt, state}
    def handle_event(:generate, state), do: {:prompt, "generated", state}
  end

  defp start_agent(opts \\ []) do
    name = Keyword.get(opts, :name, "requests-#{System.unique_integer([:positive])}")
    backend = Keyword.get(opts, :backend, Backend)
    module = if backend == Mock, do: TestAgent, else: Host
    opts = Keyword.merge([name: name, backend: backend, observer: self()], opts)
    {:ok, _} = GenAgent.start_agent(module, opts)
    on_exit(fn -> if GenAgent.whereis(name), do: GenAgent.stop(name) end)
    name
  end

  defp ask(name, id) do
    {:ok, ref} = GenAgent.tell_with_completion(name, "ask:" <> id)
    assert_receive {:asked, ^id, task}
    {ref, task}
  end

  defp submit(name, message), do: :gen_statem.send_request(GenAgent.whereis(name), message)

  defp response(request) do
    assert {:reply, reply} = :gen_statem.receive_response(request, 5_000)
    reply
  end

  defp gate(name) do
    request = submit(name, {:respond, "gate", :allow})
    assert_receive {:respond, "gate", :allow, worker}
    {request, worker}
  end

  defp observe(name) do
    handler = "requests-#{System.unique_integer([:positive])}"
    events = for event <- [:responded, :respond_failed], do: [:gen_agent, :request, event]
    :ok = :telemetry.attach_many(handler, events, &__MODULE__.forward/4, {self(), name})
    on_exit(fn -> :telemetry.detach(handler) end)
  end

  def forward(event, measurements, %{agent: name} = metadata, {test, name}),
    do: send(test, {:telemetry, List.last(event), measurements, metadata})

  def forward(_event, _measurements, _metadata, _config), do: :ok

  for {label, decision} <- [
        allow: :allow,
        allow_with_input: {:allow, %{"command" => "ls"}},
        deny: {:deny, "not now"}
      ] do
    test "lists and answers once during a running turn: #{label}" do
      name = start_agent()
      {ref, _} = ask(name, "r1")

      assert {:ok, [%Request{id: "r1", kind: :tool_permission, raw: %{}}]} =
               GenAgent.pending_requests(name)

      decision = unquote(Macro.escape(decision))
      assert :ok = GenAgent.respond(name, "r1", decision)
      assert_receive {:decided, "r1", ^decision}
      assert_receive {:gen_agent, :completion, ^name, ^ref, {:ok, _}}
      assert {:error, :unknown_request} = GenAgent.respond(name, "r1", :allow)
      assert {:ok, []} = GenAgent.pending_requests(name)
    end
  end

  test "a reply that loses to interrupt or a replacement agent has no effect" do
    name = start_agent()
    ask(name, "r1")
    assert {:ok, [_]} = GenAgent.pending_requests(name)
    GenAgent.interrupt(name)
    assert {:error, :unknown_request} = GenAgent.respond(name, "r1", :allow)
    assert :ok = GenAgent.reset_session(name)

    :ok = GenAgent.stop(name)
    start_agent(name: name)
    assert {:error, :unknown_request} = GenAgent.respond(name, "r1", :allow)
    refute_received {:decided, _, _}
  end

  test "rejects invalid ids and decisions without calling the backend" do
    name = start_agent()

    for id <- ["", nil, :r1] do
      assert {:error, :invalid_request_id} = GenAgent.respond(name, id, :allow)
    end

    for decision <- [:deny, nil, {:allow, []}, {:deny, :no}, {:allow, %{}, 1}] do
      assert {:error, :invalid_decision} = GenAgent.respond(name, "r1", decision)
    end

    refute_received {:respond, _, _, _}
  end

  test "reports unsupported backends, unknown agents and halted agents" do
    observe_name = "requests-#{System.unique_integer([:positive])}"
    observe(observe_name)
    name = start_agent(name: observe_name, backend: Mock)
    assert {:error, :unsupported} = GenAgent.pending_requests(name)
    assert {:error, :unsupported} = GenAgent.respond(name, "r1", :allow)
    assert_receive {:telemetry, :respond_failed, _, %{reason_kind: :unsupported}}

    assert {:error, :not_found} = GenAgent.pending_requests("requests-missing")
    assert {:error, :not_found} = GenAgent.respond("requests-missing", "r1", :allow)

    halted = start_agent()
    assert :ok = GenAgent.notify_ack(halted, :halt)
    assert {:error, :halted} = GenAgent.pending_requests(halted)
    assert {:error, :halted} = GenAgent.respond(halted, "r1", :allow)
  end

  test "supports?/2 needs both callbacks" do
    assert GenAgent.Backend.supports?(Backend, :requests)
    refute GenAgent.Backend.supports?(ListOnly, :requests)
    refute GenAgent.Backend.supports?(Mock, :requests)
    refute GenAgent.Backend.supports?(NoSuchBackend, :requests)
  end

  test "passes backend errors through and wraps other respond failures" do
    name = "requests-#{System.unique_integer([:positive])}"
    observe(name)
    start_agent(name: name)

    for {id, error, kind} <- [
          {"error", {:provider, "secret-error"}, :backend_error},
          {"invalid", {:respond_failed, :invalid_return}, :invalid_return},
          {"exit", {:respond_failed, :exit}, :exit},
          {"raise", {:respond_failed, {:error, RuntimeError}}, :crash}
        ] do
      assert {:error, ^error} = GenAgent.respond(name, id, {:deny, "secret-reason"})
      assert_receive {:telemetry, :respond_failed, _, %{reason_kind: ^kind}}
    end

    # Never retried.
    for id <- ["error", "invalid", "exit", "raise"] do
      assert_received {:respond, ^id, _, _}
    end

    refute_received {:respond, _, _, _}
  end

  for {list, error} <- [
        error: :offline,
        invalid: {:pending_requests_failed, :invalid_return},
        bare: {:pending_requests_failed, :invalid_return},
        slow: {:pending_requests_failed, :timeout}
      ] do
    test "pending_requests failure: #{list}" do
      name = start_agent(list: unquote(list))
      assert {:error, unquote(Macro.escape(error))} = GenAgent.pending_requests(name)
    end
  end

  test "a slow respond hits the time limit without blocking the agent" do
    name = "requests-#{System.unique_integer([:positive])}"
    observe(name)
    start_agent(name: name)
    {ref, _} = ask(name, "r1")
    slow = submit(name, {:respond, "slow", :allow})
    assert_receive {:respond, "slow", :allow, worker}
    monitor = Process.monitor(worker)
    assert %{state: :processing} = GenAgent.status(name, 500)

    assert {:error, {:respond_failed, :timeout}} = response(slow)
    assert_receive {:DOWN, ^monitor, :process, ^worker, _}
    assert_receive {:telemetry, :respond_failed, _, %{reason_kind: :timeout}}

    assert :ok = GenAgent.respond(name, "r1", :allow)
    assert_receive {:gen_agent, :completion, ^name, ^ref, {:ok, _}}
  end

  test "stopping the agent replies to active and queued calls" do
    name = "requests-#{System.unique_integer([:positive])}"
    observe(name)
    start_agent(name: name)
    {active, worker} = gate(name)
    monitor = Process.monitor(worker)
    queued = submit(name, {:respond, "queued", {:deny, "secret-reason"}})
    listing = submit(name, :pending_requests)
    assert %{state: :idle} = GenAgent.status(name)
    assert :ok = GenAgent.stop(name)

    for request <- [active, queued, listing] do
      assert {:error, {:agent_terminated, :shutdown}} = response(request)
    end

    assert_receive {:DOWN, ^monitor, :process, ^worker, _}

    for decision <- [:allow, :deny] do
      assert_receive {:telemetry, :respond_failed, _,
                      %{decision: ^decision, reason_kind: :agent_terminated}}
    end

    refute_received {:respond, "queued", _, _}
  end

  test "shares the delivery queue, holds back reset and reports a full queue" do
    name = start_agent()
    {active, worker} = gate(name)
    queued = for n <- 1..16, do: submit(name, {:respond, "q#{n}", :allow})

    assert {:error, :requests_busy} = GenAgent.respond(name, "over", :allow)
    assert {:error, :requests_busy} = GenAgent.pending_requests(name)
    assert {:error, :deliver_busy} = GenAgent.deliver(name, "text", mode: :context)
    assert {:error, :busy} = GenAgent.reset_session(name)

    send(worker, :release)
    assert :ok = response(active)
    for request <- queued, do: assert({:error, :unknown_request} = response(request))
    assert {:ok, []} = GenAgent.pending_requests(name)
    refute_received {:respond, "over", _, _}
  end

  test "a waiting turn closes admission" do
    name = start_agent()
    {_, worker} = gate(name)
    assert :ok = GenAgent.notify_ack(name, :generate)
    assert {:error, :requests_busy} = GenAgent.respond(name, "later", :allow)
    send(worker, :release)
  end

  test "telemetry carries no request content" do
    name = "requests-#{System.unique_integer([:positive])}"
    observe(name)
    start_agent(name: name)
    ask(name, "secret-id")

    assert :ok = GenAgent.respond(name, "secret-id", {:deny, "secret-reason"})
    assert_receive {:telemetry, :responded, measurements, metadata}
    assert [:system_time] = Map.keys(measurements)
    assert metadata == %{agent: name, backend: Backend, decision: :deny}

    assert {:error, :unknown_request} =
             GenAgent.respond(name, "secret-id", {:allow, %{"k" => "secret-input"}})

    assert_receive {:telemetry, :respond_failed, _, metadata}

    assert metadata == %{
             agent: name,
             backend: Backend,
             decision: :allow,
             reason_kind: :unknown_request
           }
  end
end
