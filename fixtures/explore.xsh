##! Drives the runtime and the reference with the same events and compares them after each one.

use fixtures.invariants
use fixtures.reference
use json
use sqlite
use xd.model
use xd.runtime

## The kind every explored task has.
export const KINDS = [runtime.Kind(name: "k", oldest: 1, current: 1)]

## A turn as the reference predicts it.
export type Offer = {id: Str, name: Str}

type Seen = {id: Str, phase: Str, cancelled: Int, cause: Str?, due: Int?, verdict: Str?, state: Str?, attempt: Int?, probes: Int?}

const STATES = """SELECT t.id, t.phase, t.cancelled, t.wake ->> 'cause' AS cause, t.due, t.verdict,
  e.state, e.attempt, e.probes FROM task AS t LEFT JOIN effect AS e ON e.task = t.id AND e.number = t.effects ORDER BY t.id"""

## What the store holds, reduced to what the reference knows.
export proc stored(db: SqliteDb) -> Result[List[Str], Error] {
  let rows = sqlite.rows(db, STATES)?.require(List[Seen])?
  Ok([f"{r.id} {r.phase} {r.cancelled} {r.cause ?? "-"} {r.due ?? -1} {r.verdict ?? "-"} {r.state ?? "-"} {r.attempt ?? 0} {r.probes ?? 0}" for r in rows])
}

## What the reference expects, in the same form.
export pure expected(world: reference.World) -> List[Str] {
  collect {
    for {value: node} in world.nodes {
      let deed = node.deed
      let mark = if node.cancelled { 1 } else { 0 }
      let effect = if deed == null { "- 0 0" } else { f"{deed.state} {deed.attempt} {deed.probes}" }
      yield f"{node.id} {node.phase} {mark} {node.cause ?? "-"} {node.due ?? -1} {node.verdict ?? "-"} {effect}"
    }
  }
}

## Fail unless both agree and every law holds.
export proc agree(db: SqliteDb, world: reference.World, after: Str) -> Result[Unit, Error] {
  let left = stored(db)?
  let right = expected(world) |> sort()
  assert left == right, f"after {after}\nxd        {left.join("\n          ")}\nreference {right.join("\n          ")}"
  let laws = invariants.broken(db)?
  assert laws.is_empty(), f"after {after}: {laws.join("; ")}"
}

## The runtime's form of a reduced step.
export pure real(wanted: reference.Try) -> model.Step {
  let children = if let .Grow(_, names) = wanted { [model.Child(name: n, kind: "k", version: 1, input: null) for n in names] } else { [] }
  let move: model.Move = match wanted {
    reference.Go(state) => .Advance(state)
    reference.Grow(state, _) => .Advance(state)
    reference.Nap(state, due) => .SleepUntil(state, due)
    reference.Listen(state, keys, due) => .Await(state, keys, due)
    reference.Meet(state, names, gather) => .Join(state, names, gather)
    reference.Act(state, policy, attempts) => .Perform(state, model.Request(operation: "act", payload: null, policy:, attempts:, delay: 10))
    reference.End(verdict) => .Finish(model.Outcome(verdict:, value: null))
  }
  model.Step(children:, move:)
}

## The name of a turn and its task, as the reference predicts them.
export pure turn_name(turn: runtime.Turn) -> Offer {
  match turn {
    runtime.Advance(view) => {id: view.id, name: "advance"}
    runtime.Cancel(view) => {id: view.id, name: "cancel"}
    runtime.Perform(effect) => {id: effect.task, name: "perform"}
    runtime.Reconcile(effect) => {id: effect.task, name: "reconcile"}
    runtime.Idle(_) => {id: "", name: "idle"}
  }
}

## Take one turn at `now`, answer it with `wanted` or `finding`, and return the reference's next world.
export proc turn(owner: runtime.Owner, before: reference.World, wanted: reference.Try, finding: model.Finding, now: Int) -> Result[reference.World, Error] {
  let world = reference.tick(before, now)
  let offered = runtime.next(owner, now)?
  let {id, name} = turn_name(offered)
  let possible = reference.runnable(world, now)
  if name == "idle" {
    assert possible.is_empty(), f"idle, but the reference can run {json.encode(possible)?}"
    if let .Idle(due) = offered { assert due == reference.deadline(world), "the deadlines differ" }
    return Ok(world)
  }
  assert (possible.get(id) ?? "nothing") == name, f"{name} {id}, but the reference can run {json.encode(possible)?}"
  match offered {
    runtime.Advance(view) => {
      let _ = runtime.commit(owner, view, real(wanted), now)?
      Ok(reference.step(world, id, wanted, now))
    }
    runtime.Cancel(view) => {
      let _ = runtime.commit(owner, view, real(wanted), now)?
      Ok(reference.step(world, id, wanted, now))
    }
    runtime.Perform(effect) => {
      let started = reference.begun(world, id, now)
      agree(owner.db, started, f"starting {id}")
      let _ = runtime.settle(owner, effect, finding, now)?
      Ok(reference.found(started, id, finding, now))
    }
    runtime.Reconcile(effect) => {
      let started = reference.begun(world, id, now)
      agree(owner.db, started, f"reconciling {id}")
      let _ = runtime.settle(owner, effect, finding, now)?
      Ok(reference.found(started, id, finding, now))
    }
    runtime.Idle(_) => Ok(world)
  }
}
