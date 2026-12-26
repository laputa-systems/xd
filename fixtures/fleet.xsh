##! An xd-side synthetic fleet consumer that transcribes usr incumbent rules at pin
##! 01c0093c31c516ea6b935bb0dd2ed4f02a1189af (tools/subagent-bridge/src).
##!
##! Cited usr policy transcribed here:
##!   session_record.xsh:139-163 plan_of, 239-264 scope_of (attempt_limit is 1 or 2),
##!     273-287 extensions_of (added entries sum at most 2), 348-396 the schema/tier/
##!     plan/executor/limit subset of decode (schema 2..5, expert needs 4, leaf/fx-fallback
##!     and Fx need 3, codex-last needs 5, the execution target must be in the plan's
##!     destinations, attempt_limit 1 or 2, non-negative counters, extensions 1 or 2 summing
##!     to at most 2). decode's other required and typed checks (id equal to the file name,
##!     cwd, title, task, scope structure, cancel_requested, attempts presence, owner,
##!     admitting_parent, extension reason/at, pending and last steer) are not transcribed.
##!   session_snapshot.xsh:49 STEER_LIMIT=2, 51 CONTINUATION_LIMIT=2, 206-212 claim_of,
##!     266-269 unfinished.
##!   session_run.xsh:50-65 run_id members: steers enter run_id for Process and Transition
##!     only; PiSession omits steers, and steer_pi starts no process (worker_control.xsh:102-117),
##!     so an accepted Pi steer leaves run_id unchanged.
##!   owner_endpoint.xsh:111-125 take_generation, 236-265 journaled/recorded, 267-279
##!     owned/current_run and stale-target, 309-333 command RPC (unknown-command), 359
##!     command-id-conflict, 363-396 begin/conflict/may_be_admitted/outcome/settle (the
##!     recorded journal is checked before the run is inspected).
##!   worktree_lease.xsh:16-30 holder, 33-51 claim (Taken for any current holder, the same
##!     holder included), 54-59 ensure, 62-70 release (only the holder releases; any other
##!     holder leaves the lease alone).
##!   worker_control.xsh:26 EXTENSION_LIMIT=2, 57-90 resume (continuation, extension and
##!     attempt limits), 182-204 steer (STEER_LIMIT and active state), 235-250 handoff,
##!     265-294 let_go/settle_unclear, 313-321 cancel, 324-331 interrupt.
##!   session_settle.xsh:7-16 release_ended (ended states release the lease unless an FX
##!     child may still run).
##!   owner_effect.xsh:17-34 refusal to receipt reason.
##!   worker_start.xsh:81-85 settle_holder, 101-114 withdraw/undone (a refused admission
##!     releases the lease), 125-147 start.
##!
##! Synthetic xd-consumer decisions (not usr policy): the task shapes and admission
##! outcomes (admitted/duplicate/conflict), signal delivery labels (delivered/duplicate/
##! conflict/closed/not-found), lease epoch reuse and its duplicate/busy admission labels,
##! the closed and not-found command and lease-release outcomes (usr's endpoint answers a
##! recorded command before checking the run and stale-target when the run is absent, and
##! worktree_lease.release returns a boolean), the signal slot keys (<kind>.<round> and
##! rel.<round>), the SQLite ledger schema and the effect executor. An admitted-without-result
##! command receipt (owner_effect.xsh:60-64 uncertain) is not modeled; only the unknown
##! mode injects xd effect doubt. No fleet concept lives in xd/ itself. Effects are performed
##! against a local SQLite service that remembers each effect key, and the settle and cancel
##! effects release a held lease by signalling its fleet.lease task, whose own holder-only
##! rule performs the release.

use fixtures.drive
use json
use sqlite
use xd.model
use xd.runtime

## How often a parent may steer one session (session_snapshot.xsh:49).
export const STEER_LIMIT = 2

## How often a session may go on for free after a turn that ended too early (session_snapshot.xsh:51).
export const CONTINUATION_LIMIT = 2

## Reviewed attempts a parent may add to a session (worker_control.xsh:26, session_record.xsh:285).
export const EXTENSION_LIMIT = 2

## The sanitized admission record of one worker session, kept in its root task input.
export type SessionInput = {
  id: Str, repo: Str, schema_version: Int, tier: Str, plan: Str, execution: Str, executor: Str,
  attempt_limit: Int, attempts: Int, continuations: Int, steers: Int, extensions: Int,
  owner_generation: Int, owner: Str, flags: List[Str],
}

## What committed work is in flight while the task runs one effect.
export type Pending = {kind: Str, release: Bool, receipt: Str?, state: Str?, claim: Str?}

## The session task checkpoint, a projection of what usr keeps in the session record.
export type SessionState = {
  id: Str, repo: Str, schema_version: Int, tier: Str, plan: Str, execution: Str, executor: Str,
  attempt_limit: Int, attempts: Int, continuations: Int, steers: Int, extensions: Int,
  owner_generation: Int, owner: Str, run_id: Int, round: Int, state: Str, claim: Str?, unfinished: Bool,
  clean: Bool, fx_left: Bool, pi_live: Bool, pending: Pending?,
}

## One claimed worktree token.
export type LeaseInput = {token: Str, holder: Str, epoch: Int}

## The lease task checkpoint.
export type LeaseState = {token: Str, holder: Str, epoch: Int, round: Int, phase: Str}

