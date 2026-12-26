# Controlled fleet pilot (D6)

`dev/pilot.xsh` runs D6: a bounded fleet pilot in one isolated namespace on a real host, using the real
usr admission, claim, lease and owner endpoint, comparing the incumbent usr coordinator with FX 0.0.21
against the real `xfx acp` worker artifact and the optional durable xd owner (`xfx.turn`, XFX's
`integrations/xd/src/xd_driver.xsh`). The production coordinator and FX default stay the rollback: the
pilot touches only the namespace it creates, never `~/.local/bin`, `~/.local/state`, `~/.fx`, a real
repository or usr/xfx checkouts.

```sh
eval "PATH=$(dev/acquire):$PATH"
xsh dev/pilot.xsh --check-deps
xsh dev/pilot.xsh --all --namespace ~/tmp/xd-d6/run1 \
  --usr-src ~/tmp/xd-d6/src/usr --xfx-src ~/tmp/xd-d6/src/xfx   # exported pinned trees
xsh dev/pilot.xsh --all --namespace .work/tmp/run1               # from Git checkouts at ~/repos
```

## Pins (threadripper, linux-x64)

| Component | Pin |
| --- | --- |
| XSH / XSHT | `52c07face589edfd1638557c3671e714f11185bc` (`sources.lock.json`; xfx `ecbd186`) |
| usr | `1ec3e4215d4f5e2a60fc29f5590baead0e47f243` (frozen in usr PR joshuarli/usr#383 `docs/verification/xd-d6-usr-evidence-2026-12-26.md`) |
| usr runtime XSH | usr runs its own pinned runtime `5490e600653dcc7ff29de5d278e29ed51073e8ac` (`usr/bootstrap/xsh-runtime.lock`): x86_64-linux-musl digest `29f485292fca0027849ba3aa24d483640c24e86cdc0addf8615c1742e8c7d888`, darwin-arm64 `64a277b8b14d560ed4d0856e133bc301473e05cefa9fd6c0d1e0c99507d2a896`, aarch64-linux-musl `f5078fac8cb23afba9dc453ddc77bef3b463e0a7a53e11c3c7b7c4d174018863`. The lab seeds `cache/usr-xsh/<digest>` from `~/.cache/usr-xsh` (or copies the running xsh when its sha256 matches), requires it (`cache_seeded=true` in the evidence) and records the digest as `usr_xsh`; it must be present before the run (for example from a usr `dev/acquire` or `sh sync`). |
| xfx | `ecbd186d4744baf7c41ac82f1482907071f65b92` (the tree of the common 52c07fac pin; xfx `main` moved on afterwards); artifact built by `dev/artifact.xsh` with the 52c07fac xsh |
| xfx artifact | linux-x64 `3c4c7497ceee75e70de628416abda64290f486272ff97ca1bdc29fc591f3f4d6` (10,572,928 B); darwin-arm64 `fac287f1fea0c8f2cd4cd8bc5eaea0d1adbf7f34814abe935de9e2cf765727dc` (7,972,112 B) |
| xd | `feat/d6-pilot` head (PR #16; main `eb10324` merged); `dev/pilot.xsh`, `fixtures/pilot.xsh` and this page are its additions |
| FX (incumbent) | 0.0.21; linux-x64 `689b2a5a3158c272019575c345a5735f172e3e1e64352b5a851f5d6abed30845`, darwin-arm64 `dd461d7fc59a1bb9c5ce2be2c2da88ded36b106a4bdcb491d6a39305dfb67597` |
| XMCP modules | `5a3a2660d4c753d26903ddb1c12cc4170b0d530cb4f9765d1a3038bac010daeb` (checked before artifact build) |

## Namespace and lab-only changes

`DIR` must be fresh: `home/<lab>/` (scratch HOME: `checkout/` copied usr tree, `repository/` with lane
worktree `.work/wt/a`, state `repository/.work/worker-bridge`, `.local/bin/{fx,usr-hook}`, `tmp/`),
`cache/usr-xsh`, `tmp/`, `usr/` (usr export), `xfx-src/` and `xfx/` (xfx export and unpacked artifact),
`xd/` (copied `xd/` and `xd.xsh`), `evidence.jsonl`. A scripted OpenAI chat-completions server on
127.0.0.1:0 is the only model. Lab-only edits in the copied checkout: `policy_data.xsh` points FxGo and
baseUrl at loopback and (pilot mode) pins the wrapper's sha; `policy_json.xsh` drops the FX login; the
provider lists in `session_record.xsh`/`fx_worker.xsh` accept `omlx`; in pilot mode `fx_worker.xsh` adds
the writer tools list and lowers `MAX_STEPS` to 20 and `WALL_MS` to 120000, and `$HOME/.local/bin/fx` is
a wrapper (`--version` -> `0.0.21`, `hook` -> 0, else `exec` the real xfx artifact). `usr-hook`
denies commands containing `rule-denied`. Real host admission (`agent-admit` cgroup leaf) is used when
the lab `agent-admit` probe succeeds; otherwise `USR_ADMISSION=off` as usr's tests do. Every spawned
handle and lab is tracked: `cleanup_all` (a `defer` in each scenario and after the loop) kills leftover
child processes and drops the lab cgroup leaves on failure paths too, and `build_namespace` asserts the
installed FX binary's sha256 equals the 0.0.21 pin for the host.

## Scenarios and results (threadripper, 63.2 s total, admission=real)

Each scenario asserts its counters (`pilot.same`/`pilot.expect`), including the owner generation jumps in `coordinator_kill`, the incumbent resume ending `succeeded` in the same native session, and zero accepted stale or duplicate effects. After `xfx acp` is SIGKILLed the pilot resume ends `failed` with a `protocol` error on the D6 pin `ecbd186`; with xfx `c56bf12` it ends `succeeded` in the same native session with `turn_interrupted` and `turn_committed` recorded and no replay (see the step-2 rerun below; the scenario asserts whichever behavior the artifact under test has). A captain rerun on threadripper at the branch head (with the review fixes: counter asserts and lab cleanup) passed 7/7 with `code=0`, `admission=real` and `usr_xsh=29f48529...`; the pre-review head `c29bd49` also ran 7/7 in 59.4 s.

| Scenario | Pilot counters | Incumbent counters |
| --- | --- | --- |
| `baseline` | usr start -> `xfx acp`: succeeded, claim met, changed `pilot.txt`, 1 admission, 0 leases, step budget (`MAX_STEPS`) 20, `end_turn` | usr start -> FX 0.0.21: succeeded, claim met, changed `pilot.txt`, 1 admission, 0 leases |
| `coordinator_kill` | SIGKILL xd owner mid provider request; restart idle (generation asserted to advance); unknown 1 -> resolve not-applied; next owner generation asserted to advance again (1->2->3); recovered outcome equals calm (`end_turn`, same text and usage) | SIGKILL usr MCP owner; new owner generation 2; handoff; stale old target rejected 1; succeeded, 1 admission |
| `worker_disconnect` | SIGKILL `xfx acp` child: state failed, resume accepted; on the D6 pin `ecbd186` final failed (`protocol`: xfx refuses a session left pending by a hard kill); on xfx `c56bf12` final succeeded in the same native session (`turn_interrupted` + `turn_committed` in the session log, resumed reply asserted, marker written once, no replay); 1 admission, lease released | SIGKILL FX ACP child: state failed, resume accepted, final succeeded in the same native session, marker once, 1 admission, lease released |
| `duplicate_result` | xd submit Dup 1, conflict submit 1, signal repeated 1, differs 1, duplicate settle Stale 1, accepted duplicate effects 0 | owner steer command id twice: one `admitted` + one `result` journal entry, 2 launches, 1 steer, same receipt, 1 admission |
| `stale_owner` | old owner commit and settle Fenced after takeover (2) and after its kill (2); 0 accepted stale writes; restarts 1 | handoff refused while old owner lives 1; stale-target rejected 2; accepted 0 |
| `pending_approval` | `Await` on `permit-<sha48>`; owner killed before decision; `xd.xsh signal allow` or `deny` delivered early; allow ran 1, deny ran 0, verdict completed, 0 unapproved runs | usr shell_guard: 1 permission request allow_once; `rule-denied` blocked by usr-hook 1; allow ran, deny ran 0 |
| `uncertain_effect` | SIGKILL xd owner mid shell; unknown 1; resolve applied -> 1 marker, attempt 1; resolve not-applied -> retry, 2 markers, attempt 2; 0 blind replays | kill FX child and supervisor after side effect: `unknown_or_interrupted`; resume refused; cancel keeps the lease (dirty worktree); marker 1 |


## Rollback drill (2026-12-26 follow-up)

`--scenarios rollback` executes the rollback the D7 proposal named as a gap: one usr session (`usrw_...`) in
one lane worktree, whose pilot turn (real `xfx acp` worker through usr admission, lease and supervisor)
writes `rollback.txt` and ends `incomplete` (no acceptance line, acknowledged work on disk), then switches
mid-lane back to the incumbent FX 0.0.21 worker and completes on it. The naive switch is tried first and
fails closed: usr's `resume` reuses the pilot's native token; where admission allows the launch (macOS),
FX accepts it and then refuses the xfx session log (`protocol: FX ACP run ended without completing (stop
reason null)`), and where the shared host's cgroup budget is busy (threadripper), the resume is refused at
admission. Either way the branch asserts the pilot native session is never reused: `rollback.txt` intact,
no `finish.txt`, one admission, and (when accepted) no extra model request. The rollback then runs the
lab-only `rollback` command (below) with a FRESH native session on the incumbent target in the same
session record, lease and worktree (`attempts` 1 -> 2, one `route_switches` entry whose `previous_native`
is asserted equal to the pilot native session and whose `to` is `fx`), and continues with a lead prompt
saying the acknowledged work is kept. The scenario asserts: `rollback.txt` intact, `finish.txt` written
only by the incumbent, changed paths `["finish.txt","rollback.txt"]`, out of scope `[]`, `succeeded` with
`ACCEPTANCE: met`, one admission, lease released, 4 model requests (two pilot: the tool write and the
incomplete final step; two incumbent: the tool write and the acceptance step; the uninterrupted control
run makes 3; the incumbent prompt carries the rollback lead and the feedback and does not replay the
pilot tool call), and a final outcome vector equal to an uninterrupted incumbent control run.

Evidence (threadripper x86_64 with real host admission, and macOS arm64):

```
# threadripper x86_64, admission=real (both branches were observed there: an accepted naive resume that
# FX refused, and a run where the shared host's cgroup budget was busy and admission refused it)
d6 rollback pilot=pass incumbent=pass naive_resume=failed native_changed=true attempts=1->2 route_switches=1 model_requests=4 control=equal admission=real result=pass
d6 rollback pilot=pass incumbent=pass naive_resume=refused native_changed=true attempts=1->2 route_switches=1 model_requests=4 control=equal admission=real result=pass
# macOS arm64, admission=off (the naive resume was accepted, then FX refused the xfx session)
d6 rollback pilot=pass incumbent=pass naive_resume=failed native_changed=true attempts=1->2 route_switches=1 model_requests=4 control=equal admission=off result=pass
```

The naive branch emits what happened: when accepted, `{"accepted":"true","state":"failed","note":"protocol:
FX ACP run ended without completing (stop reason null)"}` and the branch asserts the failed resume made no
extra model request (2 pilot requests still); when refused at admission, `{"accepted":"false","state":
"refused","note":"...host budget busy..."}`; in both cases `rollback.txt` stayed intact, `finish.txt` was
not written by the naive switch and the session was still one admission.

What needs a usr-side hook. Rollback cannot be done with usr 1ec3e421 alone: `resume` always resumes the
session's recorded native session, and the pilot native session belongs to xfx. The lab-only hook is a
parent-only `worker_rollback` command in the copied checkout (commands.xsh, worker_command.xsh, cli.xsh,
worker_control.xsh, worker_launch.xsh): same preconditions as `resume` (settled, in scope, not active or
interrupted, attempt limit + extensions respected, incumbent route enabled, pinned and available), then
`attempts + 1`, a `route_switches` record `{from, to, previous_native, at}` (`previous_native` is the prior
run's native session id read from its `native.json`; when a failed naive attempt has moved the session
record to its own run (which has no native record), the hook takes the `native.json` whose sibling job
record shares the prior job's `fxHome`, which identifies the pilot run and not the rollback run), and
`worker_launch.refresh`: it writes the
moving transition, spawns the incumbent target with the usual prompt plus the rollback lead and the
feedback with NO native token (a fresh upstream session), saves the new process run, and restores the
record and lease if the launch is refused. Names are `worker_rollback` / `rollback`, with the same
`CWD SESSION_ID FEEDBACK_FILE` operands as `resume`. The exact patch lives in `dev/pilot.xsh`
(`ROLLBACK_REFRESH`, `ROLLBACK_CONTROL`, `install_rollback_hook`). usr landed the same command natively as
`worker_rollback` (usr PR #403); `dev/pilot.xsh` applies the lab-only patch only when the usr source lacks
native `worker_rollback` (`native_rollback(lab)` checks `proc rollback(` in the copied
`worker_control.xsh`), so at usr revisions carrying the native command the lab uses it unchanged.

## Bounded live-provider turn harness (prepared, owner-gated; turn skipped by principal decision)

Status: the principal decided on 2026-12-26 ~14:05Z (answer to question 5244e06b) to skip the bounded live
turn and keep D7 offline-only for now. The harness remains prepared and documented here for
re-authorization; live-provider success, real token/cache numbers and native `worker_rollback` with a live
provider are **deferred by owner decision, not pending**.

`--scenarios live` runs ONE bounded live-provider turn on one prompt (`LIVE_PROMPT`: state the capital of
France and end with `ACCEPTANCE: met`) through three paths and compares them:

1. the real `xfx acp` artifact under usr admission/lease/supervisor on the `opencode-go` /
   `deepseek-v4.1-flash` route, with the worker talking only to a loopback broker in the harness process
   that attaches `Authorization: Bearer <token>` on the upstream hop;
2. the durable xd owner (`xd_driver`, `xfx.turn`) on the same route, prompt and broker;
3. the incumbent FX 0.0.21 worker through usr on the same prompt, reading the same token from a 0600 lab
   file in the lab-only copy of its auth command.

Bounds: both worker labs are the copied usr `fx_worker` pinned to `MAX_STEPS = 1` and `WALL_MS = 90000`
(the regular pilot labs use 20 steps, 120 s and the writer tools). The xfx worker lab is read-only through
the xfx root `tools = ["read_file"]` (the lab wrapper answers `hook` with exit 0, so no permission can be
asked). Released FX 0.0.21 reads a root `tools` list only from profile.json, not from root settings, so
the incumbent FX lab is made read-only through its settings permission (`edit`, `bash`, `shell`, `terminal`
all `deny`; `read`, `glob`, `grep` allowed) instead. The xd owner spec is `steps: 1`, `timeout_ms: 90000`,
`tools: ["read_file"]`, `policy: {read: "allow", "*": "deny"}`, `stop_on_idle`. There are no retries on
ambiguous effects and the harness waits 120 s per path after a 90 s worker wall. `LIVE_PROMPT` is passed as
the task brief to both worker labs (stored as the session `task` and written to `brief.txt`; `scope.json`
holds the editable paths, proof and attempt limit) and is the prompt in the xd spec.

It requires explicit consent (`--authorize-live`) because it spends provider quota; the principal had
authorized this single bounded check on an already-approved route (not ChatGPT subscription) and later
skipped it (see the status above). Token
handling: `--live-token-file PATH` (mode 0600 enforced, no group/other bits) or the default
`opencode auth export opencode | jaq -er 'first(.[] | select(.active) | .value.access)'`. The token is
never written into the evidence or the xfx and xd labs; the incumbent FX lab's lab-only auth command reads
it from a 0600 file at `home/live-fx/token` (the lab root is `home/<name>`), the only copy inside the
namespace, which is excluded from the first leak scan and removed and rescanned after the run. The loopback broker adds the bearer only on the
upstream hop and the worker request is asserted to carry no `Authorization` header; a token canary is
scanned out of every lab directory and out of the evidence file, and the summary line is asserted to
contain no token. Upstream defaults to `https://opencode.ai/inference/go/openai/v1`; `--live-upstream URL`
overrides the broker's upstream and the lab-only incumbent `baseUrl`. `--live-model NAME` overrides the xd
spec model and the copied usr `GO_MODEL` pin (the named model must be one xfx and the provider know; the
default is `deepseek-v4.1-flash`). `--usr-rev REV` exports that usr commit from a git checkout (default
the D6 pin `1ec3e421` when present; without it `--usr-src ~/repos/usr` still exports the pin), so the
landed usr `xfx-worker` route can be exercised at its exact commit.

`--live-selftest` runs the identical code offline against two scripted loopback upstreams
(`fixtures/pilot.xsh` `UPSTREAM_SCRIPT`), with a fresh canary token per run, and asserts the plumbing,
the no-Authorization worker requests, the canary scans, one provider request per path, the three replies
agreeing on the same text digest, the worker-lab settings bounds (xfx lab `max_agent_steps` 1 and
`tools` `["read_file"]`; FX lab `max_agent_steps` 1 and permission `edit` and `shell` `deny`), and the
token-file 0600 guard (a 0644 file is refused, a 0600 file is read). It replaces only the network hop and the FX loopback lab (FX's omlx loopback profile has no auth
command); the real run keeps the incumbent FX auth command with the token file. Prepared command (the usr
captain runs the single real call on the landed usr `xfx-worker` route and trusted proxy; this harness
uses its own loopback broker as the xd-side reference for the same keyless-worker boundary):

```sh
eval "PATH=$(dev/acquire):$PATH"
xsh dev/pilot.xsh --scenarios live --namespace ~/tmp/xd-d6/live --authorize-live \
  --live-token-file ~/tmp/token-0600 --usr-src ~/repos/usr --usr-rev <landed usr commit> \
  --xfx-src ~/repos/xfx --xfx-rev c56bf126057508af6ba7ef584d0602077ff72c2a \
  --evidence ~/tmp/xd-d6/live/evidence.jsonl
```

Selftest evidence (identical code offline, canary token per run):

```
# macOS arm64
d6 live pilot=pass incumbent=pass xfx_state=succeeded xd_state=done fx_state=succeeded xfx_requests=1 xd_requests=1 token_leaks=0 admission=off selftest=true result=pass
# threadripper x86_64, admission=real
d6 live pilot=pass incumbent=pass xfx_state=succeeded xd_state=done fx_state=succeeded xfx_requests=1 xd_requests=1 token_leaks=0 admission=real selftest=true result=pass
```

## Step-2 rerun: rebuilt xfx c56bf12 artifact (pinned usr 1ec3e421, 2026-12-26)

Pins: `xsh 0.0.1 (52c07fac...)`, usr `1ec3e4215d4f5e2a60fc29f5590baead0e47f243` (exported tree, D6 pin),
xfx `c56bf126057508af6ba7ef584d0602077ff72c2a` (exported tree; artifact rebuilt by `dev/pilot.xsh` from
it: linux-x64 sha256 `458d7ea78ba2041b8dbca94a7ff710afd8ede3eb2eb58437088f0a4c0da8a19a`, 10588584 bytes),
FX 0.0.21 `689b2a5a...`, xd main `3d00c6392b1f51012d473f8c1e3e186fbd3a4de5`. Threadripper x86_64,
`admission=real`.

`xsh dev/pilot.xsh --all --usr-src .../usr --xfx-src .../xfx-c56bf12` at xd main `3d00c63` first
passed 7/8 and failed `worker_disconnect` on the old assertion `pilot resume final state: [succeeded] is
not [failed]` — the expected consequence of the xfx `c56bf12` fix. The scenario now asserts the artifact's
behavior: if the pilot resume ends `succeeded`, the scenario requires the same native session, no blind
replay (marker written once), the resumed reply, and `turn_interrupted` (`reason: interrupted`) plus
`turn_committed` in the session log; otherwise it keeps the `failed` + `protocol` assertions (verified at
the D6 pin `ecbd186` on macOS, `pilot_final=failed ... result=pass`). At head `18cda64` on threadripper
with `admission=real` the full `--all` run passed 8/8 with `code=0`:

```
d6 baseline pilot=pass incumbent=pass admissions=1,1 duplicate_admissions=0 lease_released=true,true changed=pilot.txt xfx_stop=end_turn steps=20 admission=real result=pass
d6 coordinator_kill pilot=pass incumbent=pass generations=1->2->3 restarts=2 unknown=1 resolved_not_applied=1 recovered_outcome=calm inc_handoff=ok inc_stale_rejected=1 inc_admissions=1 admission=real result=pass
d6 worker_disconnect pilot=pass incumbent=pass incumbent_after_kill=failed incumbent_resume_accepted=true incumbent_final=succeeded pilot_after_kill=failed pilot_resume_accepted=true pilot_final=succeeded no_replay=1,1 admissions=1,1 lease_released=true,true admission=real result=pass
d6 duplicate_result pilot=pass incumbent=pass inc_journal_admitted=1 inc_journal_result=1 inc_launches=2 inc_steers=1 duplicate_admissions=1 repeated_signals=1 differing_signals=1 duplicate_settle=stale accepted_duplicate_effects=0 admissions=1,1 admission=real result=pass
d6 stale_owner pilot=pass incumbent=pass inc_stale_rejected=2 inc_stale_accepted=0 inc_handoff_refused_alive=1 pilot_fenced=4 pilot_accepted_stale=0 pilot_generations=1->2,1->2 pilot_restarts=1 admission=real result=pass
d6 pending_approval pilot=pass incumbent=pass inc_permission_requests=1 inc_allow_decisions=1 inc_reject_decisions=0 inc_hook_blocks=1 inc_allow_ran=1 inc_deny_ran=0 pilot_allow_ran=1 pilot_deny_ran=0 pilot_early_signal=delivered,delivered unapproved_runs=0 admission=real result=pass
d6 uncertain_effect pilot=pass incumbent=pass inc_state=unknown_or_interrupted inc_marker=1 inc_resume_refused=true inc_cancel_released=false pilot_unknown=1 resolved_applied=1 resolved_not_applied=1 applied_markers=1 retry_markers=2 blind_replays=0 admission=real result=pass
d6 rollback pilot=pass incumbent=pass naive_resume=failed native_changed=true attempts=1->2 route_switches=1 model_requests=4 control=equal admission=real result=pass
code=0
```

Deferred by principal decision (2026-12-26 ~14:05Z, answer to question 5244e06b; not pending): the
native `worker_rollback` end-to-end run on the real opt-in `xfx-worker` route with a live provider (the
offline `rollback_xfx` lab below exercises the native command on a real `xfx-fallback` session; run B at
usr `5d99a40f` shows the old lab's same-target rollback correctly refused), real token/cache numbers and
the ONE bounded real live-provider turn. The usr captain's one attempt through the real pinned
`xfx acp c56bf12` + usr bridge admission + trusted-side proxy got HTTP 429 `GoUsageLimitError`, "OpenCode
Go usage limit reached (weekly, resets in 1d 14h)", `$0` spent, canary clean; D7 stays offline-only for
now and the prepared harness stays documented above for re-authorization.

## Paired resources (2026-12-26)

`--all` emits one `resources` evidence record per usr worker lab when the scenario ends, read from the
host cgroup leaf (`/sys/fs/cgroup/experimental/agent/bridge-fx-<nonce>`) before it is dropped: `cpu_ms`
is the sum of `cpu.stat` `usage_usec` over the lab's worker leaves (worker tree only, not the harness
process) and `peak_rss_bytes` is the max `memory.peak` over them. `baseline` session records also carry
`wall_ms` (admission to terminal state) and the reported receipt `usage`. Records appear only when real
host admission ran (Linux cgroup); on `admission=off` no `resources` record is emitted.

On the shared threadripper host the 4G leaf is sometimes refused while other lanes hold the budget
(`host budget busy: ... was refused and no worker started`). The first run at this head hit it twice
(`worker_disconnect` incumbent resume and the `rollback` incumbent launch), so it passed 6/8
(`worker_disconnect` and `rollback` failed) with that environmental refusal; the harness now retries a launch refused with exactly that message (`bridge_wait`,
up to 240 s in 5 s steps; no retry after any worker started). The rerun passed 8/8, `code=0`,
`admission=real`, at the same pins as the step-2 rerun above (xsh 52c07fac, usr 1ec3e421, xfx c56bf12,
artifact linux-x64 `458d7ea7…`):

```
d6 baseline pilot=pass incumbent=pass admissions=1,1 duplicate_admissions=0 lease_released=true,true changed=pilot.txt xfx_stop=end_turn steps=20 admission=real result=pass
d6 coordinator_kill pilot=pass incumbent=pass generations=1->2->3 restarts=2 unknown=1 resolved_not_applied=1 recovered_outcome=calm inc_handoff=ok inc_stale_rejected=1 inc_admissions=1 admission=real result=pass
d6 worker_disconnect pilot=pass incumbent=pass incumbent_after_kill=failed incumbent_resume_accepted=true incumbent_final=succeeded pilot_after_kill=failed pilot_resume_accepted=true pilot_final=succeeded no_replay=1,1 admissions=1,1 lease_released=true,true admission=real result=pass
d6 duplicate_result pilot=pass incumbent=pass inc_journal_admitted=1 inc_journal_result=1 inc_launches=2 inc_steers=1 duplicate_admissions=1 repeated_signals=1 differing_signals=1 duplicate_settle=stale accepted_duplicate_effects=0 admissions=1,1 admission=real result=pass
d6 stale_owner pilot=pass incumbent=pass inc_stale_rejected=2 inc_stale_accepted=0 inc_handoff_refused_alive=1 pilot_fenced=4 pilot_accepted_stale=0 pilot_generations=1->2,1->2 pilot_restarts=1 admission=real result=pass
d6 pending_approval pilot=pass incumbent=pass inc_permission_requests=1 inc_allow_decisions=1 inc_reject_decisions=0 inc_hook_blocks=1 inc_allow_ran=1 inc_deny_ran=0 pilot_allow_ran=1 pilot_deny_ran=0 pilot_early_signal=delivered,delivered unapproved_runs=0 admission=real result=pass
d6 uncertain_effect pilot=pass incumbent=pass inc_state=unknown_or_interrupted inc_marker=1 inc_resume_refused=true inc_cancel_released=false pilot_unknown=1 resolved_applied=1 resolved_not_applied=1 applied_markers=1 retry_markers=2 blind_replays=0 admission=real result=pass
d6 rollback pilot=pass incumbent=pass naive_resume=failed native_changed=true attempts=1->2 route_switches=1 model_requests=4 control=equal admission=real result=pass
```

Paired samples from that run (scripted loopback model; one sample per lab, threadripper x86_64, host
load ~6–7 during the run):

| Scenario | Lab | Worker | CPU (ms) | Peak memory (MB, bytes/1e6) | Wall (ms) |
| --- | --- | --- | ---: | ---: | ---: |
| `baseline` | `a-inc` | incumbent usr + FX 0.0.21 | 158 | 29.0 | 2538 |
| `baseline` | `a-pilot` | pilot usr + `xfx acp` c56bf12 | 474 | 102.1 | 2382 |
| `worker_disconnect` | `c-inc` | incumbent | 203 | 30.9 | |
| `worker_disconnect` | `c-p` | pilot | 638 | 101.8 | |
| `duplicate_result` | `d-inc` | incumbent | 59 | 17.4 | |
| `stale_owner` | `e-inc` | incumbent | 134 | 24.7 | |
| `pending_approval` | `f-inc` | incumbent | 146 | 26.9 | |
| `uncertain_effect` | `g-inc` | incumbent | 104 | 29.2 | |
| `rollback` | `rb-lane` | pilot (the rolled-back lane) | 691 | 102.7 | |
| `rollback` | `rb-control` | uninterrupted incumbent control | 134 | 24.3 | |

What these numbers do and do not say. The pilot worker (`xfx acp` plus its supervisor) uses 3.0–3.1× the
CPU and 3.3–3.5× the peak memory of the incumbent FX 0.0.21 worker in the two matched single-worker
comparisons (`baseline`: 474/158 CPU, 102.1/29.0 memory; `worker_disconnect`: 638/203, 101.8/30.9), and its
baseline wall time is similar (2382 vs 2538 ms, one sample each). The `rollback` row is not a like-for-like
pair: `rb-lane` sums two launches (the pilot turn and the rolled-back incumbent turn), so its 691 ms CPU,
102.7 MB and 5.2× CPU over the uninterrupted control are mostly the pilot launch's cost. MB is bytes/1e6
and `memory.peak` is the cgroup peak (anonymous and page cache), slightly broader than RSS. Tokens are scripted: the loopback
upstream reports 32 input and 13 output tokens for both baseline turns, cache fields are null, so token
and cache numbers here only prove the receipt fields are captured, not real provider usage; real
token/cache numbers would need the bounded live turn, skipped by principal decision (see above). Wake
latency is a store property measured by `dev/bench.xsh` (see `docs/d7-proposal.md` Measurements), not per
worker lab. These are single samples on a shared host, not a benchmark.

## Step-2 rerun at the landed usr routes (2026-12-26)

Two runs at xd main `4daec72` (the paired-resources sampler + `native_rollback` guard) and the rebuilt xfx
`c56bf12` artifact (`458d7ea7…`, built by `dev/pilot.xsh` on threadripper; the usr pin copy of the same
commit built on the xfx host is `ff209171…`), xsh 52c07fac, usr worker runtime 29f48529, threadripper
x86_64, `admission=real`:

- **Run A** at usr `1638253b630998a8d10fadd19769fa4c05c8cca9` (PR #400 `xfx-worker-bridge` landed; no
  native `worker_rollback` yet, so the lab-only hook is applied): `--all` **8/8 pass, `code=0`**. Rollback
  line: `d6 rollback pilot=pass incumbent=pass naive_resume=failed native_changed=true attempts=1->2
  route_switches=1 model_requests=4 control=equal admission=real result=pass`; the other seven lines are
  the same as the c56bf12 rerun above (only the usr pin line differs).
- **Run B** at usr `5d99a40fe2e18a25d08b6e620ca806e0338073ce` (PR #403 landed: native `worker_rollback`,
  `native_rollback(lab)` in `dev/pilot.xsh` sees `proc rollback(` and skips the lab-only hook):
  **7/8 pass, `code=1`**. Rollback fails with usr's same-target (no-op) refusal:
  `d6 rollback pilot=fail incumbent=n/a error=assertion failed: ran.code == 0: subagent-bridge rollback
  failed (1): subagent-bridge: Error: The session is already on the incumbent FX route; use
  worker_resume result=fail`.

Why native rollback refuses in the lab: usr `worker_control.rollback` compares `target = session.plan.fx`
with `session.target` and refuses when they are equal. The D6 lab launches the pilot worker on the **Fx
executor** through a lab wrapper at `$HOME/.local/bin/fx` (it answers `--version` 0.0.21 and `hook` exit 0
and execs the xfx artifact; usr's copied `fx_worker.xsh` uses the `omlx` profile and the Fx executor, the
same target type as the incumbent), so `plan.fx == session.target`. That is the right refusal for a no-op
rollback. A real session started on usr #400's opt-in `xfx-fallback` route (scout, mechanic or worker
tier) has `session.target.executor == Xfx` while `plan.fx` is the Fx route, so the equality check passes;
`worker_rollback` then requires the destination gate (incumbent FX route `fx` + `opencode-go` enabled and
the pinned FX binary available; `xfx`/`xfx-worker` are not required), and still refuses a session that
already fell back to `plan.fx` (a Pi-only expert has `plan.fx` null). The lab exercises the native command
end to end on that route since `rollback_xfx` (below); running it on the real opt-in route with a live
provider is deferred by owner decision (the bounded live turn is skipped, see above). The old `rollback`
scenario stays selectable by name and
remains the lab-only hook drill at usr revisions without the native command.

Paired samples from runs A and B (scripted loopback model, one sample per lab; MB is bytes/1e6, peak is
the cgroup peak; `wall_ms` is admission to terminal state; peaks vary per launch because every launch
gets its own leaf):

| Run | Scenario | Lab | CPU (ms) | Peak memory (MB) | Wall (ms) |
| --- | --- | --- | ---: | ---: | ---: |
| A | `baseline` | `a-inc` (incumbent) | 109 | 28.6 | 3844 |
| A | `baseline` | `a-pilot` (xfx c56bf12) | 640 | 104.8 | 4492 |
| A | `worker_disconnect` | `c-inc` / `c-p` | 53 / 126 | 20.1 / 62.0 | |
| A | `rollback` | `rb-lane` / `rb-control` | 161 / 115 | 25.0 / 26.4 | |
| B | `baseline` | `a-inc` | 122 | 26.5 | 2368 |
| B | `baseline` | `a-pilot` | 421 | 102.6 | 2370 |
| B | `worker_disconnect` | `c-inc` / `c-p` | 178 / 528 | 31.2 / 102.1 | |
| B | `rollback` | `rb-lane` (rollback refused, no incumbent launch) | 509 | 104.1 | |

The other labs in both runs are incumbent-only (`b-inc`, `d-inc`, `e-inc`, `f-inc`, `g-inc`): 48–234 ms CPU
and 17–31 MB peak memory. Same caveats as the paired-resources section: single shared-host samples,
scripted tokens (32 in / 13 out, cache null), not a benchmark. Run A's `c-p` 62.0 MB and `rb-lane` 25.0 MB
peaks are well below its baseline `a-pilot` 104.8 MB, and run B's are 102.1–104.1 MB; the raw values were
re-read from the evidence JSONL rather than assumed.

## Native worker_rollback on the xfx-worker route (2026-12-26)

`--scenarios rollback_xfx` (selected by `--all` when the usr source has native `worker_rollback`, i.e.
`proc rollback(` in its copied `worker_control.xsh`) exercises usr's native `worker_rollback` end to end
offline on a real `xfx-fallback` session; the old `rollback` lab-hook scenario stays selectable by name and
remains what `--all` runs at usr revisions without the native command.

- The lab copies usr `5d99a40f` (PR #400 `xfx-worker` route, PR #403 native `worker_rollback`), enables
  `xfx`, `xfx-worker`, `fx`, `fx-worker` and `opencode-go` in its `harnesses.json`, extracts the XFX
  release archive pinned in the copied `tools/sync/xfx.pin.json` (archive sha256 checked against the pin)
  into `$XDG_DATA_HOME/buildlib/cache/xfx/<digest>`, installs the sync-managed launcher
  `$HOME/.local/bin/xfx`, and puts a lab `opencode` script (printing a per-run canary token) on `$PATH` as
  the trusted token source. The copied `fx_worker`/`session_record` keep the `omlx` loopback profile for
  the incumbent FX route, while the Xfx pin stays `opencode-go`. The scripted model is the upstream behind
  usr's trusted-side loopback proxy (`xfx_provider_proxy.xsh`), which the bridge spawns.
- `worker_start` on tier `worker` admits the session on the `Xfx` target (`plan.kind xfx-fallback`,
  `execution.executor xfx`, provider `opencode-go`, proxy leaf `bridge-xfx-proxy-<nonce>`); the worker
  settings point at the proxy with `auth: none`, and the canary token appears in neither the job record,
  the worker settings, the session record nor the incumbent's job record. The pilot turn writes
  `rollback.txt` and ends `incomplete` (claim missing, changed `["rollback.txt"]`, native session a 32-hex
  xfx id, 1 admission, lease released).
- Native `worker_rollback` admits the incumbent FX route with a fresh native session (the incumbent job
  record has no `resume`, provider `omlx`, prompt with `ROUTE ROLLBACK CONTINUATION` and the feedback); the
  incumbent FX 0.0.21 binary writes `finish.txt` and ends `succeeded` with claim `met`, changed
  `["finish.txt","rollback.txt"]`, out of scope `[]`; `attempts` 1 -> 2; one `route_switches` entry
  `{from: "xfx", to: "fx", previous_native: <32-hex pilot id>}`; the incumbent native session differs from
  the pilot's; 4 model requests (no pilot tool replay); one admission; lease released; outcome equals the
  uninterrupted incumbent control run; a second `rollback` is refused. The Xfx and proxy cgroup leaves are
  dropped in `finish_lab` (no `bridge-xfx*` leaves remained on the host after the run).
- `--xfx-archive PATH` (or `D6_XFX_ARCHIVE`) names the pinned archive; a usr git checkout exports
  `tools/sync/xfx.pin.json` automatically, an exported usr tree must already contain it.

Evidence at xd main `f5565df` plus this change, usr `5d99a40fe2e18a25d08b6e620ca806e0338073ce`, xfx
`c56bf12` (threadripper: rebuilt artifact `458d7ea7…`; macOS: the pinned release archive `498fd566…` used
as the lab's Xfx payload), xsh 52c07fac, usr runtime 29f48529 (linux-x64; macOS arm64 uses 64a277b8…):

```
# macOS arm64, admission=off, pinned darwin-arm64 archive
d6 rollback_xfx pilot=pass incumbent=pass plan=xfx-fallback native_rollback=accepted target=xfx->fx attempts=1->2 route_switches=1 previous_native=xfx_native model_requests=4 control=equal admission=off result=pass
# threadripper x86_64, admission=real, pinned linux-x64 archive; full --all at usr 5d99a40f passed 8/8, code=0
# (the other seven lines are the same as in runs A/B above; the eighth is:)
d6 rollback_xfx pilot=pass incumbent=pass plan=xfx-fallback native_rollback=accepted target=xfx->fx attempts=1->2 route_switches=1 previous_native=xfx_native model_requests=4 control=equal admission=real result=pass
```

Resource records from the threadripper run: `baseline` a-inc 121 ms CPU / 26.2 MB vs a-pilot 431 / 102.5;
`worker_disconnect` c-inc 170 / 31.7 vs c-p 543 / 103.3; `rollback_xfx` rb-xfx 348 ms / 39.5 MB vs
rb-xfx-control 106 / 27.9. The rb-xfx figure is not comparable: usr releases each run's own cgroup leaf
when that run ends, so only leaves still present at scenario end are summed; use baseline and
worker_disconnect for the paired comparison.

## Not covered

- A live provider turn in the default scenarios: the model is always the scripted loopback server (no
  credentials spent); the separate, owner-gated `live` scenario above is prepared for one bounded live
  turn and is not part of `--all`.
- The Pi worker and host admission on macOS (its `agent-admit` probe fails there; Linux ran real admission).
- The durable xd owner inside ACP: `xfx acp` is the worker entrypoint and `xfx.turn` is a separate owner.
- Resuming an xfx ACP session after SIGKILL with the D6 pin `ecbd186`: its `xfx acp` refuses the pending
  session, so usr's resume is accepted then fails; xfx `c56bf12` fixes it (`session/resume` records
  `turn_interrupted` and continues from the committed prefix; `xfx ask --resume` still refuses). The
  step-2 reruns repeat the pilot against the rebuilt `c56bf12` artifact at pinned usr `1ec3e421`
  (8/8) and at the landed usr routes `1638253b` (8/8) and `5d99a40f` (7/8: native `worker_rollback`
  refuses a same-target rollback in the lab; see "Step-2 rerun at the landed usr routes" above). Native
  `worker_rollback` is exercised end to end offline on a scripted `xfx-fallback` session by
  `rollback_xfx` above; usr's `a-real-xfx-session-rolls-back-to-fx` (usr #406, `502b1b92`) runs the same
  drill with the real archive inside usr's own bridge fixture); running it on the real opt-in route with
  a live provider is deferred by owner decision (the bounded live turn is skipped, see above).
- Reboots, multiple hosts and hostile local users.
