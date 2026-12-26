##! Shadow the usr fleet's decisions with xd against sanitized real traces and a synthetic protocol trace.
##!
##!   xsh dev/shadow.xsh [--faults N] [DIRECTORY] [TRACE...]
##!   xsh dev/shadow.xsh --extract DIR
##!
##! With no TRACE, every fixtures/fleet/*.jsonl runs. With no DIRECTORY, stores and logs live
##! in a temporary directory; DIRECTORY is created if missing. Stores are private 0600 xd
##! files replayed against a disposable in-memory SQLite ledger. Nothing here contacts a
##! network, dispatches a worker, touches a socket or mutates a production checkout: it reads
##! traces only, and `--extract` scans a copied worker-bridge tree read-only, emitting only
##! whitelisted enums, counts, booleans and opaque tokens (never prompts, paths, timestamps,
##! ids, steer messages or job payloads).
##!
##! The pinned pair is required:
##!
##!   eval "PATH=$(dev/acquire):$PATH"
##!   xsh dev/shadow.xsh
##!   xsh dev/shadow.xsh --extract ~/repos > fixtures/fleet/usr-01c0093c.jsonl
##!   xsh dev/shadow.xsh --faults 3 .work/tmp/run fixtures/fleet/protocol.jsonl
##!
##! Each trace replays in five modes: calm (every decision field compared with the transcribed
##! incumbent model in fixtures/fleet.xsh, then every expect field checked), duplicate (every
##! idempotent event re-delivered immediately and after settlement, zero ledger/child delta),
##! disorder (duplicates before a task's first await, post-cancel results last, trailing
##! post-restart commands last), restart (owner killed at --faults deterministic boundaries,
##! capped at 4 so no task reaches RESTARTS=5; stale views and effects must be fenced) and
##! unknown (absent session, lease and command ids, a closed task, a differing command hash
##! where a command slot exists, and one Once effect driven through doubt, reconciliation and
##! unknown to resolve). Every mode ends with the same rows and ledger as calm and all 25 laws
##! hold after every committed state, including direct runtime calls and recovered opens.
##! Exit status is 0 only when every trace passes. `--extract` fails on a missing, unreadable
##! or empty extract root rather than printing an empty trace.
##!
##! Counts in the output line: decisions are the unique calm comparison points against the
##! incumbent model (one per compared field); expect counts the expect assertions checked on
##! top of those; matched is decisions plus expect fields that matched (every one asserted);
##! duplicates are idempotent re-deliveries that left zero task, effect or ledger delta;
##! unknown counts every Missing, Shut, Differs, unknown-command, stale-target or unknown-
##! effect outcome observed during the unknown replay; fenced counts stale-owner commit and
##! settle attempts refused with Fenced; restarts counts owner restarts in the restart and
##! unknown modes plus protocol owner.restart events.

use fixtures.drive
use fixtures.fleet
use fixtures.invariants
use fs
use json
use sqlite
use xd.model
use xd.runtime

const USR_PIN = "01c0093c31c516ea6b935bb0dd2ed4f02a1189af"
const TIERS = ["scout", "mechanic", "worker", "expert"]
const PLANS = ["leaf", "fx-fallback", "codex-last", "pi-only"]
const EXECUTIONS = ["process", "pi", "transition"]
const EXECUTORS = ["codex", "fx", "pi"]
const CLAIMS = ["met", "not_met", "missing"]
const STATES = ["running", "queued", "idle_or_queued", "succeeded", "incomplete", "failed", "turn_limit",
  "cancelled", "canceled", "timed_out", "interrupted", "unknown_or_interrupted", "blocked_partial_work",
  "blocked_admission", "blocked_transition", "blocked_fallback", "unknown"]

type Gen = {repo: Str, gen: Int}
type Slot = {cid: Str, task: Str, key: Str, value: Any}
type Rec = {
  index: Int, kind: Str, name: Str, child_kind: Str, task: Str, key: Str, value: Any, input: Any, answer: Map[Any],
}
type State = {
  mode: Str, path: Path, kinds: List[runtime.Kind], owner: runtime.Owner, ledger: SqliteDb, now: Int, calls: Int,
  deaths: List[Int], restarts: Int, fenced: Int, duplicates: Int, unknown: Int, gens: List[Gen], slots: List[Slot],
  recs: List[Rec], unknown_target: Str, unknown_kills: Int, unknown_value: Any,
}
type Answered = {state: State, decision: Map[Any]}
type Played = {
  calls: Int, restarts: Int, fenced: Int, duplicates: Int, unknown: Int, signature: List[Str],
  decisions: List[Map[Any]],
}
type Job = {mode: Str, deaths: List[Int]}
type NamedPlayed = {mode: Str, played: Played}
type Report = {line: Str, decisions: Int, expects: Int, matched: Int, duplicates: Int, unknown: Int, fenced: Int, restarts: Int}
type RawResult = {stem: Str, state: Str, claim: Str, unfinished: Bool}
type RawPi = {id: Str, stem: Str}
type RawSession = {
  dir: Int, sid: Str, schema_version: Int, tier: Str, plan: Str, execution: Str, executor: Str, attempt_limit: Int,
  attempts: Int, continuations: Int, steers: Int, extensions: Int, owner_id: Str, owner_generation: Int, flags: List[Str],
  result_state: Str?, result_claim: Str?, result_unfinished: Bool?,
}
type RawLease = {dir: Int, sid: Str, cwd: Str}
type RawDir = {
  path: Path, generation: Int?, steer_files: Int, job_files: Int, results: Int, sessions: List[RawSession], leases: List[RawLease],
}

pure gen_of(gens: List[Gen], repo: Str) -> Int? {
  for g in gens { return g.gen when g.repo == repo }
  null
}

pure with_gen(gens: List[Gen], repo: Str, gen: Int) -> List[Gen] {
  return gens + [Gen(repo:, gen:)] when repo not in [g.repo for g in gens]
  [if g.repo == repo { Gen(repo:, gen:) } else { g } for g in gens]
}

pure slot_of(slots: List[Slot], cid: Str) -> Slot? {
  for slot in slots { return slot when slot.cid == cid }
  null
}

pure delivery_name(delivery: runtime.Delivery) -> Str { f"{delivery}" }

pure admission_name(admission: runtime.Admission) -> Str { f"{admission}" }

pure cancellation_name(cancellation: runtime.Cancellation) -> Str { f"{cancellation}" }

## Map a raw record string to a closed set; absent becomes the extractor marker, anything else "other".
pure closed_enum(value: Str, known: List[Str], absent: Str) -> Str {
  return absent when value == ""
  return value when value in known
  "other"
}

pure as_map(value: Any) -> Map[Any] {
  var out: Map[Any] = {}
  if let Ok(found) = value.require(Map[Any]) {
    out = found
  }

  out
}

pure as_list(value: Any) -> List[Any] {
  var out = []
  if let Ok(found) = value.require(List[Any]) {
    out = found
  }

  out
}

pure object_at(m: Map[Any], key: Str) -> Map[Any] { as_map(fleet.member(m, key)) }

pure list_at(m: Map[Any], key: Str) -> List[Any] { as_list(fleet.member(m, key)) }

proc read_map(path: Path) -> Map[Any]? {
  if let Ok(value) = json.read(path) {
    if let Ok(found) = value.require(Map[Any]) {
      found
    } else {
      null
    }
  } else {
    null
  }
}