## The outcome of one command policy check, shared by the task and the incumbent model.
export type Rule = {
  receipt: Str, state: Str, attempts: Int, continuations: Int, steers: Int, extensions: Int, run_delta: Int,
}

## One line of a fleet trace: a header or an event. Absent members decode as null.
export type Event = {
  t: Str, origin: Str?, usr_pin: Str?, extraction: Str?, redaction: Str?, order: Str?, split: Str?,
  counts: Map[Any]?, repo: Str?, session: Str?, token: Str?, holder: Str?, by: Str?, command_id: Str?,
  hash: Str?, method: Str?, generation: Int?, owner_generation: Int?, target_generation: Int?,
  target_run: Int?, extension: Int?, tier: Str?, plan: Str?, executor: Str?, execution: Str?,
  schema_version: Int?, attempt_limit: Int?, attempts: Int?, continuations: Int?, steers: Int?,
  extensions: Int?, flags: List[Str]?, owner: Str?, state: Str?, claim: Str?, clean: Bool?,
  unfinished: Bool?, fx_left: Bool?, pi_live: Bool?, refusal: Str?, why: Str?, expect: Map[Any]?,
}

##
export pure member(m: Map[Any], key: Str) -> Any { m.get(key) ?? null }

## A text member of a decoded JSON map, or null.
export pure text_of(m: Map[Any], key: Str) -> Str? { member(m, key).require(Str) ?? null }

## An integer member of a decoded JSON map, or null.
export pure int_of(m: Map[Any], key: Str) -> Int? { member(m, key).require(Int) ?? null }

## A boolean member of a decoded JSON map, or null.
export pure bool_of(m: Map[Any], key: Str) -> Bool? { member(m, key).require(Bool) ?? null }

## Whether a command target is stale (owner_endpoint.xsh:267-279).
export pure stale(endpoint_generation: Int, owner_generation: Int, run_id: Int, target_generation: Int, target_run: Int) -> Bool {
  target_generation != endpoint_generation or target_generation != owner_generation or target_run != run_id
}

## Whether a session state is that of a run that has not ended (worker_session.xsh:22,36-38).
export pure active(state: Str) -> Bool { state in ["running", "queued"] }

## The acceptance claim on the last line of a worker's text (session_snapshot.xsh:202-212).
export pure claim_of(text: Str) -> Str {
  let lines = text.trim_end().split("\n")
  return "missing" when lines.is_empty()
  let plain = lines[-1].replace("*", with: "").replace("`", with: "").trim().lower()
  match plain {
    "acceptance: met" => "met"
    "acceptance: not met" => "not_met"
    else => "missing"
  }
}

## Whether a turn ended without an acceptance line or a stop condition (session_snapshot.xsh:266-269).
export pure unfinished_claim(text: Str) -> Bool {
  claim_of(text) == "missing" and !(text.split("\n") |> any .replace("*", with: "").replace("`", with: "").trim().lower().starts_with("stopped_on:"))
}

## Whether an ended session releases its worktree lease (session_settle.xsh:7-16, worker_control.xsh:265-294,313-321).
export pure release_for(state: Str, clean: Bool, fx_left: Bool, pi_live: Bool) -> Bool {
  if state in ["succeeded", "failed", "turn_limit", "cancelled", "canceled", "interrupted", "timed_out"] { return !fx_left }
  if state in ["blocked_admission", "blocked_partial_work", "blocked_fallback"] {
    return !fx_left and !(state == "blocked_admission" and pi_live)
  }
  return ! fx_left and clean when state == "unknown_or_interrupted"
  false
}

## The schema/tier/plan/executor/limit subset of usr decode at pin 01c0093c (session_record.xsh:139-163,239-264,273-287,348-396).
export pure decode_refusal(input: SessionInput) -> Str? {
  return "unsupported-version" when input.schema_version < 2 or input.schema_version > 5
  if input.tier not in ["scout", "mechanic", "worker", "expert"] { return "unsupported-tier" }
  return "unsupported-tier" when input.tier == "expert" and input.schema_version < 4
  if input.plan not in ["leaf", "fx-fallback", "codex-last", "pi-only"] { return "invalid-plan" }
  let destinations = match input.plan {
    "leaf" => ["fx", "codex"]
    "fx-fallback" => ["fx", "gateway", "codex", "pi"]
    "codex-last" => ["pi", "codex", "fx", "gateway", "terminal"]
    else => ["pi"]
  }
  return "invalid-execution" when input.executor not in ["codex", "fx", "pi"]
  return "execution-leaves-plan" when input.executor not in destinations
  if input.schema_version == 2 and (input.plan in ["leaf", "fx-fallback"] or input.executor == "fx") { return "version-plan" }
  return "version-plan" when input.schema_version != 5 and input.plan == "codex-last"
  return "invalid-scope" when input.attempt_limit != 1 and input.attempt_limit != 2
  if input.attempts < 0 or input.continuations < 0 or input.steers < 0 { return "invalid-record" }
  return "invalid-record" when input.extensions < 0 or input.extensions > EXTENSION_LIMIT
  null
}

