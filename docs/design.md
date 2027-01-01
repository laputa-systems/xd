# Design

## Parts

| File | Holds |
| --- | --- |
| `xd/model.xsh` | Types and `transition`, the pure function that accepts or refuses a step |
| `xd/runtime.xsh` | The schema and every transaction |
| `xd/gate.xsh` | How other processes reach a store and wake its owner |
| `xd/state.xsh` | Canonical state home, named stores and copy-on-first-use adoption |
| `xd/observe.xsh` | Read-only task and effect view for session observation |
| `xd/delegate.xsh` | Durable delegation records over the runtime: worktree leases (`xd.lease`) and worker supervision (`xd.worker`), see [delegate](delegate.md) |
| `xd.xsh` | JSON command line over the same calls |

The runtime never calls task code. The owner asks `next` what to do, does it outside any transaction, and
answers with `commit` or `settle`. So a store needs no registry of handlers, and a crash can only fall between
two calls.

## Tasks

An identity is a path: `deploy/build/arm64` is a child of `deploy/build`. A root is submitted once; the same name
with the same kind and input is a duplicate, with others a conflict, also after the task ended. A task has a kind and
a version. An owner states which kinds and which range of versions it understands, and tasks outside it stay where they
are until an owner that knows them comes.

| Phase | Meaning |
| --- | --- |
| ready | `next` will hand it out |
| sleeping | waits for a deadline, signals, or both |
| joining | waits for children |
| performing | has one open effect |
| closing | its outcome, or its cancellation, waits for its children |
| done | ended; only the receipt is left |

- A step creates children and makes one move, together or not at all.
- An owner task ends after its children. A task that ends without completing cancels its children first.
- Cancelling marks the whole subtree in one transaction. Tasks then run once more, children first, to clean up. A
  cancelled task cannot sleep, wait or create children, but it can perform effects to compensate.
- A task joins only its own children, so waits cannot form a cycle.
- A step that breaks a rule, or changes nothing, faults its task. So does a ready task that five unclean stops
  or more have kept from committing: it probably causes them. A commit or a clean close clears the count.

## Signals and time

A signal is one value under one key of one task. It is kept until the task waits for the key. A key takes one value and
ends at most one wait, which makes a repeated delivery harmless and the order of deliveries irrelevant. The same key with
another value answers `conflict`. A deadline that passes closes the keys it waited for, so a wait ends exactly one way.

Deadlines are wall-clock milliseconds and every call takes the clock as an argument. A clock that steps back delays a
wake; it never takes one back. Deadlines that passed while nothing ran are due at once. An owner that waits for a deadline
looks at the clock at least once a minute, so a clock that steps forward, or a host that was suspended, delays a wake by
no more than that. An owner that waits only for visitors does not wake at all.

Used keys stay with their task until it ends, so that a late duplicate is recognised. A task that should run for years and
use a new key each time grows without a bound; let it finish and submit its successor.

An idle owner sleeps in `poll` on a socket. A visitor locks `STORE.gate`, connects to `STORE.wake`, commits and leaves.
The kernel closes the connection and drops the lock if the visitor dies. The connection stays queued until the owner takes
it, and the owner takes connections only while it holds the lock itself. By then every visitor that knocked has
committed or died, so the owner's next look sees each commit and no knock is used up early.

A visitor can also commit while the owner is inside `next`. So every transaction reads again what it acts on: an effect
starts only if it is still wanted, and a step commits only on the revision it was decided on.

## Effects

A task asks for an effect in a committed step; that is the intent. `next` records the start of an attempt before it
returns `Perform`. The owner calls the outside world and reports one of four findings:

| Finding | Meaning | Then |
| --- | --- | --- |
| `Applied(value)` | It happened | The task gets the value |
| `Rejected(note)` | It did not and never will | The task is told |
| `NotApplied(note)` | It certainly did not happen | Another attempt after a backoff, until `attempts` are spent |
| `Doubt(note)` | Nobody knows | Depends on the policy |

An owner that dies during an attempt leaves it in doubt. What happens to a doubt:

| Policy | Promise the task makes | After a doubt |
| --- | --- | --- |
| `Repeatable` | Running it twice does no harm | It runs again |
| `Keyed` | The other side recognises `effect.key` | It runs again with the same key |
| `Once` | None | `Reconcile`. It runs again only if that finds that it did not happen |

