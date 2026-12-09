defmodule GenAgent.BackendOptionsTest do
  use ExUnit.Case, async: true

  alias GenAgent.Backend

  defmodule Described do
    def options_schema do
      [
        name: spec(:string),
        count: spec(:integer),
        budget: spec(:number),
        flag: spec(:boolean),
        mode: spec(:atom, [:fast, :slow]),
        tag: spec(:atom),
        items: spec(:list),
        meta: spec(:map),
        hook: %{spec(:any) | internal: true},
        limit: spec([:integer, :atom], [:infinity])
      ]
    end

    defp spec(type, values \\ nil),
      do: %{type: type, values: values, doc: "An option.", internal: false}
  end

  defmodule Undescribed do
    def start_session(_opts), do: raise("must not be called")
  end

  describe "options_schema/1" do
    test "returns the schema of a backend that has one" do
      assert Backend.options_schema(Described) == Described.options_schema()
    end

    test "returns nil without a schema or module" do
      assert Backend.options_schema(Undescribed) == nil
      assert Backend.options_schema(GenAgent.NoSuchBackend) == nil
    end

    test "the callback is optional" do
      assert {:options_schema, 0} in Backend.behaviour_info(:optional_callbacks)
    end
  end

  describe "validate_options/2" do
    test "accepts valid options, including internal ones" do
      opts = [
        name: "a",
        count: 1,
        budget: 0.5,
        flag: false,
        mode: :fast,
        tag: :anything,
        items: [],
        meta: %{},
        hook: &Function.identity/1,
        limit: :infinity
      ]

      assert Backend.validate_options(Described, opts) == :ok
      assert Backend.validate_options(Described, budget: 2, limit: 3) == :ok
      assert Backend.validate_options(Described, []) == :ok
    end

    test "treats nil as unset" do
      assert Backend.validate_options(Described, name: nil, mode: nil) == :ok
    end

    test "rejects values of the wrong type or not among the allowed atoms" do
      for {key, value} <- [
            name: :a,
            count: 1.5,
            budget: "1",
            flag: "true",
            mode: :medium,
            mode: "fast",
            tag: "x",
            items: %{},
            meta: [],
            limit: :never,
            limit: "infinity"
          ] do
        assert Backend.validate_options(Described, [{key, value}]) ==
                 {:error, {:invalid_option, key, value}}
      end
    end

    test "rejects unknown keys and non-keyword options" do
      assert Backend.validate_options(Described, nope: nil) == {:error, {:unknown_option, :nope}}

      for opts <- [%{name: "a"}, [{"name", "a"}], :name] do
        assert Backend.validate_options(Described, opts) == {:error, {:invalid_options, opts}}
      end
    end

    test "returns :unknown without calling a backend that has no schema" do
      assert Backend.validate_options(Undescribed, anything: 1) == :unknown
    end
  end
end