## Steer, resume and interrupt policy (worker_control.xsh:57-90,182-204,324-331; owner_effect.xsh:17-34; session_run.xsh:50-65).
export pure command_rule(method: Str, state: Str, execution: Str, claim: Str?, unfinished: Bool, attempts: Int, continuations: Int, steers: Int, extensions: Int, attempt_limit: Int, extension: Int) -> Rule {
  let rejected = Rule(receipt: "rejected:unknown-method", state:, attempts:, continuations:, steers:, extensions:, run_delta: 0)
  if method == "steer" {
    return {...rejected, receipt: "rejected:steer-limit"} when steers >= STEER_LIMIT
    return {...rejected, receipt: "rejected:not-running"} unless active(state)
    let run_delta = if execution == "pi" { 0 } else { 1 }
    return Rule(receipt: "accepted", state:, attempts:, continuations:, steers: steers + 1, extensions:, run_delta:)
  }
  if method == "resume" {
    if active(state) or state in ["interrupted", "unknown_or_interrupted"] { return {...rejected, receipt: "rejected:already-running"} }
    let cut_short = state == "turn_limit"
    let more = continuations < CONTINUATION_LIMIT
    return {...rejected, receipt: "rejected:continuation-limit"} when cut_short and ! more
    let free = cut_short or (more and state == "succeeded" and unfinished)
    if !free and extensions + extension > EXTENSION_LIMIT { return {...rejected, receipt: "rejected:attempt-limit"} }
    if !free and attempts >= attempt_limit + extensions + extension { return {...rejected, receipt: "rejected:attempt-limit"} }
    if free {
      return Rule(receipt: "accepted", state: "running", attempts:, continuations: continuations + 1, steers:, extensions:, run_delta: 1)
    }
    return Rule(receipt: "accepted", state: "running", attempts: attempts + 1, continuations:, steers:, extensions: extensions + extension, run_delta: 1)
  }
  if method == "interrupt" {
    return {...rejected, receipt: "accepted"} when active(state)
    return {...rejected, receipt: "rejected:not-running"}
  }
  rejected
}

## The name of a lease root task. An ending lease identity stays as a receipt, so a later claim uses the next epoch.
export pure lease_task_name(token: Str, epoch: Int) -> Str { f"lease-{token}.{epoch}" }

## The wait slot of one signal kind at one session round.
export pure slot_key(kind: Str, round: Int) -> Str { f"{kind}.{round}" }

## The keys a session waits for at one round.
export pure wait_keys(round: Int) -> List[Str] { [slot_key(kind, round) for kind in ["steer", "resume", "interrupt", "result", "owner"]] }

## The release slot of a lease at one round.
export pure rel_key(round: Int) -> Str { f"rel.{round}" }

## The two task kinds of the fleet consumer.
export pure kinds() -> List[runtime.Kind] {
  [runtime.Kind(name: "fleet.session", oldest: 1, current: 1), runtime.Kind(name: "fleet.lease", oldest: 1, current: 1)]
}

pure request(operation: Str, payload: Any, policy: model.Policy) -> model.Request {
  model.Request(operation:, payload:, policy:, attempts: 20, delay: 100)
}

pure answer_command(cp: SessionState, sig: Map[Any], method: Str) -> Result[SessionState, Error] {
  let round = cp.round + 1
  let pending_target = int_of(sig, "target_generation") ?? 0
  let pending_run = int_of(sig, "target_run") ?? 0
  let endpoint = int_of(sig, "endpoint_generation") ?? 0
  if stale(endpoint, cp.owner_generation, cp.run_id, pending_target, pending_run) {
    return Ok({...cp, round: round, pending: Pending(kind: "command", release: false, receipt: "rejected:stale-target", state: null, claim: null)})
  }
  let ruled = command_rule(method, cp.state, cp.execution, cp.claim, cp.unfinished, cp.attempts, cp.continuations, cp.steers, cp.extensions, cp.attempt_limit, int_of(sig, "extension") ?? 0)
  Ok({...cp, round: round, state: ruled.state, attempts: ruled.attempts, continuations: ruled.continuations, steers: ruled.steers,
       extensions: ruled.extensions, run_id: cp.run_id + ruled.run_delta,
       pending: Pending(kind: "command", release: false, receipt: ruled.receipt, state: null, claim: null)})
}

