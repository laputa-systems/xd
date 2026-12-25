# Semantics compared with Pi Durable

The reference is [Pi Durable](https://github.com/earendil-works/pi/tree/b4e3aa901eaa274b69bb87f3300a1bf64e6a71b7/packages/durable)
at `b4e3aa90` and its [specification](https://github.com/earendil-works/pi/blob/b4e3aa901eaa274b69bb87f3300a1bf64e6a71b7/packages/durable/docs/spec.md).
xd aims for the same behaviour where both have the feature, not for the same interface or storage.

## What Pi Durable contains

| Category | Parts | In xd |
| --- | --- | --- |
| Generic durable execution | Tasks and checkpoints, atomic commits, sleeps, deadlines, signals, joins, held outcomes, cancellation from the leaves up, progress rule, restart limit, versions, single owner | Yes |
| Agent-specific | Conversations, entries, documents, submissions, model and tool phases, context and compaction | No; a consumer keeps them in checkpoints and effects |
| Chord-specific | Interface subscriptions, live views, session names | No |
| Incidental to TypeScript | Handler registry, hooks, schemas as values, promises and abort signals, memos inside a phase | No; an explicit loop, JSON values and pure functions |
| Not needed | Background tasks without an owner, waits on tasks of others, deferred commits, pluggable storage | No |

xd adds what Pi leaves to its tools: an intent journal, replay policies, reconciliation and explicit unknown outcomes.

## Deliberate differences

| Situation | Pi Durable | xd | Why |
| --- | --- | --- | --- |
| Cancelling a tree | Spreads over several commits | One transaction | No state in which half a tree is cancelled |
| A key signalled twice with different values | Duplicate | Conflict | The second sender learns that its value was not used |
| Waiting for a task that is not a child | Allowed | Refused | Waits cannot form a cycle or outlive their owner |
| Work in a phase | May do effects and be replayed | Pure; effects only through the journal | A crash cannot repeat an effect silently |
| Power loss | SQLite with `synchronous = NORMAL`; the last commits may be lost | Each commit is flushed before it is acknowledged | An effect must never be ahead of its recorded intent |
| Restart limit | Counts recoveries of every running task | Counts tasks that were ready at the crash, as they are offered again | A dormant task costs no write at start |

## How they are compared

`conformance/pi/scenarios.json` holds 37 scenarios written for xd from the specification's sections. `dev/oracle/record`
runs them on the pinned Pi with its SQLite storage and must reproduce `conformance/pi/traces.json` byte for byte. The
`pi_*` tests run the same scenarios on xd and compare every wake, answer and state.

## Provenance and license

Pi is MIT, copyright 2026 Earendil Inc. xd contains no Pi code. `dev/oracle/trace.ts` calls Pi's public interface and its
test helpers, runs only inside a Pi checkout and is not shipped. The traces are recorded output.

xd is Apache-2.0, the fleet's license for new work. `dev/acquire` and `dev/check-runtime.xsh` come from xmcp, which has the
same owner.
