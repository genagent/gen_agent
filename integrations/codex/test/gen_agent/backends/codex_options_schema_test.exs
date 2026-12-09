defmodule GenAgent.Backends.CodexOptionsSchemaTest do
  use ExUnit.Case, async: true

  alias GenAgent.Backends.Codex

  test "describes exactly the keys start_session/1 accepts" do
    keys = Keyword.keys(Codex.options_schema())

    assert Enum.sort(keys) == Enum.sort(Codex.__option_keys__())

    for key <- keys do
      assert {:ok, _session} = Codex.start_session([{key, nil}])
    end
  end

  test "every entry is complete" do
    for {name, spec} <- Codex.options_schema() do
      assert %{type: type, values: values, doc: doc, internal: internal} = spec, inspect(name)
      assert type != []
      assert is_nil(values) or :atom in List.wrap(type)
      assert doc != ""
      assert is_boolean(internal)
    end
  end

  test "start_session/1 accepts every listed atom value" do
    for {name, %{values: values}} <- Codex.options_schema(), value <- values || [] do
      assert {:ok, _session} = Codex.start_session([{name, value}])
    end
  end

  test "marks host- and backend-managed options internal" do
    internal = for {name, %{internal: true}} <- Codex.options_schema(), do: name

    assert Enum.sort(internal) == [:ephemeral, :exec_fn, :verbose]
  end

  # The helper is absent from older supported core versions.
  if Code.ensure_loaded?(GenAgent.Backend) and
       function_exported?(GenAgent.Backend, :validate_options, 2) do
    test "core validates options against the schema" do
      validate = &GenAgent.Backend.validate_options(Codex, &1)

      assert validate.(sandbox: :read_only, response_text: :final_message, images: []) == :ok
      assert validate.(sandbox: "read_only") == {:error, {:invalid_option, :sandbox, "read_only"}}
      assert validate.(thread_id: "t") == {:error, {:unknown_option, :thread_id}}
    end
  end
end
