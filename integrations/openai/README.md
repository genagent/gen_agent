# GenAgentOpenAI

[![CI](https://github.com/genagent/gen_agent/actions/workflows/ci.yml/badge.svg)](https://github.com/genagent/gen_agent/actions/workflows/ci.yml)
[![Hex.pm](https://img.shields.io/hexpm/v/gen_agent_openai.svg)](https://hex.pm/packages/gen_agent_openai)
[![Docs](https://img.shields.io/badge/hex-docs-blue.svg)](https://hexdocs.pm/gen_agent_openai)

The package source and new issues live in
[`genagent/gen_agent/integrations/openai`](https://github.com/genagent/gen_agent/tree/main/integrations/openai).
The [former repository](https://github.com/genagent/gen_agent_openai) retains
historical releases and discussions.

HTTP-direct OpenAI backend for [GenAgent](https://github.com/genagent/gen_agent),
built on [Req](https://hex.pm/packages/req).

Provides `GenAgent.Backends.OpenAI`, which talks directly to the
[OpenAI Responses API](https://platform.openai.com/docs/api-reference/responses)
(`POST /v1/responses`) and translates the response into the
normalized `GenAgent.Event` values the state machine consumes.

Unlike the CLI-backed backends (`gen_agent_claude`, `gen_agent_codex`),
this backend:

- Talks HTTP, not a subprocess
- Has **no tool use** by default (pure text in/text out)
- Tracks conversation state via the API's server-side
  `previous_response_id` by default, or via a local session history
  when `store: false`
- Is the simplest backend to use for HTTP-only workflows or when
  you do not want a CLI dependency

## Responses API vs Chat Completions

This backend targets the **Responses API** (`/v1/responses`), not
Chat Completions. The Responses API is OpenAI's newer agent-first
primitive and is a much cleaner fit for `GenAgent`:

- With the default `store: true`, server-side state via
  `previous_response_id` means the session tracks one id across turns.
  With `store: false`, it keeps input and output items locally and
  resends them on each turn.
- Reasoning models surface reasoning items in the
  output array; this backend ignores them for text extraction but
  surfaces `:reasoning_output_tokens` in the `:usage` event so patterns
  can reason about cost.
- Built-in tools, streaming, and structured outputs are available
  in future versions without redesigning the session shape.

If you specifically need Chat Completions, open an issue and we
can add `GenAgent.Backends.OpenAI.ChatCompletions` alongside.

## Prerequisites

You need an OpenAI API key. Set `OPENAI_API_KEY` in your
environment, or pass `:api_key` as a backend option.

## Installation

Add `gen_agent` using the current requirement in the [core installation guide](https://github.com/genagent/gen_agent#installation).

```elixir
def deps do
  [{:gen_agent_openai, "~> 0.6.0"}] # x-release-please-version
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
  backend: GenAgent.Backends.OpenAI
)

{:ok, response} = GenAgent.ask("my-assistant", "Explain OTP gen_statem in one sentence.")
IO.puts(response.text)
```

## Session continuation

By default this backend sends `store: true`. OpenAI stores each response
as application state for at least 30 days, so it can be referenced via
`previous_response_id` in the next request. The backend threads one id
across turns:

```elixir
# Turn 1: fresh conversation, no previous_response_id
{:ok, r1} = GenAgent.ask("my-assistant", "Remember the number 42")
# Turn 2: backend sends previous_response_id from r1's terminal event
# (r1.terminal.data.response_id), carried forward automatically
# OpenAI replays turn 1's context on the server side
{:ok, r2} = GenAgent.ask("my-assistant", "What number did I ask you to remember?")
# r2.text =~ "42"
```

The `previous_response_id` lives on the session struct and is
updated via `update_session/2` when each terminal `:result` event
lands.

Set `store: false` in the backend options to disable response storage:

```elixir
backend_opts = [system_prompt: "Be concise.", store: false]
```

The backend then keeps completed input and output items in its local
session and resends them with each new prompt. It requests encrypted
reasoning content for models that return reasoning items. No
`previous_response_id` is sent in this mode. History grows with each
turn, increasing request size and input-token usage; reset the session
to discard it. Failed and incomplete turns are not added to history.
This setting controls response application-state storage, not the
separate abuse-monitoring logs described in OpenAI's
[data controls](https://developers.openai.com/api/docs/guides/your-data).
Use `store: false` explicitly for organizations where OpenAI enforces
Zero Data Retention, so the backend uses local continuation.

If the API rejects an established chain because the previous response is
unavailable or the context window is exceeded, the failed turn returns
`{:error, %GenAgent.Backend.Error{kind: :conversation_lost}}` with the old
`{:conversation_lost, body}` reason in `:raw`. The backend clears the saved
`previous_response_id`, so the next prompt starts a fresh conversation
without losing the agent process or its application state. It does not
retry the failed prompt automatically. Set `truncation: "auto"` to let the
API drop older items before the context window fills; the default is the
API's `"disabled"` behavior. Other HTTP errors retain the chain.

Call `GenAgent.reset_session(name)` between turns to discard the current
`previous_response_id` or local history and start a fresh conversation on
the next prompt.
The agent process and its application state remain in place. Reset returns
`{:error, :busy}` during an active turn.
Other HTTP failures use the same error struct with `:status`,
`:retryable?`, and the original `Req.Response` (including headers) in
`:raw`. The `:retry_after` field preserves the unparsed `Retry-After`
header on rate limits. Invalid 200 response bodies are labeled
`:invalid_response`, separately from exceptions in an injected `:http_fn`.
When paired with a core version that predates `GenAgent.Backend.Error`,
this adapter retains its earlier tuple reasons.

## Instructions do not persist across turns

OpenAI's docs are explicit: instructions from a prior turn do
**not** carry over when you chain via `previous_response_id`. This
backend therefore resends the `:system_prompt` option as API `instructions`
on every request when the option is set. The per-turn token cost is tiny, but the
invariant matters -- a future optimization that "only sends
instructions once" would silently break system-prompt behavior on
every turn after the first.

## Backend options

Default refresh (verified against official OpenAI documentation on 2026-10-24):
[OpenAI's deprecation notice](https://developers.openai.com/api/docs/deprecations)
lists GPT-5 and its snapshot for shutdown December 11, 2026, recommending
`gpt-5.6-sol`. The [replacement model](https://developers.openai.com/api/docs/models/gpt-5.6-sol)
supports the Responses API and `reasoning.effort`. This selects the documented
replacement rather than tracking the newest flagship. The output limit remains
unset; the 180-second receive timeout gives reasoning turns more headroom without
guaranteeing completion. Explicit model, limit, and timeout settings pass through
unchanged. Re-evaluate cost and latency for your workload before upgrading.

- `:api_key` -- OpenAI API key. Defaults to
  `System.get_env("OPENAI_API_KEY")`. Starting without a non-empty key
  returns `{:error, :missing_api_key}` (through `GenAgent.start_agent/2`,
  `{:error, {:backend_start_failed, :missing_api_key}}`), unless a one-arity
  `:http_fn` is supplied.
- `:base_url` -- API prefix, default `"https://api.openai.com/v1"`.
  The backend appends `/responses`. HTTPS is required except for loopback
  HTTP. The configured host receives the API key and conversation content.
- `:headers` -- additional headers as a string-keyed map or list of
  `{name, value}` pairs. Auth, content type, and transport headers cannot
  be overridden. Values must contain only printable ASCII or horizontal tabs.
- `:request_fields` -- extra JSON body fields such as `%{metadata: %{task: "example"}}`.
  Backend-owned fields (input, storage, continuation, reasoning, streaming,
  and tools) cannot be overridden.
- `:model` -- model name. Defaults to `"gpt-5.6-sol"`.
- `:store` -- whether OpenAI stores responses for server-side continuation.
  Defaults to `true`. Set `false` to replay local context each turn.
- `:system_prompt` -- system prompt (string). Resent every turn as API
  `instructions`; `:instructions` and `:system` remain deprecated aliases.
- `:reasoning_effort` -- an atom or string passed through as
  `reasoning.effort` on reasoning models (for example `:low`,
  `:medium`, `:high`), or `nil` for the model default. The backend
  does not validate it; accepted values depend on the model.

- `:max_output_tokens` -- cap on output tokens per turn. Defaults
  to `nil` (model default). `:max_tokens` remains a deprecated alias.
- `:truncation` -- `"auto"` or `"disabled"`. Omitted by default; the API
  then uses `"disabled"`. `"auto"` drops older conversation items to fit
  the context window.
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

See `GenAgent.Backends.OpenAI` for the full module docs.
Unknown keys fail session startup with `{:unknown_option, key}`; conflicting
values supplied through aliases fail with `{:conflicting_options, keys}`.

When the API includes `usage.input_tokens_details.cached_tokens`, the
normalized `Response.usage.cached_input_tokens` reports that subset of
`input_tokens`. It is not added to the total a second time.

`Response.usage.context_tokens` repeats a positive `input_tokens`. Each turn
is one request that carries the whole conversation, directly or through
`previous_response_id`, so it is the context size. The API reports no context
window; supply it from configuration when deciding to roll a session over with
`GenAgent.reset_session/2`.

## Why no tool use?

This backend is deliberately minimal: text in, text out. The
Responses API supports built-in tools (web search, file search,
code interpreter) and custom function tools, but adding them
means a richer event surface and roundtripping tool results --
better served by a future version or by using `gen_agent_claude`
if you want tool-using agents today.

## Testing your agent

Return `:http_fn` in the backend options from your agent's `init_agent/1`
(for example, `{:ok, Keyword.take(opts, [:http_fn]), initial_state}`).
Then application tests can use a canned response with no API key or HTTP calls:

```elixir
body = %{
  "id" => "resp_test", "model" => "test-model", "status" => "completed",
  "output" => [%{"type" => "message", "content" => [%{"type" => "output_text", "text" => "hi"}]}],
  "usage" => %{"input_tokens" => 1, "output_tokens" => 1, "total_tokens" => 2}
}

{:ok, _pid} = GenAgent.start_agent(MyApp.Assistant,
  name: "test-assistant",
  backend: GenAgent.Backends.OpenAI,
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

Unit tests stub the HTTP layer via the `:http_fn` backend option,
so no tokens are burned during `mix test`.

Live tests (tagged `:live`) hit the real API and require
`OPENAI_API_KEY` in the environment:

```bash
mix test --only live
```

## Core compatibility

The Hex dependency supports GenAgent core 0.2.x through 0.12.x. Source
checkouts continue to use the local core path.


## License

MIT. See [LICENSE](LICENSE).
