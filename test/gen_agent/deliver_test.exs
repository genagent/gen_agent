defmodule GenAgent.DeliverTest do
  use ExUnit.Case, async: true

  alias GenAgent.Backends.Mock
  alias GenAgent.Event
  alias GenAgent.Support.TestAgent

  defmodule Backend do
    @behaviour GenAgent.Backend

    @impl true
    def start_session(opts), do: {:ok, %{observer: opts[:observer], id: nil}}

    @impl true
    def prompt(session, text), do: {:ok, [Event.new(:result, %{text: text})], session}

    @impl true
    def prompt(session, "hold", %{checkpoint: checkpoint}) do
      stream =
        Stream.map([:text, :usage, :result], fn
          :text ->
            Event.new(:text, %{text: "started"})

          :usage ->
            :ok = checkpoint.("checkpoint")
            send(session.observer, {:waiting, self()})

            receive do
              :release -> Event.new(:usage, %{input_tokens: 12, output_tokens: 3})
            end

          :result ->
            Event.new(:result, %{text: "done"})
        end)

      {:ok, stream, %{session | id: "finished"}}
    end

    def prompt(session, text, _), do: prompt(session, text)

    @impl true
    def checkpoint_session(session, id), do: %{session | id: id}

    @impl true
    def deliver(session, text, opts) do
      send(session.observer, {:delivery, session.id, text, opts, self()})

      case text do
        "unsupported" -> {:error, :unsupported}
        "raise" -> raise "private"
        "exit" -> exit({:private, text})
        "kill" -> Process.exit(self(), :kill)
        "slow" -> Process.sleep(:infinity)
        "invalid" -> {:ok, "private"}
        _ -> {:ok, %{joined_running_turn: opts[:mode] == :join}}
      end
    end

    @impl true
    def terminate_session(_session), do: :ok
  end

  defmodule Agent do
    use GenAgent

    @impl true
    def init_agent(opts), do: {:ok, Keyword.take(opts, [:observer]), opts[:observer]}

    @impl true
    def handle_response(_ref, _response, state), do: {:noreply, state}

    @impl true
    def handle_event(:halt, state), do: {:halt, state}

    def handle_event(event, state) do
      send(state, {:handled, event})
      {:noreply, state}
    end
  end

  defp start_agent(backend \\ Backend) do
    name = "deliver-#{System.unique_integer([:positive])}"
    module = if backend == Mock, do: TestAgent, else: Agent
    {:ok, _} = GenAgent.start_agent(module, name: name, backend: backend, observer: self())
    on_exit(fn -> if GenAgent.whereis(name), do: GenAgent.stop(name) end)
    name
  end

  test "joins using the original session across checkpoints and preserves the running request" do
    name = start_agent()

    assert {:ok, ref} =
             GenAgent.tell_with_completion(name, "hold", self(), 5000, stream_to: self())

    assert_receive {:waiting, task}
    assert_receive {:gen_agent, :event, ^name, ^ref, %Event{kind: :text}}

    assert {:ok, %{joined_running_turn: true}} =
             GenAgent.deliver(name, "fact", from: "ci", timeout: 1000)

    assert_receive {:delivery, nil, "fact", [mode: :join, from: "ci"], worker}
    assert worker != task
    assert {:ok, _} = GenAgent.deliver(name, "more", mode: :context)
    assert_receive {:delivery, nil, "more", [mode: :join, from: nil], _}
    assert %{current_request: ^ref, queued: 0} = GenAgent.status(name)
    send(task, :release)
    assert_receive {:gen_agent, :event, ^name, ^ref, %Event{kind: :usage}}
    assert_receive {:gen_agent, :event, ^name, ^ref, %Event{kind: :result}}
    assert_receive {:gen_agent, :completion, ^name, ^ref, {:ok, response}}
    assert response.usage == %{input_tokens: 12, output_tokens: 3}
    assert Enum.map(response.events, & &1.kind) == [:text, :usage, :result]
    assert {:ok, :completed, ^response} = GenAgent.poll(name, ref)
    assert {:error, :idle} = GenAgent.deliver(name, "late")
    assert {:ok, %{joined_running_turn: false}} = GenAgent.deliver(name, "next", mode: :context)
    assert_receive {:delivery, "checkpoint", "next", [mode: :context, from: nil], _}
    assert %{state: :idle, queued: 0} = GenAgent.status(name)
    refute_received {:delivery, _, "late", _, _}
  end

  test "interrupt still ends the turn and queued tells and notifications drain normally" do
    name = start_agent()
    assert {:ok, ref} = GenAgent.tell(name, "hold")
    assert_receive {:waiting, _}
    assert :ok = GenAgent.notify(name, :note)
    assert {:ok, queued} = GenAgent.tell(name, "queued")
    assert {:ok, _} = GenAgent.deliver(name, "fact")
    assert %{queued: 1, pending_notifications: 1} = GenAgent.status(name)
    assert :ok = GenAgent.interrupt(name)
    assert {:error, :interrupted} = GenAgent.poll(name, ref)
    assert_receive {:handled, :note}
    assert {:ok, %{text: "ask"}} = GenAgent.ask(name, "ask")
    assert {:ok, :completed, %{text: "queued"}} = GenAgent.poll(name, queued)
  end

  test "distinguishes module support from session support" do
    refute GenAgent.Backend.supports?(Mock, :deliver)
    assert {:error, :unsupported} = GenAgent.deliver(start_agent(Mock), "fact")
    assert GenAgent.Backend.supports?(Backend, :deliver)
    name = start_agent()
    assert {:error, :unsupported} = GenAgent.deliver(name, "unsupported", mode: :context)
  end

  test "rejects unknown, invalid and halted deliveries without buffering" do
    assert {:error, :not_found} = GenAgent.deliver("missing", "fact")
    name = start_agent()
    for text <- [nil, "", 1], do: assert({:error, :invalid_text} = GenAgent.deliver(name, text))
    assert {:error, :invalid_mode} = GenAgent.deliver(name, "x", mode: :now)
    assert {:error, :invalid_from} = GenAgent.deliver(name, "x", from: 1)
    GenAgent.notify(name, :halt)

    for mode <- [:join, :context] do
      assert {:error, :halted} = GenAgent.deliver(name, "x", mode: mode)
    end

    assert %{queued: 0} = GenAgent.status(name)
    refute_received {:delivery, _, _, _, _}
  end

  test "caller timeout is independent of the callback limit" do
    name = start_agent()
    pid = GenAgent.whereis(name)
    :ok = :sys.suspend(pid)

    try do
      assert {:timeout, _} = catch_exit(GenAgent.deliver(name, "fact", timeout: 10))
    after
      :sys.resume(pid)
    end
  end

  test "isolates failures and kills stalled callbacks" do
    name = start_agent()
    pid = GenAgent.whereis(name)

    for {text, reason} <- [
          {"raise", {:error, RuntimeError}},
          {"exit", {:exit, :other}},
          {"kill", :exit},
          {"invalid", :invalid_return},
          {"slow", :timeout}
        ] do
      assert {:error, {:deliver_failed, ^reason}} =
               GenAgent.deliver(name, text, mode: :context, timeout: 4000)

      assert_receive {:delivery, _, ^text, _, worker}
      monitor = Process.monitor(worker)
      assert_receive {:DOWN, ^monitor, :process, ^worker, _}
    end

    assert GenAgent.whereis(name) == pid
    assert {:ok, _} = GenAgent.ask(name, "still here")
  end

  test "delivery telemetry includes only bounded outcomes and content-free metadata" do
    name = start_agent()
    parent = self()
    events = for event <- [:delivered, :delivery_failed], do: [:gen_agent, :input, event]

    :ok =
      :telemetry.attach_many(
        name,
        events,
        fn event, measurements, metadata, _ ->
          if metadata.agent == name, do: send(parent, {event, measurements, metadata})
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(name) end)
    assert {:ok, _} = GenAgent.deliver(name, "é", mode: :context, from: "private")
    assert_receive {[:gen_agent, :input, :delivered], measurements, metadata}
    assert measurements == %{bytes: 2}
    assert metadata == %{agent: name, mode: :context, from_set: true, outcome: :ok}
    assert {:error, _} = GenAgent.deliver(name, "raise", mode: :context)
    assert_receive {[:gen_agent, :input, :delivery_failed], failed, details}
    assert failed == %{bytes: 5}
    assert details == %{agent: name, mode: :context, from_set: false, outcome: :error}
  end
end
