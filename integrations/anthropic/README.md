# GenAgentAnthropic

[![CI](https://github.com/genagent/gen_agent/actions/workflows/ci.yml/badge.svg)](https://github.com/genagent/gen_agent/actions/workflows/ci.yml)
[![Hex.pm](https://img.shields.io/hexpm/v/gen_agent_anthropic.svg)](https://hex.pm/packages/gen_agent_anthropic)
[![Docs](https://img.shields.io/badge/hex-docs-blue.svg)](https://hexdocs.pm/gen_agent_anthropic)

The package source and new issues live in
[`genagent/gen_agent/integrations/anthropic`](https://github.com/genagent/gen_agent/tree/main/integrations/anthropic).
The [former repository](https://github.com/genagent/gen_agent_anthropic) retains
historical releases and discussions.

HTTP-direct Anthropic backend for [GenAgent](https://github.com/genagent/gen_agent),
built on [Req](https://hex.pm/packages/req).

Provides `GenAgent.Backends.Anthropic`, which talks directly to the
[Anthropic Messages API](https://docs.anthropic.com/en/api/messages)
and translates the response into the normalized `GenAgent.Event`
values the state machine consumes.

Unlike the CLI-backed backends (`gen_agent_claude`, `gen_agent_codex`),
this backend:

- Talks HTTP, not a subprocess
- Has **no tool use** by default (pure text in/text out)
- Tracks conversation history in the session struct (the API is
  stateless; every request carries the full messages array)
- Is the simplest backend to use for HTTP-only workflows or when you
  do not want a CLI dependency

## Prerequisites

You need an Anthropic API key. Set `ANTHROPIC_API_KEY` in your
environment, or pass `:api_key` as a backend option.

## Installation

Add `gen_agent` using the current requirement in the [core installation guide](https://github.com/genagent/gen_agent#installation).

```elixir
def deps do
  [{:gen_agent_anthropic, "~> 0.6.0"}] # x-release-please-version
end
```

## Quick start

```elixir
defmodule MyApp.Assistant do
  use GenAgent

  defmodule State do
    defstruct responses: []
  end

  @impl true
  def init_agent(_opts) do
    backend_opts = [
      system_prompt: "You are a concise, helpful assistant.",
      max_output_tokens: 512
    ]

    {:ok, backend_opts, %State{}}
  end

  @impl true
  def handle_response(_ref, response, state) do
    {:noreply, %{state | responses: state.responses ++ [response.text]}}
  end
end

{:ok, _pid} = GenAgent.start_agent(MyApp.Assistant,
  name: "my-assistant",
  backend: GenAgent.Backends.Anthropic
)

{:ok, response} = GenAgent.ask("my-assistant", "Explain OTP gen_statem in one sentence.")
IO.puts(response.text)
```

## Session continuation

The Anthropic API is **stateless** -- every request carries the full
messages array. This backend tracks the conversation history on the
session struct so multi-turn conversations work transparently:

```elixir
# Turn 1: fresh conversation
{:ok, r1} = GenAgent.ask("my-assistant", "Remember the number 42")
# Turn 2: backend sends the full history including turn 1
{:ok, r2} = GenAgent.ask("my-assistant", "What number did I ask you to remember?")
# r2.text == "42"
```

Conversation history lives in `session.messages` as an in-order list
of `%{role: ..., content: ...}` maps with atom keys. The user message is
included in the API request. The assistant message is appended when the
terminal `:result` event carries non-blank text. If that text is empty or
only whitespace, the unanswered user message is removed. Refusals and
incomplete responses also leave prior history intact, so a later turn does
not resend a failed prompt.
When the caller explicitly sets `request_fields.thinking`, the backend retains
full assistant content blocks, including signatures and redacted blocks, for
later turns with non-blank answers; the result event still exposes only answer
text. Without that field, including with the default model's adaptive thinking,
the backend retains only answer text.

Set `:max_history_turns` to a nonnegative integer to retain only that many
completed user/assistant pairs for the next request. The default,
`:infinity`, keeps the full history; `0` makes each turn independent. You can
also call `GenAgent.reset_session(name)` between turns to clear the history
without restarting the agent or discarding its application state. Reset
returns `{:error, :busy}` during an active turn.

`end_turn` and `stop_sequence` are successful stops. Their terminal event
data includes `:stop_reason` and, when the API provides it,
`:stop_details`; callers can read them through `response.terminal.data`.
A refusal, incomplete response, or unexpected stop returns
`{:error, %GenAgent.Backend.Error{}}` when using a core version with that
struct. Its `:kind` distinguishes `:refusal`, `:response_incomplete`, and
`:unexpected_stop_reason`; `:raw` retains the prior tuple and stop details.
Older core versions still receive the tuple. This text-only backend cannot
complete a paused or tool-use turn.

HTTP failures use the same error struct. A 429 response has
`kind: :rate_limited`, `retryable?: true`, and the original `Req.Response`
in `:raw`, including headers. The `:retry_after` field preserves the
unparsed `Retry-After` header when present. A 200 response with an invalid
body has `kind: :invalid_response`, distinct from an exception raised by
the injected `:http_fn`.

## Backend options

Default refresh (verified against official documentation on 2026-10-24):
[Anthropic's deprecation notice](https://platform.claude.com/docs/en/about-claude/model-deprecations)
recommends Sonnet 5.5 for Sonnet 4.5, whose retirement is November 30, 2026.
[Sonnet 5.5's migration guide](https://platform.claude.com/docs/en/models/sonnet-5-5/migration-guide)
confirms adaptive thinking runs when `thinking` is omitted and shares the output
budget with answer text. The 8,192-token budget and 180-second receive timeout
provide more headroom; they do not guarantee completion. Larger budgets can
increase cost. Explicit models, token limits (including the legacy alias), and
timeouts pass through unchanged.

- `:api_key` -- Anthropic API key. Defaults to
  `System.get_env("ANTHROPIC_API_KEY")`. Starting without a non-empty key
  returns `{:error, :missing_api_key}` (through `GenAgent.start_agent/2`,
  `{:error, {:backend_start_failed, :missing_api_key}}`), unless a one-arity
  `:http_fn` is supplied.
- `:base_url` -- API prefix, default `"https://api.anthropic.com/v1"`.
  The backend appends `/messages`. HTTPS is required except for loopback
  HTTP. The configured host receives the API key and conversation content.
- `:api_version` -- `anthropic-version` header, default `"2023-06-01"`.
- `:headers` -- additional headers as a string-keyed map or list of
  `{name, value}` pairs. Auth, version, content type, and transport headers
  cannot be overridden. Values must contain only printable ASCII or
  horizontal tabs.
- `:request_fields` -- extra JSON body fields such as `%{metadata: %{user_id: "example-user"}}`.
  The default model uses adaptive thinking. For example, set
  `request_fields: %{output_config: %{effort: "medium"}}` to adjust effort.
  Thinking budgets and sampling parameters are model-specific; Sonnet 5.5
  rejects `budget_tokens`, `temperature`, `top_p`, and `top_k`.
  Backend-owned fields (messages, model, token limit, caching, streaming,
  and tools) cannot be overridden.
- `:model` -- model name. Defaults to `"claude-sonnet-5-5"`.
- `:max_output_tokens` -- max tokens per turn. Defaults to `8192` (thinking plus answer tokens).
  `:max_tokens` remains a deprecated alias.
- `:system_prompt` -- system prompt (string). `:system` and
  `:instructions` remain deprecated aliases.
- `:cache` -- opt in to automatic 5-minute prompt caching. When `true`,
  each request includes `cache_control: %{type: "ephemeral"}`. Defaults to
  `false` because single turns and idle conversations can incur cache-write
  cost without a later hit. `Response.usage` includes
  `:cache_write_input_tokens` and `:cached_input_tokens` when the API
  reports them. Both `Response.usage.input_tokens` and
  `Response.usage.context_tokens` include these counts and report the size
  of the retained conversation sent with the turn. The API reports no context window;
  supply it from configuration when deciding to roll a session over with
  `GenAgent.reset_session/2`.
- `:max_history_turns` -- completed user/assistant pairs retained between
  turns. Defaults to `:infinity`; `0` retains none.
- `:receive_timeout` -- HTTP receive timeout in milliseconds. Defaults
  to `180_000`. Requests are not streamed, so the response arrives only
  when the turn finishes: a turn slower than this fails with an HTTP timeout
  even though the agent watchdog (`:watchdog_ms`, default 10 minutes) has
  not fired. Raise both together for slow or long reasoning turns.
- `:connect_timeout` -- HTTP connect timeout in milliseconds. Defaults
  to `nil` (Req's default). Configure it when starting a named Finch pool;
  `:connect_timeout` cannot be combined with `finch: [name: MyFinch]`.
- `:finch` -- per-session Finch options. Use
  `finch: [size: 100, pool_timeout: 20_000]` for a dynamic pool, or start
  a Finch child with a larger pool and pass `finch: [name: MyFinch]`.
  `:count` is also supported for dynamic pools; `:pool_timeout` is accepted
  with either kind. Req's default HTTP/1 pool has 50 connections per host
  and a 5-second checkout timeout. Named pools set connection options at
  startup; pool `:size` and `:count` cannot be combined with `:name`.
  Dynamic pools with identical pool configuration are shared across sessions;
  `:size` limits connections per shard.
- `:http_fn` -- a 1-arity function
  `(request_map) -> {:ok, response_map} | {:error, term}`
  that replaces the default `Req`-backed HTTP call. Intended for
  tests that want to stub out the API.

See `GenAgent.Backends.Anthropic` for the full module docs.
Unknown keys fail session startup with `{:unknown_option, key}`; conflicting
values supplied through aliases fail with `{:conflicting_options, keys}`.

## Usage

`Response.usage.reasoning_output_tokens` reports the thinking-token subset
of output when the API includes `usage.output_tokens_details.thinking_tokens`.

## Why no tool use?

This backend is deliberately minimal: text in, text out. Anthropic's
Messages API supports tool use, but adding it means a richer event
surface, tool schema definitions, and roundtripping tool results --
all of which is better served by the Claude CLI backend
(`gen_agent_claude`), which gets that flow from Claude Code itself.

If you want tool-using agents with Anthropic as the provider, reach
for `gen_agent_claude`. If you want a thin HTTP client for
single-turn or multi-turn text exchanges, this is the right
backend.

## Testing your agent

Return `:http_fn` in the backend options from your agent's `init_agent/1`
(for example, `{:ok, Keyword.take(opts, [:http_fn]), initial_state}`).
Then application tests can use a canned response with no API key or HTTP calls:

```elixir
body = %{
  "id" => "msg_test", "model" => "test-model", "stop_reason" => "end_turn",
  "content" => [%{"type" => "text", "text" => "hi"}],
  "usage" => %{"input_tokens" => 1, "output_tokens" => 1}
}

{:ok, _pid} = GenAgent.start_agent(MyApp.Assistant,
  name: "test-assistant",
  backend: GenAgent.Backends.Anthropic,
  http_fn: fn %{body: _request_body} -> {:ok, body} end
)

{:ok, %GenAgent.Response{text: "hi"}} = GenAgent.ask("test-assistant", "hello")
:ok = GenAgent.stop("test-assistant")
```

The stub receives a request map and returns the decoded response body.
See the [keyless primitive examples](https://github.com/genagent/gen_agent/tree/main/examples/primitives) for callback assertions.

## Testing

```bash
mix test
```

Unit tests stub the HTTP layer via the `:http_fn` backend option, so
no tokens are burned during `mix test`.

Live tests (tagged `:live`) hit the real API and require
`ANTHROPIC_API_KEY` in the environment:

```bash
mix test --only live
```

## Core compatibility

The Hex dependency supports GenAgent core 0.2.x through 0.12.x. Source
checkouts continue to use the local core path.


## License

MIT. See [LICENSE](LICENSE).
