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
| xfx | `ecbd186d4744baf7c41ac82f1482907071f65b92`; artifact built by `dev/artifact.xsh` with the 52c07fac xsh |
| xfx artifact | linux-x64 `3c4c7497ceee75e70de628416abda64290f486272ff97ca1bdc29fc591f3f4d6` (10,572,928 B); darwin-arm64 `fac287f1fea0c8f2cd4cd8bc5eaea0d1adbf7f34814abe935de9e2cf765727dc` (7,972,112 B) |
| xd | `9c03803e8fedb719391b684bbc4974822cfd4e29` (`feat/d6-pilot`, main `eb10324` merged); `dev/pilot.xsh`, `fixtures/pilot.xsh` and this page are its additions |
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
the lab `agent-admit` probe succeeds; otherwise `USR_ADMISSION=off` as usr's tests do.

## Scenarios and results (threadripper, 63.2 s total, admission=real)

| Scenario | Pilot counters | Incumbent counters |
| --- | --- | --- |
| `baseline` | usr start -> `xfx acp`: succeeded, claim met, changed `pilot.txt`, 1 admission, 0 leases, steps 20, `end_turn` | usr start -> FX 0.0.21: succeeded, claim met, changed `pilot.txt`, 1 admission, 0 leases |
| `coordinator_kill` | SIGKILL xd owner mid provider request; restart idle; unknown 1 -> resolve not-applied; restart 2 more generations 1->2->3; recovered outcome equals calm (`end_turn`, same text and usage) | SIGKILL usr MCP owner; new owner generation 2; handoff; stale old target rejected 1; succeeded, 1 admission |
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
