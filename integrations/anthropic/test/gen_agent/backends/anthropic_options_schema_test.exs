defmodule GenAgent.Backends.AnthropicOptionsSchemaTest do
  use ExUnit.Case, async: true

  alias GenAgent.Backends.Anthropic

  # {options, whether they are accepted}
  @cases [
    {[], true},
    {[model: "m", max_output_tokens: 1, cache: true, system_prompt: "s"], true},
    {[api_key: "k", base_url: "https://example.com/v1", api_version: "2023-06-01"], true},
    {[headers: [{"x-test", "1"}], request_fields: %{metadata: %{}}], true},
    {[headers: %{"x-test" => "1"}, max_history_turns: 0], true},
    {[receive_timeout: :infinity, connect_timeout: 1, finch: [size: 1]], true},
    {[model: :"claude-test", api_key: false, receive_timeout: nil], true},
    {[system_prompt: [%{type: "text", text: "hello"}]], true},
    {[system: [%{"type" => "text", "text" => "hello"}]], true},
    {[system_prompt: [%{type: "image"}]], false},
    {[instructions: [%{type: "text", text: 1}]], false},
    {[system_prompt: ["hello"]], false},
    {[http_fn: nil], false},
    {[api_key: true], false},
    {[model: 1], false},
    {[model: nil], false},
    {[max_output_tokens: 0], false},
    {[receive_timeout: "1"], false},
    {[cache: "true"], false},
    {[system_prompt: 1], false},
    {[api_key: 1], false},
    {[base_url: "http://example.com"], false},
    {[api_version: "latest"], false},
    {[headers: [["x-test", "1"]]], false},
    {[request_fields: %{model: "m"}], false},
    {[finch: [name: MyFinch], connect_timeout: 1], false},
    {[system: "a", instructions: "b"], false},
    {[http_fn: 1], false},
    {[nope: 1], false}
  ]

  # A stub transport, so that no API key is needed to start a session.
  defp stubbed(opts), do: Keyword.put_new(opts, :http_fn, &Function.identity/1)

  defp outcome({:ok, _session}), do: :ok
  defp outcome(error), do: error

  test "marks exactly the credential-carrying options as secret and sensitive" do
    schema = Anthropic.options_schema()
    secret_options = for {name, %{secret: true}} <- schema, do: name

    assert Enum.sort(secret_options) == [:api_key, :headers, :request_fields]
    assert Enum.all?(secret_options, &schema[&1].sensitive)
  end

  test "describes exactly the keys start_session/1 accepts" do
    keys = Keyword.keys(Anthropic.options_schema())

    assert Enum.sort(keys) == Enum.sort(Anthropic.__option_keys__())
  end

  test "every entry is complete" do
    for {name, spec} <- Anthropic.options_schema() do
      assert %{type: type, values: values, doc: doc} = spec, inspect(name)
      assert %{internal: internal, nullable: nullable, sensitive: sensitive} = spec
      assert type != []
      assert is_nil(values) or :atom in List.wrap(type)
      assert doc != ""
      assert Enum.all?([internal, nullable, sensitive], &is_boolean/1)
    end
  end

  test "nullable matches whether nil is accepted" do
    for {name, %{nullable: nullable}} <- Anthropic.options_schema() do
      assert Anthropic.check_options([{name, nil}]) == :ok == nullable, inspect(name)
    end
  end

  test "check_options/1 and start_session/1 agree" do
    for {opts, accepted?} <- @cases do
      result = Anthropic.check_options(stubbed(opts))

      assert result == :ok == accepted?, inspect(opts)
      assert outcome(Anthropic.start_session(stubbed(opts))) == result, inspect(opts)
    end
  end

  test "check_options/1 needs no credentials and does not echo a bad key" do
    assert Anthropic.check_options([]) == :ok
    assert Anthropic.check_options(api_key: 1) == {:error, {:invalid_option, :api_key, :invalid}}
  end

  test "start_session/1 accepts every listed atom value" do
    for {name, %{values: values}} <- Anthropic.options_schema(), value <- values || [] do
      assert {:ok, _session} = Anthropic.start_session(stubbed([{name, value}]))
    end
  end

  test "marks host-managed and sensitive options" do
    schema = Anthropic.options_schema()

    assert Enum.sort(for {name, %{internal: true}} <- schema, do: name) == [:finch, :http_fn]

    assert Enum.sort(for {name, %{sensitive: true}} <- schema, do: name) ==
             [:api_key, :base_url, :finch, :headers, :http_fn, :request_fields]
  end

  test "check_options/1 redacts individual secret values and malformed lists" do
    for key <- [:api_key, :headers, :request_fields] do
      value = {:example, "credential"}

      assert Anthropic.check_options([{key, value}]) ==
               {:error, {:invalid_option, key, :invalid}}

      assert Anthropic.check_options([{key, value}, :malformed]) ==
               {:error, {:invalid_options, [{key, :invalid}, :malformed]}}
    end
  end

  # The helper is absent from older supported core versions.
  if Code.ensure_loaded?(GenAgent.Backend) and
       function_exported?(GenAgent.Backend, :validate_options, 2) do
    test "core validate_options/2 redacts secret values" do
      assert GenAgent.Backend.validate_options(Anthropic, api_key: {:example, "credential"}) ==
               {:error, {:invalid_option, :api_key, :invalid}}
    end

    test "core validate_options/2 agrees with start_session/1" do
      for {opts, _accepted?} <- @cases do
        opts = stubbed(opts)

        assert GenAgent.Backend.validate_options(Anthropic, opts) ==
                 outcome(Anthropic.start_session(opts)),
               inspect(opts)
      end
    end
  end
end
