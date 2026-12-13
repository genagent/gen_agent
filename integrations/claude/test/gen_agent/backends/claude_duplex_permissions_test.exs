defmodule GenAgent.Backends.ClaudeDuplexPermissionsTest do
  # `permission_requests: :ask` against a real `ClaudeWrapper.DuplexSession`
  # running the scripted fake CLI. Most tests call the backend directly, so they
  # run under every supported core.
  use ExUnit.Case, async: false

  alias GenAgent.Backends.Claude
  alias GenAgent.Backends.Claude.Duplex

  @moduletag capture_log: true

  # Pending requests were added to core after 0.15.0.
  @compile {:no_warn_undefined,
            [
              GenAgent.Request,
              {GenAgent, :pending_requests, 1},
              {GenAgent, :respond, 3},
              {GenAgent.Backend, :supports?, 2}
            ]}
  @requests? Code.ensure_loaded?(GenAgent.Request)

  defmodule Agent do
    use GenAgent

    @impl true
    def init_agent(opts), do: {:ok, opts, %{}}

    @impl true
    def handle_response(_ref, _response, state), do: {:noreply, state}
  end

  setup do
    dir = Path.join(System.tmp_dir!(), "gen-agent-permit-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    binary = Path.join(dir, "claude-duplex-fixture")
    File.cp!(Path.expand("../../fixtures/claude_duplex_cli.sh", __DIR__), binary)
    File.chmod!(binary, 0o755)
    on_exit(fn -> File.rm_rf!(dir) end)

    opts = [
      mode: :duplex,
      permission_requests: :ask,
      binary: binary,
      env: [{"GEN_AGENT_DUPLEX_DIR", dir}]
    ]

    %{dir: dir, opts: opts}
  end

  defp session(context, opts \\ []) do
    {:ok, session} = Claude.start_session(Keyword.merge(context.opts, opts))
    on_exit(fn -> Claude.terminate_session(session) end)
    session
  end

  # Runs a turn in its own process, as GenAgent does.
  defp turn(session, prompt) do
    Task.async(fn ->
      {:ok, stream, _session} = Claude.prompt(session, prompt)
      Enum.to_list(stream)
    end)
  end

  defp held(session), do: Enum.map(:sys.get_state(session.duplex).requests, & &1.id)

  # Starts a turn that asks `count` times and waits until the requests are held.
  defp asking(session, count) do
    task = turn(session, "permit:#{count}")
    eventually(fn -> length(held(session)) == min(count, 16) end)
    task
  end

  defp finished(task) do
    assert %GenAgent.Event{kind: :result} = List.last(Task.await(task, 10_000))
  end

  # The permission answers the fake CLI has read, as {request_id, response}.
  defp answers(dir) do
    dir
    |> Path.join("answers.*")
    |> Path.wildcard()
    |> Enum.flat_map(&(&1 |> File.read!() |> String.split("\n", trim: true)))
    |> Enum.map(fn line ->
      %{"response" => %{"request_id" => id, "response" => response}} = Jason.decode!(line)
      {id, response}
    end)
  end

  defp answered(dir, count) do
    eventually(fn -> length(answers(dir)) >= count end)
    answers(dir)
  end

  defp eventually(fun, tries \\ 200) do
    cond do
      fun.() ->
        true

      tries == 0 ->
        flunk("condition not met in time")

      true ->
        Process.sleep(25)
        eventually(fun, tries - 1)
    end
  end

  describe "answering" do
    unless @requests?, do: @tag(skip: "needs GenAgent.Request")

    test "lists requests oldest first", context do
      assert GenAgent.Backend.supports?(Claude, :requests)
      session = session(context)
      _task = asking(session, 2)

      assert {:ok, [first, second]} = Claude.pending_requests(session)

      assert %{__struct__: GenAgent.Request, id: "perm-1", kind: :tool_permission} = first
      assert %{tool: "Bash", input: %{"command" => "secret-input-1"}, raw: raw} = first
      assert raw == %{}
      assert second.id == "perm-2"
      assert DateTime.compare(first.requested_at, second.requested_at) != :gt
    end

    test "allow sends the recorded input, once", context do
      session = session(context)
      task = asking(session, 1)

      assert Claude.respond(session, "perm-9", :allow) == {:error, :unknown_request}
      assert Claude.respond(session, "perm-1", :allow) == :ok
      assert Claude.respond(session, "perm-1", :allow) == {:error, :unknown_request}
      finished(task)

      assert answers(context.dir) == [
               {"perm-1",
                %{"behavior" => "allow", "updatedInput" => %{"command" => "secret-input-1"}}}
             ]
    end

    test "allow can replace the input, and deny gives a reason, without logging", context do
      session = session(context)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          task = asking(session, 2)
          assert Claude.respond(session, "perm-1", {:allow, %{"command" => "true"}}) == :ok
          assert Claude.respond(session, "perm-2", {:deny, "secret-reason"}) == :ok
          finished(task)
        end)

      refute log =~ "secret-reason"
      refute log =~ "secret-input"

      assert Enum.sort(answers(context.dir)) == [
               {"perm-1", %{"behavior" => "allow", "updatedInput" => %{"command" => "true"}}},
               {"perm-2", %{"behavior" => "deny", "message" => "secret-reason"}}
             ]
    end

    test "an invalid decision leaves the request pending", context do
      session = session(context)
      task = asking(session, 1)

      for decision <- [
            {:deny, String.duplicate("x", 1025)},
            {:deny, <<255>>},
            {:deny, :no},
            {:allow, %{"pid" => self()}},
            {:allow, %{"text" => <<255>>}},
            {:allow, "input"},
            :maybe
          ] do
        assert Claude.respond(session, "perm-1", decision) == {:error, :invalid_decision}
      end

      assert held(session) == ["perm-1"]
      assert Claude.respond(session, "perm-1", {:deny, String.duplicate("x", 1024)}) == :ok
      finished(task)
    end

    test "a holder or session that does not answer is a timeout", context do
      session = session(context)
      _task = asking(session, 1)
      {:ok, pid} = Duplex.current(session.duplex, 500)

      :sys.suspend(session.duplex)
      assert Claude.respond(session, "perm-9", :allow) == {:error, :timeout}
      :sys.resume(session.duplex)

      :sys.suspend(pid)
      assert Claude.respond(session, "perm-1", :allow) == {:error, :timeout}
      :sys.resume(pid)

      # The outcome was unknown; the entry is spent either way.
      assert Claude.respond(session, "perm-1", :allow) == {:error, :unknown_request}
    end
  end

  describe "limits" do
    test "an unanswered request is denied and dropped after the timeout", context do
      session = session(context, permission_request_timeout_ms: 100)
      finished(turn(session, "permit:1"))

      assert [{"perm-1", %{"behavior" => "deny", "message" => message}}] = answers(context.dir)
      assert message == "the permission request timed out"
      assert held(session) == []
      assert Claude.respond(session, "perm-1", :allow) == {:error, :unknown_request}
    end

    test "requests beyond sixteen are denied at once", context do
      session = session(context)
      _task = asking(session, 17)

      assert [{"perm-17", %{"behavior" => "deny", "message" => message}}] =
               answered(context.dir, 1)

      assert message == "too many pending permission requests"
      assert length(held(session)) == 16
      refute "perm-17" in held(session)
    end
  end

  describe "dropped requests" do
    test "when the turn ends", context do
      session = session(context)
      finished(turn(session, "permit-end"))

      assert held(session) == []
      assert Claude.respond(session, "perm-1", :allow) == {:error, :unknown_request}
    end

    test "when the CLI withdraws one or starts and ends a turn of its own", context do
      session = session(context)
      _task = turn(session, "permit-cancel")
      eventually(fn -> File.exists?(Path.join(context.dir, "pids")) end)
      {:ok, pid} = await_process(session)
      send(session.duplex, {:permission_request, pid, "other", "Bash", %{}, DateTime.utc_now()})
      eventually(fn -> held(session) == ["other"] end)

      result = ClaudeWrapper.Result.from_json(%{"type" => "result", "result" => ""})
      send(session.duplex, {:claude, {:unsolicited_result, result}})
      send(session.duplex, {:claude, {:control_cancel, "never-held"}})
      assert held(session) == []
    end

    test "when the turn's process is killed, denying them and later ones", context do
      session = session(context)
      task = asking(session, 1)
      {:ok, pid} = Duplex.current(session.duplex, 500)

      Task.shutdown(task, :brutal_kill)
      eventually(fn -> held(session) == [] end)
      assert Claude.respond(session, "perm-1", :allow) == {:error, :unknown_request}

      assert [{"perm-1", %{"behavior" => "deny", "message" => "the turn was interrupted"}}] =
               answered(context.dir, 1)

      # The interrupted turn has not ended for the holder until its result.
      :sys.replace_state(session.duplex, &%{&1 | abandoned: true})
      send(session.duplex, {:permission_request, pid, "late", "Bash", %{}, DateTime.utc_now()})
      assert held(session) == []
    end

    test "when the stream is stopped early", context do
      session = session(context)

      task =
        Task.async(fn ->
          {:ok, stream, _session} = Claude.prompt(session, "permit:1")
          Enum.take(stream, 1)
        end)

      Task.await(task, 10_000)

      assert [{"perm-1", %{"behavior" => "deny", "message" => "the turn was interrupted"}}] =
               answered(context.dir, 1)

      assert held(session) == []
    end

    test "when the turn's deadline passes", context do
      session = session(context, timeout: 300)
      events = Task.await(turn(session, "permit:1"), 10_000)

      assert %GenAgent.Event{kind: :error} = List.last(events)
      assert held(session) == []
      assert Claude.respond(session, "perm-1", :allow) == {:error, :unknown_request}
    end

    test "when the session is reset", context do
      session = session(context)
      _task = asking(session, 1)

      {:ok, session} = Claude.reset_session(session)

      assert held(session) == []
      assert Claude.respond(session, "perm-1", :allow) == {:error, :no_active_session}
    end

    test "when the process dies", context do
      session = session(context)
      task = asking(session, 1)
      {:ok, pid} = Duplex.current(session.duplex, 500)

      Process.exit(pid, :kill)
      Task.await(task, 10_000)

      assert held(session) == []
      assert Claude.respond(session, "perm-1", :allow) == {:error, :no_active_session}
    end

    defp await_process(session) do
      eventually(fn -> match?({:ok, _}, Duplex.current(session.duplex, 500)) end)
      Duplex.current(session.duplex, 500)
    end
  end

  describe "sessions that cannot ask" do
    test ":deny, the default, denies and is unsupported", context do
      session = session(context, permission_requests: nil)
      finished(turn(session, "permit:1"))

      assert [{"perm-1", %{"behavior" => "deny", "message" => message}}] = answers(context.dir)
      assert message == "no permission handler installed"
      assert session.permission_requests == :deny
      assert Claude.respond(session, "perm-1", :allow) == {:error, :unsupported}
      assert Claude.pending_requests(session) == {:error, :unsupported}
    end

    test "per-turn mode is unsupported" do
      {:ok, session} =
        Claude.start_session(
          permission_requests: :deny,
          permission_request_timeout_ms: 5,
          stream_fn: fn _prompt, _opts -> [] end
        )

      refute Keyword.has_key?(session.opts, :permission_requests)
      refute Keyword.has_key?(session.opts, :permission_request_timeout_ms)
      assert Claude.pending_requests(session) == {:error, :unsupported}
      assert Claude.respond(session, "perm-1", :allow) == {:error, :unsupported}
    end

    test "before the first turn or after termination there is no session", context do
      session = session(context)
      assert Claude.respond(session, "perm-1", :allow) == {:error, :no_active_session}
      assert Claude.pending_requests(session) == {:error, :no_active_session}

      Claude.terminate_session(session)
      assert Claude.respond(session, "perm-1", :allow) == {:error, :no_active_session}
    end
  end

  test "options are validated and marked sensitive" do
    assert Claude.check_options(mode: :duplex, permission_requests: :ask) == :ok

    for opts <- [[permission_requests: :ask], [mode: :per_turn, permission_requests: :ask]] do
      assert Claude.check_options(opts) ==
               {:error, {:conflicting_options, [:mode, :permission_requests]}}
    end

    for {key, value} <- [
          permission_requests: :allow,
          permission_request_timeout_ms: 0,
          permission_request_timeout_ms: "1"
        ] do
      assert Claude.check_options([{key, value}]) == {:error, {:invalid_option, key, value}}
    end

    schema = Claude.options_schema()

    for key <- [:permission_requests, :permission_request_timeout_ms] do
      assert %{sensitive: true, secret: false, internal: false} = schema[key]
    end
  end

  unless @requests?, do: @tag(skip: "needs GenAgent.pending_requests/1")

  test "GenAgent lists and answers a running turn's request", context do
    name = "claude-permit-#{System.unique_integer([:positive])}"
    {:ok, _pid} = GenAgent.start_agent(Agent, [name: name, backend: Claude] ++ context.opts)
    on_exit(fn -> if GenAgent.whereis(name), do: GenAgent.stop(name) end)

    task = Task.async(fn -> GenAgent.ask(name, "permit:1") end)
    eventually(fn -> match?({:ok, [_]}, GenAgent.pending_requests(name)) end)

    assert GenAgent.respond(name, "perm-1", :allow) == :ok
    assert GenAgent.respond(name, "perm-1", :allow) == {:error, :unknown_request}
    assert {:ok, %{text: "answered"}} = Task.await(task, 10_000)

    task = Task.async(fn -> GenAgent.ask(name, "permit:1") end)
    eventually(fn -> match?({:ok, [_]}, GenAgent.pending_requests(name)) end)
    GenAgent.interrupt(name)
    assert {:error, :interrupted} = Task.await(task, 10_000)
    eventually(fn -> GenAgent.pending_requests(name) == {:ok, []} end)
  end
end