proc counts(owner: runtime.Owner, ledger: SqliteDb) -> Result[List[Int], Error] {
  let store = owner.db.query("SELECT (SELECT count(*) FROM task), (SELECT count(*) FROM effect)")?.rows[0]
  let books = ledger.query("SELECT (SELECT count(*) FROM applied), (SELECT coalesce(sum(times), 0) FROM applied), (SELECT count(*) FROM lease), (SELECT coalesce(sum(released), 0) FROM lease), (SELECT count(*) FROM command), (SELECT count(*) FROM settle)")?.rows[0]
  Ok([store[0].require()?, store[1].require()?, books[0].require()?, books[1].require()?,
       books[2].require()?, books[3].require()?, books[4].require()?, books[5].require()?])
}

proc signature(owner: runtime.Owner, ledger: SqliteDb) -> Result[List[Str], Error] {
  let db = owner.db
  var after = ""
  let lines: List[Str] = collect {
    while true {
      let rows = runtime.list(db, after:, limit: 200, finished: true)?
      break when rows.is_empty()
      for row in rows {
        var entry: Map[Any] = {}
        entry["id"] = row.id
        entry["owner"] = row.owner
        entry["name"] = row.name
        entry["kind"] = row.kind
        entry["version"] = row.version
        entry["input"] = row.input
        entry["phase"] = f"{row.phase}"
        entry["checkpoint"] = row.checkpoint
        entry["parked"] = row.parked
        entry["wake"] = row.wake
        entry["due"] = row.due
        entry["cancelled"] = row.cancelled
        entry["cancel_reason"] = row.cancel_reason
        entry["verdict"] = if let verdict = row.verdict { f"{verdict}" } else { null }
        entry["value"] = row.value
        entry["live"] = row.live
        entry["effects"] = row.effects
        yield f"task {json.encode(entry)?}"
        for effect in runtime.effects(db, row.id)? {
          var item: Map[Any] = {}
          item["task"] = effect.task
          item["number"] = effect.number
          item["operation"] = effect.operation
          item["payload"] = effect.payload
          item["policy"] = f"{effect.policy}"
          item["delay"] = effect.delay
          item["state"] = f"{effect.state}"
          item["cleanup"] = effect.cleanup
          item["result"] = effect.result
          item["note"] = effect.note
          item["digest"] = effect.digest
          yield f"effect {json.encode(item)?}"
        }
      }

      after = rows[-1].id
    }

    for row in sqlite.rows(ledger, "SELECT operation, payload, times FROM applied ORDER BY operation, payload", [])?.require(List[Map[Any]])? {
      yield f"applied {json.encode(row)?}"
    }

    for row in sqlite.rows(ledger, "SELECT token, holder, epoch, released FROM lease ORDER BY token", [])?.require(List[Map[Any]])? {
      yield f"lease {json.encode(row)?}"
    }

    for row in sqlite.rows(ledger, "SELECT command_id, method, hash, receipt FROM command ORDER BY command_id", [])?.require(List[Map[Any]])? {
      yield f"command {json.encode(row)?}"
    }

    for row in sqlite.rows(ledger, "SELECT session, state, claim, release FROM settle ORDER BY session", [])?.require(List[Map[Any]])? {
      yield f"settle {json.encode(row)?}"
    }
  }
  Ok(lines)
}

pure idempotent(calm: Map[Any], again: Map[Any]) -> Result[Bool, Error] {
  if "admission" in calm {
    let a = calm["admission"].require(Str)?
    let b = again["admission"].require(Str)?
    return Ok(b == a or b in ["duplicate", "conflict"])
  }
  if "delivery" in calm {
    let a = calm["delivery"].require(Str)?
    let b = again["delivery"].require(Str)?
    return Ok(b == a or b in ["duplicate", "closed"])
  }
  if "cancellation" in calm {
    let a = calm["cancellation"].require(Str)?
    let b = again["cancellation"].require(Str)?
    return Ok(b == a or b in ["already", "ended"])
  }
  if "receipt" in calm {
    let a = calm["receipt"].require(Str)?
    let b = again["receipt"].require(Str)?
    return Ok(a == b)
  }
  Ok(false)
}

proc duplicate_rec(st: State, rec: Rec) -> Result[State, Error] {
  var out = st
  return Ok(out) when rec.kind == "skip"
  let before = counts(out.owner, out.ledger)?
  let now = 1000 + rec.index * 10
  var again: Map[Any] = {}
  if rec.kind == "session_submit" or rec.kind == "lease_submit" {
    let child = model.Child(name: rec.name, kind: rec.child_kind, version: 1, input: rec.input)
    let admission = runtime.submit(out.owner.db, child, now)?
    again = {admission: admission_name(admission)}
  } else if rec.kind == "signal" {
    let delivery = runtime.signal(out.owner.db, rec.task, rec.key, rec.value, now)?
    again = {delivery: delivery_name(delivery)}
  } else if rec.kind == "cancel" {
    let cancellation = runtime.cancel(out.owner.db, rec.task, "cancelled")?
    again = {cancellation: cancellation_name(cancellation)}
  } else if rec.kind == "lookup" {
    let found = fleet.command_row(out.ledger, rec.task)?
    again = {receipt: if found == null { "unknown-command" } else { found.receipt }}
  }
  invariants.hold(out.owner.db)
  assert idempotent(rec.answer, again)?, f"event {rec.index} duplicate answered {json.encode(again)?}, calm was {json.encode(rec.answer)?}"
  let after = counts(out.owner, out.ledger)?
  assert before == after, f"event {rec.index} duplicate changed state: {json.encode(before)?} -> {json.encode(after)?}"
  out.duplicates += 1
  Ok(out)
}

proc kill_only(st: State) -> Result[State, Error] {
  var out = st
  drive.kill(out.owner)
  out.owner = runtime.open(out.path, out.kinds)?
  out.restarts += 1
  invariants.hold(out.owner.db)
  Ok(out)
}

proc fenced_commit(st: State, view: runtime.View, step: model.Step) -> Result[State, Error] {
  var out = st
  let {owner: {generation: old_gen, identity: old_id, ..}, ..} = out
  drive.kill(out.owner)
  out.owner = runtime.open(out.path, out.kinds)?
  out.restarts += 1
  invariants.hold(out.owner.db)
  let stale_db = runtime.connect(out.path)?
  let stale = runtime.Owner(db: stale_db, lock: null, generation: old_gen, identity: old_id)
  match runtime.commit(stale, view, step, out.now) {
    Err(model.XdError.Fenced {..}) => { out.fenced += 1 }
    Ok(_) => fail "a stale owner committed a view",
    Err(_) => fail "a stale commit failed for another reason",
  }
  stale_db.close()
  invariants.hold(out.owner.db)
  Ok(out)
}

proc fenced_settle(st: State, effect: runtime.Effect) -> Result[State, Error] {
  var out = st
  let {owner: {generation: old_gen, identity: old_id, ..}, ..} = out
  drive.kill(out.owner)
  out.owner = runtime.open(out.path, out.kinds)?
  out.restarts += 1
  invariants.hold(out.owner.db)
  let stale_db = runtime.connect(out.path)?
  let stale = runtime.Owner(db: stale_db, lock: null, generation: old_gen, identity: old_id)
  match runtime.settle(stale, effect, .Applied(null), out.now) {
    Err(model.XdError.Fenced {..}) => { out.fenced += 1 }
    Ok(_) => fail "a stale owner settled an effect",
    Err(_) => fail "a stale settle failed for another reason",
  }
  stale_db.close()
  invariants.hold(out.owner.db)
  Ok(out)
}

