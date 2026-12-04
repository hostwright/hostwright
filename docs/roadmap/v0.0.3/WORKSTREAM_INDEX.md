# v0.0.3 Workstream Index

Generated from `issues.json`. See the [work plan](IMPLEMENTATION_PLAN.md#6-work-plan) for dependencies and acceptance criteria.

## Phase 0 — foundations (sprints 1–2)

| Work item | Issue | Title |
| --- | ---: | --- |
| `V3-01` | [#461](https://github.com/hostwright/hostwright/issues/461) | Cache SwiftPM build output in PR CI |
| `V3-02` | [#464](https://github.com/hostwright/hostwright/issues/464) | Measure and raise compile parallelism |
| `V3-03` | [#462](https://github.com/hostwright/hostwright/issues/462) | Cancel superseded CI runs |
| `V3-04` | [#463](https://github.com/hostwright/hostwright/issues/463) | Run Swift/C CodeQL on main, weekly, and PRs that change Swift/C build inputs |
| `V3-05` | [#490](https://github.com/hostwright/hostwright/issues/490) | Trusted release reuses same-SHA CI and runs only the uncovered shards |
| `V3-06` | [#491](https://github.com/hostwright/hostwright/issues/491) | Fail fast in runtime ingredient pipelines |
| `V3-07` | [#492](https://github.com/hostwright/hostwright/issues/492) | Generalize release gates and the release pipeline beyond v0.0.2 |
| `V3-08` | [#477](https://github.com/hostwright/hostwright/issues/477) | Measure coverage and time per suite; produce the removal list |
| `V3-09` | [#481](https://github.com/hostwright/hostwright/issues/481) | Remove prose-coupled and release-ceremony tests |
| `V3-10` | [#482](https://github.com/hostwright/hostwright/issues/482) | Nightly job for slow live and durable suites |
| `V3-11` | [#458](https://github.com/hostwright/hostwright/issues/458) | Restore the 104 deleted cluster tests |
| `V3-12` | [#459](https://github.com/hostwright/hostwright/issues/459) | ADR 0018: multi-Mac cluster mode |
| `V3-13` | [#493](https://github.com/hostwright/hostwright/issues/493) | Cluster threat model |
| `V3-14` | [#472](https://github.com/hostwright/hostwright/issues/472) | Spike: Local Network permission and the TLS exporter |
| `V3-15` | [#474](https://github.com/hostwright/hostwright/issues/474) | Spike: cloud Mac viability before renting |
| `V3-16` | [#494](https://github.com/hostwright/hostwright/issues/494) | Cluster observability scaffolding |
| `V3-17` | [#468](https://github.com/hostwright/hostwright/issues/468) | Fix stale docs |
| `V3-18` | [#476](https://github.com/hostwright/hostwright/issues/476) | Simulated-cluster test harness |
| `V3-19` | [#470](https://github.com/hostwright/hostwright/issues/470) | Test-only runtime build flavor (D19) |
| `V3-90` | [#469](https://github.com/hostwright/hostwright/issues/469) | Map existing cluster contracts to this plan |
| `V3-91` | [#473](https://github.com/hostwright/hostwright/issues/473) | Spike: link transport |
| `V3-92` | [#495](https://github.com/hostwright/hostwright/issues/495) | Spike: a second macOS user as a free real-container node |

## Phase 1 — a container on another Mac (sprints 3–5)

| Work item | Issue | Title |
| --- | ---: | --- |
| `V3-20` | [#496](https://github.com/hostwright/hostwright/issues/496) | Schema v25 cluster store |
| `V3-21` | [#497](https://github.com/hostwright/hostwright/issues/497) | `hostwright cluster init` |
| `V3-22` | [#498](https://github.com/hostwright/hostwright/issues/498) | Node link transport |
| `V3-23` | [#499](https://github.com/hostwright/hostwright/issues/499) | Stream layer |
| `V3-24` | [#500](https://github.com/hostwright/hostwright/issues/500) | Join flow |
| `V3-25` | [#501](https://github.com/hostwright/hostwright/issues/501) | Worker role in `hostwrightd` |
| `V3-26` | [#502](https://github.com/hostwright/hostwright/issues/502) | Node status and capacity |
| `V3-31` | [#503](https://github.com/hostwright/hostwright/issues/503) | Real nodes in the lifecycle scheduler |
| `V3-85` | [#504](https://github.com/hostwright/hostwright/issues/504) | Placement filter and placement IDs |
| `V3-86` | [#505](https://github.com/hostwright/hostwright/issues/505) | Multi-project daemon reconcile |
| `V3-27` | [#506](https://github.com/hostwright/hostwright/issues/506) | Assignment protocol |
| `V3-28` | [#507](https://github.com/hostwright/hostwright/issues/507) | Cluster dry run and confirm for `up` |
| `V3-88` | [#508](https://github.com/hostwright/hostwright/issues/508) | Cluster `down` |
| `V3-29` | [#509](https://github.com/hostwright/hostwright/issues/509) | Remote image preparation |
| `V3-30` | [#510](https://github.com/hostwright/hostwright/issues/510) | Remote logs, events, and cluster status |

## Phase 2 — scheduling and node operations (sprints 6–7)

| Work item | Issue | Title |
| --- | ---: | --- |
| `V3-32` | [#511](https://github.com/hostwright/hostwright/issues/511) | Node labels and taints |
| `V3-33` | [#512](https://github.com/hostwright/hostwright/issues/512) | Preferred affinity, anti-affinity, `scheduleAnyway` |
| `V3-34` | [#513](https://github.com/hostwright/hostwright/issues/513) | Disruption budgets |
| `V3-35` | [#514](https://github.com/hostwright/hostwright/issues/514) | Cordon, uncordon, drain |
| `V3-36` | [#515](https://github.com/hostwright/hostwright/issues/515) | Placement explanations |
| `V3-37` | [#516](https://github.com/hostwright/hostwright/issues/516) | Replan on worker refusal |
| `V3-38` | [#517](https://github.com/hostwright/hostwright/issues/517) | Node-bound volumes |
| `V3-87` | [#518](https://github.com/hostwright/hostwright/issues/518) | Cross-node action graph |
| `V3-89` | [#519](https://github.com/hostwright/hostwright/issues/519) | Remaining verbs across nodes |
| `V3-95` | [#520](https://github.com/hostwright/hostwright/issues/520) | Host-bound features pinned to the control Mac |

## Phase 3 — cross-Mac networking (sprints 8–10)

| Work item | Issue | Title |
| --- | ---: | --- |
| `V3-40` | [#521](https://github.com/hostwright/hostwright/issues/521) | Full-duplex tunnel forwarder |
| `V3-41` | [#522](https://github.com/hostwright/hostwright/issues/522) | Connection limits and backpressure |
| `V3-42` | [#523](https://github.com/hostwright/hostwright/issues/523) | Service streams over the node link |
| `V3-43` | [#525](https://github.com/hostwright/hostwright/issues/525) | Host access to tunnel handoff |
| `V3-44` | [#526](https://github.com/hostwright/hostwright/issues/526) | Cluster endpoint map and DNS |
| `V3-45` | [#527](https://github.com/hostwright/hostwright/issues/527) | Receiving-node L4 allowlist |
| `V3-46` | [#528](https://github.com/hostwright/hostwright/issues/528) | Ingress to remote replicas |
| `V3-47` | [#529](https://github.com/hostwright/hostwright/issues/529) | Worker-to-worker relay through the control Mac |
| `V3-48` | [#530](https://github.com/hostwright/hostwright/issues/530) | Network measurement harness |
| `V3-49` | [#524](https://github.com/hostwright/hostwright/issues/524) | Helper-to-daemon socket handoff |

## Phase 4 — security completion (sprints 11–12)

| Work item | Issue | Title |
| --- | ---: | --- |
| `V3-50` | [#531](https://github.com/hostwright/hostwright/issues/531) | Node authorization and cluster RBAC |
| `V3-51` | [#532](https://github.com/hostwright/hostwright/issues/532) | Certificate rotation |
| `V3-52` | [#533](https://github.com/hostwright/hostwright/issues/533) | `node remove` and `node reset` |
| `V3-53` | [#534](https://github.com/hostwright/hostwright/issues/534) | Secret delivery |
| `V3-54` | [#535](https://github.com/hostwright/hostwright/issues/535) | Delegated image trust |
| `V3-55` | [#536](https://github.com/hostwright/hostwright/issues/536) | Cross-node audit |
| `V3-56` | [#537](https://github.com/hostwright/hostwright/issues/537) | Listener hardening |
| `V3-94` | [#538](https://github.com/hostwright/hostwright/issues/538) | Re-enroll after certificate expiry |
| `V3-57` | [#539](https://github.com/hostwright/hostwright/issues/539) | Threat-model verification tests |

## Phase 5 — resilience (sprints 13–15)

| Work item | Issue | Title |
| --- | ---: | --- |
| `V3-60` | [#540](https://github.com/hostwright/hostwright/issues/540) | Node conditions |
| `V3-61` | [#541](https://github.com/hostwright/hostwright/issues/541) | Static stability |
| `V3-62` | [#542](https://github.com/hostwright/hostwright/issues/542) | Fenced reconcile on reconnect |
| `V3-63` | [#543](https://github.com/hostwright/hostwright/issues/543) | Automatic re-placement of stateless replicas |
| `V3-64` | [#544](https://github.com/hostwright/hostwright/issues/544) | Control Mac restart recovery |
| `V3-65` | [#545](https://github.com/hostwright/hostwright/issues/545) | Worker restart recovery |
| `V3-66` | [#546](https://github.com/hostwright/hostwright/issues/546) | Rolling update across nodes |
| `V3-67` | [#547](https://github.com/hostwright/hostwright/issues/547) | Fault-injection suite |
| `V3-68` | [#548](https://github.com/hostwright/hostwright/issues/548) | Control store backup, restore, and re-enrollment runbook |
| `V3-93` | [#549](https://github.com/hostwright/hostwright/issues/549) | Sleep and wake |

## Phase 6 — product surface (sprints 16–17)

| Work item | Issue | Title |
| --- | ---: | --- |
| `V3-70` | [#550](https://github.com/hostwright/hostwright/issues/550) | CLI polish |
| `V3-71` | [#551](https://github.com/hostwright/hostwright/issues/551) | Desktop cluster view |
| `V3-72` | [#552](https://github.com/hostwright/hostwright/issues/552) | Install and upgrade paths |
| `V3-73` | [#553](https://github.com/hostwright/hostwright/issues/553) | Version skew and upgrade |
| `V3-74` | [#554](https://github.com/hostwright/hostwright/issues/554) | Documentation |
| `V3-75` | [#555](https://github.com/hostwright/hostwright/issues/555) | Contract and capability bumps |

## Phase 7 — proof and release (sprints 18–19)

| Work item | Issue | Title |
| --- | ---: | --- |
| `V3-80` | [#556](https://github.com/hostwright/hostwright/issues/556) | Proof scenario script |
| `V3-81` | [#557](https://github.com/hostwright/hostwright/issues/557) | Two consecutive green rehearsals |
| `V3-82` | [#558](https://github.com/hostwright/hostwright/issues/558) | Proof day |
| `V3-83` | [#559](https://github.com/hostwright/hostwright/issues/559) | Capability-gap matrix from the running product |
| `V3-84` | [#560](https://github.com/hostwright/hostwright/issues/560) | Release v0.0.3 |
