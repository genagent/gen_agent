defmodule GenAgent.Backends.OpenAIOptionsSchemaTest do
  use ExUnit.Case, async: true

  alias GenAgent.Backends.OpenAI

  test "describes exactly the keys start_session/1 accepts" do
    keys = Keyword.keys(OpenAI.options_schema())

    assert Enum.sort(keys) == Enum.sort(OpenAI.__option_keys__())

    for key <- keys do
      opts = Keyword.put([http_fn: &Function.identity/1], key, nil)
      refute match?({:error, {:unknown_option, _}}, OpenAI.start_session(opts))
    end
  end

  test "every entry is complete" do
    for {name, spec} <- OpenAI.options_schema() do
      assert %{type: type, values: values, doc: doc, internal: internal} = spec, inspect(name)
      assert type != []
      assert is_nil(values) or :atom in List.wrap(type)
      assert doc != ""
      assert is_boolean(internal)
    end
  end

  test "start_session/1 accepts every listed atom value" do
    for {name, %{values: values}} <- OpenAI.options_schema(), value <- values || [] do
      opts = Keyword.put([http_fn: &Function.identity/1], name, value)
      assert {:ok, _session} = OpenAI.start_session(opts)
    end
  end

  test "marks host-managed options internal" do
    internal = for {name, %{internal: true}} <- OpenAI.options_schema(), do: name

    assert Enum.sort(internal) == [:finch, :http_fn]
  end

  # The helper is absent from older supported core versions.
  if Code.ensure_loaded?(GenAgent.Backend) and
       function_exported?(GenAgent.Backend, :validate_options, 2) do
    test "core validates options against the schema" do
      validate = &GenAgent.Backend.validate_options(OpenAI, &1)

      assert validate.(model: "m", store: false, reasoning_effort: :low) == :ok
      assert validate.(store: "false") == {:error, {:invalid_option, :store, "false"}}
      assert validate.(nope: 1) == {:error, {:unknown_option, :nope}}
    end
  end
end
