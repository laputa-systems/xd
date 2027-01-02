# Durable delegation records: `xd.lease` and `xd.worker`

The durable state and recovery behind delegation, as tasks over the xd runtime. They carry the XD share of the
XFX + XD replacement of `subagent-bridge` ([subagent-bridge-split](subagent-bridge-split.md)): BR-02 durable
worktree lease, BR-03 detached worker supervision and durable recovery, BR-04 lane admission in one transaction.
The runtime stays generic: nothing here knows about models, prompts, providers or policies. The caller still
decides [what xfx owns](xfx-boundary.md): scoped admission policy, steering, questions, ownership handoff and
provider routing.

The module is `xd/delegate.xsh`. One owner process at a time opens the store with `delegate.kinds()` and calls
`delegate.drive(owner, name, options)`; a caller that keeps a store of its own never runs a daemon.

## Kinds

`delegate.kinds()` returns both kinds at version 1:

| Kind | Record | Purpose |
| --- | --- | --- |
| `xd.lease` | One root per worktree, named `w_<first 48 hex of sha256(cwd)>` | Holder, epoch, lane (target, base, writable paths, branch) and the scope verdict |
| `xd.worker` | One child of its lease record, named by the caller | Launch identity, polling, log size and resource sample, stop on cancellation |

A worker is a child of its lease, so one tree holds the lane and its workers: `xd.xsh cancel STORE w_... reason`
reaches every worker below the lease, each worker runs its compensating stop effect first, then the lease ends.

## `xd.lease`

Input (`LeaseInput`): `{v: 1, cwd, holder, target, base, writable: [..], branch: Str?, scope_ok: Bool, reason: Str?}`.
The caller computes the scope verdict (`scope_ok`) itself and records it. The first `Advance` commit is the claim:
it writes `state: "held"`, `epoch: 1`, `holder`, `target`, `base`, `writable`, `branch` and `claimed_at` in one
transaction. When `scope_ok` is false the commit writes `state: "free"` with `holder`, `target`, `base` and
`branch` null and `refused: <reason>`: a refused scope creates no lane. A later claim, release or takeover is a
`LeaseCommand` delivered with `delegate.send(db, task, LeaseCommand(v: 1, kind, body), now)`, which signals under
the one key the record waits on (`awaiting_key(db, task)` returns it):

| `kind` | `body` | Effect |
| --- | --- | --- |
| `claim` | `Claim{holder, target, base, writable, branch, scope_ok, reason}` | On a free record: a held lane at `epoch + 1`, or a refusal when `scope_ok` is false. On a held record: refused, `refused` names the holder; the holder and epoch stay |
| `takeover` | `Takeover{epoch, holder, target, base, writable, branch, scope_ok, reason}` | Only when the record is held and `epoch` equals the current one: a held lane for the new holder at `epoch + 1` (or a recorded refusal when `scope_ok` is false). A stale epoch is ignored |
| `release` | `Release{epoch, holder}` | Only when the record is held, the epoch and the holder match: `state: "free"`, the holder and lane cleared, the epoch kept for the next claim. Anything else is ignored |
| `worker` | `WorkerRequest{name, argv: [program, args...], cwd, log, poll_ms: Int?}` | Only when a lane is held and `name` is a valid child name: creates the `xd.worker` child `w_.../<name>` whose holder is the lane's holder. Otherwise `refused` is set and no child is created |

Each key carries one command: the checkpoint's `awaiting` number names the key `cmd-<awaiting>` the record parks
on, and every commit advances it. A command under an earlier key is already consumed (`conflict`). A signal sent
with `runtime.signal` under a later key is retained by xd, like any signal sent before its wait, and would be
consumed when the record later awaits that key: use `delegate.send`, which always addresses the awaited key. A
value under the awaited key that is not a `LeaseCommand` envelope at all, a malformed body, or an unknown `kind`
is refused: the record stays as it was (holder, epoch and lane unchanged), records the reason in `refused` and
moves on to the next key. Cancelling the lease ends it
cancelled with `{v: 1, phase: "cancelled", epoch, holder, target, base, branch}` (the lane fields are null when no
claim was committed); its live workers are cancelled first by the runtime.

## `xd.worker`

Input (`WorkerInput`): `{v: 1, lease, holder, epoch, argv: [program, args...], cwd, log, poll_ms: Int?}`. The holder
and epoch are those of the claim that admitted the worker; a worker admitted at epoch 1 never releases a later
claim at epoch 2.

A worker's checkpoint (`WorkerState`) carries `phase` (`launching`, `running`, `checking`, `stopping`), the launch
identity (`pid`, `start` = the process start time in ms), `log`, `exit` (the exit-status file, `<log>.exit`),
`poll_ms` (clamped to 20 ms to 60 s, default 1000), `since`, the last observed `log_bytes` and an optional
`rss_bytes` sample.

