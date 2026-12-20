# Changelog

## Unreleased

### Fixed

- Pipeline validates its non-empty proper stage list, tuple specs, binary names,
  module atoms, keyword options and duplicate identities before starting children.
  Invalid stage configuration now raises a bounded `ArgumentError` during
  initialization instead of failing through tuple matching or later dispatch.

- Ensemble-issued tokens now use cryptographically strong opaque identifiers
  with the `tok-` prefix. Tokens remain strings; repeatable `await/3`, destructive
  `poll/2`, inbox draining and result retention are unchanged. The API assumes
  a trusted host; random identifiers do not provide authorization.

- Forward operations now send through `GenAgent.Client.notify/2` to the owned
  PID captured during validation, preventing delivery to a replacement registered
  under the same member key. A dead captured target reports bounded `:not_alive`;
  later death remains best effort. Dispatch uses the same captured-PID helper
  while preserving asynchronous admission and exact-ref cancellation.

- Runtime mutating strategy callback raises, throws, exits and malformed results
  now halt through normal reply ownership while keeping the session readable.
  Reasons are redacted. Session halt telemetry distinguishes deliberate halts,
  callback failures and invalid results; callback error logs expose only the
  callback atom and kind/category. Proper operation-list validation runs before installing
  strategy state or applying any prefix. Completed results retain existing limits;
  internal framework failures remain fatal.

### Runtime lifecycle continuations

Runtime strategy-generated child start/shutdown supervisor waits now use lifecycle
workers. Reads, await timers, admission, result evidence and unrelated cancellation
controls remain responsive. Batch order is preserved; independent callback batches
may interleave, with lifecycle work sharing one ordered lane. Rejection fallback
waits for nested callback operations and respects installed cancellation.
Only the member currently being started or stopped is reserved; custom strategies
must sequence dependencies on members named later in an unexecuted batch tail.

Strategy callbacks, custom child-spec construction and telemetry handlers remain
synchronous. Initialization and graceful shutdown still wait for owned children.
Cancellation confirmation covers captured request ownership, not strategy cleanup
completion or remote provider settlement.

Runtime `tell` and `notify` returns, and a subsequent `status`, may observe a
pending lifecycle operation. Completions from a member being stopped may still
reach the strategy before retirement. When cancellation has no in-flight refs,
its reply can wait for the `handle_cancel` cleanup batch to finish or the
five-second cancellation deadline, even though confirmation only describes
captured request ownership. Cleanup can continue after that deadline.

### Cancellation control deadline

Exact-PID cancellation and interruption attempts now share one five-second
absolute deadline for the token, rather than restarting the timeout for each
control and reference. No new control is sent after expiry; unresolved refs
retain their capacity leases. Controls now run in monitored workers after all target refs are fenced and
`handle_cancel/2` removes the token from strategy bookkeeping. Replies are
deferred; duplicate cancellation returns `{:error, :cancelling}` and caller
death does not abandon the operation. Reads, results, admissions and other
cancellations remain available while controls wait. Terminal evidence settles
ownership during the attempt; worker failure or expiry retains only unresolved
refs. Strategy callbacks remain synchronous and outside this budget.

Strategy replies and token-scoped dispatches cannot reopen a cancelling token.
Captured-PID death confirms settlement without touching replacement members;
completion after fencing settles ownership without relaying results or events.
Halt during controls returns `{:error, {:halted, reason}}`.

### Cancellation capacity ownership

Unconfirmed cancellation still closes the logical token with `:cancelled`, but
retains its original admission count/byte charge until all unresolved captured
requests have terminal completion, admission rejection, or captured-PID death
evidence. Admission alone and consuming/evicting the cancelled result do not
release capacity. Status reports the retained token/ref counts under admission.
No prompt or response is stored in these ownership records; status formatting
redacts the records. Evidence retirement emits no duplicate terminal telemetry.

A control timeout is
uncertainty, not proof that provider work stopped. Child death likewise does
not prove remote provider settlement. These leases bound admitted token
replacement, not custom-strategy fanout or total physical/provider work.

### Core compatibility

