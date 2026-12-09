defmodule GenAgent.Event do
  @moduledoc """
  A normalized event emitted by a backend during a prompt turn.

  Backends translate their native event streams into `GenAgent.Event` values
  so the state machine and user callbacks see a consistent shape regardless
  of which LLM is on the other end.

  ## Event kinds

    * `:session` -- backend-reported session metadata, such as the model.
      See "Session ids" below.
    * `:text` -- an assistant text chunk (delta). `data` carries `%{text: String.t()}`.
      A backend can set `message_boundary: true` when the text starts a
      separate completed assistant message rather than continuing a delta.
    * `:tool_use` -- the agent invoked a tool. `data` is backend-specific.
    * `:tool_result` -- a tool returned. `data` is backend-specific.
    * `:usage` -- per-turn usage measurements. See the usage keys below.
    * `:result` -- terminal event for a successful turn. `data` carries at
      minimum `%{text: String.t()}` with the full assembled assistant text.
    * `:error` -- terminal event for a failed turn. `data` carries
      `%{reason: term()}`.

  Exactly one terminal event (`:result` or `:error`) is emitted per turn.
  Custom atom kinds are also accepted by `new/2` and are nonterminal.

  ## Session ids

  The `:session` event's `data` carries `session_id: String.t()` when the
  backend knows it. The key is omitted otherwise, and a turn can have no
  `:session` event at all.

  The CLI backends (`GenAgent.Backends.Claude` and `GenAgent.Backends.Codex`)
  emit it as soon as the CLI reports the id, before the turn ends. Backends
  that cannot (the HTTP backends report their id only on the terminal
  `:result`) give no such promise.

  With an early id, a host can resume a conversation after a turn that
  fails, is interrupted, hits the watchdog, or crashes. Core already
  checkpoints a CLI backend's id for later turns on the same surviving
  agent. The handoff below matters when the host needs the id independently
  of that agent, for example to resume after the agent is gone.

  Read it in `c:GenAgent.handle_stream_event/2`, which sees every event as
  it is consumed. In the callback, hand the id off right away (for example
  by sending it to another process): agent state returned during a turn is
  lost if the turn is interrupted, times out, or crashes.

  The opt-in `stream_to:` relay of `GenAgent.tell_with_completion/5` and
  `GenAgent.Client.submit_with_completion/4` is best effort. It runs after
  the callback, so an event can be lost if the callback crashes or the
  request ends before the event is forwarded. Do not rely on it alone for
  the id.

  ## Usage keys

  The `:usage` event's `data` and `GenAgent.Response`'s `usage` use these
  atom keys when the backend can report the corresponding measurements:

    * `:input_tokens` -- total input tokens for the turn, including cache reads
      and writes.
    * `:cached_input_tokens` -- input tokens read from cache, a subset of
      `:input_tokens`.
    * `:cache_write_input_tokens` -- input tokens written to cache, a subset of
      `:input_tokens`.
    * `:output_tokens` -- total output tokens for the turn.
    * `:reasoning_output_tokens` -- reasoning tokens, a subset of
      `:output_tokens`.
    * `:context_tokens` -- the backend's measurement of the prompt context
      size, which can differ from the turn's total input.
    * `:cost_usd` -- the provider-reported turn cost in US dollars.

  Backends omit unavailable measurements and may include additional keys.
  The keys above have the same meanings across backends.
  """

  @type kind ::
          :session
          | :text
          | :tool_use
          | :tool_result
          | :usage
          | :result
          | :error
          | atom()

  @type t :: %__MODULE__{
          kind: kind(),
          data: map(),
          timestamp: integer()
        }

  defstruct [:kind, :data, :timestamp]

  @doc """
  Build an event of the given `kind` with `data`.

  The timestamp is stamped from `System.monotonic_time/1` in milliseconds,
  so event timestamps are suitable for computing durations within a single
  turn but are not wall-clock values.

  ## Examples

      iex> event = GenAgent.Event.new(:text, %{text: "hello"})
      iex> {event.kind, event.data, is_integer(event.timestamp)}
      {:text, %{text: "hello"}, true}
  """
  @spec new(kind(), map()) :: t()
  def new(kind, data \\ %{}) when is_atom(kind) and is_map(data) do
    %__MODULE__{
      kind: kind,
      data: data,
      timestamp: System.monotonic_time(:millisecond)
    }
  end

  @doc """
  True if the event is a terminal event (`:result` or `:error`).

  Terminal events mark the end of a turn. The stream from
  `c:GenAgent.Backend.prompt/2` should emit exactly one terminal event.

  ## Examples

      iex> GenAgent.Event.terminal?(GenAgent.Event.new(:result, %{text: "done"}))
      true
      iex> GenAgent.Event.terminal?(GenAgent.Event.new(:text, %{text: "partial"}))
      false
  """
  @spec terminal?(t()) :: boolean()
  def terminal?(%__MODULE__{kind: kind}), do: kind in [:result, :error]
end
