# Changelog

## Unreleased

* Every turn that reports `thread.started` now begins with a nonterminal
  `:session` event carrying `session_id` (the thread id), so a host learns
  the id before the turn ends. `thread.started` was filtered before. The
  order of the other events is unchanged. Update consumers that match exact
  event lists, read `hd(response.events)` or assume the first event is
  `:text`. The event also counts against `:max_events_per_turn` and
  `:max_event_bytes_per_turn`, so a turn at a limit retains one fewer later
  event. A `thread.started` without a non-empty string `thread_id` is
  ignored.
* Upgrade to `codex_wrapper ~> 0.10.0`. Fresh and resumed turns pass `-`
  as the final CLI argument and deliver prompts through stdin. Update custom
  runners and CLI shims that read prompts from argv. The bundled runners
  need a writable temporary directory (`TMPDIR` when configured).
* Streaming reports `{:exit_status, n}` for nonzero exits and
  `{:signal, signal}` for Forcola signal termination. The latest
  protocol error takes precedence, and a protocol terminal ends the turn.
  Missing executables yield `{:exit_status, 127}` on Port and
  `{:spawn, :executable_not_found}` on Forcola. Invalid working
  directories yield `{:exit_status, 2}` on Port and `{:spawn, reason}` on
  Forcola. Port-open failures also return `{:spawn, reason}`.
  Prompt-file preparation failures return `{:stdin_file, reason}`.
* Release boot variables and release PATH entries are scrubbed by default.
  Use the per-agent `release_env: :inherit` option to keep them.
* Use `forcola ~> 0.12` for process-group cancellation. Coordinate this
  release with the Claude adapter upgrade so applications using both
  adapters with Forcola can resolve a shared version.

* **deps:** admit GenAgent core 0.10.x while retaining existing supported core ranges.

## [0.11.2](https://github.com/genagent/gen_agent/compare/gen_agent_codex-v0.11.1...gen_agent_codex-v0.11.2) (2026-12-13)


### Bug Fixes

