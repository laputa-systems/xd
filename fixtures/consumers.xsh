##! Four consumers in the shapes xd is meant for. Their services are simulated and remember what happened.

use fixtures.drive
use json
use sqlite
use xd.model
use xd.runtime

const STAGES = ["survey", "build", "ship"]

pure kinds(names: List[Str]) -> List[runtime.Kind] { [runtime.Kind(name: n, oldest: 1, current: 1) for n in names] }

pure at(view: runtime.View) -> Str { if view.checkpoint is Str { view.checkpoint } else { "" } }

pure stopped(view: runtime.View) -> model.Step { drive.just(.Finish(model.Outcome(verdict: .Cancelled, value: null))) }

pure lost(view: runtime.View) -> model.Step { drive.just(.Finish(model.Outcome(verdict: .Failed, value: f"unexpected wake at {at(view)}"))) }

proc keyed(ledger: SqliteDb, effect: runtime.Effect) -> Result[model.Finding, Error] {
  drive.apply(ledger, effect, true)
  Ok(.Applied(effect.operation))
}

# A service without idempotency keys, which can still be asked what it has done.
proc forgetful(ledger: SqliteDb, effect: runtime.Effect) -> Result[model.Finding, Error] {
  drive.apply(ledger, effect, false)
  Ok(.Applied(effect.operation))
}

proc look_up(ledger: SqliteDb, effect: runtime.Effect) -> Result[model.Finding, Error] {
  Ok(if drive.seen(ledger, effect.key) { .Applied(effect.operation) } else { .NotApplied("no record") })
}

proc nobody(store: SqliteDb, ledger: SqliteDb, now: Int) [fs, error] -> Result[Bool, Error] { Ok(false) }

# --- A campaign of stages, each a set of parallel jobs and a gate that a person opens -------------------------

pure campaign(view: runtime.View) -> model.Step {
  if view.kind == "job" {
    return match view.wake {
      model.Started => drive.just(.Perform("work", drive.request("work", view.input, .Keyed)))
      model.Settled(_) => drive.done("worked")
      else => lost(view)
    }
  }
  let stage = if view.checkpoint is Int { view.checkpoint } else { 0 }
  match view.wake {
    model.Started => jobs(0)
    model.Joined(ended) => {
      return lost(view) when ended |> any .outcome.verdict != model.Completed
      drive.just(.Await(stage, [f"open-{STAGES[stage]}"], null))
    }
    model.Signalled(_, _) => if stage + 1 == STAGES.len() { drive.done(STAGES) } else { jobs(stage + 1) }
    else => lost(view)
  }
}

pure jobs(stage: Int) -> model.Step {
  let names = [f"{STAGES[stage]}-{n}" for n in range(3)]
  model.Step(children: [drive.child(n, "job", n) for n in names], move: .Join(stage, names, .AllOf))
}

proc gatekeeper(store: SqliteDb, ledger: SqliteDb, now: Int) -> Result[Bool, Error] {
  let row = runtime.inspect(store, "campaign")?
  return Ok(false) when row == null or row.phase != .Sleeping
  let stage = (row.checkpoint ?? "0") as Int
  let _ = runtime.signal(store, "campaign", f"open-{STAGES[stage]}", "yes", now)?
  Ok(true)
}

# --- One agent turn: ask a model, run the tool it asks for, ask again ---------------------------------------

pure agent(view: runtime.View) -> model.Step {
  match view.wake {
    model.Started => drive.just(.Perform("asked", drive.request("model", {turn: 1}, .Once)))
    model.Settled(finding) => {
      guard finding is .Applied(_) else { return lost(view) }
      match at(view) {
        "asked" => drive.just(.Perform("edited", drive.request("tool", {write: "file"}, .Once)))
        "edited" => drive.just(.Perform("answered", drive.request("model", {turn: 2}, .Once)))
        else => drive.done("answer")
      }
    }
    else => lost(view)
  }
}

