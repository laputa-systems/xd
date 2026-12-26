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

Each scenario asserts its counters (`pilot.same`/`pilot.expect`), including the owner generation jumps in `coordinator_kill`, the incumbent resume ending `succeeded` in the same native session and the pilot resume ending `failed` with a `protocol` error after `xfx acp` is SIGKILLed, and zero accepted stale or duplicate effects. A captain rerun on threadripper at the branch head (with the review fixes: counter asserts and lab cleanup) passed 7/7 with `code=0`, `admission=real` and `usr_xsh=29f48529...`; the pre-review head `c29bd49` also ran 7/7 in 59.4 s.

| Scenario | Pilot counters | Incumbent counters |
| --- | --- | --- |
| `baseline` | usr start -> `xfx acp`: succeeded, claim met, changed `pilot.txt`, 1 admission, 0 leases, step budget (`MAX_STEPS`) 20, `end_turn` | usr start -> FX 0.0.21: succeeded, claim met, changed `pilot.txt`, 1 admission, 0 leases |
| `coordinator_kill` | SIGKILL xd owner mid provider request; restart idle (generation asserted to advance); unknown 1 -> resolve not-applied; next owner generation asserted to advance again (1->2->3); recovered outcome equals calm (`end_turn`, same text and usage) | SIGKILL usr MCP owner; new owner generation 2; handoff; stale old target rejected 1; succeeded, 1 admission |
| `worker_disconnect` | SIGKILL `xfx acp` child: state failed, resume accepted, final failed (`protocol`: xfx refuses a session left pending by a hard kill), marker written once, 1 admission, lease released | SIGKILL FX ACP child: state failed, resume accepted, final succeeded in the same native session, marker once, 1 admission, lease released |
| `duplicate_result` | xd submit Dup 1, conflict submit 1, signal repeated 1, differs 1, duplicate settle Stale 1, accepted duplicate effects 0 | owner steer command id twice: one `admitted` + one `result` journal entry, 2 launches, 1 steer, same receipt, 1 admission |
| `stale_owner` | old owner commit and settle Fenced after takeover (2) and after its kill (2); 0 accepted stale writes; restarts 1 | handoff refused while old owner lives 1; stale-target rejected 2; accepted 0 |
| `pending_approval` | `Await` on `permit-<sha48>`; owner killed before decision; `xd.xsh signal allow` or `deny` delivered early; allow ran 1, deny ran 0, verdict completed, 0 unapproved runs | usr shell_guard: 1 permission request allow_once; `rule-denied` blocked by usr-hook 1; allow ran, deny ran 0 |
| `uncertain_effect` | SIGKILL xd owner mid shell; unknown 1; resolve applied -> 1 marker, attempt 1; resolve not-applied -> retry, 2 markers, attempt 2; 0 blind replays | kill FX child and supervisor after side effect: `unknown_or_interrupted`; resume refused; cancel keeps the lease (dirty worktree); marker 1 |

## Not covered

- A live provider turn: the model is always the scripted loopback server (no credentials spent).
- The Pi worker and host admission on macOS (its `agent-admit` probe fails there; Linux ran real admission).
- The durable xd owner inside ACP: `xfx acp` is the worker entrypoint and `xfx.turn` is a separate owner.
- Resuming an xfx ACP session after SIGKILL: `xfx acp` aborts pending session state only on a clean stop,
  so usr's resume is accepted but the ACP `session/resume` is refused; recorded honestly above.
- Reboots, multiple hosts and hostile local users.
