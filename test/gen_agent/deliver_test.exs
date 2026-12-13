defmodule GenAgent.DeliverTest do
  use ExUnit.Case, async: true

  @moduletag capture_log: true

  alias GenAgent.Backends.Mock
  alias GenAgent.Event
  alias GenAgent.Support.TestAgent

  defmodule Backend do
    @behaviour GenAgent.Backend

    @impl true
    def start_session(opts), do: {:ok, %{observer: opts[:observer], id: nil}}

    @impl true
    def prompt(session, text) do
      send(session.observer, {:prompt, text})
      {:ok, [Event.new(:result, %{text: text})], session}
    end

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

    def prompt(session, "chain", %{checkpoint: checkpoint}) do
      send(session.observer, {:before_checkpoint, self()})

      receive do
        :release -> :ok = checkpoint.("new-id")
      end

      prompt(session, "chain")
    end

    def prompt(session, text, _), do: prompt(session, text)

    @impl true
    def checkpoint_session(session, id), do: %{session | id: id}

    @impl true
    def deliver(session, "gate", opts) do
      # A backend can trap linked exits while talking to its provider.
      Process.flag(:trap_exit, true)
      send(session.observer, {:delivery, session.id, "gate", opts, self()})

      receive do
        :release -> {:ok, %{}}
      end
    end

    def deliver(session, text, opts) do
      send(session.observer, {:delivery, session.id, text, opts, self()})

      case text do
        "unsupported" ->
          {:error, :unsupported}

        "raise" ->
          raise "private"

        "exit" ->
          exit({:private, text})

        "kill" ->
          Process.exit(self(), :kill)

        "slow" ->
          Process.sleep(:infinity)

        "invalid" ->
          {:ok, "private"}

        _ ->
          {:ok, %{joined_running_turn: opts[:mode] == :join}}
      end
    end

    @impl true
    def terminate_session(session) do
      send(session.observer, {:terminated, session.id})
      :ok
    end
  end

  defmodule Agent do
    use GenAgent

    @impl true
    def init_agent(opts), do: {:ok, Keyword.take(opts, [:observer]), opts[:observer]}

    @impl true
    def handle_response(_ref, %{text: "chain"}, state), do: {:prompt, "chained", state}
    def handle_response(_ref, _response, state), do: {:noreply, state}

    @impl true
    def handle_event(:generate, state), do: {:prompt, "generated", state}
    def handle_event(:halt, state), do: {:halt, state}

    def handle_event(event, state) do
      send(state, {:handled, event})
      {:noreply, state}
    end

    @impl true
    def handle_info(message, state) do
      send(state, {:unexpected, message})
      {:noreply, state}
    end
  end

  defp start_agent(backend \\ Backend, opts \\ []) do
    name = "deliver-#{System.unique_integer([:positive])}"
    module = if backend == Mock, do: TestAgent, else: Agent

    {:ok, _} =
      GenAgent.start_agent(module, [name: name, backend: backend, observer: self()] ++ opts)

    on_exit(fn -> if GenAgent.whereis(name), do: GenAgent.stop(name) end)
    name
  end

  # Send several requests from one process with deterministic mailbox order.
  defp submit(name, text, mode \\ :context) do
    :gen_statem.send_request(GenAgent.whereis(name), {:deliver, text, mode, nil})
  end

  defp gate(name) do
    request = submit(name, "gate")
    assert_receive {:delivery, _, "gate", _, worker}
    {request, worker}
  end

  for action <- [:kill, :stop] do
    test "#{action} during delivery removes the linked worker and closes the session" do
      name = start_agent(Backend, shutdown: 500)
      pid = GenAgent.whereis(name)
      {_, worker} = gate(name)
      monitor = Process.monitor(worker)
      assert {:links, links} = Process.info(worker, :links)
      assert pid in links

      case unquote(action) do
        :kill -> Process.exit(pid, :kill)
        :stop -> assert :ok = GenAgent.stop(name)
      end

      assert_receive {:DOWN, ^monitor, :process, ^worker, _}
      assert_receive {:terminated, nil}
      refute_receive {:terminated, _}
    end
  end

  test "stop replies and emits one failure per active and queued delivery" do
    name = start_agent()
    observe_delivery(name)
    {active, _} = gate(name)
    queued = submit(name, "waiting")
    assert %{state: :idle} = GenAgent.status(name)
    assert :ok = GenAgent.stop(name)

    for {request, bytes} <- [{active, 4}, {queued, 7}] do
      assert {:reply, {:error, {:agent_terminated, :shutdown}}} =
               :gen_statem.receive_response(request, 500)

      assert_receive {[:gen_agent, :input, :delivery_failed], %{bytes: ^bytes},
                      %{agent: ^name, outcome: :error}}
    end

    refute_received {[:gen_agent, :input, _], _, _}
    refute_received {:delivery, _, "waiting", _, _}
  end

  test "kill during delivery closes the session updated after the worker started" do
    name = start_agent()
    assert {:ok, ref} = GenAgent.tell_with_completion(name, "chain")
    assert_receive {:before_checkpoint, task}
    gate(name)
    send(task, :release)
    assert_receive {:gen_agent, :completion, ^name, ^ref, {:ok, _}}
    Process.exit(GenAgent.whereis(name), :kill)
    assert_receive {:terminated, "new-id"}
  end

  test "a waiting self-chain closes admission but earlier deliveries still drain" do
    name = start_agent()
    observe_delivery(name)
    assert {:ok, ref} = GenAgent.tell_with_completion(name, "chain")
    assert_receive {:before_checkpoint, task}
    {_, worker} = gate(name)
    earlier = submit(name, "earlier")
    assert %{state: :processing} = GenAgent.status(name)
    send(task, :release)
    assert_receive {:gen_agent, :completion, ^name, ^ref, {:ok, _}}
    assert %{self_chain_pending: true} = GenAgent.status(name)
    assert {:error, :deliver_busy} = GenAgent.deliver(name, "later", mode: :context)
    send(worker, :release)
    assert {:reply, {:ok, _}} = :gen_statem.receive_response(earlier, 500)
    assert_receive {:delivery, "new-id", "earlier", [mode: :context, from: nil], _}
    # Queued during the turn, dispatched after it: telemetry reports the mode
    # the backend was called with.
    assert_receive {[:gen_agent, :input, :delivered], %{bytes: 7}, %{mode: :context}}
    assert_receive {:prompt, "chained"}
  end

  test "overflow during a turn reports join even for a context request" do
    name = start_agent()
    observe_delivery(name)
    assert {:ok, _} = GenAgent.tell(name, "hold")
    assert_receive {:waiting, _}
    gate(name)
    for _ <- 1..16, do: submit(name, "waiting")
    assert {:error, :deliver_busy} = GenAgent.deliver(name, "later", mode: :context)
    assert_receive {[:gen_agent, :input, :delivery_failed], _, %{mode: :join}}
  end

  test "one worker and sixteen FIFO slots, with immediate overflow" do
    name = start_agent()
    {first, worker} = gate(name)
    requests = for n <- 1..16, do: submit(name, Integer.to_string(n))

    assert {:error, :deliver_busy} =
             GenAgent.deliver(name, "overflow", mode: :context, timeout: 500)

    refute_received {:delivery, _, _, _, _}
    send(worker, :release)
    assert {:reply, {:ok, _}} = :gen_statem.receive_response(first, 500)

    for {request, n} <- Enum.with_index(requests, 1) do
      assert {:reply, {:ok, _}} = :gen_statem.receive_response(request, 500)
      assert_receive {:delivery, _, text, _, _}
      assert text == Integer.to_string(n)
    end

    refute_received {:delivery, _, "overflow", _, _}
  end

  test "dead queued callers free all sixteen slots before the active delivery finishes" do
    name = start_agent()
    {_, worker} = gate(name)

    {pid, ref} =
      spawn_monitor(fn ->
        for _ <- 1..16, do: submit(name, "abandoned")
        GenAgent.status(name)
      end)

    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}

    GenAgent.TestPollingAssertions.wait_until(fn ->
      {_, data} = :sys.get_state(GenAgent.whereis(name))
      data.delivery_queue == []
    end)

    replacements = for _ <- 1..16, do: submit(name, "replacement")
    assert %{state: :idle} = GenAgent.status(name)
    send(worker, :release)

    for request <- replacements do
      assert {:reply, {:ok, _}} = :gen_statem.receive_response(request, 500)
    end

    refute_received {:delivery, _, "abandoned", _, _}
  end

  test "continuous delivery attempts cannot extend a prompt's wait" do
    name = start_agent()
    for _ <- 1..4, do: submit(name, "gate")
    assert {:ok, ref} = GenAgent.tell_with_completion(name, "work")

    for _ <- 1..4 do
      assert_receive {:delivery, _, "gate", _, worker}

      for _ <- 1..5 do
        assert {:error, :deliver_busy} =
                 GenAgent.deliver(name, "more", mode: :context, timeout: 500)
      end

      send(worker, :release)
    end

    assert_receive {:gen_agent, :completion, ^name, ^ref, {:ok, _}}
    refute_received {:delivery, _, "more", _, _}
  end

  test "a prompt delayed only by delivery uses neither pending limit" do
    name =
      start_agent(Backend,
        max_pending_prompts: 1,
        max_pending_prompt_bytes: :erlang.external_size("x")
      )

    {_, worker} = gate(name)
    assert {:ok, _} = GenAgent.tell(name, "larger than the byte limit")
    assert {:error, {:overloaded, %{limit: :bytes, pending_bytes: 0}}} = GenAgent.tell(name, "xx")
    assert {:ok, _} = GenAgent.tell(name, "x")
    assert {:error, {:overloaded, %{limit: :count, pending_count: 1}}} = GenAgent.tell(name, "x")
    send(worker, :release)
    assert_receive {:prompt, "larger than the byte limit"}
    assert_receive {:prompt, "x"}
  end

  test "zero pending limits allow one idle prompt but none during a turn" do
    name = start_agent(Backend, max_pending_prompts: 0, max_pending_prompt_bytes: 0)
    {_, worker} = gate(name)
    assert {:ok, ref} = GenAgent.tell(name, "cancel")
    assert {:ok, :cancelled} = GenAgent.cancel_request(name, ref)
    assert :ok = GenAgent.notify_ack(name, :generate)
    assert {:error, {:overloaded, _}} = GenAgent.tell(name, "extra")
    send(worker, :release)
    assert_receive {:prompt, "generated"}
    GenAgent.TestPollingAssertions.wait_until(fn -> GenAgent.status(name).state == :idle end)
    assert {:ok, _} = GenAgent.tell(name, "hold")
    assert_receive {:waiting, _}
    gate(name)
    assert {:error, {:overloaded, _}} = GenAgent.tell(name, "extra")
  end

  test "a live caller catching its timeout still has a queued delivery" do
    name = start_agent()
    {_, worker} = gate(name)

    assert {:timeout, _} =
             catch_exit(GenAgent.deliver(name, "queued", mode: :context, timeout: 10))

    send(worker, :release)
    assert_receive {:delivery, _, "queued", _, _}
  end

  test "idle context drains in order before the next prompt" do
    name = start_agent()
    {_, first} = gate(name)
    second = submit(name, "gate")
    assert {:ok, ref} = GenAgent.tell_with_completion(name, "next")
    assert %{state: :idle, queued: 1} = GenAgent.status(name)
    assert {:error, :busy} = GenAgent.reset_session(name)
    send(first, :release)
    assert_receive {:delivery, _, "gate", [mode: :context, from: nil], worker}
    assert %{state: :idle, queued: 1} = GenAgent.status(name)
    refute_received {:prompt, _}
    send(worker, :release)
    assert {:reply, {:ok, _}} = :gen_statem.receive_response(second, 500)
    assert_receive {:prompt, "next"}
    assert_receive {:gen_agent, :completion, ^name, ^ref, {:ok, _}}
  end

  test "stream and completion proceed while delivery is blocked" do
    name = start_agent()

    assert {:ok, ref} =
             GenAgent.tell_with_completion(name, "hold", self(), 5000, stream_to: self())

    assert_receive {:waiting, task}
    {first, worker} = gate(name)
    late = for _ <- 1..3, do: submit(name, "slow", :join)
    assert %{state: :processing} = GenAgent.status(name)
    send(task, :release)
    assert_receive {:gen_agent, :event, ^name, ^ref, %Event{kind: :usage}}
    assert_receive {:gen_agent, :completion, ^name, ^ref, {:ok, _}}
    assert Process.alive?(worker)
    send(worker, :release)
    assert {:reply, {:ok, _}} = :gen_statem.receive_response(first, 500)

    for id <- late do
      assert {:reply, {:error, :idle}} = :gen_statem.receive_response(id, 500)
    end

    refute_received {:delivery, _, "slow", _, _}
  end

  test "interrupt is prompt even with multiple blocked deliveries" do
    name = start_agent()
    assert {:ok, ref} = GenAgent.tell(name, "hold")
    assert_receive {:waiting, _}
    {_, worker} = gate(name)
    for _ <- 1..3, do: submit(name, "slow")
    assert {:ok, :accepted} = GenAgent.interrupt_request(name, ref, 500)
    assert {:error, :interrupted} = GenAgent.poll(name, ref)
    assert Process.alive?(worker)
  end

  test "the delivery timer does not replace the running turn watchdog" do
    name = start_agent(Backend, watchdog_ms: 200)
    assert {:ok, ref} = GenAgent.tell_with_completion(name, "hold")
    assert_receive {:waiting, _}
    {_, worker} = gate(name)
    assert_receive {:gen_agent, :completion, ^name, ^ref, {:error, :timeout}}, 1000
    assert Process.alive?(worker)
  end

  test "timeout cannot retract input already handed to the backend and does not replay" do
    name = start_agent()
    {request, worker} = gate(name)
    monitor = Process.monitor(worker)
    assert {:ok, _} = GenAgent.tell(name, "after timeout")

    assert {:reply, {:error, {:deliver_failed, :timeout}}} =
             :gen_statem.receive_response(request, 4000)

    assert_receive {:prompt, "after timeout"}
    assert_receive {:DOWN, ^monitor, :process, ^worker, :killed}
    refute_received {:delivery, _, "gate", _, _}
    refute_received {:unexpected, _}
  end

  test "reports a full task supervisor while the only slot runs the prompt" do
    supervisor = start_supervised!({Task.Supervisor, max_children: 1})
    name = "capped-#{System.unique_integer([:positive])}"

    start_supervised!(
      {Agent, name: name, task_supervisor: supervisor, backend: Backend, observer: self()}
    )

    assert {:ok, ref} = GenAgent.tell(name, "hold")
    assert_receive {:waiting, _}
    assert {:error, {:deliver_failed, :task_supervisor_full}} = GenAgent.deliver(name, "fact")
    assert {:ok, :accepted} = GenAgent.interrupt_request(name, ref)
  end

  test "logs callback kind and frames without exception data or provenance" do
    name = start_agent()

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert {:error, _} =
                 GenAgent.deliver(name, "raise", mode: :context, from: "private source")
      end)

    assert log =~ "deliver/3 failed (error: RuntimeError)"
    assert log =~ "deliver_test.exs"
    refute log =~ "private"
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

  defp observe_delivery(name) do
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
  end

  test "delivery telemetry includes only bounded outcomes and content-free metadata" do
    name = start_agent()
    observe_delivery(name)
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
