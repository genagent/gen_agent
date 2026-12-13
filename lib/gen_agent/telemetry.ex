defmodule GenAgent.Telemetry do
  @moduledoc """
  Telemetry contract for GenAgent turns and local agent observation.

  ## Content-free turn lifecycle

  Use these events for ordinary metrics and traces:

  | Event | Measurements | Metadata |
  | --- | --- | --- |
  | `[:gen_agent, :turn, :start]` | `system_time` (native unit) | `agent`, `ref`, `attempt`, `origin` |
  | `[:gen_agent, :turn, :stop]` | `duration_ms` (non-negative milliseconds) | `agent`, `ref`, `attempt`, `origin` |
  | `[:gen_agent, :turn, :error]` | `duration_ms` (non-negative milliseconds) | `agent`, `ref`, `attempt`, `origin`, `reason_kind` |
  | `[:gen_agent, :turn, :rejected]` | `system_time` (native unit) | `agent`, `ref`, `attempt`, `origin`, `reason_kind` |
  | `[:gen_agent, :turn, :cancelled]` | `system_time` (native unit) | `agent`, `ref`, `attempt`, `origin`, `reason_kind` |

  `ref` is the request reference. For dispatched turns, it correlates
  each start with one terminal event per `(ref, attempt)` pair. `attempt` is
  1-based; caller-owned retries reuse the ref and retain the ask or tell
  origin. `origin` is one of `:ask`, `:tell`, `:event`, or `:self_chain`.
  A dispatched turn emits `:start` and then `:stop` or
  `:error` when it settles. Duration uses the agent process's
  monotonic clock from dispatch to backend outcome, watchdog,
  interruption, or task crash. An agent or VM crash can prevent a
  terminal event.

  `:rejected` means a prompt was declined before dispatch, so it has
  **no matching `:start`** and no duration. It covers queued prompt
  overload and `pre_turn/2` skip, halt, or invalid return. Rejected
  notifications are instead reported by `[:gen_agent, :input,
  :rejected]`; they are not prompt turns.

  `:cancelled` means accepted queued work was removed before dispatch,
  so it also has **no matching `:start`** and no duration. Its
  `reason_kind` is `:caller_cancelled` for a queued tell cancelled by
  ref, or `:caller_down` for a queued ask whose caller died.

  `reason_kind` is deliberately coarse: terminal errors use
  `:timeout`, `:interrupted`, `:task_crashed`, or
  `:backend_or_callback_error`. Pre-dispatch rejections use
  `:overloaded`, `:pre_turn_skipped`, `:pre_turn_halted`,
  `:pre_turn_invalid`, `{:pre_turn_crashed, exception_kind}`, or
  `:task_supervisor_unavailable`. Queue cancellations use `:caller_cancelled` or
  `:caller_down`. The raw reason, prompt, response, backend
  session, and agent state are never included in these turn events.
  `agent` and especially `ref` can still have high cardinality: use
  them to correlate traces, not as unbounded metric labels. The
  bounded `origin` and `reason_kind` fields are suitable dimensions.

  ## Content-free input delivery

  Each `GenAgent.deliver/3` call the agent answers emits
  `[:gen_agent, :input, :delivered]` on success or
  `[:gen_agent, :input, :delivery_failed]` on error. The measurement
  `bytes` counts input bytes. Metadata includes `agent`, the `mode`
  the backend was called with, or for a call that never reached the backend
  the effective mode at arrival (`:join` during a turn),
  `from_set` (boolean) and `outcome` (`:ok` or `:error`). Text, provenance
  labels, receipts and error details are excluded. A stop that runs
  `terminate/3` emits one failure per active or queued delivery. Queued calls dropped when
  their caller dies have no reply or delivery event.

  ## Content-free request replies

  Each `GenAgent.respond/4` call the agent answers emits
  `[:gen_agent, :request, :responded]` on success or
  `[:gen_agent, :request, :respond_failed]` on error, with the measurement
  `system_time` (native unit). Metadata includes `agent`, `backend` and
  `decision` (`:allow` or `:deny`); failures add `reason_kind`, one of
  `:unknown_request`, `:unsupported`, `:halted`, `:requests_busy`,
  `:agent_terminated`, `:timeout`, `:exit`, `:crash`, `:invalid_return`,
  `:task_supervisor_full`, `:task_supervisor_unavailable` or
  `:backend_error` (any other error the backend returned). The tool, input,
  reason text, request id and raw error are excluded. Calls rejected before
  reaching the agent (invalid id or decision, unknown agent) and queued calls
  dropped when their caller dies emit nothing, and neither does
  `GenAgent.pending_requests/2`.

  ## Local agent events

  These events are for trusted, in-process observers:

  | Event | Measurements | Metadata that may contain application data |
  | --- | --- | --- |
  | `[:gen_agent, :state, :changed]` | `system_time` (native unit) | `agent`, `from`, `to` |
  | `[:gen_agent, :mailbox, :queued]` | `depth` (count) | `agent` |
  | `[:gen_agent, :input, :rejected]` | `system_time` (native unit) | `agent`, raw `reason` |
  | `[:gen_agent, :halted]` | `system_time` (native unit) | `agent`, `agent_state` |
  | `[:gen_agent, :terminated]` | `system_time` (native unit) | `agent`, raw `reason` |

  `:input, :rejected`, `:halted` and `:terminated` can contain
  application data in `reason` or `agent_state` and should not be
  exported or turned into metrics without filtering.

  `:terminated` fires after agent and backend cleanup callbacks when the
  agent process's termination callback runs. Its raw reason may contain
  application data. Abrupt `:kill` exits and VM termination bypass this
  callback; use a process monitor when observing every exit is required.

  Normalized token usage is on `GenAgent.Response.usage`; inspect it
  in `handle_response/3` or `post_turn/3`. Backend-specific usage or
  cost fields can be read from normalized stream events by a trusted
  `handle_stream_event/2` callback. The core turn events do not copy
  usage or provider data, and adapters do not need to duplicate the
  turn lifecycle just to expose latency.
  """
end
