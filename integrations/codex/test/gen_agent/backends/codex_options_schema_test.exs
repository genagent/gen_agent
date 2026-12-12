defmodule GenAgent.Backends.CodexOptionsSchemaTest do
  use ExUnit.Case, async: true

  alias GenAgent.Backends.Codex

  # {options, whether they are accepted}
  @cases [
    {[], true},
    {[model: "m", sandbox: :read_only, approval_policy: :never], true},
    {[binary: "codex", timeout: 1, idle_timeout_ms: 1, working_dir: "/tmp"], true},
    {[env: [{"A", "1"}]], true},
    {[env: %{"A" => false}], true},
    {[runner: CodexWrapper.Runner.Port, release_env: :inherit], true},
    {[runner: :task], true},
    {[runner: :forcola], true},
    {[images: ["a.png"], config_overrides: [], full_auto: false], true},
    {[exec_fn: &__MODULE__.exec/2, response_text: :final_message], true},
    {[ephemeral: false, verbose: nil], true},
    {[model: 1], false},
    {[timeout: 0], false},
    {[sandbox: "read_only"], false},
    {[approval_policy: :always], false},
    {[response_text: :last], false},
    {[full_auto: "yes"], false},
    {[images: [:a]], false},
    {[env: [["A", "1"]]], false},
    {[runner: System], false},
    {[runner: "port"], false},
    {[release_env: :unknown], false},
    {[runner_options: []], false},
    {[cwd: 1], false},
    {[working_dir: "/tmp", cwd: 1], false},
    {[exec_fn: nil], false},
    {[exec_fn: &__MODULE__.exec/1], false},
    {[ephemeral: true], false},
    {[verbose: true], false},
    {[cd: "/tmp"], false},
    {[system_prompt: "s"], false},
    {[thread_id: "t"], false},
    {%{model: "m"}, false}
  ]

  def exec(_prompt), do: {:ok, []}
  def exec(_prompt, _session), do: {:ok, []}

  defp outcome({:ok, _session}), do: :ok
  defp outcome(error), do: error

  test "marks exactly the credential-carrying options as secret and sensitive" do
    schema = Codex.options_schema()
    secret_options = for {name, %{secret: true}} <- schema, do: name

    assert Enum.sort(secret_options) == [:config_overrides, :env]
    assert Enum.all?(secret_options, &schema[&1].sensitive)
  end

  test "describes exactly the keys start_session/1 accepts" do
    keys = Keyword.keys(Codex.options_schema())

    assert Enum.sort(keys) == Enum.sort(Codex.__option_keys__())
  end

  test "every entry is complete" do
    for {name, spec} <- Codex.options_schema() do
      assert %{type: type, values: values, doc: doc} = spec, inspect(name)
      assert %{internal: internal, nullable: nullable, sensitive: sensitive} = spec
      assert type != []
      assert is_nil(values) or :atom in List.wrap(type)
      assert doc != ""
      assert Enum.all?([internal, nullable, sensitive], &is_boolean/1)
    end
  end

  test "nullable matches whether nil is accepted" do
    for {name, %{nullable: nullable}} <- Codex.options_schema() do
      assert Codex.check_options([{name, nil}]) == :ok == nullable, inspect(name)
    end
  end

  test "check_options/1 and start_session/1 agree" do
    for {opts, accepted?} <- @cases do
      result = Codex.check_options(opts)

      assert result == :ok == accepted?, inspect(opts)
      assert outcome(Codex.start_session(opts)) == result, inspect(opts)
    end
  end

  test "nil exec options are left out of the session" do
    assert {:ok, session} = Codex.start_session(images: nil, config_overrides: nil)
    assert session.exec_opts == []
  end

  test "accepts an unbounded idle timeout" do
    assert {:ok, session} = Codex.start_session(idle_timeout_ms: :infinity)
    assert session.config.idle_timeout_ms == :infinity
    assert Codex.options_schema()[:idle_timeout_ms].values == [:infinity]
    assert {:error, _} = Codex.start_session(timeout: :infinity)
  end

  describe "env entries at the runner boundary" do
    # Runs a real port through the bundled runner.
    defp run_with_env(env) do
      "/bin/echo"
      |> CodexWrapper.Runner.Port.stream_lines(["ok"], [env: env], 5_000)
      |> Enum.to_list()
    end

    test "the runner opens a port with every kind of accepted entry" do
      env = [
        {"A", "b=c"},
        {~c"B", ~c"bär"},
        {"C", false},
        {"D", ""}
      ]

      assert Codex.check_options(env: env) == :ok
      assert run_with_env(env) == ["ok"]
    end

    test "rejects invalid entries before constructing a wrapper config" do
      for entry <- [
            {"", "value"},
            {[], "value"},
            {"A", [:invalid]},
            {[:invalid], "x"},
            {"A", [0xD800]},
            {"A", [-1]},
            {"A", [?a | "b"]},
            {"A", <<255>>},
            {"A", "a\0b"},
            {"A=B", "x"},
            {false, "x"},
            {:a, "x"}
          ] do
        assert Codex.check_options(env: [entry]) ==
                 {:error, {:invalid_option, :env, :invalid}},
               inspect(entry)

        assert Codex.start_session(env: [entry]) == {:error, {:invalid_option, :env, :invalid}}
      end
    end
  end

  test "does not echo rejected environment values" do
    assert Codex.check_options(env: "SECRET") == {:error, {:invalid_option, :env, :invalid}}
  end

  test "start_session/1 accepts every listed atom value" do
    for {name, %{values: values}} <- Codex.options_schema(), value <- values || [] do
      assert {:ok, _session} = Codex.start_session([{name, value}])
    end
  end

  test "marks host- and backend-managed options internal" do
    internal = for {name, %{internal: true}} <- Codex.options_schema(), do: name

    assert Enum.sort(internal) == [:duplex_start_fn, :ephemeral, :exec_fn, :verbose]
  end

  test "marks options affecting code, credentials and permissions sensitive" do
    schema = Codex.options_schema()

    for name <- [
          :binary,
          :env,
          :runner,
          :release_env,
          :config_overrides,
          :sandbox,
          :approval_policy,
          :working_dir
        ] do
      assert schema[name].sensitive, inspect(name)
    end

    refute schema[:model].sensitive
  end

  test "check_options/1 redacts individual secret values and malformed lists" do
    for key <- [:config_overrides, :env] do
      value = {:example, "credential"}

      assert Codex.check_options([{key, value}]) ==
               {:error, {:invalid_option, key, :invalid}}

      assert Codex.check_options([{key, value}, :malformed]) ==
               {:error, {:invalid_options, [{key, :invalid}, :malformed]}}
    end
  end

  # The helper is absent from older supported core versions.
  if Code.ensure_loaded?(GenAgent.Backend) and
       function_exported?(GenAgent.Backend, :validate_options, 2) do
    test "core validate_options/2 redacts secret values" do
      assert GenAgent.Backend.validate_options(Codex, config_overrides: "x") ==
               {:error, {:invalid_option, :config_overrides, :invalid}}
    end

    test "core validate_options/2 agrees with start_session/1" do
      for {opts, _accepted?} <- @cases do
        assert GenAgent.Backend.validate_options(Codex, opts) ==
                 outcome(Codex.start_session(opts)),
               inspect(opts)
      end
    end
  end
end