* **adapters:** admit core 0.16 ([9af4703](https://github.com/genagent/gen_agent/commit/9af4703f1c899f9632b3be235e8cb856c01a97c0))

## [0.11.1](https://github.com/genagent/gen_agent/compare/gen_agent_codex-v0.11.0...gen_agent_codex-v0.11.1) (2026-12-13)


### Bug Fixes

* **adapters:** admit core 0.15 ([a879d77](https://github.com/genagent/gen_agent/commit/a879d7735567ae71a4ec91e1a30f7ade38ed2665))

## [0.11.0](https://github.com/genagent/gen_agent/compare/gen_agent_codex-v0.10.1...gen_agent_codex-v0.11.0) (2026-12-12)


### Features

* **codex:** opt-in duplex mode over CodexWrapper.DuplexSession ([9ae5183](https://github.com/genagent/gen_agent/commit/9ae5183121acd951919f19cc5cb9419a72586711))


### Bug Fixes

* **codex:** drop a turn-id guard that can never match ([49e5fc9](https://github.com/genagent/gen_agent/commit/49e5fc9ab3e52c5210bb3331768d2156f0ad33ce))
* **codex:** keep duplex settlement deadline across watchdogs ([1a20108](https://github.com/genagent/gen_agent/commit/1a201081d1ec1a6337286eeefa413c29f9150a87))
* **codex:** recover duplex sessions and align event translation ([a293dd3](https://github.com/genagent/gen_agent/commit/a293dd379caf649490bdedf0fbb7864b7874e21c))

## [0.10.1](https://github.com/genagent/gen_agent/compare/gen_agent_codex-v0.10.0...gen_agent_codex-v0.10.1) (2026-12-09)


### Bug Fixes

* **codex:** allow codex_wrapper through 0.12.x for history readers ([bb8becf](https://github.com/genagent/gen_agent/commit/bb8becffec2528b3e798a24de612364be29b4088))
* **codex:** classify the resume prefix before draining inherited stderr ([47ef9fe](https://github.com/genagent/gen_agent/commit/47ef9fe578f3d009029d2988c7126032478d076d))
* **codex:** preserve full resume stderr when head reads ahead ([1d5d909](https://github.com/genagent/gen_agent/commit/1d5d9090a631224d5e8aebfde1d3dba411fabc3f))

## [0.10.0](https://github.com/genagent/gen_agent/compare/gen_agent_codex-v0.9.0...gen_agent_codex-v0.10.0) (2026-12-09)


### Features

* **codex:** mark credential-carrying options as secret ([7a9b248](https://github.com/genagent/gen_agent/commit/7a9b24899574f478af8633adcd86df133092c82e)), closes [#599](https://github.com/genagent/gen_agent/issues/599)
* **codex:** report a missing resume session as session_not_found ([f909bd2](https://github.com/genagent/gen_agent/commit/f909bd26fa0e661ba7be8d161ddaec463ef4c8ec)), closes [#601](https://github.com/genagent/gen_agent/issues/601)


### Bug Fixes

* **adapters:** admit core 0.14 ([#610](https://github.com/genagent/gen_agent/issues/610)) ([0eb34c6](https://github.com/genagent/gen_agent/commit/0eb34c6c8fbab30b8bbcb96e6f9d20d662d6fa49))

## [0.9.0](https://github.com/genagent/gen_agent/compare/gen_agent_codex-v0.8.1...gen_agent_codex-v0.9.0) (2026-12-09)


### ⚠ BREAKING CHANGES

* **codex:** turns that report thread.started now begin with an extra, nonterminal :session event. Consumers that match exact event lists, read hd(response.events) or assume the first event carries text must skip it, and it counts toward event capture limits.
* **codex:** fresh and resumed prompts are sent on stdin with a trailing - in argv, so custom runners and CLI shims must read stdin. Release boot variables are scrubbed from the CLI environment by default. Forcola users need forcola ~> 0.12, so release alongside the Claude adapter upgrade. Launch failures and nonzero exits without a protocol error now surface as {:exit_status, n}, {:spawn, _} or {:stdin_file, _} errors.

### Features

* **codex:** describe backend options with options_schema/0 ([21fbe92](https://github.com/genagent/gen_agent/commit/21fbe92a57af2aceb5fb86fcf49901336a264a28)), closes [#582](https://github.com/genagent/gen_agent/issues/582)
* **codex:** emit :session with the thread id on thread.started ([e5df3fd](https://github.com/genagent/gen_agent/commit/e5df3fdf86b08a7feae875e11ad8e6041fc90cd3))
* **codex:** share option checks through check_options/1 ([f31b3fd](https://github.com/genagent/gen_agent/commit/f31b3fd4c727106bf9d80ad11d122c66bf9b89a6)), closes [#582](https://github.com/genagent/gen_agent/issues/582)
* **codex:** upgrade to codex_wrapper 0.10 ([6040d43](https://github.com/genagent/gen_agent/commit/6040d4355df6701ada7571cd3a993ae7fc6b9213))


### Bug Fixes

* **adapters:** admit core 0.13 ([b8feac1](https://github.com/genagent/gen_agent/commit/b8feac10d9b1d57338047000dbfba1f487c67148))

## [0.8.1](https://github.com/genagent/gen_agent/compare/gen_agent_codex-v0.8.0...gen_agent_codex-v0.8.1) (2026-11-01)


### Bug Fixes

* **adapters:** admit core 0.12 ([#570](https://github.com/genagent/gen_agent/issues/570)) ([46845ea](https://github.com/genagent/gen_agent/commit/46845eaee74930d8adcaa284b90d4fe6ae83e5e5))

## [0.8.0](https://github.com/genagent/gen_agent/compare/gen_agent_codex-v0.7.0...gen_agent_codex-v0.8.0) (2026-10-28)


### Features

* **codex:** report per-turn context tokens in usage ([dba49f1](https://github.com/genagent/gen_agent/commit/dba49f1e9d51c41894b391feede945fc8edffe38))

## [0.7.0](https://github.com/genagent/gen_agent/compare/gen_agent_codex-v0.6.2...gen_agent_codex-v0.7.0) (2026-10-26)


### Features

* **codex:** implement reset_session/1 ([f9b12b8](https://github.com/genagent/gen_agent/commit/f9b12b89c55661bccf7c5084d14291e0a8eacadc))


### Bug Fixes

* **codex:** admit codex_wrapper 0.8 and core 0.11 ([7e111c2](https://github.com/genagent/gen_agent/commit/7e111c20730067770bda554c6b67f6efcb5eda7b))

## [0.6.2](https://github.com/genagent/gen_agent/compare/gen_agent_codex-v0.6.1...gen_agent_codex-v0.6.2) (2026-10-24)


### Bug Fixes

* **adapters:** admit core 0.10.0 ([e4ec64b](https://github.com/genagent/gen_agent/commit/e4ec64b9ae09f8b4ab776b16df36a55c1265a233))

## [0.6.1](https://github.com/genagent/gen_agent/compare/gen_agent_codex-v0.6.0...gen_agent_codex-v0.6.1) (2026-10-23)


### Bug Fixes

* **deps:** admit core 0.9 in published adapters ([#502](https://github.com/genagent/gen_agent/issues/502)) ([df18e37](https://github.com/genagent/gen_agent/commit/df18e3727a99b91e7d4c2f016a4371da3df2a3ce))

## [0.6.0](https://github.com/genagent/gen_agent/compare/gen_agent_codex-v0.5.0...gen_agent_codex-v0.6.0) (2026-10-14)


### Features

* **backends:** expose CLI turn model in responses ([#422](https://github.com/genagent/gen_agent/issues/422)) ([22300ef](https://github.com/genagent/gen_agent/commit/22300ef2d1344bb99dee6c13a02314bc79bab073))
* **backends:** normalize provider failures with retry metadata ([#432](https://github.com/genagent/gen_agent/issues/432)) ([97c410e](https://github.com/genagent/gen_agent/commit/97c410e498714c5485c5c8df711aa8fd4ff5356b))


### Bug Fixes

* **deps:** admit core 0.8 through compatible consumers ([#492](https://github.com/genagent/gen_agent/issues/492)) ([4689326](https://github.com/genagent/gen_agent/commit/46893267206aede98b0a9b55e2a928259b28a91f))

## [0.5.0](https://github.com/genagent/gen_agent/compare/gen_agent_codex-v0.4.8...gen_agent_codex-v0.5.0) (2026-10-05)


### Features

* **codex:** optionally return only the final agent message ([#394](https://github.com/genagent/gen_agent/issues/394)) ([b251a13](https://github.com/genagent/gen_agent/commit/b251a1321242edea1c895f76e0a16d38c357dc53))


### Bug Fixes

* **backends:** align CLI adapter wrapper constraints ([#396](https://github.com/genagent/gen_agent/issues/396)) ([#397](https://github.com/genagent/gen_agent/issues/397)) ([ecbbec4](https://github.com/genagent/gen_agent/commit/ecbbec479745689685a78ec0aa1b7c2e8aaad4c2))

## [0.4.8](https://github.com/genagent/gen_agent/compare/gen_agent_codex-v0.4.7...gen_agent_codex-v0.4.8) (2026-10-03)


### Bug Fixes

* **backends:** validate options and align shared names ([#389](https://github.com/genagent/gen_agent/issues/389)) ([68abf7c](https://github.com/genagent/gen_agent/commit/68abf7cde4ca185980ac3f8375d94390f98bf3d4))

## [0.4.7](https://github.com/genagent/gen_agent/compare/gen_agent_codex-v0.4.6...gen_agent_codex-v0.4.7) (2026-10-03)


### Bug Fixes

* **codex:** require wrapper oversized-line errors ([#388](https://github.com/genagent/gen_agent/issues/388)) ([19561f7](https://github.com/genagent/gen_agent/commit/19561f7efdacce476ca4ec39d75b191f93a609b9))
* **codex:** translate current item types without duplicate payloads ([#386](https://github.com/genagent/gen_agent/issues/386)) ([c4baa01](https://github.com/genagent/gen_agent/commit/c4baa01ff07070b73b19055a62968025d60c4b46)), closes [#184](https://github.com/genagent/gen_agent/issues/184)

## [0.4.6](https://github.com/genagent/gen_agent/compare/gen_agent_codex-v0.4.5...gen_agent_codex-v0.4.6) (2026-10-03)


### Bug Fixes

* **codex:** report CLI stream timeouts to GenAgent ([#383](https://github.com/genagent/gen_agent/issues/383)) ([c0ca936](https://github.com/genagent/gen_agent/commit/c0ca936ab415ea562bc0851f08f50128aeabe0d6))
* **codex:** require buffered timeout drain fix ([#384](https://github.com/genagent/gen_agent/issues/384)) ([172b24c](https://github.com/genagent/gen_agent/commit/172b24c20aff847f5aaaabb4db085d3bc8c12741))
* **codex:** validate session sandbox and working directory ([#377](https://github.com/genagent/gen_agent/issues/377)) ([255ce70](https://github.com/genagent/gen_agent/commit/255ce7032ec6757f7f4fa5b56c27184c5e8a0465))

## [0.4.5](https://github.com/genagent/gen_agent/compare/gen_agent_codex-v0.4.4...gen_agent_codex-v0.4.5) (2026-10-02)


### Bug Fixes

* **codex:** report completed-turn usage deltas ([#371](https://github.com/genagent/gen_agent/issues/371)) ([9d89ff3](https://github.com/genagent/gen_agent/commit/9d89ff3569b4bee3d1056f968c8bc1246416b4fa))

## [0.4.4](https://github.com/genagent/gen_agent/compare/gen_agent_codex-v0.4.3...gen_agent_codex-v0.4.4) (2026-10-02)


### Bug Fixes

* **codex:** reject ephemeral and verbose session options ([#368](https://github.com/genagent/gen_agent/issues/368)) ([4935fc3](https://github.com/genagent/gen_agent/commit/4935fc3e3c0fb72f9025398d8748250c658e572a))

## [0.4.3](https://github.com/genagent/gen_agent/compare/gen_agent_codex-v0.4.2...gen_agent_codex-v0.4.3) (2026-10-02)


### Bug Fixes

* **codex:** require wrapper with Forcola 0.4 support ([#362](https://github.com/genagent/gen_agent/issues/362)) ([378ff10](https://github.com/genagent/gen_agent/commit/378ff10e5d931704b7df6c3f5fac40f2924cdcf0))

## [0.4.2](https://github.com/genagent/gen_agent/compare/gen_agent_codex-v0.4.1...gen_agent_codex-v0.4.2) (2026-10-02)


### Bug Fixes

* **deps:** allow core 0.7 in CLI adapters and Ensemble ([#327](https://github.com/genagent/gen_agent/issues/327)) ([f9d3a21](https://github.com/genagent/gen_agent/commit/f9d3a218b5e7beb82217f829c4b267c2f7504829))

## [0.4.1](https://github.com/genagent/gen_agent/compare/gen_agent_codex-v0.4.0...gen_agent_codex-v0.4.1) (2026-10-02)


### Bug Fixes

* **backends:** require compatible core for CLI adapters ([#308](https://github.com/genagent/gen_agent/issues/308)) ([286f578](https://github.com/genagent/gen_agent/commit/286f578461e75de6e32a43a277b2b5150a2b0e44))

## [0.4.0](https://github.com/genagent/gen_agent/compare/gen_agent_codex-v0.3.0...gen_agent_codex-v0.4.0) (2026-10-02)


### Features

* **core:** checkpoint CLI sessions during active turns ([52f2919](https://github.com/genagent/gen_agent/commit/52f2919f2e677a14b428b05f1ad6dd1628741cd0))

## [0.3.0](https://github.com/genagent/gen_agent/compare/gen_agent_codex-v0.2.5...gen_agent_codex-v0.3.0) (2026-10-02)


### Features

* **codex:** forward config isolation and profile options ([#277](https://github.com/genagent/gen_agent/issues/277)) ([bd75f86](https://github.com/genagent/gen_agent/commit/bd75f86d6c17a5233e75597fb0f212a01bedcf59))

## [0.2.5](https://github.com/genagent/gen_agent/compare/gen_agent_codex-v0.2.4...gen_agent_codex-v0.2.5) (2026-10-01)


### Bug Fixes

* accept gen_agent 0.5 in component packages ([#167](https://github.com/genagent/gen_agent/issues/167)) ([43272dd](https://github.com/genagent/gen_agent/commit/43272dd2a699927d8d1bdc42390e795f853b6c84))
* **codex:** distinguish unsupported options from resume limitations ([#162](https://github.com/genagent/gen_agent/issues/162)) ([6be8ef9](https://github.com/genagent/gen_agent/commit/6be8ef9f053069f9a4a71d158d877cb815eda627))
* **codex:** keep retry notifications nonterminal ([#155](https://github.com/genagent/gen_agent/issues/155)) ([0ad56d1](https://github.com/genagent/gen_agent/commit/0ad56d1f34acc9126e211264a204b9b3e7f29351))

## [0.2.4](https://github.com/genagent/gen_agent/compare/gen_agent_codex-v0.2.3...gen_agent_codex-v0.2.4) (2026-10-01)


### Bug Fixes

* allow adapters to use gen_agent 0.4 ([#81](https://github.com/genagent/gen_agent/issues/81)) ([b78fada](https://github.com/genagent/gen_agent/commit/b78fadacf1221c8270239470637d8d88802f6a8d))

## [0.2.3](https://github.com/genagent/gen_agent/compare/gen_agent_codex-v0.2.2...gen_agent_codex-v0.2.3) (2026-10-01)


### Bug Fixes

* preserve boundaries between Codex agent messages ([#74](https://github.com/genagent/gen_agent/issues/74)) ([e03b4f6](https://github.com/genagent/gen_agent/commit/e03b4f629787d91013a02854b4d875c40b8005fa))

## [0.2.2](https://github.com/genagent/gen_agent/compare/gen_agent_codex-v0.2.1...gen_agent_codex-v0.2.2) (2026-10-01)


### Bug Fixes

* repoint adapter source links after consolidation ([#55](https://github.com/genagent/gen_agent/issues/55)) ([6b81a75](https://github.com/genagent/gen_agent/commit/6b81a75beb4d9517c13d56a16b23176d86a60c67))

## [0.2.1](https://github.com/genagent/gen_agent_codex/compare/v0.2.0...v0.2.1) (2026-10-01)


### Bug Fixes

* support GenAgent 0.3.0 ([#21](https://github.com/genagent/gen_agent_codex/issues/21)) ([60ad407](https://github.com/genagent/gen_agent_codex/commit/60ad407847714c5bea3ecaad86ee4e180fecc004))

## [0.2.0](https://github.com/genagent/gen_agent_codex/compare/v0.1.2...v0.2.0) (2026-10-01)


### Features

* preserve output schema across Codex turns ([#19](https://github.com/genagent/gen_agent_codex/issues/19)) ([c84417d](https://github.com/genagent/gen_agent_codex/commit/c84417dc13bcfae2643fbdabd5412eab4539e26a))

## [0.1.2](https://github.com/genagent/gen_agent_codex/compare/v0.1.1...v0.1.2) (2026-09-30)


### Bug Fixes

* stream Codex turns and preserve resume options ([#13](https://github.com/genagent/gen_agent_codex/issues/13)) ([42a7553](https://github.com/genagent/gen_agent_codex/commit/42a75533d07f7b0682cad94b434d5013e7cc6bdb))

## [0.1.1](https://github.com/genagent/gen_agent_codex/compare/v0.1.0...v0.1.1) (2026-04-11)


### Bug Fixes

* update codex_wrapper_ex link to genagent org ([#2](https://github.com/genagent/gen_agent_codex/issues/2)) ([6c2da0d](https://github.com/genagent/gen_agent_codex/commit/6c2da0d0116ff575acf89abe359045470da82540))

## [0.1.0](https://github.com/genagent/gen_agent_codex/releases/tag/v0.1.0) (2026-04-11)


### Features

* initial release ([495faf9](https://github.com/genagent/gen_agent_codex/commit/495faf971607c6eb7200be15300f752b4b441a21))