Ensemble requires GenAgent core `>= 0.10.0 and < 0.11.0` (`~> 0.10.0`).
Forward operations use `GenAgent.Client.notify/2`, introduced in core 0.10.0;
earlier cores cannot supply that function and are incompatible with this code.
The older synchronous child-admission implementation admitted core 0.7, 0.8,
and 0.9.

### Strategy migration: asynchronous child admission

For external strategy authors: synchronous ownership-guard rejection of a
scoped dispatch still ends its operation batch. Child admission rejection is
asynchronous; later operations in the batch, including sibling starts and
dispatches, may already have run before `handle_dispatch_rejected/4` is called.
Strategies must tolerate and clean up that work; rejection does not roll it
back. Unscoped rejection is logged without calling that token-scoped callback.
Submission reserves a per-token ordinal even when the child rejects it; the
`:dispatch, :rejected` event carries that ordinal and ref. Guard-time rejection
has neither. Accepted dispatch ordinals can therefore have gaps.

## [0.8.5](https://github.com/genagent/gen_agent/compare/gen_agent_ensemble-v0.8.4...gen_agent_ensemble-v0.8.5) (2026-12-20)


### Bug Fixes

* **adapters:** admit core 0.16 ([9af4703](https://github.com/genagent/gen_agent/commit/9af4703f1c899f9632b3be235e8cb856c01a97c0))

## [0.8.4](https://github.com/genagent/gen_agent/compare/gen_agent_ensemble-v0.8.3...gen_agent_ensemble-v0.8.4) (2026-12-13)


### Bug Fixes

* **adapters:** admit core 0.15 ([a879d77](https://github.com/genagent/gen_agent/commit/a879d7735567ae71a4ec91e1a30f7ade38ed2665))
* **codex:** classify the resume prefix before draining inherited stderr ([47ef9fe](https://github.com/genagent/gen_agent/commit/47ef9fe578f3d009029d2988c7126032478d076d))

## [0.8.3](https://github.com/genagent/gen_agent/compare/gen_agent_ensemble-v0.8.2...gen_agent_ensemble-v0.8.3) (2026-12-09)


### Bug Fixes

* **adapters:** admit core 0.14 ([#610](https://github.com/genagent/gen_agent/issues/610)) ([0eb34c6](https://github.com/genagent/gen_agent/commit/0eb34c6c8fbab30b8bbcb96e6f9d20d662d6fa49))

## [0.8.2](https://github.com/genagent/gen_agent/compare/gen_agent_ensemble-v0.8.1...gen_agent_ensemble-v0.8.2) (2026-12-09)


### Bug Fixes

* **adapters:** admit core 0.13 ([b8feac1](https://github.com/genagent/gen_agent/commit/b8feac10d9b1d57338047000dbfba1f487c67148))

## [0.8.1](https://github.com/genagent/gen_agent/compare/gen_agent_ensemble-v0.8.0...gen_agent_ensemble-v0.8.1) (2026-11-01)


### Bug Fixes

* **adapters:** admit core 0.12 ([#570](https://github.com/genagent/gen_agent/issues/570)) ([46845ea](https://github.com/genagent/gen_agent/commit/46845eaee74930d8adcaa284b90d4fe6ae83e5e5))

## [0.8.0](https://github.com/genagent/gen_agent/compare/gen_agent_ensemble-v0.7.5...gen_agent_ensemble-v0.8.0) (2026-10-26)


### Features

* **ensemble:** add opt-in per-run member sessions ([6fe8e75](https://github.com/genagent/gen_agent/commit/6fe8e752deb468cec4ab6685e91ca37cc5590a64))


### Bug Fixes

* **ensemble:** admit core 0.11 ([f6601b9](https://github.com/genagent/gen_agent/commit/f6601b9ae2f56d7ef765853120cba4edbb649f0e))
* **ensemble:** validate Pipeline stages before startup ([#535](https://github.com/genagent/gen_agent/issues/535)) ([4d7c0cd](https://github.com/genagent/gen_agent/commit/4d7c0cd4835a9e45071f132756fb3a1139289b59))

## [0.7.5](https://github.com/genagent/gen_agent/compare/gen_agent_ensemble-v0.7.4...gen_agent_ensemble-v0.7.5) (2026-10-25)


### Bug Fixes

* **ensemble:** use opaque result tokens ([9f5af71](https://github.com/genagent/gen_agent/commit/9f5af710eea518b0e9ee719bc3fefc378869325a))

## [0.7.4](https://github.com/genagent/gen_agent/compare/gen_agent_ensemble-v0.7.3...gen_agent_ensemble-v0.7.4) (2026-10-24)


### Bug Fixes

* **ensemble:** contain runtime strategy callback failures ([#521](https://github.com/genagent/gen_agent/issues/521)) ([0839cfe](https://github.com/genagent/gen_agent/commit/0839cfe55aa2d772669ab9a8a2edc68b1dc35108))
* **ensemble:** keep cancellation responsive during child controls ([#518](https://github.com/genagent/gen_agent/issues/518)) ([4429296](https://github.com/genagent/gen_agent/commit/44292966d87d3edc2e09a53bbcac2ee76cd67b47))
* **ensemble:** keep lifecycle waits off the server ([#519](https://github.com/genagent/gen_agent/issues/519)) ([29fdd57](https://github.com/genagent/gen_agent/commit/29fdd57cd78f336ceb0194085f60778e8c12f14b))
* **ensemble:** pin forwarded events to owned PID ([657b724](https://github.com/genagent/gen_agent/commit/657b724896d3aedfadfad7ece05e6c96e4295172))

## [0.7.3](https://github.com/genagent/gen_agent/compare/gen_agent_ensemble-v0.7.2...gen_agent_ensemble-v0.7.3) (2026-10-24)


### Bug Fixes

* **ensemble:** retain capacity after uncertain cancellation ([#516](https://github.com/genagent/gen_agent/issues/516)) ([e931e11](https://github.com/genagent/gen_agent/commit/e931e11b090ff4113c6b66dc265bec3beb40fb80))

## [0.7.2](https://github.com/genagent/gen_agent/compare/gen_agent_ensemble-v0.7.1...gen_agent_ensemble-v0.7.2) (2026-10-24)


### Bug Fixes

* **ensemble:** keep dispatch responsive during slow child admission ([#500](https://github.com/genagent/gen_agent/issues/500)) ([8adcdd3](https://github.com/genagent/gen_agent/commit/8adcdd388e7591ec44c275253e6cb47b8d8e51af))

## [0.7.1](https://github.com/genagent/gen_agent/compare/gen_agent_ensemble-v0.7.0...gen_agent_ensemble-v0.7.1) (2026-10-23)


### Bug Fixes

* **deps:** admit core 0.9 in published adapters ([#502](https://github.com/genagent/gen_agent/issues/502)) ([df18e37](https://github.com/genagent/gen_agent/commit/df18e3727a99b91e7d4c2f016a4371da3df2a3ce))
* **ensemble:** keep status reads from crashing sessions ([#496](https://github.com/genagent/gen_agent/issues/496)) ([224ee89](https://github.com/genagent/gen_agent/commit/224ee8980e7534cad95319f93e5cff041bf84f61))

## [0.7.0](https://github.com/genagent/gen_agent/compare/gen_agent_ensemble-v0.6.1...gen_agent_ensemble-v0.7.0) (2026-10-14)


### ⚠ BREAKING CHANGES

* **ensemble:** Member Registry keys are tagged tuples. Use GenAgentEnsemble.member_name/2 or status.member_names instead of handwritten session/member strings.

### Features

* **core:** publish scripted mock backend ([#416](https://github.com/genagent/gen_agent/issues/416)) ([bcb801f](https://github.com/genagent/gen_agent/commit/bcb801ff9d929121c2c425c7d930770037b56607))
* **ensemble:** forward token-correlated child stream events ([#342](https://github.com/genagent/gen_agent/issues/342)) ([5562407](https://github.com/genagent/gen_agent/commit/556240769113d78b92a10383ecfeb8a06bcd40b4))
* **ensemble:** retain Pipeline stage results ([#361](https://github.com/genagent/gen_agent/issues/361)) ([c83f678](https://github.com/genagent/gen_agent/commit/c83f678e1b9c9becab9c4cc4f8a1c06d32642dcd))


### Bug Fixes

* **core:** attribute startup failures to the right component ([#366](https://github.com/genagent/gen_agent/issues/366)) ([1ffbe5c](https://github.com/genagent/gen_agent/commit/1ffbe5ce12b1793bd2d75f2ded1e051db877e95f))
* **core:** return not_found for missing agent calls ([#379](https://github.com/genagent/gen_agent/issues/379)) ([c78c718](https://github.com/genagent/gen_agent/commit/c78c718385f23eddce8d23c3fa903160af074ca9))
* **deps:** admit core 0.8 through compatible consumers ([#492](https://github.com/genagent/gen_agent/issues/492)) ([4689326](https://github.com/genagent/gen_agent/commit/46893267206aede98b0a9b55e2a928259b28a91f))
* **deps:** test HTTP adapters with published core 0.7 ([#406](https://github.com/genagent/gen_agent/issues/406)) ([ce57268](https://github.com/genagent/gen_agent/commit/ce57268f57d6893b10d5bdf501e022953a85a8d6))
* **ensemble:** bound outstanding prompt admission ([#487](https://github.com/genagent/gen_agent/issues/487)) ([84745d8](https://github.com/genagent/gen_agent/commit/84745d8918eff2c62ef7570178cef1c7eb4806ce))
* **ensemble:** bound retained tell results ([#484](https://github.com/genagent/gen_agent/issues/484)) ([d009810](https://github.com/genagent/gen_agent/commit/d00981066e2890f052c0c22bec0814e8cbb7bdc1))
* **ensemble:** clarify custom callback request boundaries ([#491](https://github.com/genagent/gen_agent/issues/491)) ([5c2dc82](https://github.com/genagent/gen_agent/commit/5c2dc82afa73ca73c2978a019fe402598e8cf750))
* **ensemble:** close tokens without optional failure callbacks ([#457](https://github.com/genagent/gen_agent/issues/457)) ([2627459](https://github.com/genagent/gen_agent/commit/262745984d7e774ac04333592e21f45d3bce9521))
* **ensemble:** configure and document ask timeouts ([#485](https://github.com/genagent/gen_agent/issues/485)) ([75ab38e](https://github.com/genagent/gen_agent/commit/75ab38e099e0bd987b4385dd7e4f7bff4136d373))
* **ensemble:** contain built-in user function failures ([#460](https://github.com/genagent/gen_agent/issues/460)) ([1f82da7](https://github.com/genagent/gen_agent/commit/1f82da7766b3f846da8b69aa9521bdbd1fab2e75))
* **ensemble:** contain malformed operations and child start specs ([#486](https://github.com/genagent/gen_agent/issues/486)) ([f060f12](https://github.com/genagent/gen_agent/commit/f060f1244c4b47c43af62bbb120705ef3f57c190))
* **ensemble:** correct production config and package metadata ([#475](https://github.com/genagent/gen_agent/issues/475)) ([4186000](https://github.com/genagent/gen_agent/commit/41860000a96e5315db36cf7fcee08a1fb9edbb91))
* **ensemble:** expose caller-supervised child specifications ([#483](https://github.com/genagent/gen_agent/issues/483)) ([b139f51](https://github.com/genagent/gen_agent/commit/b139f510f57add50d72a6518cd4a2835292ea8f4))
* **ensemble:** expose typed Consensus decisions ([#477](https://github.com/genagent/gen_agent/issues/477)) ([b07d2bd](https://github.com/genagent/gen_agent/commit/b07d2bd89eaddbddec80b712995b793955ac5e29))
* **ensemble:** finish owned tree shutdown before session exit ([#456](https://github.com/genagent/gen_agent/issues/456)) ([a26f279](https://github.com/genagent/gen_agent/commit/a26f279b52064107e64efe9637692068d94a907e))
* **ensemble:** keep configured sessions stopped after normal exits ([#459](https://github.com/genagent/gen_agent/issues/459)) ([90a02ff](https://github.com/genagent/gen_agent/commit/90a02ff0236e058cf72e0faf422a1a2052801d13))
* **ensemble:** link owner before session initialization ([#444](https://github.com/genagent/gen_agent/issues/444)) ([d28e57b](https://github.com/genagent/gen_agent/commit/d28e57be27a84a054cca6e698ebeac34afbc29f5))
* **ensemble:** namespace member registrations ([#489](https://github.com/genagent/gen_agent/issues/489)) ([bbce49b](https://github.com/genagent/gen_agent/commit/bbce49bcecc3e7108e44a99d707689ff56f154e5))
* **ensemble:** preserve completed Supervisor workers and reply before cleanup ([#458](https://github.com/genagent/gen_agent/issues/458)) ([d56ff98](https://github.com/genagent/gen_agent/commit/d56ff9812f3190b161b14e1ea85bee7a1f3c9a45))
* **ensemble:** reject invalid Supervisor worker options during startup ([#474](https://github.com/genagent/gen_agent/issues/474)) ([88b0398](https://github.com/genagent/gen_agent/commit/88b03982ea85d3e3a27eb421ac4415773f53628e))
* **ensemble:** retain partial outputs in optional failure replies ([#468](https://github.com/genagent/gen_agent/issues/468)) ([f703261](https://github.com/genagent/gen_agent/commit/f70326192808b9128039001c73d734a121119d89))
* **ensemble:** retain results after strategy halt ([#488](https://github.com/genagent/gen_agent/issues/488)) ([c818877](https://github.com/genagent/gen_agent/commit/c81887785d3dc9e3b99fa197cce16f857f1186da))
* **ensemble:** validate strategy startup options ([#455](https://github.com/genagent/gen_agent/issues/455)) ([f852c0e](https://github.com/genagent/gen_agent/commit/f852c0ec522a6c52af7563a4aa2b83b296dbb99e))

## [0.6.1](https://github.com/genagent/gen_agent/compare/gen_agent_ensemble-v0.6.0...gen_agent_ensemble-v0.6.1) (2026-10-02)


### Bug Fixes

* **ensemble:** bound Supervisor fan-out ([#358](https://github.com/genagent/gen_agent/issues/358)) ([cd32dbc](https://github.com/genagent/gen_agent/commit/cd32dbc5bf3b7bc42f0b25534813358227898906))
* **ensemble:** keep original topic in debate turns ([#364](https://github.com/genagent/gen_agent/issues/364)) ([4d84f1c](https://github.com/genagent/gen_agent/commit/4d84f1c5da42dc0ff0be34e116f03f02797dc7fd))
* **ensemble:** require unique consensus and tolerate reachable errors ([#365](https://github.com/genagent/gen_agent/issues/365)) ([c5b689a](https://github.com/genagent/gen_agent/commit/c5b689a8219ae3eb827042e90bf48af564528cbb))

## [0.6.0](https://github.com/genagent/gen_agent/compare/gen_agent_ensemble-v0.5.0...gen_agent_ensemble-v0.6.0) (2026-10-02)


### Features

* **ensemble:** cancel tokens without stopping the session ([#339](https://github.com/genagent/gen_agent/issues/339)) ([e5cf390](https://github.com/genagent/gen_agent/commit/e5cf39039c246c10ae8b550c31f96cbd8c90fa68))
* **ensemble:** notify token completion and await without polling ([#337](https://github.com/genagent/gen_agent/issues/337)) ([521f62d](https://github.com/genagent/gen_agent/commit/521f62d9ff619fcb01c20d35a8fc5bf2ec02563f))

## [0.5.0](https://github.com/genagent/gen_agent/compare/gen_agent_ensemble-v0.4.0...gen_agent_ensemble-v0.5.0) (2026-10-02)


### Features

* **ensemble:** include subtasks in Supervisor synthesis ([#323](https://github.com/genagent/gen_agent/issues/323)) ([47864f4](https://github.com/genagent/gen_agent/commit/47864f4bd3e6a9cea058f5ad89597673b5a2e061))


### Bug Fixes

* **deps:** allow core 0.7 in CLI adapters and Ensemble ([#327](https://github.com/genagent/gen_agent/issues/327)) ([f9d3a21](https://github.com/genagent/gen_agent/commit/f9d3a218b5e7beb82217f829c4b267c2f7504829))

## [0.4.0](https://github.com/genagent/gen_agent/compare/gen_agent_ensemble-v0.3.0...gen_agent_ensemble-v0.4.0) (2026-10-02)


### Features

* **ensemble:** aggregate usage across multi-agent strategies ([#319](https://github.com/genagent/gen_agent/issues/319)) ([89fa88b](https://github.com/genagent/gen_agent/commit/89fa88b6fa876caf844c14e949d81606fcd4c563))

## [0.3.0](https://github.com/genagent/gen_agent/compare/gen_agent_ensemble-v0.2.1...gen_agent_ensemble-v0.3.0) (2026-10-02)


### Features

* **core:** checkpoint CLI sessions during active turns ([52f2919](https://github.com/genagent/gen_agent/commit/52f2919f2e677a14b428b05f1ad6dd1628741cd0))


### Bug Fixes

* **ensemble:** complete dispatches when members halt ([#284](https://github.com/genagent/gen_agent/issues/284)) ([a6bac3d](https://github.com/genagent/gen_agent/commit/a6bac3d855bf188081d6693f9180ecc682f27336))
* **ensemble:** preserve Supervisor subtask output order ([#275](https://github.com/genagent/gen_agent/issues/275)) ([bd7d1f0](https://github.com/genagent/gen_agent/commit/bd7d1f0cd9802a91da308f59064472dfc5fbb3bc))
* **ensemble:** reject dispatch when sub-agent is unavailable ([#271](https://github.com/genagent/gen_agent/issues/271)) ([14dc36d](https://github.com/genagent/gen_agent/commit/14dc36dd8c5ffd3104162704d784c611777089f3))
* **ensemble:** require core 0.6 for completion-aware dispatch ([d5d0d39](https://github.com/genagent/gen_agent/commit/d5d0d3926698858625b4127cc4bd7d94ecbec6bc))
* **ensemble:** rotate Pool workers and replace dead workers ([#279](https://github.com/genagent/gen_agent/issues/279)) ([d317639](https://github.com/genagent/gen_agent/commit/d317639c654bd5826576a047853d34b692a4f12e))
* redact sensitive agent state from diagnostics ([#280](https://github.com/genagent/gen_agent/issues/280)) ([3038766](https://github.com/genagent/gen_agent/commit/3038766b00c1854a2db31ca74bba5a48da13c9ad))

## [0.2.1](https://github.com/genagent/gen_agent/compare/gen_agent_ensemble-v0.2.0...gen_agent_ensemble-v0.2.1) (2026-10-01)


### Bug Fixes

* accept gen_agent 0.5 in component packages ([#167](https://github.com/genagent/gen_agent/issues/167)) ([43272dd](https://github.com/genagent/gen_agent/commit/43272dd2a699927d8d1bdc42390e795f853b6c84))

## [0.2.0](https://github.com/genagent/gen_agent/compare/gen_agent_ensemble-v0.1.4...gen_agent_ensemble-v0.2.0) (2026-10-01)


### Features

* emit observational Ensemble lifecycle telemetry ([#86](https://github.com/genagent/gen_agent/issues/86)) ([cd78875](https://github.com/genagent/gen_agent/commit/cd7887542bcfeee2804c2840f2b66b8a8424386c))

## [0.1.4](https://github.com/genagent/gen_agent/compare/gen_agent_ensemble-v0.1.3...gen_agent_ensemble-v0.1.4) (2026-10-01)


### Bug Fixes

* **ensemble:** finish tokens when dispatch is rejected ([#65](https://github.com/genagent/gen_agent/issues/65)) ([b4d42a9](https://github.com/genagent/gen_agent/commit/b4d42a9d336d223e4856dd77b88da8b6477bd1f8))

## [0.1.3](https://github.com/genagent/gen_agent/compare/gen_agent_ensemble-v0.1.2...gen_agent_ensemble-v0.1.3) (2026-10-01)


### Bug Fixes

* **ensemble:** own agents for session lifetime ([#62](https://github.com/genagent/gen_agent/issues/62)) ([e574683](https://github.com/genagent/gen_agent/commit/e574683574f94d5b07219bbd6c10770bc3cf657e))

## [0.1.2](https://github.com/genagent/gen_agent/compare/gen_agent_ensemble-v0.1.1...gen_agent_ensemble-v0.1.2) (2026-10-01)


### Bug Fixes

* **ensemble:** publish GenAgent 0.3 compatibility ([#51](https://github.com/genagent/gen_agent/issues/51)) ([89b7a23](https://github.com/genagent/gen_agent/commit/89b7a233fad9ce658bb5493ccd3595d38d86dfdc))

## [0.1.1](https://github.com/genagent/gen_agent_ensemble/compare/v0.1.0...v0.1.1) (2026-10-01)


### Bug Fixes

* fail supervisor runs when a worker dies ([#20](https://github.com/genagent/gen_agent_ensemble/issues/20)) ([71171ae](https://github.com/genagent/gen_agent_ensemble/commit/71171ae2350f1ed2d667684028e116faed328a77))
* fence ensemble responses by run token ([#18](https://github.com/genagent/gen_agent_ensemble/issues/18)) ([43bf5ea](https://github.com/genagent/gen_agent_ensemble/commit/43bf5eae3185a7166f09d60726445e009cfa8e08))

## [0.1.0](https://github.com/genagent/gen_agent_ensemble/releases/tag/v0.1.0) (2026-04-18)


### ⚠ BREAKING CHANGES

* GenAgentEnsemble.ask/3 no longer accepts a bare integer timeout. Pass `timeout: ms` in opts instead.
* GenAgentEnsemble.chat/1 is removed.

### Features

* add Echo backend for zero-setup iex dogfooding ([9f76a2b](https://github.com/genagent/gen_agent_ensemble/commit/9f76a2bd48f51c901d40abb4a569f3f7eb0f9631))
* add GenAgentEnsemble.IEx module with REPL helpers ([f2c0727](https://github.com/genagent/gen_agent_ensemble/commit/f2c0727146b4fd9e0e185b197559bd9a76e1ccbc))
* ask/3 takes opts keyword list instead of integer timeout ([55ea3e4](https://github.com/genagent/gen_agent_ensemble/commit/55ea3e47f894a0520449dd757d67cc16ec7940bd))
* Consensus strategy for N-agent structured verdict voting ([e7ec318](https://github.com/genagent/gen_agent_ensemble/commit/e7ec31842ee847a90f24d0d6fa3a748848f7933b))
* Debate strategy for two-agent cross-argument ([6ee531f](https://github.com/genagent/gen_agent_ensemble/commit/6ee531fe1e4bf4c585afaa3fb2533291282421de))
* initial release ([8bbf88c](https://github.com/genagent/gen_agent_ensemble/commit/8bbf88c4d46c74af75baee827df729a1ac2b2613))
* line-oriented chat REPL over a running ensemble ([881b59f](https://github.com/genagent/gen_agent_ensemble/commit/881b59ffbd8de4c841d2d18ce56c0a89df74d0b3))
* Switchboard strategy for caller-routed named fleets ([e9db390](https://github.com/genagent/gen_agent_ensemble/commit/e9db39066d215ba418c95163bd873c7cf0b85e49))


### Bug Fixes

* namespace sub-agent names by session to prevent cross-ensemble collision ([913ba39](https://github.com/genagent/gen_agent_ensemble/commit/913ba39b45802c93906c905d6b1a482313d2583d))
* unwrap {:ok, map} in /status command output ([de1321d](https://github.com/genagent/gen_agent_ensemble/commit/de1321d5fe8397d8646a93825867047204864826))


### Miscellaneous Chores

* set up release-please workflow for hex publishing ([#7](https://github.com/genagent/gen_agent_ensemble/issues/7)) ([5dc455a](https://github.com/genagent/gen_agent_ensemble/commit/5dc455a06626ad18acba4b7ef3f5d00f866312fc)), closes [#3](https://github.com/genagent/gen_agent_ensemble/issues/3)


### Code Refactoring

* drop in-iex chat REPL, lean on native iex with .iex.exs ([77aa4a6](https://github.com/genagent/gen_agent_ensemble/commit/77aa4a6d73cb57a3f911e54fe54c674b74263c7e))