pure session_decide(view: runtime.View) -> Result[model.Step, Error] {
  let input = view.input.require(SessionInput)?
  match view.wake {
    model.Started => {
      let refusal = decode_refusal(input)
      if refusal != null {
        return Ok(drive.just(.Finish(model.Outcome(verdict: .Failed, value: {state: "unknown", reason: refusal}))))
      }
      let cp = SessionState(id: input.id, repo: input.repo, schema_version: input.schema_version, tier: input.tier, plan: input.plan,
        execution: input.execution, executor: input.executor, attempt_limit: input.attempt_limit, attempts: input.attempts,
        continuations: input.continuations, steers: input.steers, extensions: input.extensions, owner_generation: input.owner_generation,
        owner: input.owner, run_id: 1, round: 0, state: "running", claim: null, unfinished: false, clean: false, fx_left: false, pi_live: false, pending: null)
      Ok(drive.just(.Await(cp, wait_keys(0), null)))
    }
    model.Signalled(_, value) => {
      let cp = view.checkpoint.require(SessionState)?
      let sig = value.require(Map[Any])?
      let kind = text_of(sig, "kind") ?? ""
      if kind == "handoff" {
        let gen = int_of(sig, "generation") ?? cp.owner_generation
        let next = {...cp, owner_generation: gen, round: cp.round + 1}
        return Ok(drive.just(.Await(next, wait_keys(next.round), null)))
      }
      if kind in ["steer", "resume", "interrupt"] {
        let next = answer_command(cp, sig, kind)?
        var receipt = "rejected:unexpected"
        if let pending = next.pending { receipt = pending.receipt ?? receipt }
        let payload: Map[Any] = {command_id: text_of(sig, "command_id") ?? "", method: kind, hash: text_of(sig, "hash") ?? "", receipt: receipt}
        return Ok(drive.just(.Perform(next, request("command", payload, .Keyed))))
      }
      if kind == "result" {
        let st = text_of(sig, "state") ?? "unknown"
        let claim = text_of(sig, "claim") ?? "missing"
        let clean = bool_of(sig, "clean") ?? false
        let fx_left = bool_of(sig, "fx_left") ?? false
        let pi_live = bool_of(sig, "pi_live") ?? false
        let unfinished = bool_of(sig, "unfinished") ?? claim == "missing"
        let release = release_for(st, clean, fx_left, pi_live)
        let next = {...cp, round: cp.round + 1, state: st, claim: claim, unfinished: unfinished, clean: clean, fx_left: fx_left, pi_live: pi_live,
          pending: Pending(kind: "settle", release:, receipt: null, state: st, claim:)}
        let payload: Map[Any] = {session: cp.id, state: st, claim: claim, release: release}
        return Ok(drive.just(.Perform(next, request("settle", payload, .Once))))
      }
      Ok(drive.just(.Finish(model.Outcome(verdict: .Failed, value: {state: "unknown", reason: "unexpected-signal"}))))
    }
    model.Settled(finding) => {
      let cp = view.checkpoint.require(SessionState)?
      let pending = cp.pending
      if pending == null {
        return Ok(drive.just(.Finish(model.Outcome(verdict: .Failed, value: {state: "unknown", reason: "settled-without-pending"}))))
      }
      if pending.kind in ["command", "settle"] {
        if finding is .Applied(_) {
          let done = {...cp, pending: null}
          return Ok(drive.just(.Await(done, wait_keys(done.round), null)))
        }
        return Ok(drive.just(.Finish(model.Outcome(verdict: .Failed, value: {state: "unknown", reason: "effect-refused"}))))
      }
      Ok(drive.just(.Finish(model.Outcome(verdict: .Failed, value: {state: "unknown", reason: "unexpected-settled"}))))
    }
    else => Ok(drive.just(.Finish(model.Outcome(verdict: .Failed, value: {state: "unknown", reason: "unexpected-wake"}))))
  }
}

pure lease_decide(view: runtime.View) -> Result[model.Step, Error] {
  let input = view.input.require(LeaseInput)?
  match view.wake {
    model.Started => {
      let cp = LeaseState(...input, round: 0, phase: "claiming")
      let payload: Map[Any] = {token: input.token, holder: input.holder, epoch: input.epoch}
      Ok(drive.just(.Perform(cp, request("claim", payload, .Keyed))))
    }
    model.Settled(finding) => {
      let cp = view.checkpoint.require(LeaseState)?
      if finding is .Applied(_) {
        if cp.phase == "claiming" {
          let held = {...cp, phase: "held"}
          return Ok(drive.just(.Await(held, [rel_key(held.round)], null)))
        }
        return Ok(drive.just(.Finish(model.Outcome(verdict: .Completed, value: {released: true, token: cp.token, holder: cp.holder}))))
      }
      if finding is .Rejected(_) {
        return Ok(drive.just(.Finish(model.Outcome(verdict: .Failed, value: {claim: "busy", token: cp.token, holder: cp.holder}))))
      }
      Ok(drive.just(.Finish(model.Outcome(verdict: .Failed, value: {claim: "effect-failed", token: cp.token, holder: cp.holder}))))
    }
    model.Signalled(_, value) => {
      let cp = view.checkpoint.require(LeaseState)?
      let sig = value.require(Map[Any])?
      let by = text_of(sig, "by") ?? ""
      if by == cp.holder {
        let next = {...cp, phase: "releasing"}
        let payload: Map[Any] = {token: cp.token, holder: cp.holder, epoch: cp.epoch}
        return Ok(drive.just(.Perform(next, request("release", payload, .Keyed))))
      }
      let next = {...cp, round: cp.round + 1}
      Ok(drive.just(.Await(next, [rel_key(next.round)], null)))
    }
    else => Ok(drive.just(.Finish(model.Outcome(verdict: .Failed, value: {claim: "unexpected-wake", token: input.token, holder: input.holder}))))
  }
}

## What the fleet consumer does on an Advance turn (fixture.drive::decide signature style).
export pure decide(view: runtime.View) -> Result[model.Step, Error] {
  return lease_decide(view) when view.kind == "fleet.lease"
  session_decide(view)
}

