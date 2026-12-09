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
    {%{model: "m"}, false}
  ]

  def stream(_prompt), do: []
  def stream(_prompt, _opts), do: []

  defp outcome({:ok, _session}), do: :ok
  defp outcome(error), do: error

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
      assert {:ok, _session} = Claude.start_session([{name, value}])
    end
  end

  test "marks session-managed options internal" do
    internal = for {name, %{internal: true}} <- Claude.options_schema(), do: name

    assert Enum.sort(internal) ==
             [:continue_session, :no_session_persistence, :resume, :session_id, :stream_fn]
  end

  test "marks options affecting code, credentials and permissions sensitive" do
    schema = Claude.options_schema()

    for name <- [:binary, :env, :settings, :mcp_config, :permission_mode, :working_dir] do
      assert schema[name].sensitive, inspect(name)
    end

    refute schema[:model].sensitive
  end

  # The helper is absent from older supported core versions.
  if Code.ensure_loaded?(GenAgent.Backend) and
       function_exported?(GenAgent.Backend, :validate_options, 2) do
    test "core validate_options/2 agrees with start_session/1" do
      for {opts, _accepted?} <- @cases do
        assert GenAgent.Backend.validate_options(Claude, opts) ==
                 outcome(Claude.start_session(opts)),
               inspect(opts)
      end
    end
  end
end