proc drain(st: State) -> Result[State, Error] {
  var out = st
  while true {
    let offered = runtime.next(out.owner, out.now)?
    if out.mode == "unknown" and out.unknown_target != "" and out.unknown_kills == 0 {
      let waiting = runtime.unresolved(out.owner.db)?
      for row in waiting {
        if f"{row.task}#{row.number}" == out.unknown_target {
          runtime.resolve(out.owner.db, row.task, row.number, .Applied(out.unknown_value), out.now)
          invariants.hold(out.owner.db)
          out.unknown += 1
          out.unknown_target = ""
        }
      }
      continue when offered is .Idle(_)
    }
    match offered {
      runtime.Idle(_) => { return Ok(out) }
      runtime.Advance(view) => {
        out.calls += 1
        let step = fleet.decide(view)?
        if out.calls in out.deaths {
          out = fenced_commit(out, view, step)?
          continue
        }
        match runtime.commit(out.owner, view, step, out.now)? {
          runtime.Committed(_) => { invariants.hold(out.owner.db) }
          runtime.Broke(_, why) => { fail f"{view.id} broke the rules: {why}" }
        }
      }
      runtime.Cancel(view) => {
        out.calls += 1
        let step = fleet.stop(view)?
        if out.calls in out.deaths {
          out = fenced_commit(out, view, step)?
          continue
        }
        match runtime.commit(out.owner, view, step, out.now)? {
          runtime.Committed(_) => { invariants.hold(out.owner.db) }
          runtime.Broke(_, why) => { fail f"{view.id} broke the cancellation rules: {why}" }
        }
      }
      runtime.Perform(effect) => {
        out.calls += 1
        if out.mode == "unknown" and out.unknown_target == "" and out.unknown_kills > 0 and effect.operation == "settle" and effect.probe == 0 {
          let payload = effect.payload.require(Map[Any])?
          let finding = fleet.perform(out.owner.db, out.ledger, effect, out.now)?
          if finding is .Rejected(_) { fail "a settlement effect was rejected" }
          out.unknown_value = {state: fleet.text_of(payload, "state") ?? "", claim: fleet.text_of(payload, "claim") ?? "missing", release: fleet.bool_of(payload, "release") ?? false}
          out.unknown_target = f"{effect.task}#{effect.number}"
          out.unknown_kills = runtime.PROBES
          out = kill_only(out)?
          continue
        }
        if out.calls in out.deaths {
          out = fenced_settle(out, effect)?
          continue
        }
        let finding = fleet.perform(out.owner.db, out.ledger, effect, out.now)?
        out.calls += 1
        if out.calls in out.deaths {
          out = fenced_settle(out, effect)?
          continue
        }
        let _ = runtime.settle(out.owner, effect, finding, out.now)?
        invariants.hold(out.owner.db)
      }
      runtime.Reconcile(effect) => {
        out.calls += 1
        if out.mode == "unknown" and out.unknown_target == f"{effect.task}#{effect.number}" and out.unknown_kills > 0 {
          out = kill_only(out)?
          out.unknown_kills -= 1
          continue
        }
        if out.calls in out.deaths {
          out = fenced_settle(out, effect)?
          continue
        }
        let finding = fleet.find(out.ledger, effect)?
        out.calls += 1
        if out.calls in out.deaths {
          out = fenced_settle(out, effect)?
          continue
        }
        let _ = runtime.settle(out.owner, effect, finding, out.now)?
        invariants.hold(out.owner.db)
      }
    }
  }
}