## What the fleet consumer does on a Cancel turn: once more to compensate and release a held lease, then end.
export pure stop(view: runtime.View) -> Result[model.Step, Error] {
  if view.kind == "fleet.lease" {
    return Ok(drive.just(.Finish(model.Outcome(verdict: .Cancelled, value: null))))
  }
  match view.checkpoint.require(SessionState) {
    Err(_) => Ok(drive.just(.Finish(model.Outcome(verdict: .Cancelled, value: {state: "cancelled", release: false})))),
    Ok(cp) => {
      if let pending = cp.pending {
        if pending.kind == "cancel" {
          return Ok(drive.just(.Finish(model.Outcome(verdict: .Cancelled, value: {state: "cancelled", release: pending.release}))))
        }
      }
      let release = release_for(cp.state, cp.clean, cp.fx_left, cp.pi_live)
      let next = {...cp, pending: Pending(kind: "cancel", release:, receipt: null, state: null, claim: null)}
      let payload: Map[Any] = {session: cp.id, release: release}
      Ok(drive.just(.Perform(next, request("cancel", payload, .Keyed))))
    }
  }
}

type LeaseRow = {token: Str, holder: Str, epoch: Int, released: Int, claim_key: Str}
type LeaseRef = {token: Str, epoch: Int}
type CommandRow = {command_id: Str, method: Str, hash: Str, receipt: Str}
type SettleRow = {session: Str, state: Str, claim: Str?, release: Int}

proc create(db: SqliteDb) -> Result[SqliteDb, Error] {
  let _ = db.execute("CREATE TABLE applied (key TEXT PRIMARY KEY, operation TEXT NOT NULL, payload TEXT NOT NULL, times INTEGER NOT NULL) STRICT")?
  let _ = db.execute("CREATE TABLE lease (token TEXT PRIMARY KEY, holder TEXT NOT NULL, epoch INTEGER NOT NULL, released INTEGER NOT NULL CHECK (released IN (0, 1)), claim_key TEXT NOT NULL) STRICT")?
  let _ = db.execute("CREATE TABLE command (command_id TEXT PRIMARY KEY, method TEXT NOT NULL, hash TEXT NOT NULL, receipt TEXT NOT NULL) STRICT")?
  let _ = db.execute("CREATE TABLE settle (session TEXT PRIMARY KEY, state TEXT NOT NULL, claim TEXT, release INTEGER NOT NULL CHECK (release IN (0, 1))) STRICT")?
  Ok(db)
}

## The local fleet service ledger, in memory.
export proc ledger() -> Result[SqliteDb, Error] { create(sqlite.memory()?) }

proc mark(books: SqliteDb, effect: runtime.Effect) {
  let text = json.encode(effect.payload)?
  let _ = books.execute("INSERT INTO applied (key, operation, payload, times) VALUES (?, ?, ?, 1) ON CONFLICT (key) DO NOTHING", [effect.key, effect.operation, text])?
  Ok(())
}

proc seen(books: SqliteDb, key: Str) -> Result[Bool, Error] {
  Ok(!books.query("SELECT 1 FROM applied WHERE key = ?", [key])?.rows.is_empty())
}

## The stored lease row of a token, or null.
export proc lease_row(db: SqliteDb, token: Str) -> Result[LeaseRow?, Error] {
  let rows = sqlite.rows(db, "SELECT token, holder, epoch, released, claim_key FROM lease WHERE token = ?", [token])?.require(List[LeaseRow])?
  Ok(if rows.is_empty() { null } else { rows[0] })
}

## The stored command receipt row of a command ID, or null.
export proc command_row(db: SqliteDb, command_id: Str) -> Result[CommandRow?, Error] {
  let rows = sqlite.rows(db, "SELECT command_id, method, hash, receipt FROM command WHERE command_id = ?", [command_id])?.require(List[CommandRow])?
  Ok(if rows.is_empty() { null } else { rows[0] })
}

## The stored settlement row of a session, or null.
export proc settle_row(db: SqliteDb, session: Str) -> Result[SettleRow?, Error] {
  let rows = sqlite.rows(db, "SELECT session, state, claim, release FROM settle WHERE session = ?", [session])?.require(List[SettleRow])?
  Ok(if rows.is_empty() { null } else { rows[0] })
}

## Whether a session holds a lease, released it, or never held one.
export proc lease_status(db: SqliteDb, holder: Str) -> Result[Str, Error] {
  let rows = sqlite.rows(db, "SELECT token, holder, epoch, released, claim_key FROM lease WHERE holder = ? ORDER BY token", [holder])?.require(List[LeaseRow])?
  return Ok("none") when rows.is_empty()
  for row in rows { return Ok("held") when row.released == 0 }
  Ok("released")
}

## The live holder of a token, or null when it is free.
export proc lease_holder(db: SqliteDb, token: Str) -> Result[Str?, Error] {
  let row = lease_row(db, token)?
  return Ok(null) when row == null or row.released == 1
  Ok(row.holder)
}

proc signal_leases(store: SqliteDb, books: SqliteDb, session: Str, now: Int) {
  let rows = sqlite.rows(books, "SELECT token, epoch FROM lease WHERE holder = ? AND released = 0 ORDER BY token", [session])?.require(List[LeaseRef])?
  for ref in rows {
    let id = lease_task_name(ref.token, ref.epoch)
    let row = runtime.inspect(store, id)?
    if row != null and row.phase != .Done {
      let checkpoint = json.decode(row.checkpoint ?? "null")?.require(LeaseState)?
      let value: Map[Any] = {kind: "release", by: session}
      let _ = runtime.signal(store, id, rel_key(checkpoint.round), value, now)?
    }
  }
  Ok(())
}