1. **Launch** (`worker.launch`, policy `Once`, one attempt). The driver starts the program under `/bin/sh -c` in
   a new session (`setsid`, so its process group id is the pid) with stdout and stderr redirected to `log` (the
   file is created or truncated at launch). The command line carries the launch marker `xd-worker:<effect.key>`,
   and the wrapper writes the exit status to `exit` after the program ends. The settle value is `{pid, start,
   exit}`: `start` is the process start time in ms; when the process already ended before its identity was read,
   `start` is null and `exit` carries its status, and the worker ends completed with `phase: "exited"`. When the
   pid is not yet listed and no exit status is written, the launch settles `Doubt` and the reconcile looks for the
   marker again. The host must provide `process.list()`: on a host that lists no processes the launch returns
   `NotApplied` without starting anything.
2. **Poll** (`worker.poll`, policy `Repeatable`). After the launch settles the worker sleeps until its next poll
   deadline (`SleepUntil`, no resident supervisor). Each poll checks the recorded identity (`pid` and start time):
   a different start time means the pid was reused and the worker is gone. Alive → commit `log_bytes`, `rss_bytes`
   and sleep until the next deadline. Gone → end completed with `{v: 1, phase: "exited", pid, start, exit,
   log_bytes, rss_bytes, cpu_ms}`; `exit` is read from the status file, null when the process was killed.
3. **Cancel / stop** (`worker.stop`, policy `Once`, one attempt). A cancelled worker whose process may be running
   performs `worker.stop` as its compensating effect: the driver looks the recorded identity up, and only when it
   still matches signals the process group and the process with `KILL`. It settles `{stopped, gone, reused}`:
   `stopped: true` when it signalled; `stopped: false, gone: true` when the process was already gone;
   `stopped: false, reused: true` when the pid now names another process, which is never signalled. The worker
   then ends cancelled with `{v: 1, phase: "stopped", pid, start, stopped, gone, reused, log_bytes}`. A cancelled
   worker that never launched ends cancelled with `phase: "cancelled"`.
4. **Doubt and reconciliation**. A death between a spawn and its settle leaves the launch in doubt. The next owner
   gets `Reconcile`: the driver scans the process list for the launch marker in a command line. Found → `Applied`
   with that process's identity (never a second spawn). No marker and no exit-status file → `NotApplied`, so the
   single attempt is spent and the worker ends failed (`phase: "failed"`, `note` starting `gave up after 1
   attempts`). Found exit status without a process → `Applied` with the exit code. On a host that lists no
   processes the reconcile answers `Doubt` rather than claiming nothing happened. A doubtful stop is reconciled the
   same way: still running → `NotApplied`, so the worker ends cancelled with `stopped: false` and the caller sees
   that the process is still there; gone → `Applied` (`gone: true`); a reused pid → `Applied` (`reused: true`).

Identity is `pid` plus the recorded start time in ms from `process.list()`. A missing start time is never a
wildcard: a poll with no recorded start is rejected (the worker ends failed with that note), and a stop with no
recorded start signals nothing (`Rejected`). A zombie or dead entry (`Z`, `X`) counts as gone. `stop` signals the process group and the
process only when the identity still matches, and reports whether a signal was delivered, whether the process is
gone, and whether the pid now names another process; a pid reused between the identity check and the signal can
still be signalled (check-then-signal), as with any pid-based kill.

One effect row is written per poll observation for the worker's lifetime; a long-lived worker with a short
`poll_ms` grows its effect table. Choose `poll_ms` accordingly (the default is one second).

## `drive`

`delegate.drive(owner, name, options)` loops over `runtime.next` until task `name` is done or the store is idle.
It handles every `xd.lease` and `xd.worker` turn in the store, so a wake for another record of the same store is
settled too. `Options{stop_on_idle, store_path}`: `stop_on_idle: false` parks on the store's gate (when
`store_path` is set) or sleeps until the next deadline; `stop_on_idle: true` returns an idle `Report` instead.
It returns `Report{status: "done" | "idle", kind, verdict, outcome, due}`; `outcome` is the decoded final value.

When the watched task is a worker that finished (completed, failed or cancelled) the driver releases its lease if
the lease is still held by the worker's holder at the worker's claim epoch: it sends a `release` command with that
epoch and holder, and drives the lease until it is parked again. A lane released and claimed again at a higher
epoch is not freed by an older worker ending. A lane with several workers is released by its holder through `send`
when the session settles; the driver only releases for the single worker it watched.

`delegate.perform(effect)` and `delegate.reconcile(effect)` are exported for an owner loop of a consumer's own:
they run one `worker.launch`, `worker.poll` or `worker.stop` effect and answer with a `model.Finding`.

