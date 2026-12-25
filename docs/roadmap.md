# xd — durable execution in XSH

Status: **D0–D3 implemented; the frozen cases are in `conformance/cases.json` and the way to check them in [qualification](qualification.md)** (owner direction 2026-12-25). D4 waits for Gate X, D5 for Gate U. Tier 2. The generic runtime does not wait for usr or xfx; only consumer integration does. Production adoption needs separate owner approval. xd is an XSH-native, general-purpose durable execution substrate, not a second agent harness. The first production consumer is the usr fleet coordinator through xfx. No Pi, Roam, Node, Bun, TypeScript, Temporal service or external scheduler in the shipped dependency closure.

## Sequencing and ownership

The owner moved the hard gates from implementation to consumer integration on 2026-12-25:

| Milestones | Gate |
| --- | --- |
| D0–D3 | None. Autonomous implementation and hillclimbing are authorized. |
| D4 | Gate X. |
| D5–D6 | Gate U and a qualified D4. |
| D7 and any production use | Explicit owner approval. |

xd work takes no resources from Tier 1 projects, does not touch the usr migration and proposes no speculative xfx change.

1. **Gate U (before D5):** finish usr's [TypeScript-to-XSH campaign](https://github.com/joshuarli/usr/blob/main/docs/roadmap.md#campaign-typescript-to-xsh-port), including slices 4–6, with the bridge CLI, owner effects, admission, leases, journals, worker lifecycle and policy in XSH. Existing irreducible vendor SDK/host adapters allowed by that campaign may remain; the xd/xfx coordinator path itself must not depend on them. Require landed parity evidence, updated JS allowlist, clean representative native fleet tests and stable command/receipt contracts. Do not duplicate or interrupt the active migration. At the survey revision, slices 1–3 and parts of slice 4 are done; lifecycle/admission and later adapter slices remain.
2. **Gate X (before D4):** finish xfx X3–X5, including existing milestone approvals, native qualification and the [future durable execution boundary](https://github.com/laputa-systems/xfx/blob/main/docs/roadmap.md#future-durable-execution-boundary-owner-direction-2026-12-25). XFX remains a standalone harness with a typed serializable turn-state/effect contract, tested without xd. X2 is closed; X3 is not yet authorized. Do not make xd a prerequisite for existing parity work.
3. At each gate, survey the consumer's landed revisions and contracts again and freeze exact pins and the acceptance denominator. Until then xd is exercised by synthetic consumers only. Do not guess at those interfaces or start a parallel usr rewrite.
4. xd owns generic tasks, storage transactions, signals, timers, scheduling and recovery. xfx owns model calls, context, permissions, tools, transcript and agent semantics; optional durable driver consumes xd. usr owns fleet admission, claims, leases, routing, worker supervision, sandboxing, organizational memory and coordinator policy. No xd imports of xfx or usr. stats is a telemetry consumer, not authority. No production changes outside xd without normal owner review, fleet claims and explicit authorization.

## State on 2026-12-25

D0 to D3 are implemented and reviewed. Evidence is in [#1](https://github.com/laputa-systems/xd/pull/1). Open work that needs no gate:

- Restart a real machine under load. The power cuts in CI stop a block device; no test restarts a kernel.
- Cut the power on macOS. Only its flush settings are checked.
- Prove `transition` in Lean if its rules grow. Today the exhaustive exploration covers every state that six events of a small alphabet can reach.
- Decide what a restored backup should do about effects that came after it. Today it keeps the store's identity and repeats them under the same keys.
- Drop `text_cell`, `int_cell` and the block forms that lint would rewrite once the XSH pin has [XSH-690, XSH-691 and XSH-692](https://github.com/laputa-systems/xsh/blob/master/TODO.md).

## Reference and substrate

Primary semantic reference: [Pi Durable normative specification at b4e3aa90](https://github.com/earendil-works/pi/blob/b4e3aa901eaa274b69bb87f3300a1bf64e6a71b7/packages/durable/docs/spec.md), [source at the same revision](https://github.com/earendil-works/pi/tree/b4e3aa901eaa274b69bb87f3300a1bf64e6a71b7/packages/durable). Its atomic commit, task checkpoint, ownership, replay and wake semantics are the donor, not its agent-specific API or Chord UI. Build and run it only as a development oracle where applicable; do not import Pi code into deployed xd. Record provenance and verify license/notice obligations before importing any code or fixtures. No requirement for API, storage, wire or byte parity.

Survey revisions. The implementation and oracle pins in force are in `sources.lock.json` and `conformance/`:

| Repository | Exact revision |
| --- | --- |
| Pi | b4e3aa901eaa274b69bb87f3300a1bf64e6a71b7 |
| usr | 7822e29b0482355293a3cc8e199efbe2b8b2c695 |
| xfx | 194788378d4125e679235d0598538e4d6cba54d1 |
| XSH | 94356c2657b2372a144b1892e8840cfdfe2f0154 |

The xfx survey found a synchronous imperative turn loop and an existing bounded JSONL session store that fails closed on interrupted pending/effect records. Keep that behavior in ordinary xfx mode; xd adds explicit resumable phases, not blind replay of these journals. usr already has command IDs, owner journals, generations, and repeated-command deduplication; reuse their post-port contracts instead of inventing a second owner.

Use the fleet's pinned XSH/xsht pair, Buildlib, typed SQLite binding if available and qualified, local SQLite storage, and ordinary XSH modules. Xsqlite is a possible later storage implementation, never a critical-path dependency. If the required transaction/fsync/locking API is absent, reduce it to a producer reproducer and coordinate a fix in XSH; no Python/JS or ad hoc native shim. Verify real durability settings and filesystem assumptions. Native Linux musl amd64/arm64 and macOS arm64; no systemd/dbus dependency. Follow fleet charter, executable-contract standards and usr hillclimb-preflight/campaign-preflight workflows.

## Minimal product contract

Expose a typed library plus a small inspection/runner CLI, with a single local storage owner and no mandatory server. An explicit task definition has a stable kind, schema version, serializable input/checkpoint and deterministic transition handler. A step consumes committed state plus an admitted event and proposes the next checkpoint, child tasks, waits, outbox intents or terminal result. No serializing stacks, closures, process handles or credentials. No hidden I/O in reducers or DB transactions. All work requiring effects passes an explicit boundary.

- spawn, checkpoint, join (all/any), cancel, inspect, recover; durable signal and deadline/sleep; effect intent and result; stable submission IDs and bounded retry/restart budgets.
- Persistent typed task IDs, parent/owner IDs, revisions, phase, cancellation intent, wake condition and result/fault; reject invalid transitions, unknown task kinds and incompatible schema versions. Persist task kind/definition version, not executable closures.
- Atomic task/checkpoint, event consumption, child creation and outbox writes. Visible committed state follows durable storage; strictly ordered commit sequence. No early/deferred durability in first release.
- Durable inbox: early signals retained; duplicate deliveries deduplicated by logical event ID; out-of-order signals resolved by documented version/sequence policy; lost wakeups forbidden. Specify timer behavior under restart and wall-clock changes; inject clock in tests.
- Structured ownership: no orphan active child after parent terminalization; specify join/cancel races, detached work (initially unsupported) and terminal results. A cancel request is durable; a remote effect remains uncertain until reconciled, not magically canceled.
- One active owner per local store; generation/fencing at external interfaces where supported; stale owner cannot publish. Bounded backoff, resource budgets and explicit terminal fault on repeated recovery failures.
- Effect policies: safe replay only when contract proves it; keyed idempotent operation via consumer's stable ID and durable dedup/reconciliation; unknown/non-replayable outcome blocks or faults pending explicit reconciliation. Persist intent before external call, commit result afterward. Exactly-once local transitions are distinct from external side effects; never promise exactly-once remote execution.
- Versioned storage, transactional migration with backup/rollback, bounded retention and inspection. No plaintext secrets in journals, transcript references, event payloads or telemetry. Private file modes and fail-closed permissions. Cancellation and signal admission are authenticated at consumer boundaries.
- Non-goals: workflow DSL, transparent stack persistence, arbitrary code replay, distributed consensus, cross-host storage replication, cloud service, general-purpose message broker, Chord clone, UI, providers, prompt construction, automatic permission approval, agent routing, orchestration policies.

## Hillclimb milestones

Freeze a per-milestone case ledger with stable IDs, exact source/fixture hashes, expected observable traces and reference disposition. Run pinned oracle and native candidate on identical inputs. Keep intentional semantic differences explicit and independently reviewed. Negative controls must reject broken candidates, altered corpus, fake pass, missing IDs and hidden oracle subprocesses. No live models or remote infrastructure needed for the inner loop. The owner's 2026-12-25 direction covers the D0–D3 closing sets; each is frozen in a commit before work on it starts, and the owner may overrule it. Preserve prior native IDs and record skips as debt. No optimization before independent correctness.

| Gate | Deliverable | Required closure |
| --- | --- | --- |
| D0 | Survey and feasibility | Exact pins and source inventory, license decision, mapping of Pi task semantics to XSH, SQLite transaction/crash microprobe on native targets, frozen initial cases and baseline. The usr and xfx contract audits move to D5 and D4. Establish buildlib/xsht offline reproducibility, fixtures, score ledger and campaign controller. |
| D1 | State transitions and storage | Pure typed reducer, task tree, transactions, single-writer ownership, immutable commits, restart; reference/fixture equivalence and fault-injected atomicity. No agents. |
| D2 | Signals and scheduling | Early/duplicate/out-of-order events, persistent timers, join all/any, cancellation, bounded scheduler, no busy polling or model calls while parked. Simulated deterministic clock plus real reboot tests. |
| D3 | External effects and recovery | Durable intent/result, keyed dedup, safe vs forbidden replay, unknown outcomes, retry budgets, fencing and reconciliation. Crash injection around each transition and external-effect boundary. Native qualification and independent review before any xfx integration. |
| D4 | Optional xfx durable driver | Scripted providers; generation, permission, tool, context/compaction, usage and submission continuity using existing xfx transitions. Same observable semantics in ephemeral and durable modes except explicitly approved recovery behavior. No alternate provider implementation; no duplicated agent loop. Atomic transcript/checkpoint reference or shared transaction design proven by fault injection. Preserve session IDs and approval boundaries; never log credentials or blindly repeat a tool. |
| D5 | usr fleet shadow | Post-port read-only campaign/worker/claim/event observations on Threadripper; replay actual sanitized historical traces. No worker dispatch or production mutations. Compare incumbent decisions, detect duplicate/unknown events and recover ownership after restart. |
| D6 | Controlled fleet pilot | Separate owner approval. Isolated namespace and bounded campaign, real worker via existing usr admission/sandbox, independent review, CI/event wakeup, handoff/reconciliation; kill/reboot coordinator, disconnect/reconnect worker, duplicate event, pending approval and stale owner tests. Existing coordinator remains rollback and cannot simultaneously control the pilot's claims. |
| D7 | Promotion proposal | Exact released artifact/pins, representative downstream adoption and native target evidence; compare CPU, RSS, disk writes, wake latency, coordination tokens, duplicate dispatch and recovery times. Prove safe rollback and migration. No default route or fleet deployment until owner signs off. Optional UI is subsequent usr work, not xd scope. |

D1 storage and pure transition-model design may proceed in disjoint worktrees after D0; scheduler and effects depend on transaction contracts. D4 depends on D3 plus accepted xfx interface; D5/D6 depend on actual usr migration closure. One coordinator owns the schema and contract; obtain claims and admission for disjoint worker lanes, integrate frequently. Reuse existing fleet tooling and independent reviewers rather than building a second orchestration engine.

## Qualification

- Model state transitions with an executable reference reducer, generated task graphs, seeded event permutations and exhaustive small-state traces; target formal/Lean proofs of ownership, terminal monotonicity, atomic consumption and absence of duplicate logical admission where feasible, without making proofs a substitute for crash tests.
- Deterministic in-memory test storage plus production SQLite integration on real files; crash before/after intent, checkpoint, fsync, publish, result and ack; process kill and host reboot; disk full, torn/invalid records, old/new schema, locked database, clock jumps and stale owner. Assert no acknowledged commit lost under documented filesystem assumptions.
- Independent effect service fixture with a durable idempotency ledger. Kill after remote effect but before local receipt, retry duplicate and delayed completions, partition/reconnect, revoke permission before retry, verify unknown outcomes are surfaced and no unapproved action occurs.
- For xfx use scripted model responses and exact trace comparisons, interrupted requests counted conservatively with bounded retry/usage. For usr use simulated fleet with real policy/lease/admission adapters, then a real bounded pilot. Real inference only for final separately approved qualification.
- Check no runtime invocation of Pi, Node/Bun, Python, oracle or network installer in deployed closure. Use XSH-native fixture runners and developer tooling; pinned upstream dependencies allowed only in isolated oracle lane.
- Record cold/warm commit and wake p50/p95/p99, throughput, RSS, idle CPU, idle model invocations, SQLite/WAL size and bytes written (particularly Threadripper SSD wear). Measure same-host paired runs and report evidence, not invented goals. Initial hard gates: zero duplicated logical worker admission in test corpus, zero unauthorized effect replay, zero lost acknowledged local commits within stated assumptions, zero polling LLM invocations while parked, complete frozen correctness corpus. Establish numerical performance budgets at D0; report failures as blockers.
- Suggested targets to implement at D0: make check, unit, baseline, sweep, qualify, fault-inject, bench, consumer. Existing hillclimb tools own claim/brief/accept/land. Each landing includes exact candidate and controller pins, independently reviewed evidence and native regression sweep; failed/skipped/unknown is not pass. Keep worktrees/artifacts out of product and bounded; no periodic live model polling.

## Launch and stop conditions

D0–D3 run under the 2026-12-25 direction. Before D4 and D5, record the matching gate's evidence (merge/release identifiers, native receipts, actual stable contracts) in this roadmap. Never infer approval for adoption from the passage of time or from a qualified runtime. During campaign, stop on authority/ownership conflict, unsupported substrate, contradictory reference, or two nonprogress attempts; retain minimal replay and coordinate producer correction. No changes to usr/xfx outside approved integration review. Scope, route, spend and rollout remain owner decisions.

Completion means an independently qualified XSH-only durable runtime plus an accepted real fleet coordinator pilot with demonstrated recovery, not a collection of research notes or a Pi wrapper.