proc apply_event(st: State, ev: fleet.Event, idx: Int, early: Bool) -> Result[Answered, Error] {
  var out = st
  out.now = 1000 + idx * 10
  let t = ev.t
  if t == "admit" {
    let input = fleet.input_of(ev)
    let child = fleet.session_child(input)
    let admission = runtime.submit(out.owner.db, child, out.now)?
    invariants.hold(out.owner.db)
    if !(out.mode == "disorder" and early) { out = drain(out)? }
    let found = runtime.inspect(out.owner.db, input.id)?
    if found == null { fail f"admitted session {input.id} is missing" }
    var decision: Map[Any] = {}
    if found.phase == .Done {
      let value = json.decode(found.value ?? "null")?.require(Map[Any])?
      decision = fleet.decision_admit(admission_name(admission), fleet.text_of(value, "state") ?? "unknown", fleet.text_of(value, "reason"))
    } else if found.checkpoint == null {
      decision = fleet.decision_admit(admission_name(admission), "running", null)
    } else {
      let cp = json.decode(found.checkpoint)?.require(fleet.SessionState)?
      decision = fleet.decision_admit(admission_name(admission), cp.state, null)
    }
    out.recs += [Rec(index: idx, kind: "session_submit", name: child.name, child_kind: "fleet.session", task: "", key: "", value: null, input: child.input, answer: decision)]
    return Ok(Answered(state: out, decision:))
  }
  if t == "lease.claim" or t == "lease.held" {
    let token = ev.token ?? ""
    let holder = ev.holder ?? ""
    let existing = fleet.lease_row(out.ledger, token)?
    var epoch = 1
    if existing != null { epoch = if existing.released == 0 { existing.epoch } else { existing.epoch + 1 } }
    let name = fleet.lease_task_name(token, epoch)
    let input = fleet.LeaseInput(token:, holder:, epoch:)
    let child = model.Child(name:, kind: "fleet.lease", version: 1, input:)
    let admission = runtime.submit(out.owner.db, child, out.now)?
    invariants.hold(out.owner.db)
    let adm = admission_name(admission)
    var claim = "granted"
    if adm == "duplicate" { claim = "busy" }
    if adm == "conflict" { claim = "busy" }
    if admission == .Admitted { out = drain(out)? }
    let holder_now = fleet.lease_holder(out.ledger, token)?
    let decision = fleet.decision_lease_claim(adm, claim, holder_now)
    out.recs += [Rec(index: idx, kind: "lease_submit", name: child.name, child_kind: "fleet.lease", task: "", key: "", value: null, input: child.input, answer: decision)]
    return Ok(Answered(state: out, decision:))
  }
  if t == "lease.release" {
    let token = ev.token ?? ""
    let by = ev.by ?? ""
    let value: Map[Any] = {kind: "release", by: by}
    let row = fleet.lease_row(out.ledger, token)?
    if row == null {
      let name = fleet.lease_task_name(token, 1)
      let delivered = runtime.signal(out.owner.db, name, fleet.rel_key(0), value, out.now)?
      invariants.hold(out.owner.db)
      let decision = fleet.decision_lease_release(delivery_name(delivered), false, null)
      if out.mode == "unknown" and delivered == .Missing { out.unknown += 1 }
      out.recs += [Rec(index: idx, kind: "signal", name: "", child_kind: "", task: name, key: fleet.rel_key(0), value:, input: null, answer: decision)]
      return Ok(Answered(state: out, decision:))
    }
    let name = fleet.lease_task_name(token, row.epoch)
    if row.released == 1 {
      let delivered = runtime.signal(out.owner.db, name, fleet.rel_key(0), value, out.now)?
      invariants.hold(out.owner.db)
      let decision = fleet.decision_lease_release(delivery_name(delivered), false, null)
      if out.mode == "unknown" and delivered == .Shut { out.unknown += 1 }
      out.recs += [Rec(index: idx, kind: "signal", name: "", child_kind: "", task: name, key: fleet.rel_key(0), value:, input: null, answer: decision)]
      return Ok(Answered(state: out, decision:))
    }
    let task_row = runtime.inspect(out.owner.db, name)?
    var round = 0
    if task_row != null and task_row.checkpoint != null {
      let lcp = json.decode(task_row.checkpoint)?.require(fleet.LeaseState)?
      round = lcp.round
    }
    let key = fleet.rel_key(round)
    let delivered = runtime.signal(out.owner.db, name, key, value, out.now)?
    invariants.hold(out.owner.db)
    out = drain(out)?
    let nowrow = fleet.lease_row(out.ledger, token)?
    var released = false
    var holder_now = null
    if nowrow != null {
      if nowrow.released == 0 {
        holder_now = nowrow.holder
      } else if nowrow.holder == by {
        released = true
      }
    }
    let decision = fleet.decision_lease_release(delivery_name(delivered), released, holder_now)
    out.recs += [Rec(index: idx, kind: "signal", name: "", child_kind: "", task: name, key:, value:, input: null, answer: decision)]
    return Ok(Answered(state: out, decision:))
  }
  if t == "command" {
    let sid = ev.session ?? ""
    let cid = ev.command_id ?? ""
    let method = ev.method ?? ""
    let hash = ev.hash ?? ""
    let existing_slot = slot_of(out.slots, cid)
    if let slot = existing_slot {
      var sent = slot.value
      let original = slot.value.require(Map[Any])?
      if (fleet.text_of(original, "hash") ?? "") != hash {
        var changed: Map[Any] = {k: v for {key: k, value: v} in original}
        changed["hash"] = hash
        sent = changed
      }
      let delivered = runtime.signal(out.owner.db, slot.task, slot.key, sent, out.now)?
      invariants.hold(out.owner.db)
      var label = delivery_name(delivered)
      var receipt = "rejected:command-id-conflict"
      if delivered == .Repeated {
        let found = fleet.command_row(out.ledger, cid)?
        if found != null { receipt = found.receipt }
        label = "duplicate"
      } else if delivered == .Differs {
        label = "conflict"
      } else if delivered == .Shut or delivered == .Missing {
        let found = fleet.command_row(out.ledger, cid)?
        if found != null {
          if found.hash == "" or found.hash == hash {
            label = "duplicate"
            receipt = found.receipt
          } else {
            label = "conflict"
          }
        } else if delivered == .Shut {
          label = "closed"
          receipt = "rejected:closed"
        } else {
          label = "not-found"
          receipt = "rejected:not-found"
        }
      }
      let row_now = runtime.inspect(out.owner.db, sid)?
      var run_id = null
      if row_now != null and row_now.checkpoint != null {
        let cpn = json.decode(row_now.checkpoint)?.require(fleet.SessionState)?
        run_id = cpn.run_id
      }
      let decision = fleet.decision_command(label, receipt, run_id)
      if out.mode == "unknown" and label in ["closed", "conflict", "not-found"] { out.unknown += 1 }
      out.recs += [Rec(index: idx, kind: "signal", name: "", child_kind: "", task: slot.task, key: slot.key, value: sent, input: null, answer: decision)]
      return Ok(Answered(state: out, decision:))
    }
    let row = runtime.inspect(out.owner.db, sid)?
    if row == null {
      let key = fleet.slot_key("steer", 0)
      let value: Map[Any] = {kind: method, command_id: cid, hash: hash}
      let delivered = runtime.signal(out.owner.db, sid, key, value, out.now)?
      invariants.hold(out.owner.db)
      let decision = fleet.decision_command(delivery_name(delivered), "rejected:not-found", null)
      if out.mode == "unknown" { out.unknown += 1 }
      out.recs += [Rec(index: idx, kind: "signal", name: "", child_kind: "", task: sid, key:, value:, input: null, answer: decision)]
      return Ok(Answered(state: out, decision:))
    }
    if row.cancelled == 1 or row.phase == .Done or row.phase == .Closing {
      let key = fleet.slot_key("steer", 0)
      let value: Map[Any] = {kind: method, command_id: cid, hash: hash}
      let delivered = runtime.signal(out.owner.db, sid, key, value, out.now)?
      invariants.hold(out.owner.db)
      let decision = fleet.decision_command(delivery_name(delivered), "rejected:closed", null)
      if out.mode == "unknown" { out.unknown += 1 }
      out.recs += [Rec(index: idx, kind: "signal", name: "", child_kind: "", task: sid, key:, value:, input: null, answer: decision)]
      return Ok(Answered(state: out, decision:))
    }
    let cp = json.decode(row.checkpoint ?? "null")?.require(fleet.SessionState)?
    let key = fleet.slot_key(method, cp.round)
    let repo = ev.repo ?? cp.repo
    let endpoint = gen_of(out.gens, repo) ?? cp.owner_generation
    let value: Map[Any] = {kind: method, command_id: cid, hash: hash, endpoint_generation: endpoint, target_generation: ev.target_generation ?? 0, target_run: ev.target_run ?? 0, extension: ev.extension ?? 0}
    let delivered = runtime.signal(out.owner.db, sid, key, value, out.now)?
    invariants.hold(out.owner.db)
    out.slots += [Slot(cid:, task: sid, key:, value:)]
    out = drain(out)?
    let found = fleet.command_row(out.ledger, cid)?
    var receipt = "rejected:closed"
    if let cmd = found { receipt = cmd.receipt }
    let row2 = runtime.inspect(out.owner.db, sid)?
    var run_id = null
    if row2 != null and row2.checkpoint != null {
      let cp2 = json.decode(row2.checkpoint)?.require(fleet.SessionState)?
      run_id = cp2.run_id
    }
    let decision = fleet.decision_command(delivery_name(delivered), receipt, run_id)
    if out.mode == "unknown" and receipt == "rejected:stale-target" { out.unknown += 1 }
    out.recs += [Rec(index: idx, kind: "signal", name: "", child_kind: "", task: sid, key:, value:, input: null, answer: decision)]
    return Ok(Answered(state: out, decision:))
  }
  if t == "settle" {
    let sid = ev.session ?? ""
    let state = ev.state ?? "unknown"
    let claim = ev.claim ?? "missing"
    let clean = ev.clean ?? false
    let fx_left = ev.fx_left ?? false
    let pi_live = ev.pi_live ?? false
    let unfinished = ev.unfinished ?? claim == "missing"
    let release = fleet.release_for(state, clean, fx_left, pi_live)
    let value: Map[Any] = {kind: "result", state: state, claim: claim, clean: clean, fx_left: fx_left, pi_live: pi_live, unfinished: unfinished}
    let row = runtime.inspect(out.owner.db, sid)?
    if row == null {
      let key = fleet.slot_key("result", 0)
      let delivered = runtime.signal(out.owner.db, sid, key, value, out.now)?
      invariants.hold(out.owner.db)
      let decision = fleet.decision_settle(delivery_name(delivered), state, claim, release, "none")
      if out.mode == "unknown" { out.unknown += 1 }
      out.recs += [Rec(index: idx, kind: "signal", name: "", child_kind: "", task: sid, key:, value:, input: null, answer: decision)]
      return Ok(Answered(state: out, decision:))
    }
    if row.cancelled == 1 or row.phase == .Done or row.phase == .Closing {
      var round = 0
      if row.checkpoint != null {
        let cp = json.decode(row.checkpoint)?.require(fleet.SessionState)?
        round = cp.round
      }
      let key = fleet.slot_key("result", round)
      let delivered = runtime.signal(out.owner.db, sid, key, value, out.now)?
      invariants.hold(out.owner.db)
      let lease = fleet.lease_status(out.ledger, sid)?
      let decision = fleet.decision_settle(delivery_name(delivered), state, claim, release, lease)
      if out.mode == "unknown" and delivered == .Shut { out.unknown += 1 }
      out.recs += [Rec(index: idx, kind: "signal", name: "", child_kind: "", task: sid, key:, value:, input: null, answer: decision)]
      return Ok(Answered(state: out, decision:))
    }
    var round = 0
    if row.checkpoint != null {
      let cp = json.decode(row.checkpoint)?.require(fleet.SessionState)?
      round = cp.round
    }
    let key = fleet.slot_key("result", round)
    let delivered = runtime.signal(out.owner.db, sid, key, value, out.now)?
    invariants.hold(out.owner.db)
    if out.mode == "disorder" and row.checkpoint == null {
      let _ = runtime.signal(out.owner.db, sid, key, value, out.now)?
      invariants.hold(out.owner.db)
    }
    out = drain(out)?
    let lease = fleet.lease_status(out.ledger, sid)?
    let decision = fleet.decision_settle(delivery_name(delivered), state, claim, release, lease)
    out.recs += [Rec(index: idx, kind: "signal", name: "", child_kind: "", task: sid, key:, value:, input: null, answer: decision)]
    return Ok(Answered(state: out, decision:))
  }
  if t == "cancel" {
    let sid = ev.session ?? ""
    let why = ev.why ?? "cancelled"
    let cancellation = runtime.cancel(out.owner.db, sid, why)?
    invariants.hold(out.owner.db)
    if cancellation == .Marked { out = drain(out)? }
    let lease = fleet.lease_status(out.ledger, sid)?
    let decision = fleet.decision_cancel(cancellation_name(cancellation), lease)
    out.recs += [Rec(index: idx, kind: "cancel", name: "", child_kind: "", task: sid, key: "", value: null, input: null, answer: decision)]
    return Ok(Answered(state: out, decision:))
  }
  if t == "command.lookup" {
    let cid = ev.command_id ?? ""
    let found = fleet.command_row(out.ledger, cid)?
    var receipt = "unknown-command"
    if let cmd = found { receipt = cmd.receipt }
    let decision = fleet.decision_lookup(receipt)
    if out.mode == "unknown" and receipt == "unknown-command" { out.unknown += 1 }
    out.recs += [Rec(index: idx, kind: "lookup", name: "", child_kind: "", task: cid, key: "", value: null, input: null, answer: decision)]
    return Ok(Answered(state: out, decision:))
  }
  if t == "owner.start" or t == "owner.restart" {
    let repo = ev.repo ?? ""
    var next_gen = 1
    if t == "owner.restart" {
      next_gen = (gen_of(out.gens, repo) ?? 0) + 1
      runtime.close(out.owner)
      out.owner = runtime.open(out.path, out.kinds)?
      invariants.hold(out.owner.db)
    }
    out.gens = with_gen(out.gens, repo, next_gen)
    let decision = fleet.decision_generation(next_gen)
    out.recs += [Rec(index: idx, kind: "skip", name: "", child_kind: "", task: "", key: "", value: null, input: null, answer: decision)]
    return Ok(Answered(state: out, decision:))
  }
  if t == "owner.generation" {
    let repo = ev.repo ?? ""
    let gen = ev.generation ?? 0
    out.gens = with_gen(out.gens, repo, gen)
    let decision = fleet.decision_generation(gen)
    out.recs += [Rec(index: idx, kind: "skip", name: "", child_kind: "", task: "", key: "", value: null, input: null, answer: decision)]
    return Ok(Answered(state: out, decision:))
  }
  if t == "owner.handoff" {
    let sid = ev.session ?? ""
    let gen = ev.generation ?? 0
    let value: Map[Any] = {kind: "handoff", generation: gen}
    let row = runtime.inspect(out.owner.db, sid)?
    if row == null {
      let key = fleet.slot_key("owner", 0)
      let delivered = runtime.signal(out.owner.db, sid, key, value, out.now)?
      invariants.hold(out.owner.db)
      let decision = fleet.decision_handoff(delivery_name(delivered), false, null)
      if out.mode == "unknown" { out.unknown += 1 }
      out.recs += [Rec(index: idx, kind: "signal", name: "", child_kind: "", task: sid, key:, value:, input: null, answer: decision)]
      return Ok(Answered(state: out, decision:))
    }
    if row.cancelled == 1 or row.phase == .Done or row.phase == .Closing {
      let key = fleet.slot_key("owner", 0)
      let delivered = runtime.signal(out.owner.db, sid, key, value, out.now)?
      invariants.hold(out.owner.db)
      let decision = fleet.decision_handoff(delivery_name(delivered), false, null)
      if out.mode == "unknown" and delivered == .Shut { out.unknown += 1 }
      out.recs += [Rec(index: idx, kind: "signal", name: "", child_kind: "", task: sid, key:, value:, input: null, answer: decision)]
      return Ok(Answered(state: out, decision:))
    }
    let cp = json.decode(row.checkpoint ?? "null")?.require(fleet.SessionState)?
    let key = fleet.slot_key("owner", cp.round)
    let delivered = runtime.signal(out.owner.db, sid, key, value, out.now)?
    invariants.hold(out.owner.db)
    out = drain(out)?
    let row2 = runtime.inspect(out.owner.db, sid)?
    var new_gen = cp.owner_generation
    if row2 != null and row2.checkpoint != null {
      let cp2 = json.decode(row2.checkpoint)?.require(fleet.SessionState)?
      new_gen = cp2.owner_generation
    }
    let decision = fleet.decision_handoff(delivery_name(delivered), new_gen != cp.owner_generation, new_gen)
    out.recs += [Rec(index: idx, kind: "signal", name: "", child_kind: "", task: sid, key:, value:, input: null, answer: decision)]
    return Ok(Answered(state: out, decision:))
  }
  fail f"unknown trace event {t}"
}

