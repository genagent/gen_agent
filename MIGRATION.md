# Upgrading GenAgent

## Unreleased: normalized backend usage

Claude CLI and Anthropic now include cache reads and writes in
`:input_tokens` in both `:usage` events and `GenAgent.Response.usage`.
Update accounting code that adds cache counts to the input total. To recover
the previous uncached count, subtract `:cached_input_tokens` and
`:cache_write_input_tokens` from `:input_tokens`, treating absent subsets
as zero.

Claude can now emit a usage map with only `:cost_usd` when the result
reports a cost and supplies no token counters. Check for the specific token
keys you need before reading them from the usage map.

Anthropic's `:cache_read_input_tokens` and `:cache_creation_input_tokens`
are now `:cached_input_tokens` and `:cache_write_input_tokens`.
OpenAI's `:reasoning_tokens` is now `:reasoning_output_tokens`.

## 0.11: removed public surface

Core 0.11 removes public API that had no production caller in Ensemble, the
backends, or gen_agent_server. Each removal is a breaking change.

| Removed | Replacement |
| --- | --- |
| `GenAgent.drain` and the `:draining` error | `stop/1` or `stop/2`. |
| `GenAgent.halt` and the `halt_pending` status field | Send a `notify/2` event that `handle_event/2` answers with `{:halt, state}`; `resume/1` is unchanged. |
| `GenAgent.runtime_snapshot` | `status/2`. `phase` is `state`, `pending_prompts` is `queued`, `current_request` is the ref, and the rest of the old `current_request` map is `current_turn`. `pending_notifications` and `self_chain_pending` keep their names. |
| `GenAgent.current_name` | Keep the name in agent state, for example from an `agent_name:` start option read in `init_agent/1`. |
| `GenAgent.list` | `Registry.select(GenAgent.Registry, [{{:"$1", :_, :_}, [], [:"$1"]}])` if needed. |
| `GenAgent.Client.poll` | Completion messages from `submit_with_completion/4`, or `GenAgent.poll/3` by name. |
| `Response.prompt` | Record the prompt in `pre_turn/2` if a transcript needs it. |
| `event_retention:` option, `:lossless` mode and `{:event_capture_overflow, diagnostics}` | Compact retention is the only mode. Retain events in `handle_stream_event/2` when every event is required. |
| `[:gen_agent, :prompt, :start \| :stop \| :error]` and `[:gen_agent, :event, :received]` telemetry | `[:gen_agent, :turn, *]` for turn lifecycle and latency. `pre_turn/2` rewrites are no longer reported in telemetry. |

## Unreleased: correlated local PID submission

`GenAgent.Client.submit_with_completion/4` is an additive API for a captured
local PID. It returns `{:submitted, ref}` after sending, with a separate
`{:gen_agent, :admission, name, ref, outcome}` message. Existing named
`tell/3`, `tell_with_completion/4` and `ask/3` retain their timing and return
shapes; PID-valued arguments to those functions remain Registry names.

A submitted ref is not acceptance. An immediate idle hook rejection can
complete before admission `:ok`; that terminal outcome must survive a later
admission or `:DOWN`. Monitor the captured PID before sending and consume
child messages and `:DOWN` in mailbox order. Dead-PID submission still
returns `:submitted`, with no fabricated acknowledgement or completion.

