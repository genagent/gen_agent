defmodule GenAgent.Backends.OpenAI do
  @moduledoc """
  `GenAgent.Backend` implementation backed by the OpenAI Responses API
  (`POST /v1/responses`).

  Unlike the CLI-backed backends (`GenAgent.Backends.Claude`,
  `GenAgent.Backends.Codex`), this backend talks directly to an HTTP
  API. By default, OpenAI holds conversation state server-side and the
  backend threads one `previous_response_id` value across turns. With
  `store: false`, the backend keeps the conversation in the session and
  resends its input and output items on each turn instead.

  This backend uses response IDs for stored conversations and a local
  list of input and output items for stateless conversations. Multi-turn
  works as long as `update_session/2` runs after each terminal `:result`
  event.

  ## How the two halves of a turn land in the session

  1. `prompt/2` builds the request from the incoming session, parses the
     response, and returns `{:ok, events, session}`. For `store: false`,
     the returned session also holds the completed turn pending delivery
     of its terminal event.
  2. When the state machine delivers the terminal `:result` event,
     it calls `update_session/2` with the event's data. This records the
     response ID or appends the completed input and output items to the
     local history, depending on the `:store` setting.
  3. With `store: true`, the next `prompt/2` uses the new
     `previous_response_id` and OpenAI replays prior context. With
     `store: false`, it sends the locally retained input and output items
     instead; no `previous_response_id` is sent.

  If the API reports `previous_response_not_found` or a context-window
  failure for an established chain, the turn emits `{:conversation_lost,
  body}` as a terminal error and clears `previous_response_id`. The next
  prompt starts a fresh conversation without restarting the agent process.
  The failed prompt is not retried automatically. Other HTTP failures leave
  the conversation ID intact. In stateless mode, only successful turns are
  added to the local history; resetting the session clears that history.

  ## Instructions do not persist across previous_response_id chains

  OpenAI's documentation is explicit: "the instructions used on
  previous turns will not be present in the context." This backend
  therefore resends `:instructions` on **every** request when the
  option is set. The per-request token cost is tiny, but the
  invariant is load-bearing -- a future optimization that tries to
  "save tokens by only sending instructions once" would silently
  break system-prompt behavior on every turn after the first.

  ## Reasoning models

  For reasoning models, the response body contains
  `output[]` items with `type: "reasoning"` alongside the
  `type: "message"` item. This backend ignores the reasoning items
  entirely when extracting text -- it walks `output[]` looking for
  the message item -- but surfaces `:reasoning_output_tokens` (from
  `usage.output_tokens_details.reasoning_tokens`) in the `:usage`
  event when present, so patterns can reason about cost.
  When present, `usage.input_tokens_details.cached_tokens` is also
  included as `:cached_input_tokens`; it is a subset of `:input_tokens`.
  `:context_tokens` repeats a positive `:input_tokens`: one request per turn
  sends the whole conversation (directly, or through `previous_response_id`),
  so it is the context size. The API reports no context window; supply it
  from configuration.

  Set `:reasoning_effort` to request a specific effort level, for
  example `:low`, `:medium`, or `:high`; leave it `nil` for the model
  default. The value is sent as `reasoning.effort` without validation,
  and the accepted values depend on the model, so check the model's
  documentation. An unsupported value is reported by the API as an
  error on the first prompt.

  ## Options

    * `:api_key` -- OpenAI API key. Defaults to `System.get_env("OPENAI_API_KEY")`.
      `start_session/1` returns `{:error, :missing_api_key}` when neither
      provides a non-empty key, unless a one-arity `:http_fn` is supplied.
    * `:base_url` -- API prefix. Defaults to `"https://api.openai.com/v1"`;
      `/responses` is appended. HTTPS is required except for loopback HTTP.
      The configured host receives the API key and conversation content.
    * `:headers` -- map or list of `{name, value}` pairs with string keys and
      values. Auth, content type, and transport headers cannot be overridden;
      names are matched case-insensitively. Values must contain only printable
      ASCII or horizontal tabs.
    * `:request_fields` -- map of additional JSON request fields, such as
      `%{metadata: %{task: "example"}}`. Fields managed by the backend, including input,
      storage, continuation, reasoning, streaming, and tools, cannot be
      overridden.
    * `:model` -- model name. Defaults to `"gpt-5.6-sol"`.
    * `:store` -- whether OpenAI stores responses for server-side continuation.
      Defaults to `true`. With `false`, completed turns are held in the local
      session and resent on each request; prompts grow with the conversation.
      This does not change OpenAI's separate abuse-monitoring retention policy.
    * `:system_prompt` -- system prompt (string). Resent every turn as API
      `instructions`; `:instructions` and `:system` remain deprecated aliases.
    * `:reasoning_effort` -- an atom or string passed through as
      `reasoning.effort` (for example `:low`, `:medium`, `:high`), or
      `nil` for the model default. Accepted values depend on the model.
      When set, adds `{"reasoning": {"effort": ...}}` to each request.
    * `:max_output_tokens` -- cap on output tokens per turn. Defaults to `nil`
      (model default). `:max_tokens` remains a deprecated alias.
    * `:truncation` -- `"auto"` or `"disabled"` for the Responses API.
      Omitted by default, which uses the API's `"disabled"` default.
      `"auto"` drops older conversation items when the context window fills.
    * `:receive_timeout` -- HTTP receive timeout in milliseconds. Defaults to
      `180_000`; increase it for long-context or slow reasoning turns.
      Requests are not streamed, so the response arrives only when the turn
      finishes: a turn slower than this fails with an HTTP timeout even
      though the agent watchdog (`:watchdog_ms`, default 10 minutes) has not
      fired. Raise both together for slow turns.
    * `:connect_timeout` -- HTTP connect timeout in milliseconds. Defaults to
      Req's default when unset. With a named Finch pool, configure this when
      starting Finch instead; the two session options cannot be combined.
    * `:finch` -- per-session Finch options: `:pool_timeout` (milliseconds or
      `:infinity`), `:size` and `:count` (positive integers for a dynamically
      started pool), or `:name` (an already started Finch pool). A named pool
      cannot also set `:size` or `:count`. Without this option, Req uses its
      default HTTP/1 pool of 50 connections per host with a 5-second checkout
      timeout. For example, `finch: [size: 100, pool_timeout: 20_000]` selects
      a larger pool and wait limit. Req shares dynamic pools with identical
      pool configuration across sessions; `:size` is per pool shard.
    * `:http_fn` -- a 1-arity function `(request_map) -> {:ok, response_map} | {:error, term}`
      that replaces the default `Req`-backed HTTP call. Intended for tests.

  Unknown option keys return `{:error, {:unknown_option, key}}`. Conflicting
  values for the shared name and an alias return `{:error, {:conflicting_options,
  keys}}`.

  `options_schema/0` describes every accepted key for hosts, marking the
  host-managed ones `internal: true` and those that affect the endpoint,
  credentials, retention or requests `sensitive: true`.
  Options that can carry credentials are marked `secret: true`.

  `check_options/1` runs the same checks as `start_session/1` without
  looking up credentials or starting a session. Values of the wrong type
  return `{:error, {:invalid_option, key, value}}` (`:invalid` in place of
  an `:api_key` value).
  """

  @behaviour GenAgent.Backend

  require Logger

  alias GenAgent.Backend.Error
  alias GenAgent.Event
  @compile {:no_warn_undefined, Error}

  @default_base_url "https://api.openai.com/v1"
  @default_model "gpt-5.6-sol"
  @default_receive_timeout 180_000
  @conversation_error_codes [
    "previous_response_not_found",
    "context_length_exceeded",
    "context_window_exceeded"
  ]
  @known_options [
    :api_key,
    :base_url,
    :headers,
    :request_fields,
    :finch,
    :model,
    :store,
    :system_prompt,
    :system,
    :instructions,
    :reasoning_effort,
    :max_output_tokens,
    :truncation,
    :max_tokens,
    :receive_timeout,
    :connect_timeout,
    :http_fn
  ]

  @timeout_type {[:integer, :atom], [:infinity]}
  @option_types %{
    headers: {[:string_pairs, :map], nil},
    request_fields: {:map, nil},
    finch: {:list, nil},
    store: {:boolean, nil},
    reasoning_effort: {[:string, :atom], nil},
    max_output_tokens: {:integer, nil},
    max_tokens: {:integer, nil},
    receive_timeout: @timeout_type,
    connect_timeout: @timeout_type,
    http_fn: {:any, nil},
    api_key: {[:string, :atom], [false]}
  }
  # Options not listed in @option_types are strings.
  @option_docs [
    api_key:
      "API key. nil or false uses the OPENAI_API_KEY environment variable, as omitting it does.",
    base_url:
      "API prefix. HTTPS is required except for loopback HTTP. An override receives the " <>
        "resolved API key and the conversation, including a key taken from the host environment.",
    headers: "Additional request headers.",
    request_fields: "Additional JSON request fields.",
    finch: "Finch pool options.",
    model: "Model name.",
    store: "Whether OpenAI stores responses for server-side continuation.",
    system_prompt: "System prompt, sent with every request.",
    system: "Deprecated alias for system_prompt.",
    instructions: "Deprecated alias for system_prompt.",
    reasoning_effort: "Reasoning effort; accepted values depend on the model.",
    max_output_tokens: "Maximum output tokens per turn (positive).",
    truncation: ~s("auto" or "disabled".),
    max_tokens: "Deprecated alias for max_output_tokens.",
    receive_timeout: "HTTP receive timeout in milliseconds.",
    connect_timeout: "HTTP connect timeout in milliseconds.",
    http_fn: "1-arity function replacing the HTTP call, for tests."
  ]
  # Set by the host, never by users.
  @internal_options [:finch, :http_fn]
  # Affect the endpoint, credentials, retention or what is sent with each request.
  @secret_options [:api_key, :headers, :request_fields]
  @sensitive_options [
    :api_key,
    :base_url,
    :headers,
    :request_fields,
    :finch,
    :store,
    :http_fn
  ]
  @nullable_options [
    :api_key,
    :finch,
    :system_prompt,
    :system,
    :instructions,
    :reasoning_effort,
    :max_output_tokens,
    :max_tokens,
    :truncation,
    :receive_timeout,
    :connect_timeout
  ]

  defstruct [
    :api_key,
    :base_url,
    :headers,
    :request_fields,
    :finch,
    :model,
    :store,
    :instructions,
    :reasoning_effort,
    :max_output_tokens,
    :truncation,
    :receive_timeout,
    :connect_timeout,
    :http_fn,
    :client_session_id,
    :previous_response_id,
    :history,
    :pending_turn
  ]

  @typedoc "Passed through as `reasoning.effort`; accepted values depend on the model."
  @type reasoning_effort :: atom() | String.t() | nil

  @type t :: %__MODULE__{
          api_key: String.t() | nil,
          base_url: String.t(),
          headers: [{String.t(), String.t()}],
          request_fields: map(),
          finch: keyword() | nil,
          model: String.t(),
          store: boolean(),
          instructions: String.t() | nil,
          reasoning_effort: reasoning_effort(),
          max_output_tokens: pos_integer() | nil,
          truncation: String.t() | nil,
          receive_timeout: timeout(),
          connect_timeout: timeout() | nil,
          http_fn: (map() -> {:ok, map()} | {:error, term()}),
          client_session_id: String.t(),
          previous_response_id: String.t() | nil,
          history: [map()],
          pending_turn: {[map()], [map()]} | nil
        }

  # Older supported core versions do not declare this optional callback.
  if {:options_schema, 0} in GenAgent.Backend.behaviour_info(:callbacks),
    do: @impl(GenAgent.Backend)

  def options_schema do
    Enum.map(@option_docs, fn {name, doc} ->
      {type, values} = Map.get(@option_types, name, {:string, nil})

      {name,
       %{
         type: type,
         values: values,
         doc: doc,
         internal: name in @internal_options,
         nullable: name in @nullable_options,
         sensitive: name in @sensitive_options,
         secret: name in @secret_options
       }}
    end)
  end

  # Every key start_session/1 accepts; options_schema/0 must describe each.
  @doc false
  def __option_keys__, do: @known_options

  @impl GenAgent.Backend
  def start_session(opts) do
    with :ok <- check_options(opts) do
      # check_options/1 passed, so none of these can fail.
      {:ok, base_url} = normalize_base_url(Keyword.get(opts, :base_url, @default_base_url))
      {:ok, headers} = normalize_headers(Keyword.get(opts, :headers, []))
      {:ok, request_fields} = normalize_request_fields(Keyword.get(opts, :request_fields, %{}))
      {:ok, finch} = normalize_finch(Keyword.get(opts, :finch))
      {:ok, finch} = resolve_finch(finch, Keyword.get(opts, :connect_timeout))
      opts = normalize_opts(opts)

      api_key = present(Keyword.get(opts, :api_key)) || present(System.get_env("OPENAI_API_KEY"))

      # A caller-supplied :http_fn replaces the HTTP call (a stub or a proxy that
      # adds credentials), so only the default transport requires a key.
      if is_nil(api_key) and not is_function(Keyword.get(opts, :http_fn), 1) do
        {:error, :missing_api_key}
      else
        build_session(api_key, opts, base_url, headers, request_fields, finch)
      end
    end
  end

  # Older supported core versions do not declare this optional callback.
  if {:check_options, 1} in GenAgent.Backend.behaviour_info(:callbacks),
    do: @impl(GenAgent.Backend)

  def check_options(opts) do
    with :ok <- validate_opts(opts),
         :ok <- validate_store(Keyword.get(opts, :store, true)),
         :ok <- validate_truncation(Keyword.get(opts, :truncation)),
         {:ok, _} <- normalize_base_url(Keyword.get(opts, :base_url, @default_base_url)),
         {:ok, _} <- normalize_headers(Keyword.get(opts, :headers, [])),
         {:ok, _} <- normalize_request_fields(Keyword.get(opts, :request_fields, %{})),
         {:ok, finch} <- normalize_finch(Keyword.get(opts, :finch)),
         :ok <- validate_connect_timeout(Keyword.get(opts, :connect_timeout)),
         {:ok, _} <- resolve_finch(finch, Keyword.get(opts, :connect_timeout)),
         :ok <- check_aliases(opts, :system_prompt, [:instructions, :system]),
         :ok <- check_aliases(opts, :max_output_tokens, [:max_tokens]) do
      check_types(opts)
    end
  end

  defp check_types(opts) do
    Enum.find_value(opts, :ok, fn {key, value} ->
      if not valid_type?(key, value), do: invalid_type(key, value)
    end)
  end

  defp invalid_type(key, _value) when key in @secret_options,
    do: {:error, {:invalid_option, key, :invalid}}

  defp invalid_type(key, value), do: {:error, {:invalid_option, key, value}}

  defp redact_secret_entries([{key, _value} | rest]) when key in @secret_options,
    do: [{key, :invalid} | redact_secret_entries(rest)]

  defp redact_secret_entries([entry | rest]), do: [entry | redact_secret_entries(rest)]
  defp redact_secret_entries(tail), do: tail

  # false selects the environment key, as nil does.
  defp valid_type?(:api_key, value), do: value in [nil, false] or is_binary(value)

  defp valid_type?(key, value) when key in [:system_prompt, :system, :instructions],
    do: is_nil(value) or is_binary(value)

  # An atom model name is encoded into the request as a string.
  defp valid_type?(:model, value),
    do: is_binary(value) or (is_atom(value) and value not in [nil, true, false])

  defp valid_type?(:reasoning_effort, value), do: is_atom(value) or is_binary(value)

  defp valid_type?(key, value) when key in [:max_output_tokens, :max_tokens],
    do: is_nil(value) or (is_integer(value) and value > 0)

  # nil leaves the timeout to Req's default.
  defp valid_type?(:receive_timeout, value), do: is_nil(value) or valid_timeout?(value)
  # An explicit nil is rejected so that it never selects the live transport.
  defp valid_type?(:http_fn, value), do: is_function(value, 1)
  # The other options have their own validators.
  defp valid_type?(_key, _value), do: true

  defp validate_opts(opts) do
    if Keyword.keyword?(opts),
      do: validate_known_opts(opts),
      else: {:error, {:invalid_options, redact_secret_entries(opts)}}
  end

  defp validate_known_opts(opts) do
    case Enum.find(opts, fn {key, _} -> key not in @known_options end) do
      {key, _} -> {:error, {:unknown_option, key}}
      nil -> :ok
    end
  end

  defp validate_truncation(value) when value in [nil, "auto", "disabled"], do: :ok
  defp validate_truncation(value), do: {:error, {:invalid_option, :truncation, value}}

  defp validate_store(value) when is_boolean(value), do: :ok
  defp validate_store(value), do: {:error, {:invalid_option, :store, value}}

  defp normalize_base_url(value) when is_binary(value) do
    case URI.new(value) do
      {:ok, %URI{scheme: scheme, host: host, userinfo: nil, query: nil, fragment: nil}}
      when scheme in ["https", "http"] and is_binary(host) and host != "" ->
        if not String.match?(value, ~r/\s/) and
             (scheme == "https" or String.downcase(host) in ["localhost", "127.0.0.1", "::1"]) do
          {:ok, String.trim_trailing(value, "/")}
        else
          {:error, {:invalid_option, :base_url, :invalid}}
        end

      _ ->
        {:error, {:invalid_option, :base_url, :invalid}}
    end
  end

  defp normalize_base_url(_value), do: {:error, {:invalid_option, :base_url, :invalid}}

  @reserved_headers ~w(authorization content-type host content-length transfer-encoding)
  defp normalize_headers(value) when is_map(value) or is_list(value) do
    pairs = if is_map(value), do: Map.to_list(value), else: value

    if Enum.all?(pairs, fn
         {name, header_value} when is_binary(name) and is_binary(header_value) ->
           String.match?(name, ~r/^[A-Za-z0-9-]+$/) and
             valid_header_value?(header_value) and
             String.downcase(name) not in @reserved_headers

         _ ->
           false
       end) and
         Enum.uniq_by(pairs, fn {name, _} -> String.downcase(name) end) == pairs do
      {:ok, Enum.map(pairs, fn {name, header_value} -> {String.downcase(name), header_value} end)}
    else
      {:error, {:invalid_option, :headers, :invalid}}
    end
  end

  defp normalize_headers(_value), do: {:error, {:invalid_option, :headers, :invalid}}

  defp valid_header_value?(value) do
    value
    |> :binary.bin_to_list()
    |> Enum.all?(&(&1 == 9 or &1 in 32..126))
  end

  @reserved_request_fields ~w(model input instructions previous_response_id conversation store include max_output_tokens truncation reasoning stream background tools tool_choice)
  defp normalize_request_fields(value) when is_map(value) do
    if valid_json_map?(value) and
         Enum.all?(Map.keys(value), &(json_key(&1) not in @reserved_request_fields)) do
      {:ok, Map.new(value, fn {key, field_value} -> {json_key(key), field_value} end)}
    else
      {:error, {:invalid_option, :request_fields, :invalid}}
    end
  end

  defp normalize_request_fields(_value),
    do: {:error, {:invalid_option, :request_fields, :invalid}}

  defp valid_json_map?(value) do
    keys = Map.keys(value)

    not is_struct(value) and Enum.all?(keys, &valid_json_key?/1) and
      length(Enum.uniq(Enum.map(keys, &json_key/1))) == length(keys) and
      Enum.all?(Map.values(value), &valid_json?/1)
  end

  defp valid_json?(value) when is_map(value), do: valid_json_map?(value)
  defp valid_json?(value) when is_list(value), do: Enum.all?(value, &valid_json?/1)

  defp valid_json?(value) when is_binary(value) or is_number(value) or is_atom(value),
    do: true

  defp valid_json?(_value), do: false

  defp valid_json_key?(key) when is_binary(key), do: key != ""
  defp valid_json_key?(key) when is_atom(key), do: key not in [nil, true, false]
  defp valid_json_key?(_key), do: false

  defp json_key(key) when is_atom(key), do: Atom.to_string(key)
  defp json_key(key), do: key

  defp normalize_finch(nil), do: {:ok, nil}

  defp normalize_finch(options) when is_list(options) do
    valid? =
      Keyword.keyword?(options) and
        unique_finch_keys?(options) and
        Enum.all?(options, &valid_finch_option?/1) and
        not named_pool_config_conflict?(options)

    if valid?, do: {:ok, if(options == [], do: nil, else: options)}, else: invalid_finch()
  end

  defp normalize_finch(_value), do: invalid_finch()
  defp invalid_finch, do: {:error, {:invalid_option, :finch, :invalid}}

  defp unique_finch_keys?(options) do
    keys = Keyword.keys(options)
    length(keys) == length(Enum.uniq(keys))
  end

  defp valid_finch_option?({:name, name}), do: is_atom(name) and not is_nil(name)
  defp valid_finch_option?({:pool_timeout, timeout}), do: valid_timeout?(timeout)

  defp valid_finch_option?({key, size}) when key in [:size, :count],
    do: is_integer(size) and size > 0

  defp valid_finch_option?(_), do: false

  defp named_pool_config_conflict?(options) do
    Keyword.has_key?(options, :name) and
      (Keyword.has_key?(options, :size) or Keyword.has_key?(options, :count))
  end

  defp validate_connect_timeout(nil), do: :ok

  defp validate_connect_timeout(timeout) do
    if valid_timeout?(timeout),
      do: :ok,
      else: {:error, {:invalid_option, :connect_timeout, timeout}}
  end

  defp valid_timeout?(:infinity), do: true
  defp valid_timeout?(timeout), do: is_integer(timeout) and timeout >= 0

  defp resolve_finch(nil, _timeout), do: {:ok, nil}
  defp resolve_finch(finch, nil), do: {:ok, finch}

  defp resolve_finch(finch, timeout) do
    if Keyword.has_key?(finch, :name) do
      {:error, {:conflicting_options, [:finch, :connect_timeout]}}
    else
      {:ok, Keyword.put(finch, :conn_opts, transport_opts: [timeout: timeout])}
    end
  end

  defp check_aliases(opts, canonical, aliases) do
    present = Enum.filter([canonical | aliases], &Keyword.has_key?(opts, &1))

    case Enum.uniq(Enum.map(present, &Keyword.fetch!(opts, &1))) do
      [_first, _second | _] -> {:error, {:conflicting_options, present}}
      _ -> :ok
    end
  end

  defp normalize_opts(opts) do
    opts
    |> normalize_aliases(:system_prompt, [:instructions, :system])
    |> normalize_aliases(:max_output_tokens, [:max_tokens])
  end

  # Assumes check_aliases/3 passed, so every present value is the same.
  defp normalize_aliases(opts, canonical, aliases) do
    case Enum.filter([canonical | aliases], &Keyword.has_key?(opts, &1)) do
      [] ->
        opts

      [first | _] = present ->
        Enum.each(present -- [canonical], fn alias_key ->
          Logger.warning("#{inspect(alias_key)} is deprecated; use #{inspect(canonical)}")
        end)

        value = Keyword.fetch!(opts, first)
        opts |> Keyword.drop(aliases) |> Keyword.put(canonical, value)
    end
  end

  defp build_session(api_key, opts, base_url, headers, request_fields, finch) do
    http_fn = Keyword.get(opts, :http_fn, &default_http/1)

    session = %__MODULE__{
      api_key: api_key,
      base_url: base_url,
      headers: headers,
      request_fields: request_fields,
      finch: finch,
      model: Keyword.get(opts, :model, @default_model),
      store: Keyword.get(opts, :store, true),
      instructions: Keyword.get(opts, :system_prompt),
      reasoning_effort: Keyword.get(opts, :reasoning_effort),
      max_output_tokens: Keyword.get(opts, :max_output_tokens),
      truncation: Keyword.get(opts, :truncation),
      receive_timeout: Keyword.get(opts, :receive_timeout, @default_receive_timeout),
      connect_timeout: Keyword.get(opts, :connect_timeout),
      http_fn: http_fn,
      client_session_id: generate_session_id(),
      previous_response_id: nil,
      history: [],
      pending_turn: nil
    }

    {:ok, session}
  end

  defp present(value) when is_binary(value) do
    if String.trim(value) == "", do: nil, else: value
  end

  defp present(_value), do: nil

  @impl GenAgent.Backend
  def prompt(%__MODULE__{} = session, prompt) when is_binary(prompt) do
    request = build_request(session, prompt)

    case session.http_fn.(request) do
      {:ok, body} ->
        with {:ok, events} <- parse_response(body, session.client_session_id) do
          {:ok, events, remember_pending_turn(session, prompt, body, events)}
        end

      {:error, reason} ->
        case conversation_lost_body(session, reason) do
          {:ok, body} ->
            error = Event.new(:error, %{reason: backend_error({:conversation_lost, body})})
            {:ok, [error], %{session | previous_response_id: nil}}

          :not_lost ->
            {:error, backend_error(reason)}
        end
    end
  rescue
    e -> {:error, backend_error({:http_fn_raised, Exception.message(e)})}
  end

  defp parse_response(body, client_session_id) when is_map(body) do
    {:ok, response_to_events(body, client_session_id)}
  rescue
    e -> {:error, invalid_response(body, Exception.message(e))}
  end

  defp parse_response(body, _client_session_id),
    do: {:error, invalid_response(body, "Expected a map response body")}

  defp invalid_response(body, message) do
    if Code.ensure_loaded?(Error),
      do: Error.new(:openai, :invalid_response, body, message: message),
      else: {:invalid_response, body}
  end

  defp backend_error(reason) do
    if Code.ensure_loaded?(Error),
      do: Error.normalize(:openai, reason),
      else: reason
  end

  @impl GenAgent.Backend
  def update_session(%__MODULE__{store: false, pending_turn: {input, output}} = session, %{
        text: _text
      }) do
    %{
      session
      | previous_response_id: nil,
        history: session.history ++ input ++ output,
        pending_turn: nil
    }
  end

  def update_session(%__MODULE__{} = session, %{response_id: response_id})
      when session.store and is_binary(response_id) and response_id != "" do
    %{session | previous_response_id: response_id}
  end

  def update_session(%__MODULE__{} = session, _data), do: session

  if {:reset_session, 1} in GenAgent.Backend.behaviour_info(:callbacks),
    do: @impl(GenAgent.Backend)

  def reset_session(%__MODULE__{} = session),
    do: {:ok, %{session | previous_response_id: nil, history: [], pending_turn: nil}}

  @impl GenAgent.Backend
  def terminate_session(%__MODULE__{}), do: :ok

  # ---------------------------------------------------------------------------
  # Request building
  # ---------------------------------------------------------------------------

  defp build_request(%__MODULE__{} = session, prompt) do
    input = [%{role: "user", content: prompt}]

    body =
      %{
        model: session.model,
        input: if(session.store, do: input, else: session.history ++ input),
        store: session.store
      }
      |> maybe_put(:instructions, session.instructions)
      |> maybe_put_previous_response_id(session)
      |> maybe_include_reasoning(session)
      |> maybe_put(:max_output_tokens, session.max_output_tokens)
      |> maybe_put(:truncation, session.truncation)
      |> maybe_put_reasoning(session.reasoning_effort)
      |> Map.merge(session.request_fields)

    %{
      url: session.base_url <> "/responses",
      headers:
        [
          {"authorization", "Bearer #{session.api_key || ""}"},
          {"content-type", "application/json"}
        ] ++ session.headers,
      body: body,
      receive_timeout: session.receive_timeout,
      connect_timeout: session.connect_timeout,
      finch: session.finch
    }
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp maybe_put_previous_response_id(map, %__MODULE__{store: true} = session),
    do: maybe_put(map, :previous_response_id, session.previous_response_id)

  defp maybe_put_previous_response_id(map, _session), do: map

  defp maybe_include_reasoning(map, %__MODULE__{store: false}),
    do: Map.put(map, :include, ["reasoning.encrypted_content"])

  defp maybe_include_reasoning(map, _session), do: map

  defp remember_pending_turn(%__MODULE__{store: false} = session, prompt, body, events) do
    if Enum.any?(events, &(&1.kind == :result)) do
      input = [%{role: "user", content: prompt}]
      output = if is_list(body["output"]), do: body["output"], else: []
      %{session | pending_turn: {input, output}}
    else
      session
    end
  end

  defp remember_pending_turn(session, _prompt, _body, _events), do: session

  defp maybe_put_reasoning(map, nil), do: map
  defp maybe_put_reasoning(map, effort), do: Map.put(map, :reasoning, %{effort: effort})

  defp conversation_lost_body(
         %__MODULE__{store: true, previous_response_id: previous_id},
         {:http_error, status, %{"error" => %{} = error} = body}
       )
       when is_binary(previous_id) and status in [400, 404] do
    code = error["code"] || error["type"]

    if code in @conversation_error_codes and
         (status == 400 or code == "previous_response_not_found"),
       do: {:ok, body},
       else: :not_lost
  end

  defp conversation_lost_body(
         %__MODULE__{} = session,
         %{__struct__: Error, status: status, raw: %Req.Response{body: body}}
       ),
       do: conversation_lost_body(session, {:http_error, status, body})

  defp conversation_lost_body(
         %__MODULE__{} = session,
         %{__struct__: Error, status: status, raw: %{body: body}}
       ),
       do: conversation_lost_body(session, {:http_error, status, body})

  defp conversation_lost_body(_session, _reason), do: :not_lost

  # ---------------------------------------------------------------------------
  # Response parsing
  # ---------------------------------------------------------------------------

  defp response_to_events(body, client_session_id) when is_map(body) do
    usage = extract_usage(body)
    response_id = body["id"]
    status = body["status"]

    usage_events =
      case usage do
        nil -> []
        u -> [Event.new(:usage, u)]
      end

    terminal_event =
      case response_error(body) do
        nil ->
          result_data =
            %{
              text: extract_text(body),
              session_id: client_session_id,
              response_id: response_id,
              stop_reason: status,
              model: body["model"]
            }
            |> drop_nil_values()

          Event.new(:result, result_data)

        reason ->
          error_data =
            %{reason: backend_error(reason), response_id: response_id, status: status}
            |> drop_nil_values()

          Event.new(:error, error_data)
      end

    usage_events ++ [terminal_event]
  end

  defp response_error(%{"status" => "failed"} = body),
    do: {:response_failed, body["error"]}

  defp response_error(%{"status" => "incomplete"} = body),
    do: {:response_incomplete, body["incomplete_details"]}

  defp response_error(%{"status" => "completed"} = body) do
    case extract_refusal(body) do
      nil -> nil
      refusal -> {:refusal, refusal}
    end
  end

  defp response_error(body), do: {:unexpected_response_status, body["status"]}

  defp extract_refusal(%{"output" => output}) when is_list(output) do
    Enum.find_value(output, fn
      %{"type" => "refusal", "refusal" => refusal} ->
        refusal

      %{"type" => "message", "content" => content} when is_list(content) ->
        Enum.find_value(content, fn
          %{"type" => "refusal", "refusal" => refusal} -> refusal
          _ -> nil
        end)

      _ ->
        nil
    end)
  end

  defp extract_refusal(_), do: nil

  defp extract_text(%{"output" => output}) when is_list(output) do
    output
    |> Enum.filter(&match?(%{"type" => "message"}, &1))
    |> Enum.flat_map(fn message -> Map.get(message, "content", []) end)
    |> Enum.map_join("", fn
      %{"type" => "output_text", "text" => text} when is_binary(text) -> text
      _ -> ""
    end)
  end

  defp extract_text(_), do: ""

  defp extract_usage(%{"usage" => %{} = usage}) do
    input = usage["input_tokens"]
    output = usage["output_tokens"]
    total = usage["total_tokens"]
    reasoning = get_in(usage, ["output_tokens_details", "reasoning_tokens"])
    cached = get_in(usage, ["input_tokens_details", "cached_tokens"])

    case {input, output, total, reasoning, cached} do
      {nil, nil, nil, nil, nil} ->
        nil

      _ ->
        %{
          input_tokens: input,
          output_tokens: output,
          total_tokens: total,
          reasoning_output_tokens: reasoning,
          cached_input_tokens: cached,
          context_tokens: if(is_integer(input) and input > 0, do: input)
        }
        |> drop_nil_values()
    end
  end

  defp extract_usage(_), do: nil

  # ---------------------------------------------------------------------------
  # HTTP + helpers
  # ---------------------------------------------------------------------------

  defp default_http(%{url: url, headers: headers, body: body} = request) do
    req_opts =
      [headers: headers, json: body, retry: false, redirect: false]
      |> maybe_put_opt(:receive_timeout, request[:receive_timeout])
      |> maybe_put_opt(:finch, request[:finch])
      |> maybe_put_connect_timeout(request[:finch], request[:connect_timeout])

    case Req.post(url, req_opts) do
      {:ok, %Req.Response{status: 200, body: body}} ->
        {:ok, body}

      {:ok, %Req.Response{status: status, body: body, headers: headers} = response} ->
        if Code.ensure_loaded?(Error) do
          {:error, Error.http(:openai, status, body, headers, response)}
        else
          {:error, {:http_error, status, body}}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp maybe_put_opt(opts, _key, nil), do: opts
  defp maybe_put_opt(opts, key, value), do: Keyword.put(opts, key, value)

  defp maybe_put_connect_timeout(opts, _finch, nil), do: opts
  defp maybe_put_connect_timeout(opts, finch, _timeout) when not is_nil(finch), do: opts

  defp maybe_put_connect_timeout(opts, nil, timeout) do
    opts |> Keyword.put(:finch, nil) |> Keyword.put(:connect_options, timeout: timeout)
  end

  defp generate_session_id do
    "openai-" <>
      (:crypto.strong_rand_bytes(8) |> Base.url_encode64(padding: false))
  end

  defp drop_nil_values(map) do
    map
    |> Enum.reject(fn {_k, v} -> is_nil(v) end)
    |> Map.new()
  end
end

defimpl Inspect, for: GenAgent.Backends.OpenAI do
  import Inspect.Algebra

  def inspect(session, opts) do
    fields = [
      model: session.model,
      reasoning_effort: session.reasoning_effort,
      max_output_tokens: session.max_output_tokens,
      receive_timeout: session.receive_timeout,
      connect_timeout: session.connect_timeout,
      client_session_id: session.client_session_id
    ]

    docs =
      Enum.map(fields, fn {key, value} ->
        concat([Atom.to_string(key), ": ", to_doc(value, opts)])
      end)

    concat(["#GenAgent.Backends.OpenAI<", concat(Enum.intersperse(docs, ", ")), ">"])
  end
end
