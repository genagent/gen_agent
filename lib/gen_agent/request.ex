defmodule GenAgent.Request do
  @moduledoc """
  A question a backend is waiting for the host to answer, such as a tool
  permission request.

  Adapters build these in `c:GenAgent.Backend.pending_requests/1`; the host
  lists them with `GenAgent.pending_requests/2` and answers one with
  `GenAgent.respond/4`.

  ## Sensitive content

  `input` and `raw` can hold sensitive content: file contents, commands,
  credentials or anything else the provider put in the request. Do not log
  or export them without filtering. Core puts no field of a request in its
  telemetry.

  ## Fields

    * `id` - assigned by the backend, unique within the session.
    * `kind` - `:tool_permission` for now; adapters may use other atoms.
    * `tool` - the tool name, or `nil`.
    * `input` - the tool input, or `nil`.
    * `requested_at` - when the backend received the request.
    * `raw` - the provider payload, possibly empty.
  """

  @enforce_keys [:id, :kind, :requested_at]
  defstruct [:id, :kind, :tool, :input, :requested_at, raw: %{}]

  @type t :: %__MODULE__{
          id: binary(),
          kind: :tool_permission | atom(),
          tool: binary() | nil,
          input: map() | nil,
          requested_at: DateTime.t(),
          raw: map()
        }

  @typedoc """
  An answer to a pending request. `{:allow, input}` allows it with the given
  input in place of the requested one. `{:deny, reason}` refuses it.
  """
  @type decision :: :allow | {:allow, map()} | {:deny, binary()}
end
