# The subagent-bridge split: what XD owns

**2027-01-01.** The principal resumed XFX and XD for the XFX + XD adoption campaign: complete production
replacement of FX, Pi, Codex and `subagent-bridge` by native XFX + XD, with Claude Code remaining native.
G6/G7 are not approved and no live-provider check runs. No production default changes.

The usr retirement assessment found that XFX's native `subagent` tool only does synchronous
`spawn`/`resume`/`list`, while `usr/tools/subagent-bridge` carries worktree leases, detached supervision,
scoped admission, steering, questions, ownership handoff, cancellation and provider fallback. Those
responsibilities are split three ways:

| Owner | Responsibility |
| --- | --- |
| Native XFX | The delegation engine: background and parallel child turns with durable records, steering, questions, cancellation, ownership handoff, resume and rollback; scoped worktree admission and enforcement; tier/route pinning, fallback, usage-limit cooldown; usage rows and receipts |
| XD | Durable state and recovery behind delegation: worktree leases that outlive the process, detached worker supervision records (launch, status, log, resources, cancellation), durable admission and scope records, and the existing XD lane (`xd_driver` through the owner program) |
| usr | Declarative policy and a thin adapter only: `harnesses.json` defaults, policy projections, MCP/owner/boss compatibility, the frozen corpus and ledger; the direct API Pi route stays until a native XFX equivalent qualifies |

## usr bridge modules in XD's share

The usr captain's inventory lists these modules for XD (BR-01… items, to confirm before the corpus is
frozen):

| usr module | Today | XD durable equivalent |
| --- | --- | --- |
| `worktree_lease.xsh` | a directory `.active-worktree-<sha256(cwd)>/owner.json` under the bridge state dir; claim by `mkdir`, release by removal; a crashed worker leaves the lease held | a lease record in the xd store: one holder at a time, the holder and its generation committed, held across the holder's death, changed only by an explicit commit |
| `worker_start.xsh`, `bridge_access.xsh` | admit a new worker session: switches, route plan, native-parent and delegation refusals, lease claim | admission decisions stay pure over usr's declarations; the admitted lane, its target and its lease are recorded durably in one xd transaction |
| `scope_check.xsh`, `lane_git.xsh` | git reads deciding whether a lane stayed on its branch and inside its writable paths | inputs (base, writable paths) in the task input and the check result in the checkpoint, so a restarted driver re-derives instead of remembering |
| `host_admission.xsh` | cgroup leaf budget for a worker (host-local) | host-local, not durable: the same leaf-per-worker rule stays in the owner program that starts the worker; the leaf name is recorded in the record |
| `process_supervisor.xsh`, `fx_supervision.xsh`, `process_table.xsh`, `process_tree.xsh` | a detached supervisor process watches one worker, bounds its output, records the receipt and stops its process | a supervision record task in the xd store: launch is a non-repeatable effect, stops are compensating effects, exit and resources are committed observations, polling is a deadline; a dead owner is replaced by the next owner and the process is reconciled by identity, never relaunched blindly |
| `worker_launch.xsh`, `worker_log.xsh`, `worker_resources.xsh` | per-worker launch, log offsets and resource samples kept in the session record and state directory | the worker task's checkpoint (launch identity, log path and offsets, last resource sample) and its effects |
| `xd_lane.xsh`, `xd_cli.xsh`, `xd_owner.xsh` | already the XD durable driver lane (`xd_driver`, one short owner process per call) | unchanged: this is the pattern the other records follow |
| `shell_guard.xsh`, `native_guard.xsh`, `pi_child_guard.xsh` | tool-call guards shared with Pi and the Claude Code hook | pure decision functions, not durable state: XFX's own permission rules replace the Pi/FX guards; the Claude Code hook and the route check stay usr's declarative adapter |

## What xd will provide

xd's charter stays: tasks, waits and effects whose state outlives the process; it knows nothing about
models, prompts, tokens, agents, fleets, claims or policies; one SQLite store, one owner, no server or
daemon; XSH only; it imports nothing from xfx or usr.

The durable records are task kinds over the existing runtime, in one XD module shipped here (not in usr
or xfx), driven by the same pattern as `xd_driver`: one short owner process per call opens the store with
the kinds, admits the root task once, drives it and closes.