proc play(events: List[fleet.Event], path: Path, mode: Str, deaths: List[Int]) -> Result[Played, Error] {
  for suffix in ["", ".owner", "-wal", "-shm"] {
    let stored = fp"{path}{suffix}"
    if stored.exists() { stored.remove() }
  }
  let body = [e for e in events if e.t != "header"]
  let kinds = fleet.kinds()
  let ledger = fleet.ledger()?
  let owner = runtime.open(path, kinds)?
  invariants.hold(owner.db)
  var st = State(mode:, path:, kinds:, owner:, ledger:, now: 1000, calls: 0, deaths:, restarts: 0,
    fenced: 0, duplicates: 0, unknown: 0, gens: [], slots: [], recs: [], unknown_target: "", unknown_kills: runtime.PROBES, unknown_value: null)
  var early = []
  var deferred = []
  if mode == "disorder" {
    for idx in range(body.len()) {
      let ev = body[idx]
      if ev.t == "admit" {
        let sid = ev.session ?? ""
        var next_t = ""
        for j in range(idx + 1, body.len()) {
          let later = body[j]
          if (later.t == "settle" or later.t == "command" or later.t == "owner.handoff") and (later.session ?? "") == sid {
            next_t = later.t
            break
          }
        }
        if next_t == "settle" { early += [idx] }
      }
      if ev.t == "settle" {
        let sid = ev.session ?? ""
        for j in range(0, idx) {
          if body[j].t == "cancel" and (body[j].session ?? "") == sid { deferred += [idx] }
        }
      }
      if ev.t == "command" {
        let sid = ev.session ?? ""
        let repo = ev.repo ?? ""
        var later_same = false
        for j in range(idx + 1, body.len()) {
          let later = body[j]
          if (later.session ?? "") == sid and later.t in ["admit", "settle", "command", "owner.handoff", "cancel"] { later_same = true }
        }
        var restarted = false
        for j in range(0, idx) {
          if body[j].t == "owner.restart" and (body[j].repo ?? "") == repo { restarted = true }
        }
        if restarted and !later_same and idx not in deferred { deferred += [idx] }
      }
    }
  }
  let taken: List[Map[Any]] = collect {
    for idx in range(body.len()) {
      continue when idx in deferred
      let answer = apply_event(st, body[idx], idx, idx in early)?
      st = answer.state
      yield answer.decision when mode == "calm"
      if mode == "duplicate" {
        if !st.recs.is_empty() and st.recs[-1].index == idx { st = duplicate_rec(st, st.recs[-1])? }
      }
    }
  }
  if mode == "disorder" {
    for idx in deferred {
      let answer = apply_event(st, body[idx], idx, false)?
      st = answer.state
    }
  }
  if mode == "duplicate" {
    for rec in st.recs { st = duplicate_rec(st, rec)? }
  }
  if mode == "unknown" {
    st.now = 1000 + (body.len() + 5) * 10
    let ghost: Map[Any] = {kind: "steer", command_id: "ghost", hash: "ghost"}
    let absent = runtime.signal(st.owner.db, "ghost-session", fleet.slot_key("steer", 0), ghost, st.now)?
    invariants.hold(st.owner.db)
    assert absent == .Missing
    st.unknown += 1
    let absent_lease = runtime.signal(st.owner.db, fleet.lease_task_name("ghost", 1), fleet.rel_key(0), ghost, st.now)?
    invariants.hold(st.owner.db)
    assert absent_lease == .Missing
    st.unknown += 1
    assert fleet.command_row(st.ledger, "ghost-command")? == null
    st.unknown += 1
    var closed = null
    var after = ""
    while closed == null {
      let page = runtime.list(st.owner.db, after:, limit: 200, finished: true)?
      break when page.is_empty()
      for row in page {
        if closed == null and (row.phase == .Done or row.cancelled == 1) { closed = row.id }
      }
      after = page[-1].id
    }
    if let target = closed {
      let delivery = runtime.signal(st.owner.db, target, fleet.slot_key("steer", 90), ghost, st.now)?
      invariants.hold(st.owner.db)
      assert delivery == .Shut, f"signal to closed task {target} was {delivery}"
      st.unknown += 1
    }
    for slot in st.slots {
      let row = runtime.inspect(st.owner.db, slot.task)?
      if row != null and row.cancelled == 0 and row.phase != .Done and row.phase != .Closing {
        let original = slot.value.require(Map[Any])?
        var changed: Map[Any] = {k: v for {key: k, value: v} in original}
        changed["hash"] = "ghost-hash"
        let delivery = runtime.signal(st.owner.db, slot.task, slot.key, changed, st.now)?
        invariants.hold(st.owner.db)
        assert delivery == .Differs, f"differing command hash was {delivery}"
        st.unknown += 1
        break
      }
    }
  }
  let sig = signature(st.owner, st.ledger)?
  let waiting = runtime.unresolved(st.owner.db)?
  assert waiting.is_empty(), f"{waiting.len()} effects still wait for resolve"
  invariants.hold(st.owner.db)
  runtime.close(st.owner)
  Ok(Played(calls: st.calls, restarts: st.restarts, fenced: st.fenced, duplicates: st.duplicates, unknown: st.unknown, signature: sig, decisions: taken))
}