## Perform one fleet effect against the SQLite service; the service remembers each effect key.
export proc perform(store: SqliteDb, books: SqliteDb, effect: runtime.Effect, now: Int) -> Result[model.Finding, Error] {
  let payload = effect.payload.require(Map[Any])?
  match effect.operation {
    "claim" => {
      let token = text_of(payload, "token") ?? ""
      let holder = text_of(payload, "holder") ?? ""
      let epoch = int_of(payload, "epoch") ?? 0
      let existing = lease_row(books, token)?
      if existing != null and existing.released == 0 and existing.holder != holder {
        return Ok(.Rejected("worktree-busy"))
      }
      mark(books, effect)
      let _ = books.execute("INSERT INTO lease (token, holder, epoch, released, claim_key) VALUES (?, ?, ?, 0, ?) ON CONFLICT (token) DO UPDATE SET holder = excluded.holder, epoch = excluded.epoch, released = 0, claim_key = excluded.claim_key",
        [token, holder, epoch, effect.key])?
      Ok(.Applied({claim: "granted", token: token, epoch: epoch, holder: holder}))
    }
    "release" => {
      let token = text_of(payload, "token") ?? ""
      let holder = text_of(payload, "holder") ?? ""
      let existing = lease_row(books, token)?
      return Ok(.Rejected("not-holder")) when existing == null or existing.holder != holder
      mark(books, effect)
      let _ = books.execute("UPDATE lease SET released = 1 WHERE token = ? AND holder = ?", [token, holder])?
      Ok(.Applied({released: true, token: token, holder: holder}))
    }
    "command" => {
      let command_id = text_of(payload, "command_id") ?? ""
      let method = text_of(payload, "method") ?? ""
      let hash = text_of(payload, "hash") ?? ""
      let receipt = text_of(payload, "receipt") ?? ""
      mark(books, effect)
      let _ = books.execute("INSERT INTO command (command_id, method, hash, receipt) VALUES (?, ?, ?, ?) ON CONFLICT (command_id) DO NOTHING",
        [command_id, method, hash, receipt])?
      Ok(.Applied({receipt: receipt, command_id: command_id}))
    }
    "settle" => {
      let session = text_of(payload, "session") ?? ""
      let state = text_of(payload, "state") ?? ""
      let claim = text_of(payload, "claim") ?? "missing"
      let release = bool_of(payload, "release") ?? false
      mark(books, effect)
      let _ = books.execute("INSERT INTO settle (session, state, claim, release) VALUES (?, ?, ?, ?) ON CONFLICT (session) DO UPDATE SET state = excluded.state, claim = excluded.claim, release = excluded.release",
        [session, state, claim, if release { 1 } else { 0 }])?
      if release { signal_leases(store, books, session, now) }
      Ok(.Applied({state: state, claim: claim, release: release}))
    }
    "cancel" => {
      let session = text_of(payload, "session") ?? ""
      let release = bool_of(payload, "release") ?? false
      mark(books, effect)
      let _ = books.execute("INSERT INTO settle (session, state, claim, release) VALUES (?, ?, NULL, ?) ON CONFLICT (session) DO UPDATE SET state = excluded.state, claim = NULL, release = excluded.release",
        [session, "cancelled", if release { 1 } else { 0 }])?
      if release { signal_leases(store, books, session, now) }
      Ok(.Applied({state: "cancelled", release: release}))
    }
    else => Ok(.Rejected(f"unknown operation {effect.operation}")),
  }
}

## What a reconciliation finds in the SQLite service by effect key.
export proc find(books: SqliteDb, effect: runtime.Effect) -> Result[model.Finding, Error] {
  guard seen(books, effect.key) else { return Ok(.NotApplied("no record")) }
  let payload = effect.payload.require(Map[Any])?
  match effect.operation {
    "settle" | "cancel" => {
      let session = text_of(payload, "session") ?? ""
      let row = settle_row(books, session)?
      return Ok(.NotApplied("no settle row")) when row == null
      Ok(.Applied({state: row.state, claim: row.claim, release: row.release == 1}))
    }
    "command" => {
      let command_id = text_of(payload, "command_id") ?? ""
      let row = command_row(books, command_id)?
      return Ok(.NotApplied("no command row")) when row == null
      Ok(.Applied({receipt: row.receipt}))
    }
    "claim" => {
      let token = text_of(payload, "token") ?? ""
      let row = lease_row(books, token)?
      return Ok(.NotApplied("no lease row")) when row == null
      Ok(.Applied({claim: "granted", token: token, holder: row.holder, epoch: row.epoch}))
    }
    "release" => {
      let token = text_of(payload, "token") ?? ""
      let row = lease_row(books, token)?
      return Ok(.NotApplied("no lease row")) when row == null
      Ok(.Applied({released: row.released == 1, token: token, holder: row.holder}))
    }
    else => Ok(.NotApplied("unknown operation")),
  }
}

## One decision record, the same shape both the runtime answers and the incumbent model produce.
export pure decision_admit(admission: Str, state: Str, refusal: Str?) -> Map[Any] {
  var out: Map[Any] = {admission: admission, state: state}
  if refusal != null { out["refusal"] = refusal }
  out
}

## One settlement decision record.
export pure decision_settle(delivery: Str, state: Str, claim: Str, release: Bool, lease: Str) -> Map[Any] {
  {delivery: delivery, state: state, claim: claim, release: release, lease: lease}
}