- **Lease record** (`xd.lease`, version 1). Input: the lease name (the worktree identity digest) and the
  cwd. Checkpoint: the current holder, its generation and when it was claimed. Claim, release and
  takeover are explicit commits; `submit` admits the record once per name; the generation is the fence a
  late holder is refused against. A holder's death leaves the lease held: a new owner releases or
  re-attaches it by commit, never by deleting a file.
- **Worker supervision record** (`xd.worker`, version 1). Input: the worker name, program, arguments, cwd
  and the lane it belongs to. Checkpoint: phase (`ready`, `running`, `exited`, `stopped`, `failed`), the
  launch identity (pid and start time), the log path and offsets, the last resource sample and the exit
  result. `launch` is an effect with policy `Once`: the reducer reconciles a doubtful launch by process
  identity and never starts a second copy. `stop` is the compensating effect of cancellation. Polling is
  a deadline (`SleepUntil`), not a process: with no owner running nothing polls; the next owner asks
  `next`, re-checks identity and continues. `xd.xsh cancel` reaches the record; `xd.xsh unresolved`
  lists a doubtful launch or stop for `resolve`.
- **Admission and scope record** (`xd.lane`, version 1). Input: tier, base revision and writable paths,
  the admitted target and lease name. Checkpoint: the admission result and the last scope check. The
  record is one transaction with the lease claim, so a lane cannot exist without its lease or the lease
  without its lane.

What stays out of xd: policy declarations and route tables (usr), permission rules and tool-call
decisions, prompts, steering, questions and provider routing (XFX), cgroup manipulation (the owner
program on the host). xd records their outcome; it does not decide them.

## Confirmed with the usr captain (2027-01-01, draft BR items, not yet frozen)

- **BR-02 Durable worktree lease (`xd.lease`)**: one holder at a time per worktree; the lease outlives
  the holder process (a killed worker's lease is recovered by explicit commit, not by timeouts alone);
  lease state changes only by explicit commit; release on session settle; concurrent contenders are
  refused. Incumbent: `worktree_lease.xsh` and `session_settle.xsh`.
- **BR-03 Detached worker supervision and durable recovery (`xd.worker`)**: launch as a `Once` effect
  reconciled by process identity (never double-spawn), stop as compensation, exit status, resources and
  log offsets committed as observations, polling expressed as a deadline; a worker survives parent loss
  and is observed and recovered from the store alone. Incumbent: `process_supervisor.xsh`,
  `fx_supervision.xsh`, `process_table.xsh`, `process_tree.xsh`, `worker_launch.xsh`, `worker_log.xsh`,
  `worker_resources.xsh`.
- **BR-04 Lane admission in one transaction (`xd.lane`)**: the scope check result (base revision,
  writable paths, branch) plus lane and lease committed together or not at all; a refused scope creates
  nothing. Incumbent: `worker_start.xsh`, `scope_check.xsh`, `lane_git.xsh` (admission half).

Callers: the thin usr adapter, and XFX once its native async delegation engine lands, call the XD kinds
directly; no separate bridge execution engine. `subagent-bridge xd-run` / `xd-drive` stay the
compatibility surface through the transition. Guards are pure decisions (no XD item) and host admission
stays host-local (BR-14). BR-01 and BR-05…BR-08 are XFX's; BR-09…BR-14 are usr's. The corpus names no
JSON field for BR-02…BR-04; the acceptance is behavioural, and the kind checkpoints' field names are
owned here and by the tests. A "live run" in the acceptance means a real short owner process and a
scripted child process on this host, not a live model provider.

## Milestones

1. Record the split here and in the roadmap; confirm BR items with usr captain and the XFX captain.
2. Lease and worker supervision kinds with frozen cases and controls: one holder at a time, crash of the
   holder and of the owner, doubtful launch reconciled by identity, stop as compensation, log offsets,
   resource samples, cancel and resolve.
3. A scripted end-to-end fixture: admit a lane, claim its lease, start a scripted child through the
   supervision record, kill the owner, recover, stop it, release.
4. Hand the interface to XFX and usr for the native delegation engine; no usr bridge module is removed
   by XD.
