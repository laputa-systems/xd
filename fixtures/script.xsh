##! Runs the scenario language of conformance/pi/scenarios.json on xd and records the same trace as
##! dev/oracle/trace.ts does on Pi Durable.

use json
use xd.model
use xd.runtime

## One operation of a scripted task.
export enum Verb: Str { Go = "advance", Stall = "stall", Nap = "sleep", Grow = "spawn", Meet = "join", End = "finish" }

## What the outside world does between two settled states.
export enum Deed: Str { Submit = "submit", Stop = "cancel", Tell = "signal", Tick = "clock", Reopen = "reopen" }

type Op = {op: Verb, due: Int? = null, keys: List[Str]? = null, names: List[Str]? = null, policy: model.Gather? = null, verdict: model.Verdict? = null}
type Act = {do: Deed, task: Str? = null, key: Str? = null, value: Int? = null, at: Int? = null}

## A scenario: scripts by task identity, and the actions applied to them.
export type Scenario = {name: Str, why: Str, tasks: Map[List[Op]], actions: List[Act]}

## What happened after one action: the delivery answer, each task's runs, and every task's state.
export type Beat = {answer: Str, runs: Map[List[Str]], states: Map[Str]}

## The trace of one scenario.
export type Trace = {name: Str, trace: List[Beat]}

const KINDS = [runtime.Kind(name: "script", oldest: 1, current: 1)]

pure state_name(row: runtime.Row) -> Result[Str] {
  match row.phase {
    model.Done => {
      let verdict = row.verdict
      if verdict == null { fail "a finished task has no verdict" }
      match verdict {
        model.Completed => Ok("completed")
        model.Failed => Ok("failed")
        model.Cancelled => Ok("aborted")
        model.Faulted => Ok("faulted")
      }
    }
    model.Closing => Ok("completing")
    model.Joining => Ok("waiting")
    model.Sleeping => Ok("sleeping")
    model.Ready => Ok("pending")
    model.Performing => Ok("performing")
  }
}

pure wake_name(wake: model.Wake) -> Result[Str] {
  match wake {
    model.Started => Ok("")
    model.Advanced => Ok("")
    model.Elapsed => Ok("time")
    model.Expired => Ok("expired")
    model.Signalled(key, _) => Ok(f"signal:{key}")
    model.Joined(ended) => Ok("children:" + ([e.name for e in ended] |> sort()).join(","))
    else => fail "a script performs no effects"
  }
}

pure move_of(op: Op, checkpoint: Any, stored: Any) -> Result[model.Step] {
  let move: model.Move = match op.op {
    Go => .Advance(checkpoint)
    Stall => .Advance(stored)
    Nap => {
      let keys = op.keys ?? []
      if keys.is_empty() { .SleepUntil(checkpoint, op.due ?? 0) } else { .Await(checkpoint, keys, op.due) }
    }
    Grow => .Advance(checkpoint)
    Meet => .Join(checkpoint, op.names ?? [], op.policy ?? .AllOf)
    End => .Finish(model.Outcome(verdict: op.verdict ?? .Completed, value: null))
  }
  let children = if op.op == Grow { [model.Child(name: n, kind: "script", version: 1, input: null) for n in op.names ?? []] } else { [] }
  Ok(model.Step(children:, move:))
}

proc settle_all(owner: runtime.Owner, scenario: Scenario, now: Int) -> Result[Map[List[Str]]] {
  var runs: Map[List[Str]] = {}
  while true {
    match runtime.next(owner, now)? {
      runtime.Advance(view) => {
        let at = if view.checkpoint == null { 0 } else { view.checkpoint.require(Int)? }
        let entry = f"{at} {wake_name(view.wake)?}".trim()
        runs[view.id] = [@runs.get(view.id) ?? [], entry]
        let step = move_of(scenario.tasks[view.id][at], at + 1, view.checkpoint)?
        let _ = runtime.commit(owner, view, step, now)?
      }
      runtime.Cancel(view) => {
        runs[view.id] = [@runs.get(view.id) ?? [], "cancel"]
        let _ = runtime.commit(owner, view, model.Step(children: [], move: .Finish(model.Outcome(verdict: .Cancelled, value: null))), now)?
      }
      runtime.Idle(_) => { return Ok(runs) }
      else => { fail "a script performs no effects" }
    }
  }
}

pure answer_name(delivery: runtime.Delivery) -> Str {
  match delivery {
    runtime.Delivered => "delivered"
    runtime.Repeated => "duplicate"
    runtime.Differs => "duplicate"
    runtime.Shut => "closed"
    runtime.Missing => "not_found"
    runtime.Crowded => "full"
  }
}

## Run one scenario on a store at `path`. `inspected` is called with the database after every action.
export proc play(path: Path, scenario: Scenario, inspected: proc(db: SqliteDb) [fs, error] -> Result[Unit, Error]) -> Result[Trace, Error] {
  var owner = runtime.open(path, KINDS)?
  var now = 0
  let trace: List[Beat] = collect {
    for act in scenario.actions {
      var answer = ""
      match act.do {
        Submit => let _ = runtime.submit(
          owner.db,
          model.Child(name: act.task ?? "", kind: "script", version: 1, input: null),
          now,
        )?
        Stop => let _ = runtime.cancel(owner.db, act.task ?? "", "test")?
        Tell => answer = answer_name(runtime.signal(owner.db, act.task ?? "", act.key ?? "", act.value, now)?)
        Tick => now = act.at ?? 0
        Reopen => {
          runtime.close(owner)
          owner = runtime.open(path, KINDS)?
        }
      }

      let runs = settle_all(owner, scenario, now)?
      inspected(owner.db)
      let rows = runtime.list(owner.db, finished: true)?
      yield Beat(answer:, runs:, states: {row.id: state_name(row)? for row in rows})
    }
  }
  runtime.close(owner)
  Ok(Trace(name: scenario.name, trace:))
}