## One command decision record.
export pure decision_command(delivery: Str, receipt: Str, run_id: Int?) -> Map[Any] {
  {delivery: delivery, receipt: receipt, run_id: run_id}
}

## One lease claim decision record.
export pure decision_lease_claim(admission: Str, claim: Str, holder: Str?) -> Map[Any] {
  {admission: admission, claim: claim, holder: holder}
}

## One lease release decision record.
export pure decision_lease_release(delivery: Str, released: Bool, holder: Str?) -> Map[Any] {
  {delivery: delivery, released: released, holder: holder}
}

## One cancellation decision record.
export pure decision_cancel(cancellation: Str, lease: Str) -> Map[Any] {
  {cancellation: cancellation, lease: lease}
}

## One command lookup decision record.
export pure decision_lookup(receipt: Str) -> Map[Any] { {receipt: receipt} }

## One owner generation decision record.
export pure decision_generation(generation: Int) -> Map[Any] { {generation: generation} }

## One handoff decision record.
export pure decision_handoff(delivery: Str, changed: Bool, owner_generation: Int?) -> Map[Any] {
  {delivery: delivery, changed: changed, owner_generation: owner_generation}
}

## The input record an admit event names.
## The root task of one admitted session record.
export pure session_child(input: SessionInput) -> model.Child {
  model.Child(name: input.id, kind: "fleet.session", version: 1, input:)
}

## The input record an admit event names.
export pure input_of(ev: Event) -> SessionInput {
  SessionInput(id: ev.session ?? "", repo: ev.repo ?? "", schema_version: ev.schema_version ?? 0, tier: ev.tier ?? "unknown",
    plan: ev.plan ?? "none", execution: ev.execution ?? "none", executor: ev.executor ?? "none",
    attempt_limit: ev.attempt_limit ?? 0, attempts: ev.attempts ?? 0, continuations: ev.continuations ?? 0,
    steers: ev.steers ?? 0, extensions: ev.extensions ?? 0, owner_generation: ev.owner_generation ?? 0,
    owner: ev.owner ?? "none", flags: ev.flags ?? [])
}

type IncSession = {
  input: SessionInput, refusal: Str?, state: Str, claim: Str?, unfinished: Bool, attempts: Int, continuations: Int,
  steers: Int, extensions: Int, owner_generation: Int, run_id: Int, clean: Bool, fx_left: Bool, pi_live: Bool,
  cancelled: Bool, done: Bool,
}
type IncCommand = {hash: Str, receipt: Str}
type IncLease = {holder: Str, epoch: Int, released: Bool}

pure inc_lease_status(leases: Map[IncLease], holder: Str) -> Str {
  var found = false
  for {key: token, value: row} in leases {
    if row.holder == holder {
      found = true
      return "held" unless row.released
    }
  }
  if found { "released" } else { "none" }
}

pure release_all(leases: Map[IncLease], holder: Str) -> Map[IncLease] {
  var out: Map[IncLease] = {}
  for {key: token, value: row} in leases {
    if row.holder == holder and !row.released { out[token] = IncLease(holder: row.holder, epoch: row.epoch, released: true) } else { out[token] = row }
  }
  out
}

