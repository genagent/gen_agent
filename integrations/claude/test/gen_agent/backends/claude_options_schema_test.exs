defmodule GenAgent.Backends.ClaudeOptionsSchemaTest do
  use ExUnit.Case, async: true

  alias GenAgent.Backends.Claude

  test "describes exactly the keys start_session/1 accepts" do
    keys = Keyword.keys(Claude.options_schema())

    assert Enum.sort(keys) == Enum.sort(Claude.__option_keys__())

    for key <- keys do
      assert {:ok, _session} = Claude.start_session([{key, nil}])
    end
  end

  test "every entry is complete" do
    for {name, spec} <- Claude.options_schema() do
      assert %{type: type, values: values, doc: doc, internal: internal} = spec, inspect(name)
      assert type != []
      assert is_nil(values) or :atom in List.wrap(type)
      assert doc != ""
      assert is_boolean(internal)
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

  # The helper is absent from older supported core versions.
  if Code.ensure_loaded?(GenAgent.Backend) and
       function_exported?(GenAgent.Backend, :validate_options, 2) do
    test "core validates options against the schema" do
      validate = &GenAgent.Backend.validate_options(Claude, &1)

      assert validate.(permission_mode: :plan, max_budget_usd: 1.5, add_dir: "/tmp") == :ok
      assert validate.(hermetic: :project, binary: :bundled, worktree: true) == :ok
      assert validate.(effort: "high") == {:error, {:invalid_option, :effort, "high"}}
      assert validate.(nope: 1) == {:error, {:unknown_option, :nope}}
    end
  end
end