proc death_points(calls: Int, faults: Int) -> List[Int] {
  let budget = if faults > 4 { 4 } else { faults }
  var points = []
  if budget > 0 and calls > 0 {
    for k in range(1, budget + 1) {
      let at = calls * k / (budget + 1)
      let point = if at < 1 { 1 } else { at }
      if point not in points and point <= calls { points += [point] }
    }
  }
  points
}

proc find_bridges(root: Path, depth: Int) -> Result[List[Path], Error] {
  return Ok([root]) when root.name() == "worker-bridge"
  var found = []
  let candidate = root / ".work/worker-bridge"
  if candidate.exists() {
    let info = fs.stat(candidate) ?? { fail f"extract cannot read {candidate}: {.message}" }
    if info.kind == "dir" { found += [candidate] }
  }
  if root.name() == ".work" {
    let direct = root / "worker-bridge"
    if direct.exists() {
      let info = fs.stat(direct) ?? { fail f"extract cannot read {direct}: {.message}" }
      if info.kind == "dir" { found += [direct] }
    }
    return Ok(found)
  }
  return Ok(found) when depth >= 2
  let entries = fs.children(root) ?? { fail f"extract cannot list {root}: {.message}" }
  for entry in entries {
    continue when entry.kind not in ["dir", "symlink"]
    continue when entry.name in [".git", ".work", "node_modules", "wt", "target", "tools", "tmp", "bin"]
    found += find_bridges(root / entry.name, depth + 1)?
  }

  Ok(found)
}

pure sort_paths(paths: List[Path]) -> List[Path] {
  var remaining = paths
  let ordered: List[Path] = collect {
    while !remaining.is_empty() {
      var best = 0
      for i in range(remaining.len()) {
        if remaining[i].display() < remaining[best].display() { best = i }
      }
      yield remaining[best]
      remaining = remaining[..best] + remaining[best + 1..]
    }
  }
  ordered
}

pure find_result(results: List[RawResult], stem: Str) -> RawResult? {
  for item in results { return item when item.stem == stem }
  null
}

pure find_pi(pis: List[RawPi], id: Str) -> Str? {
  for item in pis { return item.stem when item.id == id }
  null
}

proc read_bridge(path: Path, index: Int) -> Result[RawDir, Error] {
  let entries = fs.children(path)?
  let names = [e.name for e in entries if e.kind == "file"] |> sort()
  let subdirs = [e.name for e in entries if e.kind == "dir"] |> sort()
  var pis: List[RawPi] = []
  var results: List[RawResult] = []
  var steer_files = 0
  var job_files = 0
  for name in names {
    if name.ends_with(".steer.ndjson") { steer_files += 1 }
    if name.ends_with(".job.json") { job_files += 1 }
    if name.ends_with(".pi.json") {
      guard let pi = read_map(path / name) else { continue }
      let run_rec = object_at(pi, "run")
      let output = fleet.text_of(run_rec, "output") ?? ""
      let base = output.split("/")[-1]
      if let id = fleet.text_of(pi, "id") {
        if base.ends_with(".result.json") { pis += [RawPi(id:, stem: base[..base.byte_len() - 12])] }
      }
    }
    if name.ends_with(".result.json") {
      guard let found = read_map(path / name) else { continue }
      let state = closed_enum(fleet.text_of(found, "state") ?? "", STATES, "unknown")
      let text = fleet.text_of(found, "text") ?? ""
      let claim = closed_enum(fleet.claim_of(text), CLAIMS, "other")
      results += [RawResult(stem: name[..name.byte_len() - 12], state:, claim:, unfinished: fleet.unfinished_claim(text))]
    }
  }
  var generation = null
  let gen_path = path / "owner/generation.json"
  if gen_path.exists() {
    if let counter = read_map(gen_path) { generation = fleet.int_of(counter, "generation") }
  }
  var sessions: List[RawSession] = []
  for name in names {
    continue when ! name.starts_with("usrw_") or ! name.ends_with(".json")
    guard let record = read_map(path / name) else { continue }
    let sid = name[..name.byte_len() - 5]
    let schema_version = fleet.int_of(record, "schema_version") ?? 0
    let tier = closed_enum(fleet.text_of(record, "tier") ?? "", TIERS, "unknown")
    let plan = closed_enum(fleet.text_of(object_at(record, "plan"), "kind") ?? "", PLANS, "none")
    let execution = object_at(record, "execution")
    let exec_kind = closed_enum(fleet.text_of(execution, "kind") ?? "", EXECUTIONS, "none")
    var executor = "none"
    if exec_kind == "process" { executor = closed_enum(fleet.text_of(execution, "executor") ?? "", EXECUTORS, "none") }
    if exec_kind == "pi" { executor = "pi" }
    if exec_kind == "transition" {
      executor = closed_enum(fleet.text_of(object_at(execution, "to"), "executor") ?? "", EXECUTORS, "none")
    }
    let scope = object_at(record, "scope")
    let attempt_limit = fleet.int_of(scope, "attempt_limit") ?? 0
    let attempts = fleet.int_of(record, "attempts") ?? 0
    let continuations = fleet.int_of(record, "continuations") ?? 0
    let steers = fleet.int_of(record, "steers") ?? 0
    var extensions = 0
    var bad_ext = false
    for item in list_at(record, "attempt_extensions") {
      let entry = as_map(item)
      let added = fleet.int_of(entry, "added") ?? 0
      if added != 1 and added != 2 { bad_ext = true } else { extensions += added }
    }
    if bad_ext or extensions > fleet.EXTENSION_LIMIT { extensions = 3 }
    let owner = object_at(record, "owner")
    let owner_id = fleet.text_of(owner, "owner_id") ?? ""
    let owner_generation = fleet.int_of(owner, "owner_generation") ?? 0
    let flags: List[Str] = collect {
      yield "fallback" when "fallback_reason" in record
      yield "blocked" when "fallback_blocked" in record
      yield "cancel" when fleet.bool_of(record, "cancel_requested") ?? false
      yield "steered" when steers > 0
      yield "continued" when continuations > 0
      yield "extended" when extensions > 0
      yield "parent" when "admitting_parent" in record
      yield "last_steer" when "last_steer" in record
    }
    var result_state = null
    var result_claim = null
    var result_unfinished = null
    if exec_kind == "pi" {
      let pi_id = fleet.text_of(execution, "session_id") ?? ""
      if let stem = find_pi(pis, pi_id) {
        if let res = find_result(results, stem) {
          result_state = res.state
          result_claim = res.claim
          result_unfinished = res.unfinished
        }
      }
    }
    sessions += [RawSession(dir: index, sid:, schema_version:, tier:, plan:, execution: exec_kind, executor:, attempt_limit:,
      attempts:, continuations:, steers:, extensions:, owner_id:, owner_generation:, flags:, result_state:, result_claim:, result_unfinished:)]
  }
  let leases: List[RawLease] = collect {
    for name in subdirs {
      guard name.starts_with(".active-worktree-") else { continue }
      guard let owner = read_map(path / name / "owner.json") else { continue }
      let version = fleet.int_of(owner, "version") ?? 0
      let sid = fleet.text_of(owner, "session_id") ?? ""
      if let cwd = fleet.text_of(owner, "cwd") {
        if version == 1 and rx"^usrw_[0-9a-f-]{36}$".matches(sid) { yield RawLease(dir: index, sid:, cwd:) }
      }
    }
  }
  Ok(RawDir(path:, generation:, steer_files:, job_files:, results: results.len(), sessions:, leases:))
}

