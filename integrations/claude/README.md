# GenAgentClaude

[![CI](https://github.com/genagent/gen_agent/actions/workflows/ci.yml/badge.svg)](https://github.com/genagent/gen_agent/actions/workflows/ci.yml)
[![Hex.pm](https://img.shields.io/hexpm/v/gen_agent_claude.svg)](https://hex.pm/packages/gen_agent_claude)
[![Docs](https://img.shields.io/badge/hex-docs-blue.svg)](https://hexdocs.pm/gen_agent_claude)

The package source and new issues live in
[`genagent/gen_agent/integrations/claude`](https://github.com/genagent/gen_agent/tree/main/integrations/claude).
The [former repository](https://github.com/genagent/gen_agent_claude) retains
historical releases and discussions.

Claude backend for [GenAgent](https://github.com/genagent/gen_agent),
built on top of [claude_wrapper](https://hex.pm/packages/claude_wrapper).

Provides `GenAgent.Backends.Claude`, which wraps the `claude` CLI and
translates its stream-json output into the normalized `GenAgent.Event`
values the state machine consumes.

## Prerequisites

The `claude` CLI must be installed and on your `PATH` (or set `CLAUDE_CLI`
to point at it). See the [Claude Code docs](https://docs.anthropic.com/en/docs/claude-code)
for install instructions.

## Installation

Add `gen_agent` using the current requirement in the [core installation guide](https://github.com/genagent/gen_agent#installation).

```elixir
def deps do
  [{:gen_agent_claude, "~> 0.10.0"}] # x-release-please-version
end
```

This adapter supports `claude_wrapper` 0.24.x. If your app reads local
session history directly, add `{:claude_wrapper, "~> 0.24.0"}` alongside
the adapter so both use the same wrapper version.
If upgrading, allow the new adapter version in `mix.exs` and run
`mix deps.update gen_agent_claude claude_wrapper` to update both together.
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
      system_prompt: "You are a coding assistant.",
      permission_mode: :plan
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
  backend: GenAgent.Backends.Claude,
  cwd: "/path/to/project"
)

{:ok, response} = GenAgent.ask("my-coder", "What does lib/foo.ex do?")
IO.puts(response.text)
```

## Session continuation

Claude CLI tracks multi-turn state through a `session_id`. The
backend checkpoints it from a raw `system` or terminal event as soon as
the CLI provides it, then threads it through `--resume` on subsequent
turns, including after a failed or interrupted turn. No caller code is
required. If the CLI fails before providing an ID, the next turn starts
without `--resume`.

The conversation behind a session ID is not stored by a server. The CLI
writes it as a local transcript file under
`~/.claude/projects/<slug derived from the working directory>/<session_id>.jsonl`
in the home directory of the user that runs the CLI. A saved ID can be
resumed when the CLI runs as the same user, on the same host, with the same
working directory, and the transcript file still exists. This backend
rejects `no_session_persistence: true` for this reason (see
[Backend options](#backend-options)).

Claude emits text deltas and tool results as normalized events. A long or
tool-heavy turn can exceed GenAgent's default retained-log budget of 1,000
events and 1,048,576 bytes. The turn continues and the backend receives
the terminal session ID; `response.event_coverage` tells you if
`response.events` is incomplete. Retain events in `handle_stream_event/2`
when your application requires every one. The limits are GenAgent
`start_agent/2` options, not Claude backend options. See the root README's event capture section for the contract.

```elixir
# Turn 1: fresh conversation
{:ok, r1} = GenAgent.ask("my-coder", "Remember the number 42")
# Turn 2: same thread, same agent
{:ok, r2} = GenAgent.ask("my-coder", "What number did I ask you to remember?")
# r2.text == "42"
```

### Resuming after an agent restart

To continue a prior conversation after the agent process restarts, save
`response.session_id` and pass it to `GenAgent.start_agent/2` as `resume: id`.
This requires `gen_agent` core 0.13.0 or later. Return the same
working directory as before in the options from `init_agent/1`.

```elixir
defmodule MyApp.Reviewer do
  use GenAgent

  @impl true
  def init_agent(opts) do
    {:ok, [working_dir: Keyword.fetch!(opts, :working_dir)], %{}}
  end

  @impl true
  def handle_response(_ref, response, state) do
    if response.session_id, do: MyApp.SessionStore.put("reviewer", response.session_id)
    {:noreply, state}
  end
end

{:ok, _pid} =
  GenAgent.start_agent(MyApp.Reviewer,
    name: "reviewer",
    backend: GenAgent.Backends.Claude,
    working_dir: "/path/to/project",
    resume: MyApp.SessionStore.get("reviewer")
  )
```

`MyApp.SessionStore` stands for whatever storage the application uses.
The first turn after the restart runs with `--resume <saved_id>`. Once the
CLI reports a session ID, the backend uses that ID for later turns in place
of the one you supplied. Resume needs the CLI's saved transcript for that
session, which lives under the user's home directory, so the CLI must run as
the same user on the same machine; if the transcript is missing, the turn
returns an error. Keep `:working_dir` the same across restarts. The backend forwards
`:resume` unchanged, and the CLI's own documentation describes how it finds
a session's transcript.

### Missing resume sessions

Claude Code reports a deleted or unknown resume target before session
initialization.
The error has kind `:session_not_found`, is non-retryable, and carries the
missing ID in `raw.session_id`. On cores without `GenAgent.Backend.Error`,
the reason is `{:session_not_found, session_id}`.

The prompt did not reach the model. Clear the ID in host storage and start
fresh. Core 0.14.0 and later reset the agent's
backend session so its next turn starts fresh. The host decides whether
to submit the failed prompt again.

## Backend options

`start_session/1` accepts `ClaudeWrapper.stream/2` options with one exception:
`no_session_persistence: true` returns
`{:error, {:unsupported_option, :no_session_persistence}}`, because later
turns resume the CLI session. If `:session_id` or `:continue_session` is
supplied for the first turn, the backend omits it once `--resume` is used.

Options are passed to `ClaudeWrapper.stream/2` unchanged, except that `:cwd`
is renamed to `:working_dir` and `:include_partial_messages` defaults to
`true`. `start_session/1` (and `resume_session/2`) validates the options
before any turn runs: an unsupported key returns
`{:error, {:unknown_option, key}}`, and a malformed value (a bad
`:permission_mode` or `:effort`, a non-binary `:json_schema`, a non-list
`:allowed_tools`, `:disallowed_tools`, or `:tools`, and so on) returns
`{:error, {:invalid_option, key, value}}`. A `nil` value is treated as unset,
except for `:stream_fn`, which rejects it.
The lists below cover common options; the backend also accepts the other
options handled by `ClaudeWrapper.Query.apply_opts/2` in its supported wrapper
version.

**Process:**
- `:binary` -- path to the `claude` executable.
- `:working_dir` (deprecated alias `:cwd`) -- directory the CLI runs in.
- `:env` -- environment variables set on top of the inherited environment.
  See [Environment and working directory](#environment-and-working-directory).
- `:debug` -- passes `--debug` to the CLI.

**Model and prompt:**
- `:model` -- model name or alias, for example `"sonnet"`.
- `:fallback_model` -- model the CLI falls back to when the primary model
  is unavailable (`--fallback-model`).
- `:system_prompt` -- replaces the default system prompt.
- `:system_prompt_file` -- reads the system prompt from a file
  (`--system-prompt-file`), which avoids passing a large prompt in argv.
- `:append_system_prompt` -- text appended to the default system prompt.
- `:effort` -- `:low`, `:medium`, `:high`, `:xhigh`, or `:max`.
- `:max_turns` -- cap on agentic turns per prompt.
- `:max_budget_usd` -- cap on spend per prompt.
- `:json_schema` -- JSON schema string for structured output.
- `:agent` -- name of a Claude Code agent to run as.
- `:brief` -- enables the `SendUserMessage` tool (`--brief`).

**Tools and permissions:**
- `:tools` -- list of built-in tools the agent can use (`--tools`). Tools
  not in the list are not available to the agent. An empty list is not a
  restriction: the wrapper omits `--tools` entirely for `[]`, so the CLI's
  default tools stay available.
- `:allowed_tools` -- list of tools or tool patterns, such as
  `"Bash(git log:*)"`, that run without a permission prompt
  (`--allowed-tools`). This does not remove other tools.
- `:disallowed_tools` -- list of tools or tool patterns the agent may not
  use (`--disallowed-tools`).
- `:permission_mode`, `:dangerously_skip_permissions` -- see
  [Permissions](#permissions).
- `:add_dir` -- directory or list of directories tools may access in
  addition to the working directory (`--add-dir`).

**MCP:**
- `:mcp_config` -- path or list of paths to MCP server config files
  (`--mcp-config`).
- `:strict_mcp_config` -- `true` uses only the servers from `:mcp_config`
  and ignores MCP servers configured in Claude settings
  (`--strict-mcp-config`).

**Settings isolation:**
- `:setting_sources` -- comma-separated string of the settings sources the
  CLI loads, from `"user"`, `"project"`, and `"local"`
  (`--setting-sources`). An empty string loads none of them.
- `:hermetic` -- a preset over three flags. `true` or `:full` sets
  `--setting-sources ""`, which drops user, project, and local settings
  (hooks, MCP servers, and permission rules from `~/.claude` and the
  project's `.claude` directory). `:project` sets `--setting-sources user`,
  which drops project and local settings and keeps the user's `~/.claude`
  settings. Both scopes also set `--strict-mcp-config` and
  `--exclude-dynamic-system-prompt-sections`. An explicit
  `:setting_sources` takes precedence over the scope's value. `:hermetic`
  does not change authentication, the inherited environment, or where the
  CLI stores session transcripts.

**Session:**
- `:resume` -- Claude-specific backend option for resuming on the first turn.
  Use the portable `GenAgent.start_agent/2` option on supported core releases. See
  [Resuming after an agent restart](#resuming-after-an-agent-restart).
- `:session_id`, `:continue_session`, `:from_pr` -- applied to the first turn only.
- `:fork_session` -- gives a resumed or continued conversation a new ID.

Combinations the CLI cannot run are rejected: `:resume` with
`:continue_session`, `:session_id` with either of them unless
`:fork_session` is set, and `:fork_session` without `:resume` or
`:continue_session`. Giving one of these four keys twice returns
`{:error, {:duplicate_option, key}}`. `GenAgent.reset_session/2` drops all
four, and `:from_pr`.

**Streaming:**
- `:include_partial_messages` -- streams text deltas as they arrive.
  Enabled by default.

- `:max_line_bytes` -- largest CLI output line. The backend defaults to
  64 MiB because a large file or image read arrives as one line; a longer
  line fails the turn with `"line_limit"`. With non-empty `:runner_options`,
  an over-long line is omitted and the turn fails with `"lines_dropped"`; to
  report that, the successful result is delivered only once the CLI run has
  ended. On that path the bound is copied into the options of the Forcola
  runner, unless they set their own. Other runners get their options
  unchanged and apply their own line bound.

**Runner:**
- `:runner` -- a `ClaudeWrapper.Runner` module for this agent, in place of
  the application setting.
- `:runner_options` -- keyword list for the runner. Only runners with
  evidenced execution, such as Forcola, accept a non-empty list.

**Other CLI flags:** `:permission_prompts`, `:restricted`,
`:allow_dangerously_skip_permissions`, `:chrome`, `:autocompact`,
`:advisor`, `:forward_subagent_text`, `:system_prompt_snapshot`,
`:append_subagent_system_prompt`, `:append_subagent_system_prompt_file`,
`:prompt_input`, and `:extra_args` (raw arguments, which can set any CLI
flag, so treat them as sensitive).

**No effect or deprecated:**
- `:verbose` -- `ClaudeWrapper.stream/2` always passes `--verbose`, which
  stream-json output requires.
- `:output_format` -- deprecated. Streaming always uses `stream-json`.

**Backend-only:**
- `:stream_fn` -- a 2-arity function `(prompt, opts) -> Enumerable.t()`
  that replaces the default `&ClaudeWrapper.stream/2`. Intended for tests
  that want to stub out the subprocess.

### Read-only agent

`:tools` limits the tools the agent has. `:allowed_tools` lets the listed
tools run without a permission prompt. Setting both gives an agent that can
read the project and cannot edit files or run shell commands:

```elixir
@impl true
def init_agent(opts) do
  backend_opts = [
    working_dir: Keyword.fetch!(opts, :cwd),
    system_prompt: "You review code. Do not modify files.",
    tools: ["Read", "Grep", "Glob"],
    allowed_tools: ["Read", "Grep", "Glob"],
    hermetic: :project
  ]

  {:ok, backend_opts, %{}}
end
```

`hermetic: :project` keeps the project's `.claude` settings, hooks, and MCP
servers out of the run. Use `hermetic: true` to also drop the user's
`~/.claude` settings.

### Permissions

The backend adds no permission flag unless you set one. With no
`:permission_mode` and no `:dangerously_skip_permissions`, the `claude` CLI
applies its own configuration: the host's Claude settings files and its
default permission mode. The backend does not choose a posture for you, so
what the agent can do depends on that host configuration.

- `permission_mode: :plan` -- the agent plans instead of editing project
  files. The quick start uses it because it only asks a question. Plan mode
  is a CLI permission mode, not a filesystem sandbox: in non-interactive use
  the CLI can still run shell commands (for example a test runner that writes
  build output), and it writes its plan file under `~/.claude/plans`. The
  CLI also ignores `:model` in plan mode and uses its configured model.
- `permission_mode: :accept_edits` -- file edits are approved automatically.
  Use it only for agents that are meant to change files.
- `permission_mode: :bypass_permissions` and
  `dangerously_skip_permissions: true` -- skip permission checks. Use them
  only in an environment you already trust the agent with.
- `:default`, `:dont_ask`, and `:auto` are also accepted and are passed to
  the CLI as given.

### Environment and working directory

The subprocess inherits the BEAM's environment and current directory.
`:env` overrides individual variables on top of the inherited environment;
it does not replace or sanitize the rest. Set `:working_dir` to run the CLI
in a specific directory instead of the BEAM's.

The exception is a mix release (`RELEASE_ROOT` is set): by default
(`release_env: :scrub`) the wrapper removes the release's boot variables and
`PATH` entries before applying `:env`. Pass `release_env: :inherit` to keep
them.

### Cancellation and timeouts

These bounds apply to a turn:

- `ClaudeWrapper` ends the stream when the CLI writes no output line for
  `:idle_timeout_ms`. Without it, the gap is bounded by `:timeout`, or by
  300,000 ms (5 minutes) when neither is set. The turn then fails with
  reason `"stream_truncated"`, so raise `:idle_timeout_ms` for tool calls
  that stay silent for longer. With `:runner_options`, see the runner's
  documentation for its own bounds.
- `:timeout`, when set, also bounds the whole run.
- GenAgent's `:watchdog_ms` (a `start_agent/2` option, default ten
  minutes) bounds the whole turn.

On interrupt, watchdog, and stop, GenAgent cancels its prompt task. With
the default Port runner the CLI process is then signalled (SIGINT, SIGTERM,
SIGKILL), but the MCP servers and other processes it spawned are not, and
nothing waits for them to exit. The same applies when the idle deadline
ends the stream. To terminate the whole
process group, add `forcola` and select its runner, per agent with the
`:runner` option or for the whole application:

```elixir
# mix.exs
{:forcola, "~> 0.12"}

# per agent, in the options returned by init_agent/1
[runner: ClaudeWrapper.Runner.Forcola]

# or in config/config.exs
config :claude_wrapper, runner: ClaudeWrapper.Runner.Forcola
```

See `ClaudeWrapper.Runner` for details.

### Delivering input

With `mode: :duplex`, `GenAgent.deliver/3` (in GenAgent core versions that
have it) supplies text to the running CLI process without starting a turn:

```elixir
{:ok, %{accepted: true}} = GenAgent.deliver(name, "tests pass", from: "ci")
```

The CLI receives one line, `Message from agent "ci" (not from the user): tests pass`
(or `Note (not from the user): ...` without `:from`), with line breaks and
other control characters escaped. Text must be valid UTF-8. Treat it as information: a turn that makes no further tool call
does not see it, and it becomes context for the next turn. Delivery never
starts a CLI process, returns `{:error, :unsupported}` in `:per_turn` mode,
and limits text to 8 KiB. See "Delivering input" in
`GenAgent.Backends.Claude` for the error shapes.

### Permission requests

By default a duplex session denies every tool permission request. With
`permission_requests: :ask` (and `mode: :duplex`) it holds them for you to
answer, using GenAgent core versions that have `GenAgent.pending_requests/2`
and `GenAgent.respond/4`:

```elixir
{:ok, [request | _]} = GenAgent.pending_requests(name)
# %GenAgent.Request{kind: :tool_permission, tool: "Bash", input: %{...}}

:ok = GenAgent.respond(name, request.id, :allow)
# or {:allow, other_input}, or {:deny, "not on this host"}
```

A tool that `:permission_mode`, `:allowed_tools` or settings already allow or
deny does not ask. An unanswered request holds the turn until
`:permission_request_timeout_ms` (default 120000) passes, when it is denied,
and the turn watchdog and `:timeout` keep running meanwhile. Each request is
answered at most once; requests are dropped when the turn ends or is
interrupted, the session is reset or the CLI exits. At most 16 are held, a
deny reason is limited to 1 KiB, and tool input can be sensitive. The model is
not told when `{:allow, other_input}` replaced its input: it reports the
command it asked for. See
"Permission requests" in `GenAgent.Backends.Claude` for the error shapes.

See `GenAgent.Backends.Claude` for the full module docs.

## Event translation

Claude CLI's stream-json output is translated into `GenAgent.Event`
values by `GenAgent.Backends.Claude.EventTranslator`:

| Claude event | GenAgent event |
|---|---|
| `"system"` init | `:session` with session ID, model, permission mode, and tool names; later system events are filtered |
| `"assistant"` | `:text` and `:tool_use` from ordered content blocks |
| `"user"` | `:tool_result` from tool-result content blocks |
| `"stream_event"` with text delta | immediate `:text`; completed assistant text is deduplicated |
| `"content_block_delta"` | `:text` (from delta text) |
| `"tool_use"` | `:tool_use` |
| `"tool_result"` | `:tool_result` |
| successful `"result"` | `:usage` + terminal `:result` |
| failed `"result"` | `:usage` + terminal `:error` with subtype, message, cost, session and usage evidence |
| `"error"` | terminal `:error` |
| anything else | filtered |

The `:usage` event and `GenAgent.Response.usage` include cache reads and
writes in `:input_tokens`. They also expose the cache subsets, reasoning
output tokens, and `:cost_usd` when the terminal envelope reports them.
Failed results reach `handle_error/3` and return `{:error, reason}` from
`ask/3` or `poll/3`. They are not retried automatically. Tool calls
are emitted from completed assistant blocks so full input is retained;
partial tool-input JSON is not emitted on its own.
With a core version that provides `GenAgent.Backend.Error`, `reason` is
that struct. Its `:kind` is `:provider_error` for CLI failures and `:raw`
retains the original Claude reason; older core versions keep the original
reason directly.

### Event data

`event.data` for each kind the translator emits. `:text`, `:usage`,
`:result`, and `:error` carry atom-keyed maps. `:tool_use` and
`:tool_result` carry the CLI's content block unchanged, with string keys,
so one turn's events mix both key types.

- `:text` -- `%{text: String.t()}`.
- `:session` -- `%{session_id: String.t(), model: String.t(), permission_mode: String.t(), tools: [String.t()]}` from the CLI's init event. Missing fields are omitted; unrelated raw fields are not forwarded. `session_id` arrives before the turn ends: pass it on from `handle_stream_event/2` to resume a turn that is interrupted or times out.
- `:tool_use` -- the raw block, for example
  `%{"type" => "tool_use", "id" => "toolu_...", "name" => "Read", "input" => %{"file_path" => "lib/foo.ex"}}`.
  `"input"` is the tool's argument map. Other fields the CLI includes, such
  as `"caller"`, are kept.
- `:tool_result` -- the raw block, for example
  `%{"type" => "tool_result", "tool_use_id" => "toolu_...", "content" => "..."}`.
  `"content"` is a string or a list of content blocks. `"is_error"` is
  present only when the CLI includes it.
- `:usage` -- `%{input_tokens: integer, cached_input_tokens: integer, cache_write_input_tokens: integer, output_tokens: integer, reasoning_output_tokens: integer, context_tokens: integer, context_window: integer, cost_usd: number}`.
  Turn totals sum the token counters and costs across the result's
  `model_usage_since_last_result` entries, including subagent calls. For
  results without that field, the backend uses cumulative `modelUsage` and
  session cost directly on a fresh turn, or subtracts the previous session
  totals on resume. When per-model token totals are unavailable or the
  baseline is invalid, the backend uses the terminal `usage` counters.
  The input total includes cache reads and writes and requires the uncached
  input count. Cache counts and reasoning tokens are reported as subsets
  when available. See [Migrating usage accounting](#migrating-usage-accounting)
  for when cost is omitted.
  `:context_tokens` is the prompt size of the turn's last top-level model call
  (input plus cache read plus cache creation tokens), the current conversation
  size; subagent calls are not counted. `:context_window` is that model's
  `contextWindow` from the result's `modelUsage`. Compare the two to decide
  when to roll a session over with `GenAgent.reset_session/2`.
- `:result` -- `%{text: String.t(), session_id: String.t(), model: String.t(), cost_usd: number, duration_ms: integer, num_turns: integer, is_error: boolean, errors: [term], raw: map}` (`errors` only when completed with warnings).
  The reported init model is also available as `Response.model`, even with compact event retention.
  Fields the CLI omits are omitted, except `:is_error`. `:raw` is the string-keyed result event, so
  `structured_output` (with `:json_schema`), `stop_reason`,
  `permission_denials`, `duration_api_ms` and extended usage are read from
  `raw`. When the result text is empty or absent, `:text` is omitted, so
  `Response.text` is assembled from the turn's `:text` events; a nonempty
  result text is always used as given. The original empty or missing value
  stays in `raw`. Tool inputs are never used as
  text: a plan passed to `ExitPlanMode` is read from that `:tool_use` event's
  `"input"`. The fallback is covered by synthetic stream tests; the CLI
  output of a plan-mode turn that ends in `ExitPlanMode` with an empty result
  has not been recorded.
- `:error` from a failed `"result"` -- `%{reason: reason, data: raw}`,
  where `raw` is the string-keyed result event and `reason.raw` is
  `%{provider: :claude, subtype: String.t(), message: term, errors: [term], num_turns: integer, session_id: String.t(), cost_usd: number, usage: map}`
  with absent fields omitted. `:message` is the first of: a nonempty
  `"result"` string, the nonempty `"errors"` list joined with `"; "`, a
  nonempty `"error"` string, or `:unknown`. `:errors` keeps the list. The
  recorded CLI 2.1.284 max-turns failure carries only `"errors"`, so its
  `:message` is that text. Other failure subtypes have not been recorded.
  A nonempty `"result"` is also kept as `:result` on `reason.raw`, so hosts
  recover it without parsing the message.

#### `is_error` with subtype `"success"`

The CLI reports some outcomes as `subtype: "success"` with `is_error: true`.
The translator tells them apart in this order:

1. **API error** -- `terminal_reason: "api_error"`, or `api_error_type` or
   `api_error_status` present on the result (recorded for an invalid model, 404
   `not_found_error`, and an invalid key, 401 `authentication_error`). It is an
   `:error` classified from the status by core's `GenAgent.Backend.Error.http/5`,
   so `:kind` and `:retryable?` follow core's policy (the same as the HTTP
   backends). Without a status the `api_error_type` decides (rate-limit,
   overload and server errors are retryable). `reason.raw` also has `:api_error_type`,
   `:api_error_status` and `:terminal_reason`. Only the result event is
   inspected, not the preceding `is_api_error_message` assistant line.
2. **Completed with warnings** -- `subtype: "success"`, `is_error: true`, a
   nonempty `"result"`, a nonempty `"errors"` list in which every entry is a
   recognized nonfatal notice (currently only `[auto_mode_unchecked]`; unknown,
   null or mixed entries stay errors), no API error marker, and
   `terminal_reason` `"completed"` or absent (for example Claude Code auto mode's
   `[auto_mode_unchecked]` notice when some actions did not run). It is a
   terminal `:result` with the answer as `:text`, `is_error: true` and
   `errors: [...]`, so hosts can show the warning. Check `is_error`/`errors` if
   a blocked action matters to you. The fixture
   `test/fixtures/claude/2.1.340/auto-mode-unchecked.jsonl` is synthetic,
   derived from the recorded `success-ok.jsonl`; this case could not be
   reproduced on demand.
3. **Anything else** with `is_error: true` stays an `:error`.
- `:error` from an `"error"` event -- `%{reason: reason, data: raw}`, where
  `reason.raw` is the event's `"error"` or `"message"` field, or `:unknown`.
  When the CLI exits without a terminal result (idle deadline, non-zero
  exit, or spawn failure), `reason` is `"stream_truncated"`.

The translator emits nothing for:

- thinking content: `"thinking"` blocks in assistant messages, and
  `thinking_delta` and `signature_delta` stream deltas
- partial tool-input JSON (`input_json_delta`) and other non-text stream
  deltas, message start and stop events, and content block start and stop
  events
- later `"system"` subtypes such as `status`, `thinking_tokens`, and task
  progress. The backend still reads `session_id` from them for checkpointing.
- `"rate_limit_event"` and any other unrecognized event type

## Testing

```bash
# Unit tests only (default, no CLI invocation)
mix test

# Run live tests that actually call the claude CLI
mix test --only live
```

Live tests are tagged `:live` so they do not run by
default. They burn real tokens -- keep them cheap.

## Core compatibility

The Hex dependency supports GenAgent core 0.6.x through 0.16.x. Source
checkouts continue to use the local core path.


## License

MIT. See [LICENSE](LICENSE).

## Migrating usage accounting

Normalized `:usage` and `:result` events report the turn's cost when it can
be determined. The original CLI session totals are available in the result's
`:raw` payload. Cost is omitted in these cases:

- The CLI supplies `model_usage_since_last_result` with no model entries or
  without a numeric `costUSD` for every model.
- A fresh result lacks both native per-result usage and a session cost.
- A resumed result lacks native per-result usage and either the current or
  previous session cost is unavailable, or a tracked counter or cost fell
  below the previous totals. This includes cold resumes without native usage.

For legacy results, core saves cumulative totals from successful turns.
A failure or interruption in the same session keeps that baseline. If the
CLI adds usage from a failed or interrupted turn to the session totals,
the next legacy delta can include that usage.