The last attempt is reconciled whatever the policy. One reconciliation runs at a time and may take as long as it needs. One
that ends in doubt, or five whose owner died, leave the effect `unknown`: the task waits, `unresolved` lists it, and `resolve` records what a person or a program found out.
Time never decides it.

`effect.key` is the store's random identity, the task, the effect's number and a digest of its operation and payload. It is the same for every attempt and
never stands for another request. `effect.fence` grows with every owner; a service that keeps the highest one it saw can refuse a stale owner.

Cancelling revokes an effect that has not started, waits for one in flight, and reconciles one in doubt. If the doubt
stays, the cancelled task is told so instead of waiting.

**Not promised:** that an effect happens exactly once. A `Keyed` effect against a service that ignores the key, or a
`Repeatable` one that is not, will be repeated.

## Observation

`xd.observe.tasks(db)` and `xd.xsh observe STORE [--jsonl]` report every task of a store, live and finished, in
identity order, as one element each in the `xd` array shape of XFX's `session.observe/v1`: `xfx observe --json`
embeds the elements unchanged. The command prints one compact JSON object per line. Reading uses an ordinary
connection and only SELECTs: it takes no gate lock, does not wake the owner and writes nothing. A missing,
foreign, older or readable-by-others file is refused as on any other open.

```json
{"task_id": "turn-1", "kind": "xfx.turn", "version": 1, "phase": "sleeping", "verdict": null,
 "wake_reason": null,
 "waiting": {"signals": ["permit-7"], "children": [], "deadline": 1700000000000, "parked": true},
 "recovery": {"attempts": 0, "restarts": 0, "generation": 3, "fence": 3},
 "effects": [{"key": "<identity>/turn-1#1.<digest>", "operation": "provider.submit",
              "state": "unknown", "note": "reconciliation did not finish", "resolution": null}],
 "revision": 4, "checkpoint_digest": "sha256-hex"}
```

- `phase` is one of `ready`, `joining`, `sleeping`, `performing`, `closing`, `done`; `verdict` is `null` until a
  verdict is decided. `wake_reason` is the stored wake `{cause, names}` when the task has one, otherwise `null`.
- `waiting.signals` and `waiting.children` come from the stored wait of a joining or sleeping task, and are empty
  otherwise. `waiting.deadline` is the task's stored due time in epoch milliseconds: a sleep's deadline, the time
  an effect starts or retries, or `null`. `waiting.parked` is true while it joins or sleeps.
- `recovery.attempts` is the attempt count of the task's latest effect (`0` when it has none). `restarts` is the
  task's unclean-restart count. `generation` is the store's current generation, and `fence` equals it: xd records
  only the current generation, not the one each effect started under, and every new owner raises it.
- `effects` has every effect of the task, oldest first. `key` is the same stable key `next` hands out:
  `<identity>/<task>#<number>` plus `.<digest>` when the row has a digest (rows from the first schema have none).
  `operation` is the requested operation. `note` is the stored note. No payload, input, checkpoint or result is
  reported.

| Stored state | Reported `state` | `resolution` |
| --- | --- | --- |
| `pending`, `started` | `pending` | `null` |
| `doubt` | `doubt` | `null` |
| `unknown` | `unknown` | `null` |
| `applied` | `applied` | `null` |
| `rejected` | `rejected` | `null` |
| `dropped` | `not_applied` | `null` |
| `uncertain` | `resolved` | the effect's `note` |

- `checkpoint_digest` is the SHA-256 hex of the stored checkpoint JSON text, `null` when there is no checkpoint.
- Missing values are `null`, never `0`; the view contains no payload, checkpoint, result or secret.

## Ownership

One process owns a store: it holds a kernel lock on `STORE.owner` and has the highest generation number. Every write of
an owner checks its generation in the same transaction, so an owner that lost its lock unnoticed cannot commit, start an
effect or mark the store clean. `submit`, `signal`, `cancel`, `resolve`, `prune` and `backup` need no ownership.

An owner runs one turn at a time. Work that should overlap belongs in children, and an owner may start several `Perform`
turns before it settles the first. Ready tasks and due effects are handed out in the order in which they became ready.

## Storage and its assumptions

SQLite with a write-ahead log, `synchronous = FULL`, and full device flushes on macOS. A call that returned is on the
disk, given a local filesystem and a disk that keeps what it acknowledged. Network filesystems are not supported.