## The incumbent model, transcribing usr's decisions for the same events in calm order.
export pure incumbent(events: List[Event]) -> Result[List[Map[Any]], Error] {
  var generations: Map[Int] = {}
  var sessions: Map[IncSession] = {}
  var leases: Map[IncLease] = {}
  var commands: Map[IncCommand] = {}
  let out: List[Map[Any]] = collect {
    for ev in events {
      continue when ev.t == "header"
      if ev.t == "admit" {
        let input = input_of(ev)
        let id = input.id
        if id in sessions {
          let old = sessions[id]
          if json.encode(old.input)? == json.encode(input)? {
            yield decision_admit("duplicate", old.state, old.refusal)
          } else {
            yield decision_admit("conflict", old.state, old.refusal)
          }
        } else {
          let refusal = decode_refusal(input)
          let state = if refusal != null { "unknown" } else { "running" }
          sessions[id] = IncSession(
            input:,
            refusal:,
            state:,
            claim: null,
            unfinished: false,
            attempts: input.attempts,
            continuations: input.continuations,
            steers: input.steers,
            extensions: input.extensions,
            owner_generation: input.owner_generation,
            run_id: 1,
            clean: false,
            fx_left: false,
            pi_live: false,
            cancelled: false,
            done: refusal != null,
          )
          yield decision_admit("admitted", state, refusal)
        }
      } else if ev.t == "settle" {
        let sid = ev.session ?? ""
        let st = ev.state ?? "unknown"
        let claim = ev.claim ?? "missing"
        let clean = ev.clean ?? false
        let fx_left = ev.fx_left ?? false
        let pi_live = ev.pi_live ?? false
        let release = release_for(st, clean, fx_left, pi_live)
        if ! (sid in sessions) {
          yield decision_settle("not-found", st, claim, release, "none")
        } else {
          let s = sessions[sid]
          if s.cancelled or s.done {
            yield decision_settle("closed", st, claim, release, inc_lease_status(leases, sid))
          } else {
            let unfinished = ev.unfinished ?? claim == "missing"
            sessions[sid] = {
              ...s,
              state: st,
              claim: claim,
              unfinished: unfinished,
              clean: clean,
              fx_left: fx_left,
              pi_live: pi_live,
            }
            if release { leases = release_all(leases, sid) }
            yield decision_settle("delivered", st, claim, release, inc_lease_status(leases, sid))
          }
        }
      } else if ev.t == "lease.claim" or ev.t == "lease.held" {
        let token = ev.token ?? ""
        let holder = ev.holder ?? ""
        if token in leases {
          let row = leases[token]
          if ! row.released {
            if row.holder == holder {
              yield decision_lease_claim("duplicate", "busy", row.holder)
            } else {
              yield decision_lease_claim("conflict", "busy", row.holder)
            }
          } else {
            leases[token] = IncLease(holder:, epoch: row.epoch + 1, released: false)
            yield decision_lease_claim("admitted", "granted", holder)
          }
        } else {
          leases[token] = IncLease(holder:, epoch: 1, released: false)
          yield decision_lease_claim("admitted", "granted", holder)
        }
      } else if ev.t == "lease.release" {
        let token = ev.token ?? ""
        let by = ev.by ?? ""
        if ! (token in leases) {
          yield decision_lease_release("not-found", false, null)
        } else {
          let row = leases[token]
          if row.released {
            yield decision_lease_release("closed", false, null)
          } else if row.holder == by {
            leases[token] = IncLease(holder: row.holder, epoch: row.epoch, released: true)
            yield decision_lease_release("delivered", true, null)
          } else {
            yield decision_lease_release("delivered", false, row.holder)
          }
        }
      } else if ev.t == "command" {
        let sid = ev.session ?? ""
        let cid = ev.command_id ?? ""
        let hash = ev.hash ?? ""
        let method = ev.method ?? ""
        if cid in commands {
          let rec = commands[cid]
          var run_id = null
          if sid in sessions { run_id = sessions[sid].run_id }
          if rec.hash == "" or rec.hash == hash {
            yield decision_command("duplicate", rec.receipt, run_id)
          } else {
            yield decision_command("conflict", "rejected:command-id-conflict", run_id)
          }
        } else if ! (sid in sessions) {
          yield decision_command("not-found", "rejected:not-found", null)
        } else {
          let s = sessions[sid]
          if s.cancelled or s.done {
            yield decision_command("closed", "rejected:closed", null)
          } else {
            let repo = ev.repo ?? s.input.repo
            let endpoint = generations.get(repo) ?? s.owner_generation
            let tgen = ev.target_generation ?? 0
            let trun = ev.target_run ?? 0
            if stale(endpoint, s.owner_generation, s.run_id, tgen, trun) {
              commands[cid] = IncCommand(hash:, receipt: "rejected:stale-target")
              yield decision_command("delivered", "rejected:stale-target", s.run_id)
            } else {
              let ruled = command_rule(
                method,
                s.state,
                s.input.execution,
                s.claim,
                s.unfinished,
                s.attempts,
                s.continuations,
                s.steers,
                s.extensions,
                s.input.attempt_limit,
                ev.extension ?? 0,
              )
              sessions[sid] = {
                ...s,
                state: ruled.state,
                attempts: ruled.attempts,
                continuations: ruled.continuations,
                steers: ruled.steers,
                extensions: ruled.extensions,
                run_id: s.run_id + ruled.run_delta,
              }
              commands[cid] = IncCommand(hash:, receipt: ruled.receipt)
              yield decision_command("delivered", ruled.receipt, s.run_id + ruled.run_delta)
            }
          }
        }
      } else if ev.t == "command.lookup" {
        let cid = ev.command_id ?? ""
        if cid in commands {
          yield decision_lookup(commands[cid].receipt)
        } else {
          yield decision_lookup("unknown-command")
        }
      } else if ev.t == "owner.start" {
        let repo = ev.repo ?? ""
        generations[repo] = 1
        yield decision_generation(1)
      } else if ev.t == "owner.restart" {
        let repo = ev.repo ?? ""
        let gen = (generations.get(repo) ?? 0) + 1
        generations[repo] = gen
        yield decision_generation(gen)
      } else if ev.t == "owner.generation" {
        let repo = ev.repo ?? ""
        let gen = ev.generation ?? 0
        generations[repo] = gen
        yield decision_generation(gen)
      } else if ev.t == "owner.handoff" {
        let sid = ev.session ?? ""
        let gen = ev.generation ?? 0
        if ! (sid in sessions) {
          yield decision_handoff("not-found", false, null)
        } else {
          let s = sessions[sid]
          if s.cancelled or s.done {
            yield decision_handoff("closed", false, s.owner_generation)
          } else {
            let changed = s.owner_generation != gen
            if changed { sessions[sid] = {...s, owner_generation: gen} }
            yield decision_handoff("delivered", changed, gen)
          }
        }
      } else if ev.t == "cancel" {
        let sid = ev.session ?? ""
        if ! (sid in sessions) {
          yield decision_cancel("not-found", "none")
        } else {
          let s = sessions[sid]
          if s.cancelled or s.done {
            yield decision_cancel("ended", inc_lease_status(leases, sid))
          } else {
            let release = release_for(s.state, s.clean, s.fx_left, s.pi_live)
            if release { leases = release_all(leases, sid) }
            sessions[sid] = {...s, cancelled: true}
            yield decision_cancel("marked", inc_lease_status(leases, sid))
          }
        }
      }
    }
  }
  Ok(out)
}
