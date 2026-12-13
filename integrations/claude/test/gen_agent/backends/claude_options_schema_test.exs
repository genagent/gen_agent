defmodule GenAgent.Backends.ClaudeOptionsSchemaTest do
  use ExUnit.Case, async: true

  alias GenAgent.Backends.Claude

  # {options, whether they are accepted}
  @cases [
    {[], true},
    {[model: "m", max_turns: 1, max_budget_usd: 0.5], true},
    {[permission_mode: :plan, effort: :high, hermetic: :project], true},
    {[binary: :bundled, worktree: true, add_dir: "/tmp", betas: ["b"]], true},
    {[env: [{"A", "1"}]], true},
    {[env: %{"A" => false}], true},
    {[stream_fn: &__MODULE__.stream/2, no_session_persistence: false], true},
    {[system: "s", system_prompt: "s"], true},
    {[model: 1], false},
    {[max_turns: 0], false},
    {[max_budget_usd: "1"], false},
    {[permission_mode: "plan"], false},
    {[env: [["A", "1"]]], false},
    {[allowed_tools: [:read]], false},
    {[stream_fn: nil], false},
    {[stream_fn: &__MODULE__.stream/1], false},
    {[no_session_persistence: true], false},
    {[system: "a", instructions: "b"], false},
    {[nope: 1], false},
    {%{model: "m"}, false},
    {[allowed_tools: nil, tools: nil, files: nil, add_dir: nil, mcp_config: nil], true},
    {[runner: ClaudeWrapper.Runner.Forcola, runner_options: [kill_grace_ms: 1]], true},
    {[idle_timeout_ms: 1, max_line_bytes: 1, release_env: :inherit], true},
    {[permission_mode: :manual, autocompact: :auto, chrome: false], true},
    {[extra_args: ["--x"], prompt_input: :argv, permission_prompts: :none], true},
    {[runner: "Forcola"], false},
    {[runner_options: [a: 1, a: 2]], false},
    {[max_line_bytes: 0], false},
    {[idle_timeout_ms: -1], false},
    {[release_env: :keep], false},
    {[extra_args: ["--"]], false},
    {[autocompact: 0], false},
    {[env: [{"A=B", "1"}]], false},
    {[fork_session: true], false},
    {[fork_session: true, resume: "a"], true},
    {[fork_session: true, continue_session: true], true},
    {[session_id: "a", resume: "b"], false},
    {[session_id: "a", continue_session: true], false},
    {[session_id: "a", resume: "b", fork_session: true], true},
    {[resume: "a", continue_session: true], false},
    {[resume: "a", continue_session: false], true},
    {[continue_session: false, continue_session: true, resume: "old"], false},
    {[fork_session: false, fork_session: true], false},
    {[session_id: "a", session_id: "b"], false},
    {[resume: nil, resume: "a"], true},
    {[system_prompt: nil, instructions: "policy"], true}
  ]

  def stream(_prompt), do: []
  def stream(_prompt, _opts), do: []

  defp outcome({:ok, _session}), do: :ok
  defp outcome(error), do: error

  test "marks exactly the credential-carrying options as secret and sensitive" do
    schema = Claude.options_schema()
    secret_options = for {name, %{secret: true}} <- schema, do: name

    assert Enum.sort(secret_options) == [
             :agents_json,
             :env,
             :extra_args,
             :mcp_config,
             :plugin_urls,
             :runner_options,
             :settings
           ]

    assert Enum.all?(secret_options, &schema[&1].sensitive)
  end

  test "describes exactly the keys start_session/1 accepts" do
    keys = Keyword.keys(Claude.options_schema())

    assert Enum.sort(keys) == Enum.sort(Claude.__option_keys__())
  end

  test "every entry is complete" do
    for {name, spec} <- Claude.options_schema() do
      assert %{type: type, values: values, doc: doc} = spec, inspect(name)
      assert %{internal: internal, nullable: nullable, sensitive: sensitive} = spec
      assert type != []
      assert is_nil(values) or :atom in List.wrap(type)
      assert doc != ""
      assert Enum.all?([internal, nullable, sensitive], &is_boolean/1)
    end
  end

  test "nullable matches whether nil is accepted" do
    for {name, %{nullable: nullable}} <- Claude.options_schema() do
      assert Claude.check_options([{name, nil}]) == :ok == nullable, inspect(name)
    end
  end

  test "check_options/1 and start_session/1 agree" do
    for {opts, accepted?} <- @cases do
      result = Claude.check_options(opts)

      assert result == :ok == accepted?, inspect(opts)
      assert outcome(Claude.start_session(opts)) == result, inspect(opts)
    end
  end

  test "start_session/1 accepts every listed atom value" do
    for {name, %{values: values}} <- Claude.options_schema(), value <- values || [] do
      # :ask is only accepted in duplex mode.
      opts = if value == :ask, do: [mode: :duplex], else: []
      assert {:ok, session} = Claude.start_session([{name, value} | opts])
      Claude.terminate_session(session)
    end
  end

  test "marks session-managed options internal" do
    internal = for {name, %{internal: true}} <- Claude.options_schema(), do: name

    assert Enum.sort(internal) ==
             [
               :continue_session,
               :duplex_start_fn,
               :no_session_persistence,
               :resume,
               :session_id,
               :stream_fn
             ]
  end

  test "marks options affecting code, credentials and permissions sensitive" do
    schema = Claude.options_schema()

    for name <- [:binary, :env, :settings, :mcp_config, :permission_mode, :working_dir] do
      assert schema[name].sensitive, inspect(name)
    end

    refute schema[:model].sensitive
  end

  test "nil options are dropped from the session" do
    {:ok, session} = Claude.start_session(allowed_tools: nil, json_schema: nil, model: nil)

    assert Enum.sort(session.opts) ==
             [include_partial_messages: true, max_line_bytes: 67_108_864]
  end

  test "marks runner and permission options sensitive" do
    schema = Claude.options_schema()

    for name <- [:runner, :runner_options, :extra_args, :release_env, :permission_prompts] do
      assert schema[name].sensitive, inspect(name)
    end
  end

  test "resume_session/2 checks selectors against the resumed conversation" do
    assert {:ok, session} = Claude.resume_session("id", fork_session: true)
    assert session.session_id == "id"
    assert session.opts[:fork_session]
    assert {:ok, _} = Claude.resume_session("id", session_id: "a", continue_session: true)
  end

  test "a nil system prompt alias is ignored" do
    {:ok, session} = Claude.start_session(system_prompt: nil, instructions: "policy")

    assert session.opts[:system_prompt] == "policy"
  end

  test "the line bound is added to Forcola's runner options only" do
    test = self()

    stream_fn = fn _prompt, opts ->
      send(test, {:opts, opts})
      []
    end

    for {runner, expected} <- [
          {ClaudeWrapper.Runner.Forcola, [max_line_bytes: 67_108_864, custom: 1]},
          {SomeCustomRunner, [custom: 1]}
        ] do
      {:ok, session} =
        Claude.start_session(runner: runner, runner_options: [custom: 1], stream_fn: stream_fn)

      {:ok, _stream, _session} = Claude.prompt(session, "p")

      assert_received {:opts, opts}
      assert Enum.sort(opts[:runner_options]) == Enum.sort(expected)
    end
  end

  test "reset_session/1 does not leave a fork without a conversation" do
    test = self()

    stream_fn = fn _prompt, opts ->
      send(test, {:opts, opts})
      []
    end

    {:ok, session} = Claude.start_session(resume: "a", fork_session: true, stream_fn: stream_fn)
    {:ok, session} = Claude.reset_session(session)
    {:ok, _stream, _session} = Claude.prompt(session, "p")

    assert_received {:opts, opts}
    refute Keyword.has_key?(opts, :fork_session)

    session = Claude.update_session(session, %{session_id: "new"})
    {:ok, _stream, _session} = Claude.prompt(session, "q")

    assert_received {:opts, opts}
    assert opts[:resume] == "new"
    refute Keyword.has_key?(opts, :fork_session)
  end

  test "check_options/1 redacts individual secret values and malformed lists" do
    for key <- [
          :agents_json,
          :env,
          :extra_args,
          :mcp_config,
          :plugin_urls,
          :runner_options,
          :settings
        ] do
      value = {:example, "credential"}

      assert Claude.check_options([{key, value}]) ==
               {:error, {:invalid_option, key, :invalid}}

      assert Claude.check_options([{key, value}, :malformed]) ==
               {:error, {:invalid_options, [{key, :invalid}, :malformed]}}
    end
  end

  # The helper is absent from older supported core versions.
  if Code.ensure_loaded?(GenAgent.Backend) and
       function_exported?(GenAgent.Backend, :validate_options, 2) do
    test "core validate_options/2 redacts secret values" do
      assert GenAgent.Backend.validate_options(Claude, env: "x") ==
               {:error, {:invalid_option, :env, :invalid}}
    end

    test "core validate_options/2 agrees with start_session/1" do
      for {opts, _accepted?} <- @cases do
        assert GenAgent.Backend.validate_options(Claude, opts) ==
                 outcome(Claude.start_session(opts)),
               inspect(opts)
      end
    end
  end
end
