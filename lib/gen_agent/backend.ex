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
  are required; `prompt/3`, `checkpoint_session/2`, `update_session/2`,
  `resume_session/2`, `reset_session/1`, and `options_schema/0` are optional.

  ## Describing options

  A backend may implement `c:options_schema/0` to describe the options
  its `start_session/1` accepts as data. A host can then list them,
  convert external input such as JSON strings to the right values, hide
  the ones it manages itself, and check them with `validate_options/2`
  without starting a session.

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

  @typedoc "A kind of value an option takes. `:number` is an integer or a float."
  @type option_type ::
          :string | :integer | :number | :boolean | :atom | :list | :map | :any

  @typedoc """
  Description of one option.

    * `:type` - an `t:option_type/0`, or a list of them when the option
      takes more than one kind of value.
    * `:values` - the allowed atoms when `:type` is or includes `:atom`,
      or `nil` when any atom is allowed or the type has no atoms.
    * `:doc` - a human-readable description.
    * `:internal` - `true` when the option is managed by core, the host or
      the backend and must not be offered to users.
  """
  @type option_spec :: %{
          type: option_type() | [option_type()],
          values: [atom()] | nil,
          doc: String.t(),
          internal: boolean()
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

  Called only while the agent is idle by `GenAgent.reset_session/2`.
  The returned session replaces the current one atomically. The callback
  should be quick and manage any backend resources it replaces. On error,
  the existing session remains unchanged. Optional; unsupported backends
  return `{:error, :unsupported}` from the public API.
  """
  @callback reset_session(session()) :: {:ok, session()} | {:error, term()}

  @doc """
  Tear down a session.

  Called from the agent's termination callback on shutdown and crashes
  that run that callback. Abrupt exits such as `:kill` bypass it. Backends
  should release any resources held by the session here and make cleanup
  idempotent.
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

  @optional_callbacks [
    options_schema: 0,
    prompt: 3,
    checkpoint_session: 2,
    resume_session: 2,
    update_session: 2,
    reset_session: 1
  ]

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
  Check `opts` against the schema of `backend` without starting anything.

  Returns:

    * `:ok` - every key is in the schema and every value has a listed
      type and, for atoms, an allowed value.
    * `:unknown` - `backend` has no schema, so nothing was checked.
    * `{:error, {:invalid_options, opts}}` - `opts` is not a keyword list.
    * `{:error, {:unknown_option, key}}` - `key` is not in the schema.
    * `{:error, {:invalid_option, key, value}}` - wrong type or atom.

  The first problem found is returned. A `nil` value means "not set" and
  is accepted for any listed key. Some backends reject an explicit `nil`
  in `start_session/1`, so drop unset keys before starting a session.
  Internal options are checked like any other; rejecting them from user
  input is up to the host, using the `:internal` flag.

  `:ok` does not guarantee that `start_session/1` succeeds. The schema
  does not express ranges, list contents, string formats, conflicts
  between options or required credentials.
  """
  @spec validate_options(module(), keyword()) ::
          :ok
          | :unknown
          | {:error,
             {:invalid_options, term()}
             | {:unknown_option, atom()}
             | {:invalid_option, atom(), term()}}
  def validate_options(backend, opts) when is_atom(backend) do
    case options_schema(backend) do
      nil -> :unknown
      schema -> check_options(schema, opts)
    end
  end

  defp check_options(schema, opts) do
    if Keyword.keyword?(opts),
      do: Enum.find_value(opts, :ok, &option_error(schema, &1)),
      else: {:error, {:invalid_options, opts}}
  end

  defp option_error(schema, {key, value}) do
    case Keyword.fetch(schema, key) do
      :error ->
        {:error, {:unknown_option, key}}

      {:ok, spec} ->
        if not valid_option?(spec, value), do: {:error, {:invalid_option, key, value}}
    end
  end

  defp valid_option?(_spec, nil), do: true

  defp valid_option?(%{type: type, values: values}, value) do
    type |> List.wrap() |> Enum.any?(&of_type?(&1, value, values))
  end

  defp of_type?(:string, value, _values), do: is_binary(value)
  defp of_type?(:integer, value, _values), do: is_integer(value)
  defp of_type?(:number, value, _values), do: is_number(value)
  defp of_type?(:boolean, value, _values), do: is_boolean(value)
  defp of_type?(:atom, value, nil), do: is_atom(value)
  defp of_type?(:atom, value, values), do: value in values
  defp of_type?(:list, value, _values), do: is_list(value)
  defp of_type?(:map, value, _values), do: is_map(value)
  defp of_type?(:any, _value, _values), do: true
end