proc extract(dir: Path) -> Result[List[Str], Error] {
  let info = fs.stat(dir) ?? { fail f"extract root {dir} cannot be read: {.message}" }
  if info.kind != "dir" { fail f"extract root {dir} is not a directory" }
  let bridges = find_bridges(dir, 0)? |> sort_paths(_)
  if bridges.is_empty() { fail f"no worker-bridge directory under {dir}" }
  var index = 0
  let dirs: List[RawDir] = collect {
    for bridge in bridges {
      yield read_bridge(bridge, index)?
      index += 1
    }
  }
  var all_sids = []
  var all_owners = []
  var all_cwds = []
  var total_sessions = 0
  var total_results = 0
  var total_leases = 0
  var total_gens = 0
  var total_steers = 0
  var total_jobs = 0
  for d in dirs {
    total_sessions += d.sessions.len()
    total_results += d.results
    total_leases += d.leases.len()
    total_steers += d.steer_files
    total_jobs += d.job_files
    if d.generation != null { total_gens += 1 }
    for s in d.sessions {
      all_sids += [s.sid]
      if s.owner_id != "" { all_owners += [s.owner_id] }
    }
    for lease in d.leases { all_cwds += [lease.cwd] }
  }
  let sids = all_sids |> unique-by { . } |> sort()
  var sid_toks: Map[Str] = {}
  var counter = 0
  for sid in sids {
    counter += 1
    sid_toks[sid] = f"s{counter}"
  }
  let owners = all_owners |> unique-by { . } |> sort()
  var owner_toks: Map[Str] = {}
  counter = 0
  for owner in owners {
    counter += 1
    owner_toks[owner] = f"o{counter}"
  }
  let cwds = all_cwds |> unique-by { . } |> sort()
  var cwd_toks: Map[Str] = {}
  counter = 0
  for cwd in cwds {
    counter += 1
    cwd_toks[cwd] = f"w{counter}"
  }
  var by_sid: Map[RawSession] = {
    s.sid: s
    for d in dirs
    for s in d.sessions
  }
  var decoded = 0
  var refused = 0
  var refusals: Map[Str] = {}
  for sid in sids {
    let s = by_sid[sid]
    let owner = if s.owner_id == "" { "none" } else { owner_toks[s.owner_id] }
    let input = fleet.SessionInput(id: sid_toks[s.sid], repo: f"r{s.dir + 1}", schema_version: s.schema_version, tier: s.tier,
      plan: s.plan, execution: s.execution, executor: s.executor, attempt_limit: s.attempt_limit, attempts: s.attempts,
      continuations: s.continuations, steers: s.steers, extensions: s.extensions, owner_generation: s.owner_generation,
      owner:, flags: s.flags)
    let refusal = fleet.decode_refusal(input)
    if refusal == null { decoded += 1 } else { refused += 1 }
    refusals[sid] = refusal ?? "ok"
  }
  var picked: Map[Str] = {}
  var seen_bases: Map[Str] = {}
  for sid in sids {
    let s = by_sid[sid]
    let base = f"{s.schema_version}|{s.tier}|{s.plan}|{s.execution}|{s.executor}|{s.attempt_limit}|{refusals[sid]}|{s.result_state ?? "none"}|{s.result_claim ?? "none"}"
    continue when base in seen_bases
    seen_bases[base] = "1"
    picked[sid] = "1"
  }
  var covered_flags: Map[Str] = {[by_sid[sid].flags.join(",")]: "1" for sid in sids if sid in picked}
  for sid in sids {
    continue when sid in picked
    let combo = by_sid[sid].flags.join(",")
    if combo not in covered_flags {
      covered_flags[combo] = "1"
      picked[sid] = "1"
    }
  }
  var admitted = []
  var settles = 0
  let session_events: List[Map[Any]] = collect {
    for sid in sids {
      continue when sid not in picked
      let s = by_sid[sid]
      let owner = if s.owner_id == "" { "none" } else { owner_toks[s.owner_id] }
      let refusal = refusals[sid]
      admitted += [s.sid]
      var admit: Map[Any] = {t: "admit", session: sid_toks[s.sid], repo: f"r{s.dir + 1}", schema_version: s.schema_version,
        tier: s.tier, plan: s.plan, execution: s.execution, executor: s.executor, attempt_limit: s.attempt_limit,
        attempts: s.attempts, continuations: s.continuations, steers: s.steers, extensions: s.extensions,
        owner_generation: s.owner_generation, owner: owner, flags: s.flags}
      if refusal != "ok" { admit["refusal"] = refusal }
      yield admit
      if refusal == "ok" and s.result_state != null {
        let unfinished = s.result_unfinished ?? false
        let claim = s.result_claim ?? "missing"
        yield {t: "settle", session: sid_toks[s.sid], state: s.result_state, claim: claim, unfinished: unfinished}
        settles += 1
      }
    }
  }
  let generation_events: List[Map[Any]] = collect {
    for i in range(dirs.len()) {
      let gen = dirs[i].generation
      yield {t: "owner.generation", repo: f"r{i + 1}", generation: gen} when gen != null
    }
  }
  var ordered_leases: List[RawLease] = [
    lease
    for d in dirs
    for lease in d.leases
  ]
  var remaining = ordered_leases
  let sorted_leases: List[RawLease] = collect {
    while !remaining.is_empty() {
      var best = 0
      for i in range(remaining.len()) {
        if remaining[i].cwd < remaining[best].cwd { best = i }
      }
      yield remaining[best]
      remaining = remaining[..best] + remaining[best + 1..]
    }
  }
  var lease_count = 0
  let lease_events: List[Map[Any]] = collect {
    for lease in sorted_leases {
      break when lease_count >= 16
      continue when lease.sid not in sid_toks
      if lease.sid in admitted {
        yield {t: "lease.held", token: cwd_toks[lease.cwd], holder: sid_toks[lease.sid]}
        lease_count += 1
      }
    }
    for lease in sorted_leases {
      break when lease_count >= 16
      continue when lease.sid not in sid_toks
      if lease.sid not in admitted {
        yield {t: "lease.held", token: cwd_toks[lease.cwd], holder: sid_toks[lease.sid]}
        lease_count += 1
      }
    }
  }
  var tally: Map[Any] = {directories: dirs.len(), sessions: total_sessions, decoded: decoded, refused: refused, results: total_results,
    settles: settles, leases: total_leases, lease_held: lease_count, generations: total_gens, steer_files: total_steers, job_files: total_jobs,
    admits: admitted.len()}
  var header: Map[Any] = {t: "header", origin: "real", usr_pin: USR_PIN, extraction: "xsh dev/shadow.xsh --extract DIR",
    redaction: "whitelist enums/ints/opaque-ids only; no prompts, paths, timestamps, ids or steer/job payloads",
    order: "per-session causal; cross-session unordered",
    sampling: "one representative per admission shape (schema, tier, plan, execution, executor, attempt_limit, refusal, result state and claim) plus one per flag combination; up to 16 live lease snapshots",
    split: "admissions, counters/flags, terminal results, lease snapshots and owner generation maxima are real records; protocol.jsonl adds synthetic command-journal, dedup, stale-target, unknown, limit, cancel and lease events; an admitted-without-result uncertain command receipt is not modeled",
    counts: tally}
  var lines: List[Str] = [json.encode(header)?]
  for ev in generation_events { lines += [json.encode(ev)?] }
  for ev in session_events { lines += [json.encode(ev)?] }
  for ev in lease_events { lines += [json.encode(ev)?] }
  Ok(lines)
}

