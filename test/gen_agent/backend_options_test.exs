defmodule GenAgent.BackendOptionsTest do
  use ExUnit.Case, async: true

  alias GenAgent.Backend

  defmodule Described do
    def options_schema do
      [
        name: spec(:string),
        count: spec(:integer),
        env: Map.merge(spec(:map), %{sensitive: true, secret: true}),
        directory: Map.merge(spec(:string), %{sensitive: true, secret: false}),
        budget: spec(:number),
        flag: spec(:boolean),
        mode: spec(:atom, [:fast, :slow]),
        tag: spec(:atom),
        items: spec(:list),
        meta: spec(:map),
        hook: %{spec(:any) | internal: true},
        limit: spec([:integer, :atom], [:infinity]),
        pairs: spec(:string_pairs),
        optional: Map.put(spec(:atom), :nullable, true)
      ]
    end

    defp spec(type, values \\ nil),
      do: %{type: type, values: values, doc: "An option.", internal: false}
  end

  defmodule Undescribed do
    def start_session(_opts), do: raise("must not be called")
  end

  defmodule Checked do
    def options_schema, do: Described.options_schema()
    def check_options(env: value), do: {:error, {:invalid_option, :env, value}}
    def check_options(directory: value), do: {:error, {:invalid_option, :directory, value}}

    def check_options(meta: value),
      do: {:error, {:invalid_options, [{:env, value}, :malformed]}}

    def check_options(opts), do: if(opts[:count] == 0, do: {:error, :zero}, else: :ok)
  end

  defmodule CheckedOnly do
    def check_options(_opts), do: :ok
  end

  describe "options_schema/1" do
    test "returns the schema of a backend that has one" do
      assert Backend.options_schema(Described) == Described.options_schema()
    end

    test "returns nil without a schema or module" do
      assert Backend.options_schema(Undescribed) == nil
      assert Backend.options_schema(GenAgent.NoSuchBackend) == nil
    end

    test "the callbacks are optional" do
      assert {:options_schema, 0} in Backend.behaviour_info(:optional_callbacks)
      assert {:check_options, 1} in Backend.behaviour_info(:optional_callbacks)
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

    test "omits only secret option values from schema errors" do
      assert Backend.validate_options(Described, env: %{"TOKEN" => "example"}) == :ok

      for value <- ["TOKEN=example", nil] do
        assert Backend.validate_options(Described, env: value) ==
                 {:error, {:invalid_option, :env, :invalid}}
      end

      assert Backend.validate_options(Described, directory: 42) ==
               {:error, {:invalid_option, :directory, 42}}
    end

    test "redacts secret values in backend callback errors" do
      assert Backend.validate_options(Checked, env: "example") ==
               {:error, {:invalid_option, :env, :invalid}}

      assert Backend.validate_options(Checked, directory: 42) ==
               {:error, {:invalid_option, :directory, 42}}

      assert Backend.validate_options(Checked, meta: "example") ==
               {:error, {:invalid_options, [{:env, :invalid}, :malformed]}}
    end

    test "redacts secret entries in malformed option lists" do
      for backend <- [Described, Checked] do
        opts = [{:env, "example"}, :malformed, {:directory, "/work"}, {:env, "other"}]
        redacted = [{:env, :invalid}, :malformed, {:directory, "/work"}, {:env, :invalid}]

        assert Backend.validate_options(backend, opts) == {:error, {:invalid_options, redacted}}

        assert Backend.validate_options(backend, [{:env, "example"} | :tail]) ==
                 {:error, {:invalid_options, [{:env, :invalid} | :tail]}}
      end
    end

    test "accepts nil only for nullable options" do
      assert Backend.validate_options(Described, optional: nil) == :ok

      for key <- [:name, :tag, :hook] do
        assert Backend.validate_options(Described, [{key, nil}]) ==
                 {:error, {:invalid_option, key, nil}}
      end
    end

    test "accepts only lists of string tuples as string pairs" do
      assert Backend.validate_options(Described, pairs: [{"A", "1"}]) == :ok
      assert Backend.validate_options(Described, pairs: []) == :ok

      for value <- [[["A", "1"]], [{:a, "1"}], [{"A", false}], %{"A" => "1"}, [{"A", "1"} | :x]] do
        assert Backend.validate_options(Described, pairs: value) ==
                 {:error, {:invalid_option, :pairs, value}}
      end
    end

    test "uses check_options/1 instead of the schema when exported" do
      assert Backend.validate_options(Checked, count: 0) == {:error, :zero}
      assert Backend.validate_options(Checked, count: "not checked by the schema") == :ok
      assert Backend.validate_options(CheckedOnly, anything: 1) == :ok
      assert Backend.validate_options(CheckedOnly, :no) == {:error, {:invalid_options, :no}}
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