Use `GenAgent.Client.cancel_request/3` and `interrupt_request/3`
for the same incarnation. These controls default to 5 seconds, propagate
native call exits and still block behind callbacks. Timeout is uncertainty;
it does not confirm cancellation or justify a replacement submission. Keep
outstanding submissions bounded until physically resolved. See
[Correlated PID submission](README.md#correlated-pid-submission).

Ensemble adoption remains separate work; this change alone fixes neither
#221 nor #490. Consumers must set their actual minimum core dependency to
a published release containing this API when adopting it. The existing
published baseline must not be assumed to provide it.

## Unreleased: common backend errors

The Claude, Codex, Anthropic HTTP, and OpenAI HTTP adapters now pass
`%GenAgent.Backend.Error{}` to `GenAgent.ask/3`, `poll/3`, and
`handle_error/3` for backend failures when paired with a core version that
provides the struct. Match on `kind`, `retryable?`, `status`, or
`retry_after` instead of a provider-specific tuple, string, or map. The
original reason remains in `raw`. `retry_after` is the unparsed HTTP header
value, either seconds or an HTTP date; no automatic retry is performed.
Core-generated errors such as `:no_terminal_event` keep their existing shape.

Adapters still return their previous error values when paired with an older
published core that does not provide `GenAgent.Backend.Error`. Applications
supporting both core generations should handle both shapes until they raise
their minimum core requirement.

## Unreleased: caller-owned error retries

`handle_error/3` returning `{:prompt, prompt, state}` now retries an ask or tell
for its original caller. Previously the first error was delivered immediately
and the follow-up result was discarded. Ask now waits for the final outcome;
poll remains pending across attempts, and completion recipients receive exactly
one final outcome. Use `{:noreply, state}` to deliver an error immediately.
Keep retry budgets in agent state; there is no built-in cap, and the watchdog
restarts for each attempt.
Timer-based retries that return `{:noreply, state}` and later prompt from
`handle_event/2` remain separate turns: the original request receives its
first error. The Retry guide shows both forms.

Telemetry consumers must correlate dispatched start/terminal events by
`(ref, attempt)`, rather than ref alone. Each attempt retains the original
ask/tell origin and request ref. `turn.*` and `prompt.*` start, stop, and error
metadata include the 1-based attempt.

Interruptions still end the caller's request. A subsequent prompt from the
error callback is independent, as are event/self-chain error follow-ups and
all response callback follow-ups. Pending retries survive halt for asks,
plain tells, and `on_halt: :queue`; `on_halt: :fail` receives `:halted`.
A halted pending tell retry can be cancelled by its original ref.

## Runtime changes since 0.2.0

The core package and its integrations have separate versions. Check the
version of **`gen_agent`**, as well as the version of the adapter you use,
before changing an application's dependency requirements.

| Core version | Change to account for |
| --- | --- |
| 0.2.2 | A turn that exceeds the retained-event count or byte limit fails with `{:error, {:event_capture_overflow, diagnostics}}`. |
| 0.3.0 | Pending prompts and notifications have bounded queues. `ask/3` and `tell/3` can reject admission with `{:error, {:overloaded, info}}`; `tell_with_completion/4` adds request-scoped completion messages. |
| 0.5.0 | Queued tells can be cancelled by ref with `cancel_request/3`. |
| 0.6.0 | Compact event retention is the default: long turns can succeed while `Response.events` contains only a prefix. Check `Response.event_coverage`; choose `event_retention: :lossless` for the earlier overflow contract. Claude and Codex checkpoint session IDs during a turn, so an interrupted or failed turn can retain its conversation ID. |

### Event evidence and long turns

From 0.2.2 through 0.5.0, the default limits are 1,000 normalized events
and 1,048,576 bytes of retained event terms per turn. An event that does not
fit fails the turn with `{:event_capture_overflow, diagnostics}`; the rejected
event is not passed to `handle_stream_event/2`. Both limits can be changed
with positive integers in `start_agent/2` or `child_spec/2`:

```elixir
GenAgent.start_agent(MyApp.Agent,
  name: "worker",
  backend: GenAgent.Backends.Codex,
  max_events_per_turn: 5_000,
  max_event_bytes_per_turn: 8_388_608
)
```

In 0.6.0, compact retention still calls
`handle_stream_event/2` for every normalized event, but retains only the
prefix that fits. The terminal result, full response text, latest usage, and
session ID remain separate from that prefix. A consumer that treats
`Response.events` as a complete trace must check coverage first:

```elixir
case GenAgent.ask("worker", "Inspect the project") do
  {:ok, %{event_coverage: %{mode: :exact}} = response} ->
    {:complete_log, response.events}

  {:ok, %{event_coverage: %{mode: :compact}} = response} ->
    {:partial_log, response.events, response.event_coverage, response.terminal}

  {:error, reason} ->
    {:error, reason}
end
```

From 0.6.0 through 0.10, callers could set `event_retention: :lossless` for
the previous fail-on-truncation behavior; 0.11 removes that mode. If a full
log must be stored, raise the limits to suit the workload or persist events
as they arrive in `handle_stream_event/2`; neither approach makes provider output or
callback state unbounded-memory safe. See [Event capture bounds](README.md#event-capture-bounds)
for the precise retention and callback contract.

### Admission and return shapes

Since 0.3.0, each agent has separate pending-prompt and deferred-notification
queues. Each defaults to 1,000 items and 1,048,576 bytes of queued payloads.
The active prompt and notifications handled while idle do not count as
pending. Set `:max_pending_prompts`, `:max_pending_prompt_bytes`,
`:max_pending_notifications`, and `:max_pending_notification_bytes` at agent
startup; zero disables the corresponding pending queue. These are admission
limits, not total BEAM mailbox or process-memory limits.

Replace success-only matches with handling for rejection. An overloaded
`tell/3` returns **no ref** to poll or cancel:

```elixir
case GenAgent.tell("worker", "Review the diff") do
  {:ok, ref} ->
    {:accepted, ref}

  {:error, {:overloaded, %{queue: :prompts} = info}} ->
    {:rejected, info}

  {:error, reason} ->
    {:error, reason}
end
```

`ask/3` can return the same overload shape before accepting a turn. The
caller must decide whether to retry after capacity returns; rejected tells
have no corresponding result to poll. The
`info` map includes `:limit` (`:count` or `:bytes`), current count and bytes,
incoming bytes, and configured maxima. `notify/2` still returns `:ok` for a
cast even if the agent later rejects it; use `notify_ack/3` for an immediate
in-memory admission result. Admission is not durable delivery. See
[Pending input bounds](README.md#pending-input-bounds).

### Codex backend options

The Codex adapter validates the options returned by an agent's
`init_agent/1`. An unknown option such as `:system`, `:system_prompt`, or
`:max_tokens` causes agent startup to return
`{:error, {:backend_start_failed, {:unsupported_option, option}}}`.
Options such as `:cd`, `:add_dirs`, and `:search` cannot be preserved across
`codex exec resume` and return `{:unsupported_resume_option, option}` inside
the startup error. Use `:cwd` or `:working_dir` for the persistent directory;
put Codex instructions in `AGENTS.md` or Codex configuration. For example,
an agent's callback can return `{:ok, [cwd: path, sandbox: :read_only], state}`.
See [Codex backend options](https://github.com/genagent/gen_agent/tree/main/integrations/codex#backend-options)
for the accepted keys; Claude and Codex do not share one option schema.

### Dependency requirements

An application requirement such as `{:gen_agent, "~> 0.2.0"}` excludes
0.3.0 and later; update it deliberately after adapting the return shapes.
The four adapter Mix projects accept core 0.2 through 0.6 through an explicit
`or` requirement, rather than pinning only 0.2. For core 0.6.0, use the
compatible adapter release lines: Claude 0.2.0, Codex 0.4.0, Anthropic 0.3.0,
or OpenAI 0.3.0. Ensemble 0.3.0 accepts core 0.3 through 0.6. Earlier
published adapter and Ensemble releases may exclude 0.6. Run `mix deps.get`
and your application tests after updating both core and integration
requirements.

## Source repository migration

The public Hex package and Elixir module names are unchanged. Applications
using published packages do not need a new dependency name. Update local
source paths and repository links when moving to this checkout:

| Package | New source | Previous repository |
| --- | --- | --- |
| `gen_agent_claude` | [`integrations/claude`](https://github.com/genagent/gen_agent/tree/main/integrations/claude) | [`gen_agent_claude`](https://github.com/genagent/gen_agent_claude) |
| `gen_agent_codex` | [`integrations/codex`](https://github.com/genagent/gen_agent/tree/main/integrations/codex) | [`gen_agent_codex`](https://github.com/genagent/gen_agent_codex) |
| `gen_agent_anthropic` | [`integrations/anthropic`](https://github.com/genagent/gen_agent/tree/main/integrations/anthropic) | [`gen_agent_anthropic`](https://github.com/genagent/gen_agent_anthropic) |
| `gen_agent_openai` | [`integrations/openai`](https://github.com/genagent/gen_agent/tree/main/integrations/openai) | [`gen_agent_openai`](https://github.com/genagent/gen_agent_openai) |
| `gen_agent_ensemble` | [`extensions/ensemble`](https://github.com/genagent/gen_agent/tree/main/extensions/ensemble) | [`gen_agent_ensemble`](https://github.com/genagent/gen_agent_ensemble) |

The previous repositories retain their historical issues, pull requests, and
tags. File new source issues and pull requests in
[`gen_agent`](https://github.com/genagent/gen_agent). The
[`claude_wrapper`](https://github.com/genagent/claude_wrapper_ex) and
[`codex_wrapper`](https://github.com/genagent/codex_wrapper_ex) repositories
remain independent.

For local development, use this repository and run Mix from the package
directory. The sibling Mix projects resolve core and each other by path.
For a publishable archive, set `GEN_AGENT_HEX=1` so the dependencies resolve
from Hex instead. See [RELEASING.md](https://github.com/genagent/gen_agent/blob/main/RELEASING.md)
for release order and tags.

## Depending on a package from another project

Pick the form that matches how the consumer gets the code. The examples use
`gen_agent_claude`; substitute the package name and directory from the table
above, and check the package's `mix.exs` for its current version.

### Published Hex package

This is the supported choice for applications. No environment variable is
needed, and `gen_agent` resolves from Hex through the package's requirement.

```elixir
{:gen_agent_claude, "~> 0.2.2"}
```

### Git dependency on one package (sparse)

Mix can fetch a single directory of a Git repository with `:sparse`:

```elixir
{:gen_agent_claude,
 git: "https://github.com/genagent/gen_agent.git",
 sparse: "integrations/claude"}
```

A sparse checkout contains only that directory, so the core project files are
absent. The package's default `gen_agent` dependency (`path: "../.."`) points
at the checkout root, which has no core `mix.exs`. Set `GEN_AGENT_HEX=1` so the package takes `gen_agent` from Hex. The
variable is read by the package's `mix.exs` each time Mix loads it, so export
it for every Mix command in the consumer, not only `mix deps.get`:

```sh
export GEN_AGENT_HEX=1
mix deps.get
mix compile
```

Without it, `mix deps.get` succeeds but `mix compile` fails: Mix cannot
compile `:gen_agent` because there is no `mix.exs` at `../..`.
Pin a branch, tag, or commit with `ref:`, `branch:`, or `tag:` when the
consumer needs a reproducible source. A git dependency still resolves
`gen_agent` from Hex, so the requirement in the package's `mix.exs` decides
which core version is used, not the commit of the core source in the same
repository.

### Git dependency with a full checkout (subdir)

`:subdir` fetches the whole repository and uses a directory inside it as the
Mix project:

```elixir
{:gen_agent_claude,
 git: "https://github.com/genagent/gen_agent.git",
 subdir: "integrations/claude"}
```

Here `../..` resolves to the root of the fetched repository, which contains
the core source, so the default path dependency can be satisfied without
`GEN_AGENT_HEX=1`. Set `GEN_AGENT_HEX=1` to use the published core instead, as
in the sparse case.

### Local path dependency

When working in a full checkout of this repository, point at the package
directory:

```elixir
{:gen_agent_claude, path: "../gen_agent/integrations/claude"}
```

The package finds the core at `../..` inside that checkout, so
`GEN_AGENT_HEX=1` is not needed. This is a source checkout workflow for
developing across packages. Do not use it for an application that is
published or deployed from a machine without the checkout; use the Hex
form there. If the consumer also depends on `gen_agent` directly, declare it
with the same path (`path: "../gen_agent"`) or with `override: true` so the
two declarations agree.
