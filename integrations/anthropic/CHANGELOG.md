# Changelog

## Unreleased

* **deps:** admit GenAgent core 0.10.x while retaining existing supported core ranges.

## [0.8.2](https://github.com/genagent/gen_agent/compare/gen_agent_anthropic-v0.8.1...gen_agent_anthropic-v0.8.2) (2026-12-20)


### Bug Fixes

* **adapters:** admit core 0.16 ([9af4703](https://github.com/genagent/gen_agent/commit/9af4703f1c899f9632b3be235e8cb856c01a97c0))

## [0.8.1](https://github.com/genagent/gen_agent/compare/gen_agent_anthropic-v0.8.0...gen_agent_anthropic-v0.8.1) (2026-12-13)


### Bug Fixes

* **adapters:** admit core 0.15 ([a879d77](https://github.com/genagent/gen_agent/commit/a879d7735567ae71a4ec91e1a30f7ade38ed2665))

## [0.8.0](https://github.com/genagent/gen_agent/compare/gen_agent_anthropic-v0.7.0...gen_agent_anthropic-v0.8.0) (2026-12-09)


### Features

* **anthropic:** mark credential-carrying options as secret ([a03929b](https://github.com/genagent/gen_agent/commit/a03929b6c7144c9a99af919726b01a28304530a5)), closes [#599](https://github.com/genagent/gen_agent/issues/599)


### Bug Fixes

* **adapters:** admit core 0.14 ([#610](https://github.com/genagent/gen_agent/issues/610)) ([0eb34c6](https://github.com/genagent/gen_agent/commit/0eb34c6c8fbab30b8bbcb96e6f9d20d662d6fa49))

## [0.7.0](https://github.com/genagent/gen_agent/compare/gen_agent_anthropic-v0.6.0...gen_agent_anthropic-v0.7.0) (2026-12-09)


### ⚠ BREAKING CHANGES

* **anthropic:** input_tokens includes cache reads and writes, and cache subsets use normalized keys.

### Features

* **anthropic:** describe backend options with options_schema/0 ([0c3e44b](https://github.com/genagent/gen_agent/commit/0c3e44b30707125947606ea1554b3c9ee214852d)), closes [#582](https://github.com/genagent/gen_agent/issues/582)
* **anthropic:** normalize cache usage counters ([c34539d](https://github.com/genagent/gen_agent/commit/c34539d78acca0bf9629c08393dccfba06ecc39e)), closes [#583](https://github.com/genagent/gen_agent/issues/583)
* **anthropic:** share option checks through check_options/1 ([1d3c6c2](https://github.com/genagent/gen_agent/commit/1d3c6c282f8a84023177171442fa150330adc92b)), closes [#582](https://github.com/genagent/gen_agent/issues/582)


### Bug Fixes

* **adapters:** admit core 0.12 ([#570](https://github.com/genagent/gen_agent/issues/570)) ([46845ea](https://github.com/genagent/gen_agent/commit/46845eaee74930d8adcaa284b90d4fe6ae83e5e5))
* **adapters:** admit core 0.13 ([b8feac1](https://github.com/genagent/gen_agent/commit/b8feac10d9b1d57338047000dbfba1f487c67148))

## [0.6.0](https://github.com/genagent/gen_agent/compare/gen_agent_anthropic-v0.5.3...gen_agent_anthropic-v0.6.0) (2026-10-28)


### Features

* **anthropic:** report per-turn context tokens in usage ([7ffb2a2](https://github.com/genagent/gen_agent/commit/7ffb2a25a8d126a9f339b89c8ab8e986fd9921ad))

## [0.5.3](https://github.com/genagent/gen_agent/compare/gen_agent_anthropic-v0.5.2...gen_agent_anthropic-v0.5.3) (2026-10-26)


### Bug Fixes

* **anthropic:** admit core 0.11 ([b38f43f](https://github.com/genagent/gen_agent/commit/b38f43f0d077999f4de9677d5bda1a6f5320675c))

## [0.5.2](https://github.com/genagent/gen_agent/compare/gen_agent_anthropic-v0.5.1...gen_agent_anthropic-v0.5.2) (2026-10-24)


### Bug Fixes

* **adapters:** admit core 0.10.0 ([e4ec64b](https://github.com/genagent/gen_agent/commit/e4ec64b9ae09f8b4ab776b16df36a55c1265a233))

## [0.5.1](https://github.com/genagent/gen_agent/compare/gen_agent_anthropic-v0.5.0...gen_agent_anthropic-v0.5.1) (2026-10-23)


### Bug Fixes

* **deps:** admit core 0.9 in published adapters ([#502](https://github.com/genagent/gen_agent/issues/502)) ([df18e37](https://github.com/genagent/gen_agent/commit/df18e3727a99b91e7d4c2f016a4371da3df2a3ce))

## [0.5.0](https://github.com/genagent/gen_agent/compare/gen_agent_anthropic-v0.4.2...gen_agent_anthropic-v0.5.0) (2026-10-14)


### Features

* **backends:** bound and reset HTTP conversation context ([#430](https://github.com/genagent/gen_agent/issues/430)) ([37b52d0](https://github.com/genagent/gen_agent/commit/37b52d0e8f570824bbb808aa852319d21844647f))
* **backends:** normalize provider failures with retry metadata ([#432](https://github.com/genagent/gen_agent/issues/432)) ([97c410e](https://github.com/genagent/gen_agent/commit/97c410e498714c5485c5c8df711aa8fd4ff5356b))
* **backends:** report cache usage and opt in Anthropic caching ([#428](https://github.com/genagent/gen_agent/issues/428)) ([7c46c6f](https://github.com/genagent/gen_agent/commit/7c46c6fe336d18c7d7bbe1370afb9c8fc83f830e))
* **http backends:** configure endpoint, headers, and request fields ([#440](https://github.com/genagent/gen_agent/issues/440)) ([40ee8ef](https://github.com/genagent/gen_agent/commit/40ee8ef806f5dc900bd87322048583b7fe957f24))
* **http backends:** expose per-session Finch pool options ([#442](https://github.com/genagent/gen_agent/issues/442)) ([82b5e8b](https://github.com/genagent/gen_agent/commit/82b5e8bfadb3e199abbcfcad511436deac6dde67))


### Bug Fixes

* **deps:** admit core 0.8 through compatible consumers ([#492](https://github.com/genagent/gen_agent/issues/492)) ([4689326](https://github.com/genagent/gen_agent/commit/46893267206aede98b0a9b55e2a928259b28a91f))

## [0.4.2](https://github.com/genagent/gen_agent/compare/gen_agent_anthropic-v0.4.1...gen_agent_anthropic-v0.4.2) (2026-10-06)


### Bug Fixes

* **deps:** test HTTP adapters with published core 0.7 ([#406](https://github.com/genagent/gen_agent/issues/406)) ([ce57268](https://github.com/genagent/gen_agent/commit/ce57268f57d6893b10d5bdf501e022953a85a8d6))

## [0.4.1](https://github.com/genagent/gen_agent/compare/gen_agent_anthropic-v0.4.0...gen_agent_anthropic-v0.4.1) (2026-10-03)


### Bug Fixes

* **backends:** validate options and align shared names ([#389](https://github.com/genagent/gen_agent/issues/389)) ([68abf7c](https://github.com/genagent/gen_agent/commit/68abf7cde4ca185980ac3f8375d94390f98bf3d4))

## [0.4.0](https://github.com/genagent/gen_agent/compare/gen_agent_anthropic-v0.3.0...gen_agent_anthropic-v0.4.0) (2026-10-03)


### Features

* **examples:** primitive examples 04 to 06, an examples index, and HTTP testing recipes ([#317](https://github.com/genagent/gen_agent/issues/317)) ([6eb6691](https://github.com/genagent/gen_agent/commit/6eb6691129eea348d49de7c7abe29dcb76255426))


### Bug Fixes

* **anthropic:** reject incomplete and refused stops ([#381](https://github.com/genagent/gen_agent/issues/381)) ([b26cec6](https://github.com/genagent/gen_agent/commit/b26cec69ec774374421acd37aeb7329889858600))
* **backends:** reject HTTP redirects from provider endpoints ([#378](https://github.com/genagent/gen_agent/issues/378)) ([49f719c](https://github.com/genagent/gen_agent/commit/49f719cd2ed15367cc7a94a9a7d7b28169e2e57f))

## [0.3.0](https://github.com/genagent/gen_agent/compare/gen_agent_anthropic-v0.2.5...gen_agent_anthropic-v0.3.0) (2026-10-02)


### Features

* **core:** checkpoint CLI sessions during active turns ([52f2919](https://github.com/genagent/gen_agent/commit/52f2919f2e677a14b428b05f1ad6dd1628741cd0))


### Bug Fixes

* **anthropic:** skip whitespace-only assistant history ([b3e1cb2](https://github.com/genagent/gen_agent/commit/b3e1cb296a85e961b0da4edc56f4c11938bc7df6))
* **backends:** fail to start HTTP backends without credentials ([3a10e03](https://github.com/genagent/gen_agent/commit/3a10e034176e49a1c138fde95c2d64bcfb9244ad))

## [0.2.5](https://github.com/genagent/gen_agent/compare/gen_agent_anthropic-v0.2.4...gen_agent_anthropic-v0.2.5) (2026-10-02)


### Bug Fixes

* redact sensitive agent state from diagnostics ([#280](https://github.com/genagent/gen_agent/issues/280)) ([3038766](https://github.com/genagent/gen_agent/commit/3038766b00c1854a2db31ca74bba5a48da13c9ad))

## [0.2.4](https://github.com/genagent/gen_agent/compare/gen_agent_anthropic-v0.2.3...gen_agent_anthropic-v0.2.4) (2026-10-01)


### Bug Fixes

* accept gen_agent 0.5 in component packages ([#167](https://github.com/genagent/gen_agent/issues/167)) ([43272dd](https://github.com/genagent/gen_agent/commit/43272dd2a699927d8d1bdc42390e795f853b6c84))
* **anthropic:** discard unanswered turns after empty responses ([#153](https://github.com/genagent/gen_agent/issues/153)) ([990ac79](https://github.com/genagent/gen_agent/commit/990ac79acb1b13dfba07fba3542a9f2817e7edbb))

## [0.2.3](https://github.com/genagent/gen_agent/compare/gen_agent_anthropic-v0.2.2...gen_agent_anthropic-v0.2.3) (2026-10-01)


### Bug Fixes

* allow adapters to use gen_agent 0.4 ([#81](https://github.com/genagent/gen_agent/issues/81)) ([b78fada](https://github.com/genagent/gen_agent/commit/b78fadacf1221c8270239470637d8d88802f6a8d))

## [0.2.2](https://github.com/genagent/gen_agent/compare/gen_agent_anthropic-v0.2.1...gen_agent_anthropic-v0.2.2) (2026-10-01)


### Bug Fixes

* repoint adapter source links after consolidation ([#55](https://github.com/genagent/gen_agent/issues/55)) ([6b81a75](https://github.com/genagent/gen_agent/commit/6b81a75beb4d9517c13d56a16b23176d86a60c67))

## [0.2.1](https://github.com/genagent/gen_agent_anthropic/compare/v0.2.0...v0.2.1) (2026-10-01)


### Bug Fixes

* support GenAgent 0.3.0 ([#16](https://github.com/genagent/gen_agent_anthropic/issues/16)) ([880e02d](https://github.com/genagent/gen_agent_anthropic/commit/880e02dc884a800b3274d015f3a9d4534ca9e075))

## [0.2.0](https://github.com/genagent/gen_agent_anthropic/compare/v0.1.0...v0.2.0) (2026-04-18)


### Features

* accept :receive_timeout and :connect_timeout backend opts ([#3](https://github.com/genagent/gen_agent_anthropic/issues/3)) ([2d7225c](https://github.com/genagent/gen_agent_anthropic/commit/2d7225ce6f9177da4085e86eb0c0979b9125006f))

## [0.1.0](https://github.com/genagent/gen_agent_anthropic/releases/tag/v0.1.0) (2026-04-11)


### Features

* initial release ([c7f5e2f](https://github.com/genagent/gen_agent_anthropic/commit/c7f5e2f772366700d593fef2df80f96ddffef1cd))