# --- A coordinator that dispatches workers, sleeps, and commissions a review ---------------------------------

pure coordinator(view: runtime.View) -> model.Step {
  if view.kind == "worker" {
    return match view.wake {
      model.Started => drive.just(.Perform("sent", drive.request("dispatch", view.input, .Keyed)))
      model.Settled(_) => drive.just(.Await("away", ["finished"], 3600000))
      model.Signalled(_, value) => drive.done(value)
      model.Expired => drive.just(.Finish(model.Outcome(verdict: .Failed, value: "worker timed out")))
      else => lost(view)
    }
  }
  match view.wake {
    model.Started => {
      let names = ["fix", "test"]
      model.Step(children: [drive.child(n, "worker", n) for n in names], move: .Join("working", names, .AllOf))
    }
    model.Joined(ended) => {
      if at(view) == "working" {
        model.Step(children: [drive.child("review", "worker", "review")], move: .Join("reviewing", ["review"], .AllOf))
      } else { drive.done([e.outcome.value for e in ended]) }
    }
    else => lost(view)
  }
}

# Each dispatched worker reports once it is done, and reports again because its first delivery timed out.
proc workers(store: SqliteDb, ledger: SqliteDb, now: Int) -> Result[Bool, Error] {
  let waiting = ledger.query("SELECT key FROM applied WHERE told < 2 ORDER BY told, key LIMIT 1")?.rows
  return Ok(false) when waiting.is_empty()
  let key = waiting[0][0].require(Str)?
  let task = key.split("/")[1..].join("/").split("#")[0]
  let _ = runtime.signal(store, task, "finished", f"done {task}", now)?
  let _ = ledger.execute("UPDATE applied SET told = told + 1 WHERE key = ?", [key])?
  Ok(true)
}

# --- Provisioning with polling on a timer --------------------------------------------------------------------

pure provision(view: runtime.View) -> model.Step {
  match view.wake {
    model.Started => drive.just(.Perform("created", drive.request("create-vm", view.input, .Keyed)))
    model.Elapsed => drive.just(.Perform("configured", drive.request("configure", view.input, .Repeatable)))
    model.Settled(finding) => {
      if finding is .Rejected(_) { return drive.just(.Finish(model.Outcome(verdict: .Failed, value: at(view)))) }
      match at(view) {
        "created" => drive.just(.SleepUntil("booting", 60000))
        "configured" => drive.just(.Perform("named", drive.request("add-dns", view.input, .Once)))
        else => drive.done("ready")
      }
    }
    else => lost(view)
  }
}

proc cloud(ledger: SqliteDb, effect: runtime.Effect) -> Result[model.Finding, Error] {
  # The cloud is down for the first attempt to create anything.
  if effect.operation == "create-vm" and effect.attempt == 1 { return Ok(.NotApplied("unavailable")) }
  drive.apply(ledger, effect, effect.operation != "add-dns")
  Ok(.Applied(effect.operation))
}

## The four workloads.
export pure all() -> List[drive.Workload] {
  [
    drive.Workload(name: "campaign", kinds: kinds(["campaign", "job"]), root: drive.child("campaign", "campaign", null),
      decide: campaign, stop: stopped, perform: keyed, find: look_up, outside: gatekeeper),
    drive.Workload(name: "agent", kinds: kinds(["agent"]), root: drive.child("turn", "agent", null),
      decide: agent, stop: stopped, perform: forgetful, find: look_up, outside: nobody),
    drive.Workload(name: "coordinator", kinds: kinds(["chief", "worker"]), root: drive.child("chief", "chief", null),
      decide: coordinator, stop: stopped, perform: keyed, find: look_up, outside: workers),
    drive.Workload(name: "provision", kinds: kinds(["vm"]), root: drive.child("vm-1", "vm", "alpine"),
      decide: provision, stop: stopped, perform: cloud, find: look_up, outside: nobody),
  ]
}
