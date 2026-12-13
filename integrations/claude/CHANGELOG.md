# Changelog

## Unreleased

Fixes:

* A completed turn that the CLI flags `is_error: true`, a nonempty `result` and an `errors` list made only of recognized nonfatal notices (currently Claude Code auto mode's `[auto_mode_unchecked]`) is now a `:result` keeping `is_error: true` and `:errors`, instead of an `:error` that held the answer in its message. See the README, "`is_error` with subtype `"success"`".
* API failures that the CLI reports as subtype `"success"` with `is_error: true` (marked by `terminal_reason: "api_error"` or `api_error_type`/`api_error_status`) are classified from the status by core's `GenAgent.Backend.Error.http/5`, so `:kind` and `:retryable?` follow core's retry policy.
* Every other `is_error` failure now carries a nonempty result text as `:result` on `reason.raw`.

Upgrade notes:

* **Breaking:** requires `claude_wrapper ~> 0.20.0`; 0.15.2 through 0.17.x are no longer supported.
* Hosts using Forcola need `forcola ~> 0.12`. `codex_wrapper` 0.8.1 requires `forcola ~> 0.7.0`, so a host using both adapters with Forcola cannot resolve dependencies until the Codex adapter also moves.
* The built-in runners now send the prompt on stdin. An executable shim set as `:binary` must read it there, or set `prompt_input: :argv`. Custom runners still receive it in argv.
* When preparing the stdin launch fails, the turn fails with `"spawn_rejected"`.
* `:hermetic` now also turns off Claude Code auto-memory.
* When a Port run ends early (interrupt, watchdog, stop, idle deadline), the CLI's process ID is now signalled: SIGINT, then SIGTERM, then SIGKILL. Its subprocesses are not signalled.
* Hosts that consume wrapper telemetry get `[:claude_wrapper, :rate_limit]` from streamed turns. The wrapper's new permission and interrupt events come from `DuplexSession`, which this backend does not use.
* In a mix release, release boot variables are now removed from the CLI's environment. Use `release_env: :inherit` to keep them.
* **Breaking:** `start_session/1` and `check_options/1` now reject `:resume` with `:continue_session`, `:session_id` with either without `:fork_session`, `:fork_session` without either, and any of those four keys given twice.
* `reset_session/1` now also drops `:fork_session`.
* `:timeout` bounds streamed turns. This is new only for hosts coming from `claude_wrapper` 0.15.2.
* `:output_format` is deprecated.

Changes:

* **claude:** use the CLI's per-result tokens and cost, including on cold
  resumes and error results. Keep a session baseline for older CLI results
  and fall back to top-level usage when their cumulative counters decrease.
  See [Migrating usage accounting](README.md#migrating-usage-accounting).
* Add `:runner`, `:runner_options`, `:idle_timeout_ms`, `:max_line_bytes` (default 64 MiB), `:release_env`, `:extra_args` and the other new query options.
* Fix `nil` list options, map `:env` and atom variable names raising on every turn.
* **deps:** admit GenAgent core 0.10.x while retaining existing supported core ranges.

## [0.10.0](https://github.com/genagent/gen_agent/compare/gen_agent_claude-v0.9.0...gen_agent_claude-v0.10.0) (2026-12-13)


### Features

* **claude:** let a host answer tool permission requests in duplex mode ([e691679](https://github.com/genagent/gen_agent/commit/e6916798ac89817cdaf14d95fd5d18ae5bf3057c))


### Bug Fixes

* **adapters:** admit core 0.16 ([9af4703](https://github.com/genagent/gen_agent/commit/9af4703f1c899f9632b3be235e8cb856c01a97c0))

## [0.9.0](https://github.com/genagent/gen_agent/compare/gen_agent_claude-v0.8.0...gen_agent_claude-v0.9.0) (2026-12-13)


### Features

* **claude:** deliver input to a running duplex session ([c090ecc](https://github.com/genagent/gen_agent/commit/c090eccbf4bc3c12708496e5e046a688fb6b3171))


### Bug Fixes

* **adapters:** admit core 0.15 ([a879d77](https://github.com/genagent/gen_agent/commit/a879d7735567ae71a4ec91e1a30f7ade38ed2665))
* **claude:** address duplex review findings ([787a96c](https://github.com/genagent/gen_agent/commit/787a96c6e6f61a1bf5ccccf1da4676c4a30fa5a4))
* **claude:** harden delivered text and the duplex fixture ([7731b26](https://github.com/genagent/gen_agent/commit/7731b269554a032bcb59f1f1972993538713a1af))
* **claude:** select duplex frames by turn ref instead of draining ([b3cf0b5](https://github.com/genagent/gen_agent/commit/b3cf0b5adb5840db9af0b6b4326e696c4b87b79a))

## [0.8.0](https://github.com/genagent/gen_agent/compare/gen_agent_claude-v0.7.1...gen_agent_claude-v0.8.0) (2026-12-13)


### Features

* **claude:** opt-in duplex mode over ClaudeWrapper.DuplexSession ([2b66069](https://github.com/genagent/gen_agent/commit/2b66069c25185ddb15188643d250b119e9e4f2fe))


### Bug Fixes

* **claude:** address duplex review findings ([b01dff5](https://github.com/genagent/gen_agent/commit/b01dff5e2785f442f541b6b189b2057e5413192e))
* **claude:** fresh duplex start options and drop earlier turns' frames ([b0b7dcb](https://github.com/genagent/gen_agent/commit/b0b7dcb85f3dd49d0fca351c87552e8cf1b4ed01))
* **claude:** settle duplex races in the holder ([2c8f046](https://github.com/genagent/gen_agent/commit/2c8f0462821f1927a39583729df099959b157bed))

## [0.7.1](https://github.com/genagent/gen_agent/compare/gen_agent_claude-v0.7.0...gen_agent_claude-v0.7.1) (2026-12-09)


### Bug Fixes

* **claude:** allow claude_wrapper through 0.23.x for history readers ([46b5413](https://github.com/genagent/gen_agent/commit/46b5413dae972c0c7abd99db4dc862f3919531dc))

## [0.7.0](https://github.com/genagent/gen_agent/compare/gen_agent_claude-v0.6.0...gen_agent_claude-v0.7.0) (2026-12-09)


### Features

* **claude:** mark credential-carrying options as secret ([768c4f7](https://github.com/genagent/gen_agent/commit/768c4f76ed610e210260ac4facc6bd16e77c1de5)), closes [#599](https://github.com/genagent/gen_agent/issues/599)
* **claude:** report a missing resume session as session_not_found ([5994185](https://github.com/genagent/gen_agent/commit/5994185265606300aec2ad921575611135c49e86)), closes [#601](https://github.com/genagent/gen_agent/issues/601)


### Bug Fixes

* **adapters:** admit core 0.14 ([#610](https://github.com/genagent/gen_agent/issues/610)) ([0eb34c6](https://github.com/genagent/gen_agent/commit/0eb34c6c8fbab30b8bbcb96e6f9d20d662d6fa49))
* **claude:** keep completed turns flagged is_error and classify API errors ([bd139e0](https://github.com/genagent/gen_agent/commit/bd139e0168bbf80b95c3dde0cf395a1e0377b1bd)), closes [#600](https://github.com/genagent/gen_agent/issues/600)

## [0.6.0](https://github.com/genagent/gen_agent/compare/gen_agent_claude-v0.5.0...gen_agent_claude-v0.6.0) (2026-12-09)


### ⚠ BREAKING CHANGES

* **claude:** claude_wrapper 0.15.2 through 0.17.x are no longer supported. Forcola users need forcola ~> 0.12, which cannot resolve alongside gen_agent_codex releases that use codex_wrapper 0.8. Executable shims set as :binary must read the prompt on stdin (or set prompt_input: :argv). In a mix release, boot variables are now removed from the CLI environment (release_env: :inherit keeps them). resume with continue_session, session_id with either without fork_session, fork_session without either, and repeated selector keys are now rejected.
* **claude:** input_tokens includes cache reads and writes, turn totals can include subagent calls, and usage can contain only cost_usd when the result reports cost without token counts.

### Features

* **claude:** describe backend options with options_schema/0 ([e9ccf84](https://github.com/genagent/gen_agent/commit/e9ccf849b48d0b970dd4aadee43001835bb1b1d1)), closes [#582](https://github.com/genagent/gen_agent/issues/582)
* **claude:** report inclusive usage and cost ([665d90c](https://github.com/genagent/gen_agent/commit/665d90c88bc4bf9c050bfc74281087e34340d8f1)), closes [#583](https://github.com/genagent/gen_agent/issues/583)
* **claude:** report the session id on the :session event ([e2a08aa](https://github.com/genagent/gen_agent/commit/e2a08aaba64e49f3a03d436c06ec7546498406c1)), closes [#589](https://github.com/genagent/gen_agent/issues/589)
* **claude:** share option checks through check_options/1 ([35add25](https://github.com/genagent/gen_agent/commit/35add25288943e6b736811e70d28e808a4befde3)), closes [#582](https://github.com/genagent/gen_agent/issues/582)
* **claude:** upgrade to claude_wrapper 0.20 ([ffbd888](https://github.com/genagent/gen_agent/commit/ffbd8885b6090370ae8777f5aa9be6832d96ab43))


### Bug Fixes

* **adapters:** admit core 0.12 ([#570](https://github.com/genagent/gen_agent/issues/570)) ([46845ea](https://github.com/genagent/gen_agent/commit/46845eaee74930d8adcaa284b90d4fe6ae83e5e5))
* **adapters:** admit core 0.13 ([b8feac1](https://github.com/genagent/gen_agent/commit/b8feac10d9b1d57338047000dbfba1f487c67148))
* **claude:** report per-turn usage and cost on resumed sessions ([a1d5c16](https://github.com/genagent/gen_agent/commit/a1d5c16b31f0bbcd158c48cce55ddabe13bf8156)), closes [#588](https://github.com/genagent/gen_agent/issues/588)

## [0.5.0](https://github.com/genagent/gen_agent/compare/gen_agent_claude-v0.4.0...gen_agent_claude-v0.5.0) (2026-10-28)


### Features

* **claude:** report per-turn context tokens and window in usage ([d51ec28](https://github.com/genagent/gen_agent/commit/d51ec284a7ef5a46043dc5ea984c8d3d489e4ece))

## [0.4.0](https://github.com/genagent/gen_agent/compare/gen_agent_claude-v0.3.2...gen_agent_claude-v0.4.0) (2026-10-26)


### Features

* **claude:** implement reset_session/1 ([21eaa5a](https://github.com/genagent/gen_agent/commit/21eaa5a906e45fc728d7866437e9d634c3472312))


### Bug Fixes

* **claude:** admit claude_wrapper 0.17 and core 0.11 ([2052c5f](https://github.com/genagent/gen_agent/commit/2052c5fc824f07a0e7c4c30e5f5628c1c660ee09))

## [0.3.2](https://github.com/genagent/gen_agent/compare/gen_agent_claude-v0.3.1...gen_agent_claude-v0.3.2) (2026-10-24)


### Bug Fixes

* **adapters:** admit core 0.10.0 ([e4ec64b](https://github.com/genagent/gen_agent/commit/e4ec64b9ae09f8b4ab776b16df36a55c1265a233))

## [0.3.1](https://github.com/genagent/gen_agent/compare/gen_agent_claude-v0.3.0...gen_agent_claude-v0.3.1) (2026-10-23)


### Bug Fixes

* **deps:** admit core 0.9 in published adapters ([#502](https://github.com/genagent/gen_agent/issues/502)) ([df18e37](https://github.com/genagent/gen_agent/commit/df18e3727a99b91e7d4c2f016a4371da3df2a3ce))

## [0.3.0](https://github.com/genagent/gen_agent/compare/gen_agent_claude-v0.2.7...gen_agent_claude-v0.3.0) (2026-10-14)


### Features

* **backends:** expose CLI turn model in responses ([#422](https://github.com/genagent/gen_agent/issues/422)) ([22300ef](https://github.com/genagent/gen_agent/commit/22300ef2d1344bb99dee6c13a02314bc79bab073))
* **backends:** normalize provider failures with retry metadata ([#432](https://github.com/genagent/gen_agent/issues/432)) ([97c410e](https://github.com/genagent/gen_agent/commit/97c410e498714c5485c5c8df711aa8fd4ff5356b))


### Bug Fixes

* **deps:** admit core 0.8 through compatible consumers ([#492](https://github.com/genagent/gen_agent/issues/492)) ([4689326](https://github.com/genagent/gen_agent/commit/46893267206aede98b0a9b55e2a928259b28a91f))

## [0.2.7](https://github.com/genagent/gen_agent/compare/gen_agent_claude-v0.2.6...gen_agent_claude-v0.2.7) (2026-10-05)


### Bug Fixes

* **claude:** preserve parent attribution across interleaved events ([#399](https://github.com/genagent/gen_agent/issues/399)) ([8631d7b](https://github.com/genagent/gen_agent/commit/8631d7b6bde8351ab0a55686b2adc1aca5f11cf7))

## [0.2.6](https://github.com/genagent/gen_agent/compare/gen_agent_claude-v0.2.5...gen_agent_claude-v0.2.6) (2026-10-05)


### Bug Fixes

* **backends:** align CLI adapter wrapper constraints ([#396](https://github.com/genagent/gen_agent/issues/396)) ([#397](https://github.com/genagent/gen_agent/issues/397)) ([ecbbec4](https://github.com/genagent/gen_agent/commit/ecbbec479745689685a78ec0aa1b7c2e8aaad4c2))

## [0.2.5](https://github.com/genagent/gen_agent/compare/gen_agent_claude-v0.2.4...gen_agent_claude-v0.2.5) (2026-10-03)


### Bug Fixes

* **backends:** validate options and align shared names ([#389](https://github.com/genagent/gen_agent/issues/389)) ([68abf7c](https://github.com/genagent/gen_agent/commit/68abf7cde4ca185980ac3f8375d94390f98bf3d4))

## [0.2.4](https://github.com/genagent/gen_agent/compare/gen_agent_claude-v0.2.3...gen_agent_claude-v0.2.4) (2026-10-02)


### Bug Fixes

* **claude:** preserve CLI result text and errors ([#375](https://github.com/genagent/gen_agent/issues/375)) ([0ea224b](https://github.com/genagent/gen_agent/commit/0ea224bc69fb394625388474ede02676d5b59a5c))

## [0.2.3](https://github.com/genagent/gen_agent/compare/gen_agent_claude-v0.2.2...gen_agent_claude-v0.2.3) (2026-10-02)


### Bug Fixes

* **claude:** validate backend options before session start ([#373](https://github.com/genagent/gen_agent/issues/373)) ([158765c](https://github.com/genagent/gen_agent/commit/158765c71d3dd844053c54286606897d35b4708f))

## [0.2.2](https://github.com/genagent/gen_agent/compare/gen_agent_claude-v0.2.1...gen_agent_claude-v0.2.2) (2026-10-02)


### Bug Fixes

* **deps:** allow core 0.7 in CLI adapters and Ensemble ([#327](https://github.com/genagent/gen_agent/issues/327)) ([f9d3a21](https://github.com/genagent/gen_agent/commit/f9d3a218b5e7beb82217f829c4b267c2f7504829))

## [0.2.1](https://github.com/genagent/gen_agent/compare/gen_agent_claude-v0.2.0...gen_agent_claude-v0.2.1) (2026-10-02)


### Bug Fixes

* **backends:** require compatible core for CLI adapters ([#308](https://github.com/genagent/gen_agent/issues/308)) ([286f578](https://github.com/genagent/gen_agent/commit/286f578461e75de6e32a43a277b2b5150a2b0e44))

## [0.2.0](https://github.com/genagent/gen_agent/compare/gen_agent_claude-v0.1.5...gen_agent_claude-v0.2.0) (2026-10-02)


### Features

* **core:** checkpoint CLI sessions during active turns ([52f2919](https://github.com/genagent/gen_agent/commit/52f2919f2e677a14b428b05f1ad6dd1628741cd0))


### Bug Fixes

* **core:** compact retained events without losing turns ([#282](https://github.com/genagent/gen_agent/issues/282)) ([f9c9375](https://github.com/genagent/gen_agent/commit/f9c9375adbc4ef446f2bc52e336ac0006da5399c))

## [0.1.5](https://github.com/genagent/gen_agent/compare/gen_agent_claude-v0.1.4...gen_agent_claude-v0.1.5) (2026-10-01)


### Bug Fixes

* accept gen_agent 0.5 in component packages ([#167](https://github.com/genagent/gen_agent/issues/167)) ([43272dd](https://github.com/genagent/gen_agent/commit/43272dd2a699927d8d1bdc42390e795f853b6c84))
* **claude:** avoid conflicting resume options ([#154](https://github.com/genagent/gen_agent/issues/154)) ([f2de272](https://github.com/genagent/gen_agent/commit/f2de27263b9190d572f8a7ee47da3013733ec4bf))
* **claude:** require escaped CLI binary paths ([#166](https://github.com/genagent/gen_agent/issues/166)) ([151dbfd](https://github.com/genagent/gen_agent/commit/151dbfdf8859097214c5512870602507979d066b))

## [0.1.4](https://github.com/genagent/gen_agent/compare/gen_agent_claude-v0.1.3...gen_agent_claude-v0.1.4) (2026-10-01)


### Bug Fixes

* allow adapters to use gen_agent 0.4 ([#81](https://github.com/genagent/gen_agent/issues/81)) ([b78fada](https://github.com/genagent/gen_agent/commit/b78fadacf1221c8270239470637d8d88802f6a8d))

## [0.1.3](https://github.com/genagent/gen_agent/compare/gen_agent_claude-v0.1.2...gen_agent_claude-v0.1.3) (2026-10-01)


### Bug Fixes

* repoint adapter source links after consolidation ([#55](https://github.com/genagent/gen_agent/issues/55)) ([6b81a75](https://github.com/genagent/gen_agent/commit/6b81a75beb4d9517c13d56a16b23176d86a60c67))

## [0.1.2](https://github.com/genagent/gen_agent_claude/compare/v0.1.1...v0.1.2) (2026-10-01)


### Bug Fixes

* support GenAgent 0.3.0 ([#24](https://github.com/genagent/gen_agent_claude/issues/24)) ([228e03e](https://github.com/genagent/gen_agent_claude/commit/228e03ebfefdd8cdbee3608c2d40cff1b1b3eeec))

## [0.1.1](https://github.com/genagent/gen_agent_claude/compare/v0.1.0...v0.1.1) (2026-09-30)


### Bug Fixes

* refresh Claude backend stream translation ([#18](https://github.com/genagent/gen_agent_claude/issues/18)) ([1300db2](https://github.com/genagent/gen_agent_claude/commit/1300db2c1a3dd23e5e25d7b1a886f9af3fcb07b1))

## [0.1.0](https://github.com/genagent/gen_agent_claude/releases/tag/v0.1.0) (2026-04-11)


### Features

* initial release ([1470189](https://github.com/genagent/gen_agent_claude/commit/1470189ad4c86282123c2c0cefa485ee5501a629))
