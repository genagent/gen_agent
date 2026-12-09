# GenAgentCodex

[![CI](https://github.com/genagent/gen_agent/actions/workflows/ci.yml/badge.svg)](https://github.com/genagent/gen_agent/actions/workflows/ci.yml)
[![Hex.pm](https://img.shields.io/hexpm/v/gen_agent_codex.svg)](https://hex.pm/packages/gen_agent_codex)
[![Docs](https://img.shields.io/badge/hex-docs-blue.svg)](https://hexdocs.pm/gen_agent_codex)

The package source and new issues live in
[`genagent/gen_agent/integrations/codex`](https://github.com/genagent/gen_agent/tree/main/integrations/codex).
The [former repository](https://github.com/genagent/gen_agent_codex) retains
historical releases and discussions.

Codex backend for [GenAgent](https://github.com/genagent/gen_agent),
built on top of [codex_wrapper](https://hex.pm/packages/codex_wrapper).

Provides `GenAgent.Backends.Codex`, which wraps the `codex` CLI and
translates its NDJSON event output into the normalized `GenAgent.Event`
values the state machine consumes.

## Prerequisites

The `codex` CLI must be installed and on your `PATH`. See the
[Codex docs](https://github.com/openai/codex) for install instructions.

The bundled runners use `/bin/sh` and a private temporary file to deliver
the prompt. The host needs a writable temporary directory. Set `TMPDIR`
to a writable directory when configuring a custom temporary location.
The optional Forcola runner is POSIX-only.

## Installation

Add `gen_agent` using the current requirement in the [core installation guide](https://github.com/genagent/gen_agent#installation).

```elixir
def deps do
  [{:gen_agent_codex, "~> 0.10.1"}] # x-release-please-version
end
```

This adapter supports `codex_wrapper` 0.10.x through 0.12.x. If your app
reads local session history directly, add `{:codex_wrapper, "~> 0.12.1"}`
alongside the adapter for correct byte offsets in CRLF transcripts.
If upgrading, allow the new adapter version in `mix.exs` and run
`mix deps.update gen_agent_codex codex_wrapper` to update both together.
The adapter does not index transcripts.

## Quick start

```elixir
defmodule MyApp.Coder do
  use GenAgent

  defmodule State do
    defstruct [:path, responses: []]
  end

  @impl true
  def init_agent(opts) do
    path = Keyword.fetch!(opts, :cwd)

    backend_opts = [
      working_dir: path,
      sandbox: :read_only,
      skip_git_repo_check: true
    ]

    {:ok, backend_opts, %State{path: path}}
  end

  @impl true
  def handle_response(_ref, response, state) do
    {:noreply, %{state | responses: state.responses ++ [response.text]}}
  end
end

{:ok, _pid} = GenAgent.start_agent(MyApp.Coder,
  name: "my-coder",
  backend: GenAgent.Backends.Codex,
  cwd: "/path/to/project"
)

{:ok, response} = GenAgent.ask("my-coder", "What does lib/foo.ex do?")
IO.puts(response.text)
```

## Session continuation

Codex tracks conversation state via a server-side `thread_id`. The backend
captures it from the first `thread.started` event of a turn and threads it
through `codex exec resume` on subsequent turns -- transparently, no caller
code required.

```elixir
{:ok, r1} = GenAgent.ask("my-coder", "Remember the number 42")
{:ok, r2} = GenAgent.ask("my-coder", "What number did I ask you to remember?")
# r2.text == "42"
```

To continue a thread after an agent restart, save `response.session_id`
and pass it to `GenAgent.start_agent/2` as `resume: id` alongside the usual
agent options. This portable option requires `gen_agent` core
0.13.0 or later. The first turn uses `codex exec resume`.

Codex applies `:profile` only when starting a fresh thread. When an agent
starts with `resume: id`, the profile is unused until a fresh thread is
started, for example after `GenAgent.reset_session/2`.

### Missing resume sessions

For the built-in Port and Forcola runners, the adapter recognizes the CLI
missing-thread diagnostic from codex-cli 0.174.0 on exit 1 before any JSON
event. Classification requires a UUID and the local capture tools. It
checks the first 8 KiB of stderr for the recorded diagnostic and leaves
the ordinary stream error in place if the text changes or falls outside
that prefix. All stderr bytes go to the runner's stderr path and stay
out of the error reason.

The stream removes its private classification marker directory on close.
When creating a marker it also sweeps `gen-agent-codex-resume-*`
directories in the runtime temp directory that belong to the same OS
user and are older than one hour. This cleans up markers left by
forcibly stopped turns.
The error has kind `:session_not_found`, is non-retryable, and carries the
missing ID in `raw.session_id`. On cores without `GenAgent.Backend.Error`,
the reason is `{:session_not_found, session_id}`.

The prompt did not reach the model. Clear the ID in host storage and start
fresh. Core 0.14.0 and later reset the agent's
backend session so its next turn starts fresh. The host decides whether
to submit the failed prompt again.

## Streaming

The backend streams NDJSON through the configured CodexWrapper runner.
`handle_stream_event/2` receives
normalized events as they arrive while `ask/3` returns the
completed turn. `thread.started` supplies the ID used by the next
turn's `exec resume` command, and is reported at once as `session_id` on
a `:session` event: pass it on from `handle_stream_event/2` to resume a
turn that is interrupted or times out.

**Migration note.** Turns now begin with this nonterminal `:session` event
(`thread.started` used to be filtered). The order of the other events is
unchanged, but consumers that match exact event lists, read
`hd(response.events)` or assume the first event is `:text` must account for
it. It also counts against `:max_events_per_turn` and
`:max_event_bytes_per_turn`, so a turn at a limit retains one fewer later
event. A `thread.started` without a non-empty string `thread_id` emits
nothing.

## Backend options

**Config:**
- `:binary`, `:working_dir` (aliased as `:cwd`), `:env`, `:timeout`,
  `:idle_timeout_ms`. `:timeout` bounds the whole turn; `:idle_timeout_ms`
  bounds gaps between output frames (default 300,000 ms).
- `:runner` selects a streaming runner per agent. `:forcola` requires the
  optional Forcola dependency.
- `:release_env` controls release boot environment inheritance. The
  default is `:scrub`. Select `:inherit` to retain those variables.

**Exec:**
- `:model`, `:sandbox`, `:approval_policy`, `:full_auto`,
  `:dangerously_bypass_approvals_and_sandbox`, `:skip_git_repo_check`,
  `:ignore_user_config`, `:profile`,
  `:config_overrides`, `:enabled_features`, `:disabled_features`,
  `:images`, `:output_schema`

These settings are forwarded where the CLI supports them. Sandbox and
approval policy become supported `-c` overrides on resume.
The backend rejects `ephemeral: true` because its sessions must be resumable,
and rejects `verbose: true` because the CLI has no such global flag. Explicit
`false` values remain accepted as no-ops.

| Configuration option | Fresh turn | Resumed turn |
| --- | --- | --- |
| `ignore_user_config: true` | Skips the host's Codex configuration | Skips the host's Codex configuration |
| `profile: "name"` | Selects a named configuration profile | Not supported by `codex exec resume` |

`:working_dir` remains the subprocess directory on both turns. `:cwd` is a
deprecated alias.
Options that the resume command cannot preserve (`:cd`, `:add_dirs`,
`:search`) fail at session startup with
`{:error, {:unsupported_resume_option, option}}`.
Other unrecognized options fail on both start and resume with
`{:error, {:unknown_option, option}}`. System-prompt options (`:system`,
`:instructions`, `:system_prompt`) and output caps (`:max_tokens`,
`:max_output_tokens`) are known concepts Codex cannot provide and return
`{:error, {:unsupported_option, option}}`;
an agent's `init_agent/1` must return options accepted by its selected backend.

**Backend-only** (never forwarded to the CLI):
- `:exec_fn` -- a 2-arity function `(prompt, session) -> {:ok, enumerable} | {:error, term()}`
  that replaces the default `Exec`/`ExecResume` dispatch. Intended for tests.
- `:response_text` -- `:all_messages` (default) or `:final_message`. Selects
  what `response.text` holds for a successful turn. See
  [Response text](#response-text).

Codex has no equivalent of Claude's `--system-prompt`; if you need
system-level instructions, pass them via `AGENTS.md` in the working
directory or through Codex's configuration layer.

### Response text

Codex emits one `agent_message` item per assistant message. A turn that
narrates its work before answering produces several of them, and by default
`response.text` joins them all with a blank line:

```elixir
# Codex emits:  agent_message "Let me check the file."
#               agent_message {"answer": 42}
{:ok, response} = GenAgent.ask("my-coder", "Answer as JSON")
response.text
#=> "Let me check the file.\n\n{\"answer\": 42}"
```

Set `response_text: :final_message` in the backend options to make
`response.text` hold only the last completed `agent_message` of the turn.
This keeps a structured final answer (for example JSON requested through
`:output_schema`) parseable:

```elixir
backend_opts = [working_dir: path, response_text: :final_message]

{:ok, response} = GenAgent.ask("my-coder", "Answer as JSON")
response.text
#=> "{\"answer\": 42}"
Jason.decode!(response.text)
#=> %{"answer" => 42}
```

Exact semantics of `:final_message`:

- Only `response.text` changes. Every `agent_message` still becomes a
  `:text` event, reaches `handle_stream_event/2`, and is retained in
  `response.events`. GenAgent versions that expose `response.final_message`
  derive it from the same terminal text.
- The last message wins even when it is empty: an empty final
  `agent_message` gives `""`.
- A successful turn with no `agent_message` gives `""`.
- Text is tracked per turn. A resumed turn never reports a message from an
  earlier turn.
- Failed turns return `{:error, reason}`. Usage
  deltas and thread checkpointing are unaffected.
- A session resumed with `resume_session/2` keeps the mode it was given.
- `response_text: nil` means the default. Any value other than `nil`,
  `:all_messages`, or `:final_message` fails at session startup or resume
  with `{:error, {:invalid_option, :response_text, value}}` before the CLI
  is called. The option is never passed to `codex`.

### Sandbox and approvals

The backend adds no sandbox or approval flag unless you set one. With no
`:sandbox`, `:approval_policy`, `:full_auto`, or
`:dangerously_bypass_approvals_and_sandbox`, the `codex` CLI applies its own
configuration: the host's Codex config and its default sandbox and approval
behavior. The backend does not choose a posture for you.

The sandbox limits what commands can touch. The approval policy decides when
the CLI asks before running something. They are set separately.

- `sandbox: :read_only` -- commands cannot write. The quick start uses it.
- `sandbox: :workspace_write` -- commands can write inside the workspace.
- `sandbox: :danger_full_access` -- no sandbox.
- `approval_policy: :untrusted | :on_request | :never` -- when the CLI asks
  before acting.
- `full_auto: true` -- the wrapper emits `--sandbox workspace-write`, unless
  an explicit `:sandbox` is given, which wins.
- `dangerously_bypass_approvals_and_sandbox: true` -- skips both. Use it only
  in an environment you already trust the agent with.

### Environment and working directory

The CLI inherits the BEAM's environment and current directory. When
`RELEASE_ROOT` is set, the default `release_env: :scrub` removes inherited
release boot variables and release directories from `PATH`. Use
`release_env: :inherit` to keep them. The `:env` entries apply after this
policy and can set individual variables or unset them with `false`. Set
`:working_dir` (or its deprecated alias `:cwd`) to change the CLI's directory.

### Prompt transport

Both fresh and resumed turns pass `-` as the final CLI argument and send
the prompt on stdin. CLI shims should read stdin through EOF. A custom
`:runner` selected for an agent must implement `stream_lines/4` and deliver
the `:stdin` option to the child process.

### Stderr

Streaming turns parse NDJSON from the CLI's stdout, so the wrapper does not
merge stderr into it. The default Port runner sends stderr to the BEAM's stderr on fresh and
resumed turns. See [Missing resume sessions](#missing-resume-sessions) for
resume classification. CLI stderr is excluded from the `GenAgent.Event`
stream and the response.

### Cancellation

On interrupt, watchdog, and stop, GenAgent cancels its prompt task. With
the default Port runner this closes the pipes but does not guarantee that
the CLI and the MCP servers it spawned have exited. To terminate the whole
process group, add `forcola` and select its runner:

```elixir
# mix.exs
{:forcola, "~> 0.12"}

# config/config.exs
config :codex_wrapper, runner: CodexWrapper.Runner.Forcola
```

Use `runner: CodexWrapper.Runner.Forcola` in the agent's options to select
Forcola per agent. See `CodexWrapper.Runner` for details.

### Timeouts

Three independent timeouts can apply to a turn:

- GenAgent's `:watchdog_ms` (default 600,000 ms) is a `:state_timeout` on the
  agent. When it fires, GenAgent cancels the prompt task with `:timeout`, as
  described above.
- The backend's `:timeout` bounds the entire CLI turn. With Forcola and
  no explicit `:timeout`, the runner uses a one-hour whole-turn default.
- The backend's `:idle_timeout_ms` bounds the gap between output frames
  (300,000 ms by default). Use `:infinity` to disable that bound.

See `GenAgent.Backends.Codex` for the full module docs.

## Event translation

Codex CLI's NDJSON output is translated into `GenAgent.Event` values by
`GenAgent.Backends.Codex.EventTranslator`:

| Codex event | GenAgent event |
|---|---|
| `thread.started` | `:session` with `thread_id` as `session_id` |
| `turn.started` | filtered |
| `item.completed` (`agent_message`) | `:text` |
| `item.completed` (`tool_call`) | `:tool_use` |
| `item.completed` (`tool_result`) | `:tool_result` |
| `item.completed` (`mcp_tool_call`, `command_execution`, `file_change`) | `:tool_use` + `:tool_result`, carrying the complete item including ID, status and output |
| `turn.completed` | `:usage` (increase since the previous completed turn) + terminal `:result` (with captured `thread_id` as `session_id`; with `response_text: :final_message`, the last `agent_message` text as `:text`) |
| `turn.failed` | terminal `:error`; the reason falls back to the most recent `error` event when the failure carries none |
| `error` | retained for a later failure, signal, nonzero exit, or end of stream |
| `CodexWrapper.StreamError` | terminal `:error` if the turn is still open |
| anything else | filtered |

With a core version that provides `GenAgent.Backend.Error`, terminal CLI
failures and `exec_fn` failures return that struct through `ask/3`, `poll/3`,
and `handle_error/3`. Its `:kind` is `:provider_error` for unclassified CLI
failures; `:raw` retains the original Codex string, map, or wrapper error.
Older core versions keep the original reason directly. CLI text alone is
not treated as reliable retry metadata, so `:retryable?` defaults to false.

Unlike Claude, Codex emits `thread_id` in the **first** event of a turn,
not the terminal one. The streaming translator retains it and injects
it into the `:result` event emitted at the end. The backend also
checkpoints this raw ID immediately, so a failed or interrupted turn
can resume the same thread. `item.started` and
`item.updated` are ignored; completed items are reported once. Unknown
item categories are filtered. A stream that ends without a protocol
outcome, error notification, or wrapper failure returns `:no_terminal_event`.

### Streaming failures

A nonzero subprocess exit generally yields `{:exit_status, n}` on either runner.
Forcola also reports signal termination as `{:signal, signal}`. The latest
protocol error reason takes precedence over either of these reasons
when present. Once a protocol terminal has arrived, it remains the
turn's outcome.

For a missing executable, Port reports `{:exit_status, 127}` and Forcola
reports `{:spawn, :executable_not_found}`. For an invalid working
directory, Port reports `{:exit_status, 2}` and Forcola reports
`{:spawn, reason}`. Port can also report `{:spawn, reason}` if opening the
port fails.

Prompt-file preparation can fail with `{:stdin_file, reason}`. The
temporary directory selected by the runtime must allow file creation.
Other wrapper failures include whole-turn and idle timeouts, oversized
output lines, invalid arguments, and argument or environment size limits.

The terminal result carries `:model` and `Response.model` when known. If
Codex JSONL reports a model on `thread.started`, `turn.started`, or
`turn.completed`, that value wins and `:model_source` is `:reported`.
Current recorded Codex exec JSONL does not contain a model; when `:model`
was explicitly passed to the backend, the terminal uses it with
`:model_source` set to `:requested`. That is the requested model, not proof
of the model the CLI actually selected. Without either value, `Response.model`
is `nil` and both terminal fields are omitted.

## Usage

Codex reports `turn.completed.usage` as the thread's running total, so a
resumed turn reports the whole thread so far. The backend stores the previous
completed total on the session and `response.usage` holds the increase since
then. All five counters Codex emits are kept: `input_tokens`, `output_tokens`,
`cached_input_tokens`, `cache_write_input_tokens`, `reasoning_output_tokens`.

  * A session from `start_session/1` starts from zero, so the first turn
    reports its full usage.
  * A session from `resume_session/2` has no known earlier total. The first
    completed turn reports no usage and records the total; later turns report
    deltas.
  * A counter that is missing from either completed total, or that decreased
    (a thread reset), has no delta for that turn. The new total becomes the
    baseline. Negative values are never emitted.
  * A failed or interrupted turn does not update the baseline. Tokens it used
    are included in the next successful turn's delta, because completion
    totals cannot separate them.

`response.usage.context_tokens` repeats a positive `input_tokens` increase.
Codex input counts include cached tokens, so for a turn with one model call
it is the conversation size sent to the model. A turn with several calls
(tool use) sums their prompts, so it is then an upper bound. Codex exec
reports no context window; supply it from configuration when deciding to roll
a session over with `GenAgent.reset_session/2`.

## Testing

```bash
# Unit tests only (default, no CLI invocation)
mix test

# Run live tests that actually call the codex CLI
mix test --only live
```

Live tests are tagged `:live` so they do not run by
default. They burn real tokens -- keep them cheap.

## Core compatibility

The Hex dependency supports GenAgent core 0.6.x through 0.14.x. Source
checkouts continue to use the local core path.


## License

MIT. See [LICENSE](LICENSE).
