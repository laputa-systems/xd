# The XFX boundary for D4

D4 is the optional XFX durable driver: an owner loop over an xd store that advances an XFX turn through
the boundaries XFX already owns. This note states what xd offers such a driver, what D4 consumes from
XFX, and what evidence opens Gate X. No code here imports XFX or usr; no integration starts before the
gate opens.

## Gate X today (2026-12-26)

Met. XFX `main` is `7eb48b3a22f7e8ed52d6ddb08e8da702ba57a299`; the boundary landed there at
`2ac61afd6d040651d1bed847a2537af77d25dc25`, independently approved by a read-only River reviewer
(`river/deepseek-ai/DeepSeek-V4.1-Flash-1214`, thread `5e566868-aa93-4789-88aa-a08add1ebac4`, evidence
`6771f8012649cf4b2492d2d7afccf0d47eb0c0608faa15224cbeff7d83799e63`) and qualified at 100/100 native frozen
cases (`dev/grade.xsh`). `src/turn/step.xsh` is the single typed reducer, `src/turn/exec.xsh` the sole
executor of provider, permission and tool effects, `src/session/checkpoint.xsh` the compact durable
checkpoint store over content-addressed transcripts, and `src/turn/runtime.xsh` the one loop that consumes
the reducer; `tests/continuation-driver.xsh` and `docs/continuation-contract.md` carry the executable
evidence, including an alternate driver that supplies effects and results through the boundary. X4's
closing set and the remaining X4 composition items are still open and are not part of this gate. D4
starts under the owner's 2026-12-25 23:10Z authorization.

D4 landed after this record: [laputa-systems/xfx#2](https://github.com/laputa-systems/xfx/pull/2) merged at
`e65d1caf825dd9f292b4d2fe514a6548d3e1330c` preserving reviewed head `583f2ec4fb35fafbfdf0638d15c5aef38a1be0b1`
(River DeepSeek reviewer `f96fd5ab-f5d8-4b97-88a5-5de24d5ca5b2`, evidence sha256
`bbd3df34b2becc082d869188f8376c03d49d4b646f23a93c00077407596af250`, line `APPROVE 583f2ec4fb35fafbfdf0638d15c5aef38a1be0b1 d4-driver`),
with `main` at `32f1a9b1bd17c5e933e7bd37323a87b0440e64c0`, later `c4cf6d04924be3659ada2c3d44d175c617bd01` with the common XSH
52c07fac pin and `871e348dfbaaa972d29f306a93dd594b4e881998` with the provider identity follow-up (xfx#3). The driver lives under `integrations/xd/` only; the roadmap records its mapping, fixture evidence and limits.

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

## Calling the durable driver from a coordinator

D4 landed in XFX as `integrations/xd/src/xd_driver.xsh` (contract: xfx `docs/d4-xd-driver.md`); xd
exports no driver command and has no daemon or server. `xd.xsh` stays inspect and steer only: `list`,
`show`, `unresolved`, `submit`, `signal`, `cancel`, `resolve`, `prune`, `check`, `backup`, `observe`,
`path` and `adopt`. Every `xd.xsh` store command takes no ownership: `observe` connects read-only and
the rest enter the store's gate as visitors; the one owner is the process that calls `runtime.open`. A coordinator that runs a durable
turn owns the lane, admission, claims, leases, session record, receipts and sandbox; it launches one
short XSH owner process per drive call.

The reference owner program is `OWNER_SCRIPT` in `fixtures/pilot.xsh`, written out as `owner.xsh` by
`dev/pilot.xsh`. It is a fixture to copy, not a module to import. Its `run` mode, one call per drive,
opens the store, admits the root `turn` task once if it is absent, drives it and writes one JSON line
to its `OUT` file (its `probe` mode is a separate crash probe). Each call:

1. `xdrt.open(store, xd_driver.kinds())?` takes the store's single-owner lock for the process and
   records `owner.generation`.
2. If `xdrt.inspect(owner.db, "turn")?` is null, build the input with
   `xd_driver.turn_input(session, prompt, home, config)` (it creates or validates the XFX checkpoint
   under `home`) and admit `model.Child(name: "turn", kind: xd_driver.KIND, version: xd_driver.VERSION,
   input)` once with `xdrt.submit(owner.db, root, time.now())`. `config` is a `step.Config` from
   `step.config_of(ask, session, workspace, schemas, system)` (five arguments on current xfx `main`;
   the fixture's four-argument call matches the D4 pin) with `identity.Ask` as in `fixtures/pilot.xsh`.
3. `cd workspace { xd_driver.drive(owner, "turn", options) }` returns a `Report` with `status`
   (`done`, `crashed` or `idle`), `point`, `outcome`, `verdict` and `due`. The generation is
   `owner.generation`, read before `xdrt.close(owner)` (the fixture's `Ran` adds it). Set
   `Options.store_path` to the same store path so the driver listens on the store's gate; with
   `stop_on_idle: true` an idle turn returns an `Idle` report, and with `false` the owner keeps
   waiting on its gate or until `due` (it returns `Idle` only with no gate and no `due`).
4. `xdrt.close(owner)` releases the owner, and the program writes the report as one JSON line.

The runtime takes an explicit store path; the CLI additionally resolves the canonical names
`interactive` and `fleet` under the state home: `XD_STATE_HOME` when non-empty, else
`XDG_STATE_HOME/xd` when non-empty, else `~/.local/state/xd`, failing when all three are unset or
empty. Stores are mode 0600; the directory is created mode 0700 by `xd.state.adopt` when missing
(see [State home](design.md#state-home)). xd never reads `XFX_STATE_HOME`. With `store_path` set an
idle owner parks on the store's gate (`STORE.gate` and `STORE.wake` beside the store), and another
process steers or observes it without ownership through `xd.xsh show`, `unresolved`, `observe STORE
--jsonl`, `signal`, `cancel`, `resolve`, `submit`, `list`, `prune`, `backup` and `check`. A permission
answer is a signal under `xd_driver.permission_key(session, request_id)` whose value is the JSON
string `"allow"`, `"deny"`, `"stop"` or `"cancel"`; any other value denies.

xd holds no session files and migrates none: XFX's canonical XDG session layout and its
copy-on-first-use rule (`docs/session-observation.md`) are XFX and usr adoption work. xd's own
copy-on-first-use boundary for its two stores is `xd.state.adopt` and `xd.xsh adopt NAME LEGACY`
([State home](design.md#state-home)).
