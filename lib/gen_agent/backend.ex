defmodule GenAgent.Backend do
  @moduledoc """
  Behaviour for GenAgent LLM backends.

  A backend is responsible for:

    * Starting and terminating a persistent session with an LLM.
    * Translating a prompt into a stream of `GenAgent.Event` values.
    * Optionally tracking state that changes between turns (e.g. a
      session id assigned by the backend after the first response).

  The state machine owns backend lifecycle. It calls `start_session/1`
  once when the agent boots, `prompt/2` (or optional `prompt/3`) on each turn, and
  `terminate_session/1` from its termination callback. These three callbacks
  are required. `prompt/3`, `checkpoint_session/2`, `update_session/2`,
  `resume_session/2`, `reset_session/1`, `options_schema/0`,
  `deliver/3`, and `check_options/1` are optional.

  ## Describing options

  A backend may implement `c:options_schema/0` to describe the options
  its `start_session/1` accepts as data. A host can then list them,
  convert external input such as JSON strings to the right values, hide
  the ones it manages itself, and check them with `validate_options/2`
  without starting a session.

  A schema describes the shape of each value. It cannot express ranges,
  conflicts between options or string formats, so a backend should also
  implement `c:check_options/1` and call it from `start_session/1`.

  ### Converting external input

  Input such as JSON has no atoms or tuples, so a host converts it using
  the schema:

    * `:atom` with `:values` - match the string against the listed atoms,
      for example `Enum.find(values, &(Atom.to_string(&1) == input))`.
    * `:atom` without `:values` - the schema does not bound the input. Keep
      an explicit allowlist in the host, or pass the string when the type
      also includes `:string`. Never call `String.to_atom/1` on input, as
      atoms are not garbage collected.
    * `:string_pairs` - the JSON form is an array of two-string arrays,
      such as `[["NAME", "value"]]`. Convert each to a `{name, value}`
      tuple. A JSON object is the form for `:map`, where listed.

  ## Trust boundary

  Backend options are trusted configuration. They can choose which
  program runs, where prompts and credentials are sent, which local files
  are read and what the agent is allowed to do. Neither `options_schema/0`
  nor `validate_options/2` makes a value safe; they only describe and
  check it.

  A host that takes options from someone less trusted than itself should:

    * reject every `internal: true` option;
    * reject every option with `sensitive: true` or `secret: true` by default, and enable one
      only deliberately, restricting its values (for example to a list of
      approved base URLs or directories). Operators may see sensitive values
      unless they are also secret;
    * keep `secret: true` values out of logs, listings and error messages;
    * treat every option of a backend without a schema as both sensitive and
      secret.

  The flags are advice from the backend author. An unmarked option is not
  a guarantee of safety.

  ## Session values

  A `session` is an opaque term owned by the backend. It is passed back
  to the backend on each call so that the backend can carry private
  state across turns without needing its own process. Backends that need
  a process of their own can store its pid inside the session term.

  Because `prompt/2` can mutate session state (for example, capturing
  a `session_id` the first time the backend sees one), it returns an
  updated session alongside the event stream. The state machine
  replaces its cached session with whatever `prompt/2` returns.

  ## Event stream contract

  The enumerable returned from `prompt/2` must:

    * Yield `GenAgent.Event` values in arrival order.
    * Emit exactly one terminal event (`:result` or `:error`) as the
      final element. The state machine stops consuming the stream after
      a terminal event.
    * Be safe to consume from inside a `Task` (the state machine runs
      prompt execution under a `Task.Supervisor`).

  Streams may be lazy. A lazy stream that blocks until fresh events
  arrive is the expected shape for backends that wrap long-running CLIs.

  ## Cancellation and cleanup

  GenAgent stops the active prompt task on interruption, watchdog timeout,
  or agent exit, including abrupt exits that bypass termination callbacks.
  Backends must not rely on `terminate_session/1` or a stream finalizer
  running after such an exit.

  Stopping a BEAM task does not establish that a provider's subprocess or
  remote request has stopped. The backend and its transport are responsible
  for external cancellation and resource cleanup.
  """

  alias GenAgent.Event

  @typedoc "Opaque session term owned by the backend."
  @type session :: term()

  @typedoc """
  A kind of value an option takes. `:number` is an integer or a float.
  `:string_pairs` is a list of `{string, string}` tuples.
  """
  @type option_type ::
          :string
          | :integer
          | :number
          | :boolean
          | :atom
          | :list
          | :string_pairs
          | :map
          | :any

  @typedoc """
  Description of one option.

    * `:type` - an `t:option_type/0`, or a list of them when the option
      takes more than one kind of value.
    * `:values` - the allowed atoms when `:type` is or includes `:atom`,
      or `nil` when any atom is allowed or the type has no atoms.
    * `:doc` - a human-readable description.
    * `:internal` - `true` when the option is managed by core, the host or
      the backend and must not be offered to users.
    * `:nullable` - `true` when an explicit `nil` is accepted. Defaults to
      `false`.
    * `:sensitive` - `true` when the value affects endpoints, credentials,
      code that runs, files that are accessed or the agent's permissions.
      See "Trust boundary" in the module docs. Defaults to `false`.
    * `:secret` - `true` when the value can contain credentials or tokens.
      Set `:sensitive` to `true` for every secret option. Defaults to `false`.
  """
  @type option_spec :: %{
          required(:type) => option_type() | [option_type()],
          required(:values) => [atom()] | nil,
          required(:doc) => String.t(),
          required(:internal) => boolean(),
          optional(:nullable) => boolean(),
          optional(:sensitive) => boolean(),
          optional(:secret) => boolean()
        }

  @typedoc "Option descriptions keyed by option name."
  @type options_schema :: [{atom(), option_spec()}]

  @doc """
  Start a new session with the backend.

  Called once when the agent boots. `opts` are the backend options
  returned from the implementation's `c:GenAgent.init_agent/1`.
  """
  @callback start_session(opts :: keyword()) ::
              {:ok, session()} | {:error, term()}

  @doc """
  Dispatch a prompt on a session.

  Returns an event stream and an updated session. The state machine
  replaces its cached session with the returned value before the next
  call.

  A synchronous `{:error, reason}` return indicates the prompt could
  not be dispatched at all (e.g. the backend process is down). Errors
  that occur mid-turn should be delivered via an `:error` terminal
  event on the stream instead.
  """
  @callback prompt(session(), prompt :: String.t()) ::
              {:ok, Enumerable.t(Event.t()), session()}
              | {:error, term()}

  @doc """
  Dispatch a prompt with a request-scoped session checkpoint.

  `context.checkpoint.(id)` synchronously acknowledges a nonempty CLI session
  identifier while this prompt task is active. The first identifier wins;
  repeated identical identifiers are accepted. Invalid, conflicting, stale,
  or caller-mismatched checkpoints return `{:error, reason}`. A backend must
  fail its turn when a present identifier is rejected. The checkpoint is
  independent of the normalized event stream and its capture limits.

  Optional. Backends without this callback continue to use `prompt/2`.
  """
  @callback prompt(
              session(),
              prompt :: String.t(),
              context :: %{checkpoint: (term() -> :ok | {:error, atom()})}
            ) ::
              {:ok, Enumerable.t(Event.t()), session()}
              | {:error, term()}

  @doc "Apply an acknowledged CLI identifier to a backend session."
  @callback checkpoint_session(session(), session_id :: String.t()) :: session()

  @doc """
  Fold a terminal event's data into the session.

  Called once per turn, when the terminal `:result` event arrives,
  with the terminal event's `:data` map. Backends use this hook to
  capture identifiers assigned after the first response (for example,
  Claude's `session_id`).

  Optional. If not implemented, the session is unchanged.
  """
  @callback update_session(session(), event_data :: map()) :: session()

  @doc """
  Resume a previously-persisted session by id.

  Optional. Called during agent startup when `GenAgent.start_agent/2` receives
  a session ID in `:resume`. The host is responsible for storing that ID.
  """
  @callback resume_session(session_id :: String.t(), opts :: keyword()) ::
              {:ok, session()} | {:error, term()}

  @doc """
  Reset conversation context in place while preserving backend configuration.

  Called by `GenAgent.reset_session/2` while idle and after a turn fails
  with `:session_not_found`.
  The returned session replaces the current one atomically. The callback
  should be quick and manage any backend resources it replaces. On error,
  the existing session remains unchanged. Optional; unsupported backends
  return `{:error, :unsupported}` from the public API.
  """
  @callback reset_session(session()) :: {:ok, session()} | {:error, term()}

  @doc """
  Tear down a session.

  Called from the agent's termination callback on shutdown and crashes
  that run that callback. Abrupt exits such as `:kill` bypass it. During
  delivery an independent monitor also calls this function if the agent
  dies before completing cleanup. Release session resources here and make
  cleanup idempotent.
  """
  @callback terminate_session(session()) :: :ok

  @doc """
  Describe the options `start_session/1` accepts.

  List every accepted key, including aliases and the ones marked
  `internal: true`. The result must not depend on a session, and
  computing it must have no side effects.

  Optional. See `options_schema/1` and `validate_options/2`.
  """
  @callback options_schema() :: options_schema()

  @doc """
  Run every deterministic check `start_session/1` makes on `opts`.

  The callback must be pure: no credential or environment lookup, no
  filesystem, network or process setup, and no logging. `start_session/1`
  should call it first, so that the two cannot disagree. Checks that need
  the outside world, such as a missing API key, stay in `start_session/1`.

  A non-keyword `opts` returns `{:error, {:invalid_options, opts}}`.

  Optional. Without it, `validate_options/2` checks against the schema.
  """
  @callback check_options(opts :: keyword()) :: :ok | {:error, term()}

  @doc """
  Supply information without starting a turn. Optional.

  The agent starts a linked worker on its task supervisor, which needs
  a free slot alongside the prompt task. The agent continues processing
  events while the worker runs. During a turn it passes the session
  from the start of the turn, even after a checkpoint. Return quickly,
  never wait for the turn, and do not rely on an updated session.

  `:mode` is `:join` during a turn or `:context` for idle context only.
  `:from` is a provenance label or `nil`. The adapter decides how to
  present it. Include `joined_running_turn: boolean` in the receipt when
  known. Return `{:error, :unsupported}` for incompatible sessions.
  The worker is killed after two seconds. A timeout leaves the outcome
  unknown because a session process can still act on a message it received.
  See `GenAgent.deliver/3` for ordering and instruction handling.
  """
  @callback deliver(session(), text :: String.t(), opts :: keyword()) ::
              {:ok, receipt :: map()} | {:error, term()}

  @doc """
  List the questions the session is waiting for the host to answer. Optional.

  Implement it together with `c:respond/3`. It runs like `c:deliver/3`: in a
  linked worker that is killed after two seconds, with the session from the
  start of the turn while a turn is running. Return quickly and never wait
  for the turn. Because that session handle can be older than the request,
  keep pending requests somewhere the handle can reach, such as a process.
  """
  @callback pending_requests(session()) ::
              {:ok, [GenAgent.Request.t()]} | {:error, term()}

  @doc """
  Answer one pending request. Optional; implement it together with
  `c:pending_requests/1`.

  Check and remove the request in one step, so that one id is answered at
  most once. Return `{:error, :unknown_request}`, and do nothing, for an id
  that is not pending: already answered, expired, its turn ended or
  interrupted, the session reset, or issued by another session. Core calls
  this at most once per `GenAgent.respond/4` call and never retries. It runs
  under the same worker and time limit as `c:pending_requests/1`.
  """
  @callback respond(session(), request_id :: binary(), GenAgent.Request.decision()) ::
              :ok | {:error, term()}

  @optional_callbacks [
    pending_requests: 1,
    respond: 3,
    deliver: 3,
    check_options: 1,
    options_schema: 0,
    prompt: 3,
    checkpoint_session: 2,
    resume_session: 2,
    update_session: 2,
    reset_session: 1
  ]

  @doc """
  Check for an optional feature without starting a session.

    * `:deliver` - the backend exports `c:deliver/3`.
    * `:requests` - the backend exports both `c:pending_requests/1` and
      `c:respond/3`.

  Individual sessions can still return `{:error, :unsupported}`.
  """
  @spec supports?(module(), :deliver | :requests) :: boolean()
  def supports?(backend, :deliver) do
    Code.ensure_loaded?(backend) and function_exported?(backend, :deliver, 3)
  end

  def supports?(backend, :requests) do
    Code.ensure_loaded?(backend) and function_exported?(backend, :pending_requests, 1) and
      function_exported?(backend, :respond, 3)
  end

  @doc """
  Return the options schema of `backend`, or `nil` if it has none.

  `nil` is also returned for a module that cannot be loaded.
  """
  @spec options_schema(module()) :: options_schema() | nil
  def options_schema(backend) when is_atom(backend) do
    if Code.ensure_loaded?(backend) and function_exported?(backend, :options_schema, 0),
      do: backend.options_schema()
  end

  @doc """
  Check `opts` for `backend` without starting anything.

  Uses the backend's `c:check_options/1` when it is exported, and
  otherwise checks `opts` against its `c:options_schema/0`.

  Returns:

    * `:ok` - the options passed.
    * `:unknown` - `backend` has neither callback, so nothing was checked.
    * `{:error, {:invalid_options, opts}}` - `opts` is not a keyword list.
    * `{:error, reason}` - the first problem found. The schema check
      returns `{:unknown_option, key}` or `{:invalid_option, key, value}`,
      and `c:check_options/1` may return other reasons.

  For options marked `secret: true` in the schema, replaces values in
  `{:invalid_option, key, value}` and secret entries in
  `{:invalid_options, opts}` lists with `:invalid`, including in errors
  returned by `c:check_options/1`.

  The schema check accepts `nil` only for `nullable: true` options, and
  does not express ranges, string formats, conflicts between options or
  the contents of `:list` and `:map` values. Internal and sensitive
  options are checked like any other; rejecting them from user input is up
  to the host.

  `:ok` does not guarantee that `start_session/1` succeeds: credentials,
  executables and the provider are not checked.
  """
  @spec validate_options(module(), keyword()) :: :ok | :unknown | {:error, term()}
  def validate_options(backend, opts) when is_atom(backend) do
    cond do
      Code.ensure_loaded?(backend) and function_exported?(backend, :check_options, 1) ->
        opts
        |> with_keyword(&backend.check_options/1)
        |> redact_backend_error(backend)

      schema = options_schema(backend) ->
        opts
        |> with_keyword(&check_schema(schema, &1))
        |> redact_option_error(schema)

      true ->
        :unknown
    end
  end

  defp with_keyword(opts, check) do
    if Keyword.keyword?(opts),
      do: check.(opts),
      else: {:error, {:invalid_options, opts}}
  end

  defp check_schema(schema, opts), do: Enum.find_value(opts, :ok, &option_error(schema, &1))

  defp option_error(schema, {key, value}) do
    case Keyword.fetch(schema, key) do
      :error ->
        {:error, {:unknown_option, key}}

      {:ok, spec} ->
        if not valid_option?(spec, value), do: {:error, {:invalid_option, key, value}}
    end
  end

  defp redact_backend_error({:error, {:invalid_option, _key, _value}} = error, backend),
    do: redact_option_error(error, options_schema(backend))

  defp redact_backend_error({:error, {:invalid_options, opts}} = error, backend)
       when is_list(opts),
       do: redact_option_error(error, options_schema(backend))

  defp redact_backend_error(result, _backend), do: result

  defp redact_option_error(result, nil), do: result

  defp redact_option_error({:error, {:invalid_option, key, value}}, schema),
    do: {:error, {:invalid_option, key, redact_value(schema, key, value)}}

  defp redact_option_error({:error, {:invalid_options, opts}}, schema),
    do: {:error, {:invalid_options, redact_entries(opts, schema)}}

  defp redact_option_error(result, _schema), do: result

  defp redact_entries([{key, value} | rest], schema),
    do: [{key, redact_value(schema, key, value)} | redact_entries(rest, schema)]

  defp redact_entries([entry | rest], schema), do: [entry | redact_entries(rest, schema)]
  defp redact_entries(tail, _schema), do: tail

  defp redact_value(schema, key, value) when is_atom(key) do
    case Keyword.get(schema, key) do
      %{secret: true} -> :invalid
      _ -> value
    end
  end

  defp redact_value(_schema, _key, value), do: value

  defp valid_option?(spec, nil), do: Map.get(spec, :nullable, false)

  defp valid_option?(%{type: type} = spec, value) do
    type |> List.wrap() |> Enum.any?(&of_type?(&1, value, spec[:values]))
  end

  defp of_type?(:string, value, _values), do: is_binary(value)
  defp of_type?(:integer, value, _values), do: is_integer(value)
  defp of_type?(:number, value, _values), do: is_number(value)
  defp of_type?(:boolean, value, _values), do: is_boolean(value)
  defp of_type?(:atom, value, nil), do: is_atom(value)
  defp of_type?(:atom, value, values), do: value in values
  defp of_type?(:list, value, _values), do: is_list(value)
  defp of_type?(:string_pairs, value, _values), do: string_pairs?(value)
  defp of_type?(:map, value, _values), do: is_map(value)
  defp of_type?(:any, _value, _values), do: true

  defp string_pairs?([]), do: true

  defp string_pairs?([{name, value} | rest]) when is_binary(name) and is_binary(value),
    do: string_pairs?(rest)

  defp string_pairs?(_value), do: false
end