## Example

```xsh
use time
use xd.delegate
use xd.model
use xd.runtime

let owner = runtime.open(store_path, delegate.kinds())?
let lease = delegate.lease_name(cwd)
let _ = runtime.submit(owner.db, model.Child(name: lease, kind: delegate.LEASE_KIND, version: 1,
  input: delegate.LeaseInput(v: 1, cwd: cwd, holder: "h1", target: "xfx", base: base, writable: ["src"], branch: "lane-1",
    scope_ok: true, reason: null)), time.now())?
let _ = delegate.drive(owner, lease, delegate.Options(stop_on_idle: true, store_path: null))?   # the claim commit
let worker = delegate.WorkerRequest(v: 1, name: "w1", argv: ["/bin/sh", "-c", "make test"], cwd: cwd, log: log, poll_ms: 1000)
let _ = delegate.send(owner.db, lease, delegate.LeaseCommand(v: 1, kind: "worker", body: worker), time.now())?
let _ = delegate.drive(owner, lease, delegate.Options(stop_on_idle: true, store_path: null))?   # creates the child and launches it
let report = delegate.drive(owner, f"{lease}/w1", delegate.Options(stop_on_idle: false, store_path: null))?  # until the worker ends
runtime.close(owner)
```

## Evidence and limits

- Tests: `tests/delegate.xsh` (23 frozen cases in `conformance/cases.json`), checking the runtime's state laws
  after every drive, with real processes: launch and
  exit status, cancel of a process group, a doubtful launch reconciled to one process, an unperformed launch
  reconciled not applied, a stop that never ran leaving the process and saying so, identity mismatch never
  signalling, a lease cancellation reaching its workers, a killed worker observed exited, and an owner process
  killed with SIGKILL and a new owner recovering and stopping its worker. `d_witness_two_lanes_takeover_and_cancel`
  is the witness-shaped case: two lanes admitted, the parent's holder taken over at epoch 2, the old worker stopped,
  a new worker admitted under the new holder, the other lane cancelled, and the lane released when its worker ends.
  Controls for the rules are in `conformance/controls.json`.
- Packaging: `xsh dev/package.xsh [--xsh PATH]` builds the archive from `git archive HEAD` (never the working tree),
  writing `out/xd-modules-<12 hex of HEAD>.tar.xz` (top level `xd/` and `xd.xsh`, so the unpack directory is the
  `XSH_MODULE_PATH` entry), its `.sha256`, and `out/xd-modules-<sha>.files.sha256` with one sha256 per file (independent
  of tar metadata, for a consumer pinning files). It then unpacks the tarball, checks every manifest line against the
  unpacked bytes, and drives a `xd.lease` claim and `xd.xsh check` through it with PATH's `xsh` (the pinned runtime),
  and also with the consumer runtime given as `--xsh PATH` (for the XFX archive's `bin/xsh` or usr's `9dd90cb`). Verified
  with the pinned `12ec751eb`, the XFX `release-41c429e` archive's `bin/xsh` and usr's pinned `9dd90cb`.
- Qualified against XFX's shipped `release-41c429e3654dea999a0dd7c88a223bd7b2a81dbc` archive (darwin-arm64) with
  its opt-in adapter `integrations/xd` from xfx `41c429e`: `integrations/xd/tests/delegate.xsh` passes 9/9
  scenarios (`claim`, `worker_turn`, `release_late`, `scope_refusal`, `second_child_refused`, `cancel_xd`,
  `cancel_action`, `takeover`, `crash_recovery`) with `xd` main `6dea363` on the module path; the archive does
  not ship the adapter (usr bridge adoption is usr's).
- Runs under usr's pinned XSH `release-9dd90cb10f2abd04420fc06fe99a5418b279f99a` as well as the xd-pinned
  `release-12ec751eb`: a claim, a worker launch to exit and `xd.xsh cancel` on the record were exercised on
  `9dd90cb` with `xd` main `6dea363`.
- The process identity is `pid` plus the start time in milliseconds from `process.list()`; a host that lists no
  processes cannot launch a worker (`NotApplied`, nothing started), and its polls and stops answer `Rejected` or
  `Doubt` instead of guessing.
- `KILL` ends the worker's process group and session (the wrapper leads it); a descendant that starts its own
  session escapes, as with any process-group kill.
- The exit status is written by the wrapper to `<log>.exit` after the program ends; a worker killed by a signal
  has no status file and reports `exit: null`.
- A worker's name is the child name: `[A-Za-z0-9][A-Za-z0-9._-]*`, at most 64 bytes; the same name twice under one
  lease is refused by the runtime as a duplicate child and faults the lease record, so choose a fresh name per
  worker.
- The driver does not pool or supervise across hosts: one owner process per store.