proc shadow_trace(dir: Path, faults: Int, trace: Path) -> Result[Report, Error] {
  let text = trace.read_text()?
  let events: List[fleet.Event] = [json.decode(line)?.require(fleet.Event)? for line in text.split("\n") if line.trim() != ""]
  let header = events[0]
  assert header.t == "header", f"{trace} has no header"
  let origin = header.origin ?? "unknown"
  let body = [e for e in events if e.t != "header"]
  let name = trace.name().replace(".jsonl", with: "")
  let incumbent = fleet.incumbent(events)?
  assert incumbent.len() == body.len(), f"{name} has {body.len()} events, incumbent model {incumbent.len()}"
  let calm = play(events, dir / f"{name}.calm.xd", "calm", [])?
  var decisions = 0
  var expects = 0
  var matched = 0
  for idx in range(body.len()) {
    let xd = calm.decisions[idx]
    let model = incumbent[idx]
    for {key, value} in model {
      decisions += 1
      assert key in xd, f"{name} event {idx} ({body[idx].t}): xd decision lacks {key}"
      assert json.encode(xd[key])? == json.encode(value)?, f"{name} event {idx} ({body[idx].t}) {key}: xd {json.encode(xd[key])?} != incumbent {json.encode(value)?}"
      matched += 1
    }
    let expect = body[idx].expect
    if expect != null {
      for {key, value} in expect {
        expects += 1
        assert key in xd, f"{name} event {idx} ({body[idx].t}): xd decision lacks expect {key}"
        assert json.encode(xd[key])? == json.encode(value)?, f"{name} event {idx} ({body[idx].t}) expect {key}: xd {json.encode(xd[key])?} != {json.encode(value)?}"
        matched += 1
      }
    }
  }
  let points = death_points(calm.calls, faults)
  let jobs: List[Job] = [
    Job(mode: "duplicate", deaths: []), Job(mode: "disorder", deaths: []),
    Job(mode: "restart", deaths: points), Job(mode: "unknown", deaths: []),
  ]
  let outputs: List[NamedPlayed] = jobs |> par-map(jobs: 4) {
    NamedPlayed(mode: .mode, played: play(events, dir / f"{name}.{.mode}.xd", .mode, .deaths)?)
  }
  var duplicate = calm
  var restart = calm
  var unknown = calm
  for item in outputs {
    if item.mode == "duplicate" {
      duplicate = item.played
      assert duplicate.signature == calm.signature, f"{name} duplicate mode changed the final rows or ledger"
    }
    if item.mode == "disorder" {
      assert item.played.signature == calm.signature, f"{name} disorder mode changed the final rows or ledger"
    }
    if item.mode == "restart" {
      restart = item.played
      assert restart.signature == calm.signature, f"{name} restart mode changed the final rows or ledger"
    }
    if item.mode == "unknown" {
      unknown = item.played
      assert unknown.signature == calm.signature, f"{name} unknown mode changed the final rows or ledger"
    }
  }
  let restarts = restart.restarts + unknown.restarts + [e for e in body if e.t == "owner.restart"].len()
  let line = f"shadow {name} origin={origin} events={body.len()} decisions={decisions} expect={expects} matched={matched} duplicates={duplicate.duplicates} unknown={unknown.unknown} fenced={restart.fenced} restarts={restarts} result=pass"
  Ok(Report(line:, decisions:, expects:, matched:, duplicates: duplicate.duplicates, unknown: unknown.unknown, fenced: restart.fenced, restarts:))
}

proc run_traces(dir: Path, faults: Int, traces: List[Path]) {
  let reports: List[Report] = traces |> par-map(jobs: 2) { |trace| shadow_trace(dir, faults, trace)? }
  var total_decisions = 0
  var total_expects = 0
  var total_matched = 0
  var total_duplicates = 0
  var total_unknown = 0
  var total_fenced = 0
  for report in reports {
    print $report.line
    total_decisions += report.decisions
    total_expects += report.expects
    total_matched += report.matched
    total_duplicates += report.duplicates
    total_unknown += report.unknown
    total_fenced += report.fenced
  }
  print f"shadows={traces.len() * 5} traces={traces.len()} decisions={total_decisions} expect={total_expects} matched={total_matched} duplicates={total_duplicates} unknown={total_unknown} fenced={total_fenced} mismatches=0 result=pass"
  Ok(())
}

proc default_traces() -> Result[List[Path], Error] {
  let dir = p"fixtures/fleet"
  let entries = fs.children(dir)?
  let names = [e.name for e in entries if e.kind == "file" and e.name.ends_with(".jsonl") and !e.name.starts_with(".")] |> sort()
  Ok([dir / name for name in names])
}

if args.len() >= 2 and args[0] == "--extract" {
  let lines = extract(fp"{args[1]}") ?? {
    eprint f"shadow: {.message}"
    exit 1
  }
  for line in lines { print $line }
  exit 0
}
var faults = 3
var rest = []
var i = 0
while i < args.len() {
  if args[i] == "--faults" and i + 1 < args.len() {
    faults = args[i + 1].parse_int() ?? 3
    i += 2
    continue
  }
  rest += [args[i]]
  i += 1
}
var traces = []
var directory: Str? = null
if !rest.is_empty() and !rest[0].ends_with(".jsonl") {
  directory = rest[0]
  rest = rest[1..]
}
if rest.is_empty() {
  traces = default_traces()?
} else {
  traces = [fp"{arg}" for arg in rest]
}
if let chosen = directory {
  let place = fp"{chosen}"
  if !place.exists() { place.mkdir() }
  run_traces(place.resolve()?, faults, traces)
  exit 0
}
tempdir scratch {
  run_traces(scratch, faults, traces)
}?
