# D7 promotion proposal (2026-12-26)

Status: draft for independent review and principal decision. **Nothing here changes a production default.**
The existing usr coordinator with the FX 0.0.21 route remains the default and the rollback. xd stays a
Tier 2 substrate; usr owns admission, claims, leases and policy; xfx owns the agent turn.

## What adoption would mean

1. **usr** lands its default-off, opt-in `xfx-worker` route (usr XR-7): the real `xfx acp` artifact is
   admitted, claimed, leased and sandboxed through the existing usr supervisor and its ACP contract, with
   the typed `session.observe/v1` view reading `xfx observe --json` (which embeds `xd.xsh observe`).
2. **xd** gains its canonical store defaults: `~/.local/state/xd/interactive.sqlite` and
   `fleet.sqlite`, `XD_STATE_HOME` reserved, copy-on-first-use adoption that never destroys a legacy store.
3. **A bounded opt-in pilot** (the next step after this proposal) then runs the durable xd owner beside the
   existing coordinator for one or two lanes, with rollback intact, before any default changes.
4. **Not proposed now**: replacing FX, Pi or Codex, changing any default route, deploying D6's lab-only
   patches (loopback provider, wrapper, budgets) to production, or moving production state.

## Exact pins (the revisions the evidence was produced against)

| Component | Pin |
| --- | --- |
| xd | main `eb10324a59bbf181575158c1555092b06ed41222` before D6; D6 merged as `1e3c227d729495fd143a57bfe0fa40b8f7e3cb8c` (`dev/pilot.xsh`, `fixtures/pilot.xsh`, `docs/d6-pilot.md`, `docs/qualification.md`, README line) |
| xd qualification corpus | 155 frozen cases (`conformance/cases.json`, D1/D2/D3), 81 controls (`conformance/controls.json`), 25 invariant laws (`fixtures/invariants.xsh`), `dev/verify.xsh` 155 native |
| XSH / XSHT | `release-52c07face589edfd1638557c3671e714f11185bc` in both `xd/sources.lock.json` and `xfx/sources.lock.json` |
| xfx | main `9a4762958c989153ba26f0948c582c02b9c9981b` (usage alignment `8639817`); D4 optional driver at `583f2ec4fb35fafbfdf0638d15c5aef38a1be0b1` (PR #2 merged `e65d1ca`) and provider-identity follow-up `20a1eda95b55d116b3af8478a28e2588b6198f59` (PR #3 merged `ad3d417`) |
| xfx artifact (D6) | built from `ecbd186d4744baf7c41ac82f1482907071f65b92` (tree of the common pin); linux-x64 `3c4c7497ceee75e70de628416abda64290f486272ff97ca1bdc29fc591f3f4d6` (10,572,928 B), darwin-arm64 `fac287f1fea0c8f2cd4cd8bc5eaea0d1adbf7f34814abe935de9e2cf765727dc` (7,972,112 B) |
| usr | D6 ran `1ec3e4215d4f5e2a60fc29f5590baead0e47f243` (frozen in usr PR joshuarli/usr#383 `docs/verification/xd-d6-usr-evidence-2026-12-26.md`, merged; usr main `49a07a527529cf97ed4a6729a197b8930b6d9846`); usr's own worker runtime XSH `5490e600653dcc7ff29de5d278e29ed51073e8ac` (x86_64 linux digest `29f485292fca0027849ba3aa24d483640c24e86cdc0addf8615c1742e8c7d888`; recorded as `usr_xsh` in D6 evidence) |
| FX incumbent | 0.0.21; linux-x64 `689b2a5a3158c272019575c345a5735f172e3e1e64352b5a851f5d6abed30845`, darwin-arm64 `dd461d7fc59a1bb9c5ce2be2c2da88ded36b106a4bdcb491d6a39305dfb67597` |
| Hosts | threadripper (x86_64 Alpine, 32 cores, 60 GiB) and this macOS arm64 host |

## Qualification evidence (what ran, what nobody ran, what is unknown)

**D0–D3 runtime.** `xsht test` 155/155 on macOS arm64 and in CI (native ubuntu-26.04/-arm, macos-26,
faults ubuntu-26.04/-arm all green on main); `dev/verify.xsh` reports 155 native on clean commits;
`dev/controls.xsh` catches 81/81 deliberate defects; 25 invariant laws hold after every transition in the
driven tests and exhaustive small-state exploration; Linux kernel reboot under load: 40 power cuts over
45 boots, 0 acknowledged commits lost (`dev/reboot.xsh` on threadripper, PR #4); macOS flush trace asserts
every store/WAL sync is `fcntl(F_FULLFSYNC)` (PR #5); audit fixes (prune keeping root effects, bounded
notes, restart forgiveness, pre-write schema checks) landed with 4 new laws and 15 new controls (PR #8).
On threadripper `xsht test` is 151/152 under the host's load: only
`tests/kills.xsh::k_campaign_survives_sigkill` fails with the same assertion on the previous XSH pin, a
load-sensitive test rather than a pin effect; CI on ubuntu passes it. Target nobody ran: Linux arm64
native `xsht test` (CI runs it; not this captain).

**D4 optional xd durable driver (xfx `integrations/xd`).** 28-scenario fixture passes 28/28 under the
common 52c07fac pair with both the xfx-built and the xd-pinned runtime (17 s on macOS, xd branch run and
captain rerun; xfx-branch run in xfx CI/roadmap). Independent River DeepSeek reviews: `APPROVE 583f2ec...`
(thread `f96fd5ab-f5d8-4b97-88a5-5de24d5ca5b2`, evidence sha256 `bbd3df34...`) and `APPROVE 20a1eda...`
(thread `61490330-cf18-454d-ab80-b9c47eed321a`, evidence sha256 `23b3c3c5...`). Conversation, turn
request, effect results and outcome stay in XFX's compact checkpoint store; xd holds only references,
receipts and opaque provider `request_id`/`cache_epoch` (no prompts, system messages, URLs, tool output
or credentials in xd).

**D5 fleet shadow.** `dev/shadow.xsh` replays a sanitized real `worker-bridge` trace (167 lines from usr
`01c0093c`) and a hand-written protocol trace: 10 shadows, 2 traces, 544 decisions (201 with expected
receipts), 745 matched checks, 314 duplicate deliveries answered without a second effect, 21 unknown/stale
events answered, 0 mismatches; nothing
dispatches or touches production state (PR #9).

**D6 controlled fleet pilot (threadripper, real `agent-admit` cgroup admission).** `dev/pilot.xsh`
exercises the real usr admission, lease, owner endpoint, handoff and shell_guard code and the released FX
0.0.21 incumbent against the same usr path launching the real `xfx acp` artifact, plus the separate
durable xd owner through xfx's `xd_driver`. Seven scenarios pass 7/7 in 59.4–63.2 s (worker run 63.2 s,
captain reruns 59.4 s and after the review fixes):

- `baseline`: both sides succeed, claim met, one admission, lease released, `xfx acp` step budget 20.
- `coordinator_kill`: SIGKILL xd owner mid provider request, generation asserted 1→2→3, unknown 1 resolved
  not-applied, recovered outcome equals the calm run; incumbent owner SIGKILL + handoff + generation
  advance + stale old target rejected.
- `worker_disconnect`: kill FX ACP child → usr resume succeeds in the same native session; kill `xfx acp`
  child → usr accepts resume but `xfx acp` refuses the pending session (`protocol` error, asserted); no
  blind replay in either (side-effect marker written once).
- `duplicate_result`: usr owner steer command id twice gives one admitted + one result journal entry;
  xd duplicate submit/signal/settle give Dup/Repeated/Differs/Stale; 0 accepted duplicate effects.
- `stale_owner`: old xd owner commit/settle Fenced 4 times (after takeover and after its kill), 0 accepted
  stale writes; usr stale-target rejected 2, handoff refused while the old owner lives.
- `pending_approval`: xd Await on `permit-<sha48>` signalled allow/deny after the owner is killed and
  restarted (early signal retained); usr shell_guard allow/deny plus usr-hook block; 0 unapproved runs.
- `uncertain_effect`: xd owner SIGKILL mid shell → unknown 1 → resolve applied (1 marker, attempt 1) and
  not-applied (retry, 2 markers, attempt 2), 0 blind replays; incumbent kill after the side effect →
  `unknown_or_interrupted`, resume refused, cancel keeps the dirty lease.
  Full run and counter lines are in PR #16; the pilot is `admission=real`.

**Independent reviews.** Every change above passed a read-only River DeepSeek review on the exact head
(threads and evidence hashes are in `docs/roadmap.md`). This D7 document itself is reviewed separately;
the review thread and evidence hash are added below.

## Measurements (`dev/bench.xsh`, one store, host load noted)

| Measure | threadripper x86_64 (load ~700 during run) | macOS arm64 (load ~69) |
| --- | --- | --- |
| submit p50 / p95 | 1.17 ms / 1.71 ms | 4.53 ms / 11.4 ms |
| step (commit) p50 / p95 | 1.42 ms / 1.90 ms | 5.45 ms / 11.8 ms |
| signal-to-wake p50 / p95 | 43.5 ms / 876 ms | 14.3 ms / 25.8 ms |
| log bytes per step | 12,360 | 12,360 |
| disk bytes per step | 16,449 | n/a (not counted on macOS) |
| dormant store size | 1.52 MB | 1.52 MB |
| dormant RSS | 37.5 MB | 24.9 MB |
| dormant idle CPU per 10 s | 4.6 ms | 0.9 ms |
| dormant recovery | 52.9 ms | 35.4 ms |

Host load dominates the threadripper latency numbers; they are reported with conditions, not as targets.
Coordination tokens: the D4 parity fixture shows the same inputs/outputs for the ephemeral and durable
modes (0 added model tokens); D6's recovered turn equals the calm outcome including usage, and a provider
request already in flight when the owner was killed is re-issued and counted (2 requests vs 1) — never
silently. Duplicate dispatch: 0 accepted duplicate effects across D4/D5/D6. Parked tasks make no model
calls (dormant idle CPU above). Not measured: a head-to-head incumbent-vs-candidate CPU/RSS/token sample
on a production-like fleet (bench measures the xd store only; D6 records counters, not paired resource
samples); per-scenario recovery wall times inside D6. Both are pre-adoption conditions.

## Rollback and migration

- No usr/xfx default changed by D4–D6: the usr policy ladder is untouched and FX 0.0.21 remains first; D6's
  lab edits exist only inside the throwaway namespace. Rollback is to disable the opt-in xfx-worker route
  (or point it back to FX) and stop the optional xd owner process; the incumbent coordinator keeps
  owning claims, journals and handoffs, and nothing is migrated out of it.
- xd stores are disposable and reversible: canonical paths only (`~/.local/state/xd/interactive.sqlite`,
  `fleet.sqlite`; `XD_STATE_HOME`/`XDG_STATE_HOME` respected); adoption copies through `runtime.backup`
  (marks restored, raises the fence, never modifies or deletes the legacy store); backups/restore and
  schema refusal are covered by the frozen cases. An operator can archive or delete the canonical copy
  without affecting usr.
- Session observation is read-only (`xd.xsh observe STORE [--jsonl]`, xfx `session.observe/v1`); audit
  tooling never writes to the store.

## Risks and gaps (resolve or accept before production adoption)

1. `xfx acp` refuses `session/resume` of a session left pending by a hard kill (`protocol` error); usr's
   resume is accepted then fails. Needs an xfx/usr fix or a documented policy before depending on it.
2. No live provider turn ran in D4/D6 (scripted loopback only); a tiny bounded live turn through the same
   real worker is required before production.
3. Pi worker and macOS host admission were not exercised; real cgroup admission ran on threadripper only.
4. The durable xd owner is a separate process from `xfx acp`; usr's default-off opt-in xfx-worker route
   and observation adapter are not landed in usr main yet (XR-7 in progress).
5. No head-to-head resource measurement against the incumbent (see Measurements).
6. D6 ran one host without reboots/multi-host; xd's own reboot/power-cut evidence is separate.
7. The D6 artifact was built from `ecbd186`; xfx main has since moved to `9a47629` (provider identity,
   usage alignment). Rebuild the artifact from final xfx main before adoption.
8. Two XSH runtime pins remain in the worker path: xd and xfx share 52c07fac, usr's worker runtime stays
   at 5490e600 until usr bumps it.

## Recommendation

Proceed in stages, each opt-in and reversible; nothing here flips a default:

1. usr lands XR-7 (default-off `xfx-worker` route, observation adapter) and xfx/usr fix or document the
   SIGKILL-resume behavior; run one bounded live-provider turn through the real `xfx acp` worker.
2. Rebuild the xfx artifact from xfx main, then run the capped opt-in production pilot beside the
   incumbent with rollback armed, collecting paired CPU/RSS/token/wake numbers.
3. Return to the principal with that evidence before proposing any default route change.

## Independent verification

The read-only River DeepSeek review of this document on the exact head is recorded in the PR and in
`docs/roadmap.md` when it lands.