**Backups.** `backup` marks its copy, and opening the copy restores it. The original may have gone on after the backup, so a
restored store trusts nothing about effects that it does not know to have ended. Every pending effect, every effect in
flight when the original stopped, and every new one begins in doubt: `Keyed` and `Repeatable` effects run, a `Once` effect
is reconciled first, and cancelling reconciles instead of assuming that nothing happened. An effect already `unknown` stays
`unknown` and waits for `resolve`. The store keeps its identity, so a service recognises a request that the same task makes again at the same place in its
history. If signals now arrive in another order, the task may ask for the same thing under another number and so another
key. Where that matters, put a name of your own, such as an invoice number, into the payload and reconcile by it.

The fence jumps to the wall clock in milliseconds, above the owners of an original that was never restored itself or whose
clock was right when it was. All this lasts as long as the store does.

Signals, tasks and cancellations that arrived after the backup are gone; send them again. Never run the original beside
the copy. A copy made by other means, such as `cp` or a disk snapshot, has no mark and gets none of this: use `backup`.

xd runs on Linux (x86-64 and arm64) and macOS (arm64), where the pinned XSH has releases. It handles no signals: a stop by
SIGTERM is a crash, and a crash loses nothing that was acknowledged.

After an unclean stop the file is checked before use and refused if damaged. Files of other programs, newer schemas and
files that others can read are refused untouched. Only an owner migrates a schema.

Checkpoints, inputs, signals and results are stored as plain JSON. **Do not put secrets in them**; store a reference.

| Limit | Value |
| --- | --- |
| Encoded value or note | 64 KiB |
| Name | 64 bytes |
| Tree | 16 levels, 1024 children each |
| Signals of one task that it has not waited for | 256 |
| Live tasks before `submit` refuses | 100,000 |
| Attempts of one effect | 100 |

A decision of `NotApplied` on an `unknown` effect allows one more attempt, so repeated decisions raise the bound past 100.

A value over the limit is refused. If it is the result of an effect, the turn stays open and the owner settles it again with
a reference. A task that joins all its children gets their results in one value, at most 64 MiB.

Ended tasks stay as receipts. Opening a store reads every task and effect, so its time grows with them. `prune` deletes everything below an ended root and keeps the root, whose name must never be
admitted again.

## State home

The runtime takes an explicit store path and keeps no hidden global store. Applications that want a canonical
default use `xd.state`:

| Name | Path |
| --- | --- |
| state home | `XD_STATE_HOME` when non-empty, else `XDG_STATE_HOME/xd` when non-empty, else `HOME/.local/state/xd` |
| `interactive` | `STATE_HOME/interactive.sqlite` |
| `fleet` | `STATE_HOME/fleet.sqlite` |

`XD_STATE_HOME` is the reserved override. An empty value falls through to the next source; when all three are
unset or empty, resolution fails with an invalid error. Stores are private: `interactive.sqlite` and
`fleet.sqlite` have mode 0600 like every store, and the state directory is created with mode 0700 when adoption
first needs it and is absent. An integrating application may pass any path to the runtime; these are defaults
offered to it, not a global store.

`xd.state.adopt(canonical, legacy)` is the explicit copy-on-first-use migration boundary:

| canonical | legacy | Answer |
| --- | --- | --- |
| exists | any | `Already`: canonical and legacy are untouched |
| missing | missing | `Absent`: nothing is created |
| missing | exists | `Copied`: `legacy` is copied into `canonical` by `runtime.backup` |

`Copied` is a backup copy, not a move: xd never moves, deletes or edits the original store, never overwrites
`canonical`, and a damaged or foreign legacy file fails leaving no canonical store. It reads the legacy store
through a connection that takes no ownership and no gate lock, so a live owner may keep running during the copy.
Because the copy is a backup, it is marked restored and opening it restores it: its fence is above the original's
and effects the original may have done since are in doubt there (see Backups). Never run the original beside the
copy; stop the original, run the copy, and archive or delete the original yourself.

The CLI resolves `interactive` and `fleet` as store names: `xd.xsh path NAME` prints the canonical path and
`xd.xsh adopt NAME LEGACY` performs the copy and prints `{answer, target}`. Any other store is an explicit path,
including `./interactive` when a file of that name is meant.
