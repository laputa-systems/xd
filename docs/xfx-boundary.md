# The XFX boundary for D4

D4 is the optional XFX durable driver: an owner loop over an xd store that advances an XFX turn through
the boundaries XFX already owns. This note states what xd offers such a driver, what D4 consumes from
XFX, and what evidence opens Gate X. No code here imports XFX or usr; no integration starts before the
gate opens.

## Gate X today (2026-12-25)

Not met. XFX `main` is `231c3534` and X3 is accepted and qualified at 100/100 natively
(`41f6c413`, [accepted report](https://github.com/laputa-systems/xfx/blob/main/conformance/x3/accepted.json)).
X4 is in progress on `feat/x4-tui` (head `ee884a1`, not yet on `main`). The [future durable execution boundary](https://github.com/laputa-systems/xfx/blob/main/docs/roadmap.md#future-durable-execution-boundary-owner-direction-2026-12-25)
makes the following X5 work: a serializable continuation round trip at supported phase boundaries with
scripted providers and existing session recovery, executable evidence that an alternate driver can
supply effects and results without duplicating provider, permission or tool logic, a small architecture
note, and independent review. `feat/x4-tui` carries the first fixture (`tests/continuation.xsh`,
`docs/x5-continuation.md`, commit `e53489d`), which round-trips the existing session journal at its three
phases, and at `ee884a1` an unqualified, unreviewed `src/turn/continuation.xsh` (a typed serializable
`State` with host-free `accept_reply`/`accept_tool` transitions), `docs/continuation-contract.md` and
`tests/continuation-driver.xsh` (an alternate-driver fixture). Gate X stays closed until that boundary
is independently reviewed, qualified and integrated.

## What xd gives a driver

The runtime is `xd/model.xsh` (pure `transition`), `xd/runtime.xsh` (schema and every transaction) and
`xd/gate.xsh` (visitors). A driver registers the task kinds and versions it runs and loops on `next`:

| `next` returns | The driver does | Then |
| --- | --- | --- |
| `Advance(View)` | computes a pure `Step` from `View` | `commit(owner, view, step, now)` |
| `Cancel(View)` | computes a compensating pure `Step` | `commit(owner, view, step, now)` |
| `Perform(Effect)` | does the external call outside any transaction | `settle(owner, effect, finding, now)` |
| `Reconcile(Effect)` | asks the outside world what happened | `settle(owner, effect, finding, now)` |
| `Idle(due)` | sleeps in `gate.park` until `due` or a visitor | ask `next` again |

`View` holds `id`, `kind`, `version`, `input`, `checkpoint` (decoded JSON, null until the first commit),
`wake` (`Started`, `Advanced`, `Elapsed`, `Expired`, `Signalled(key, value)`, `Joined(ended)`,
`Settled(finding)`, `Dropped`, `CancelRequested`), `cancel_reason`, `live` and `revision`.

`Step` is `children` (each `{name, kind, version, input}`) plus one `Move`: `Advance(checkpoint)`,
`Perform(checkpoint, Request)`, `SleepUntil(checkpoint, due)`, `Await(checkpoint, keys, due?)`,
`Join(checkpoint, names, gather)` or `Finish(Outcome{verdict, value})`. `transition` accepts or refuses
the step; a refused step faults the task, and a refused or stale `commit` writes nothing else.

A `Request` is `{operation, payload, policy, attempts, delay}` with `policy` `Once`, `Keyed` or
`Repeatable`. `Perform` and `Reconcile` carry an `Effect`: `task`, `number`, `key`, `operation`,
`payload`, `attempt`, `probe`, `fence`, `ticket`, `note`. `key` is the store identity, the task, the
effect number and a digest of operation and payload; it never changes across attempts and never stands
for another request. `fence` is the owner generation and grows with each owner. `ticket` names the one
turn allowed to settle the effect. `settle` takes a `Finding`: `Applied(value)`, `Rejected(note)`,
`NotApplied(note)` or `Doubt(note)`.

Every `commit` and `settle` is one SQLite transaction that also writes the checkpoint, children,
effect intent or result, wake and store sequence. Storage is WAL with `synchronous = FULL` (and full
device flushes on macOS); a call that returned survives a crash. What xd never promises is that an
external effect happens once: a `Doubt` finding leaves the attempt in doubt, and `Once` reconciles
before repeating, while the last attempt is reconciled whatever the policy. A reconciliation that ends in
doubt, or five whose owner died, leave the effect `unknown` for `resolve`. A cancelled task runs once more
to compensate; a cancelled effect is revoked unless it is compensating (`cleanup`).

Signals are one value under one key of one live task, kept until awaited, deduplicated by key and
consumed at most once; a passing deadline closes the keys it waited for. Children are the only join
targets, so waits cannot form a cycle. `submit` admits a root once; `signal`, `cancel` and `resolve`
need no ownership and reach the store through `xd.gate`. After a crash the next owner hands out the same
turn again, up to five restarts of a ready task before it faults. A backup marks the copy; opening it
restores it, treats pending effects, and started ones whose owner died, as in doubt, raises the fence,
and leaves effects already `unknown` for `resolve`.

What xd does not hold: conversation messages, prompts, model identities, provider requests, permission
rules, tool implementations or transcript files. A driver keeps those in its checkpoints (plain JSON,
64 KiB per value, no secrets) and behind its effects.

## What D4 consumes from XFX

Gate X requires these four contracts from XFX, tested without xd and at a recorded pin:

1. **Headless execution contract.** The turn loop reduced to explicit transitions over a typed state:
   from committed state plus one input, the reducer returns the next action and nothing else performs
   I/O. Actions name at least a provider submission, a tool call after permission, and a terminal
   `Outcome` (including `Stop`, usage and calls). The action carries everything the driver needs to
   execute it (session identity, model, messages or request object, tool call arguments, limits) so an
   alternate driver never rebuilds a request, chooses messages, applies compaction, maps stop reasons
   or selects a route.
2. **Serializable continuation state.** The reducer's state is a plain JSON value at each supported
   boundary: conversation messages, step index, accumulated usage, call receipts, seen call IDs,
   session identity and request/config identity, step budget and cancellation state. A round trip
   `state -> JSON -> state` at each boundary yields the same next action, and two drivers reducing the
   same state and input agree exactly. No paths, handles, closures, credentials or implicit authority
   in the state.
3. **Permission boundaries.** Each tool action crosses one typed decision boundary that reuses the
   existing rules: trusted settings plus typed call arguments produce a decision (`allow`, `deny`,
   `ask`, stop/cancel) and the caller may surface a request but cannot widen scope. The boundary names
   the call ID and the candidate path or tool, refuses unknown tools and invalid arguments, and a
   denial never becomes approval. For a durable driver an `ask` must become an explicit input (for
   example an xd signal or deadline), not a live hook only.
4. **Effect semantics.** Each provider submission and each tool call is an effect with a stable logical
   operation ID (call ID; submission index) and an explicit replay classification: safe to repeat, keyed
   idempotent with a stable key, or never blindly repeated and reconciled when the outcome is unknown.
   The driver must be able to report `Applied`, `Rejected`, `NotApplied` or `Doubt` back to the reducer
   and get the same next action an uninterrupted turn would reach. The existing session journal's
   behavior stays for the ordinary mode; how the durable driver keeps the transcript and the xd
   checkpoint consistent (one shared transaction, or an atomic reference plus idempotent replay of an
   uncommitted step) must be specified and proven by fault injection.

Executable evidence: scripted providers with no network or credentials, fixtures covering a complete
turn, multiple tools, duplicate call IDs, denied permission, cancellation, step and token limits, and an
unknown effect outcome; a serializable round-trip fixture at every supported boundary; and a
demonstration that an alternate driver (a fixture loop, not xd) supplies effects and results through
the boundary without duplicating provider, permission or tool logic. Independent review, exact pins and
native qualification stay XFX's gates; xd records them here when they are met.

## What the D4 driver will do

Once Gate X opens, the driver lives in XFX as an optional module; xd stays independent. The turn is an
xd task kind whose checkpoint holds the serializable continuation state and the transcript reference.
A provider submission and a tool call are xd effects: the policy is `Once` or `Keyed` according to the
contract's classification, the key derived from the stable operation ID, and reconciliation asks the
session log or the provider-side key what happened rather than repeating blindly. Session IDs and
approval boundaries are preserved; credentials and handles never enter checkpoints, payloads or notes.
Ephemeral and durable modes must produce the same observable `Outcome`, calls and usage except for
recovery behavior the owner approves. No alternate provider implementation and no second agent loop;
fault injection proves crash points between commits, between an effect and its settle, and between the
transcript and the checkpoint.

## Not part of the boundary

xd does not learn agent concepts, and XFX does not gain a scheduler, database or storage format. usr
keeps fleet admission, claims, leases, routing, supervision and policy. No D4 code runs before Gate X;
D5 waits for a qualified D4 and Gate U.
