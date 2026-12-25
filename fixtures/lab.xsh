##! Short forms for tests that drive one owner by hand and look at each turn.

use fixtures.drive
use fixtures.invariants
use xd.model
use xd.runtime

## The one kind of a hand-driven task.
export const KIND = runtime.Kind(name: "t", oldest: 1, current: 1)

## A root or child of that kind.
export pure task(name: Str) -> model.Child { drive.child(name, "t", null) }

## A store in memory with one admitted task, `a`.
export proc one() -> Result[runtime.Owner, Error] {
  let owner = runtime.ephemeral([KIND])?
  assert runtime.submit(owner.db, task("a"), 0)? == .Admitted
  Ok(owner)
}

## A string of `length` bytes.
export pure text(length: Int) -> Str { ["x" for _ in range(length)].join("") }

## The next turn, which must be an `Advance`.
export proc turn(owner: runtime.Owner, now: Int) -> Result[runtime.View, Error] {
  if let .Advance(view) = runtime.next(owner, now)? {
    Ok(view)
  } else {
    fail "expected an Advance turn"
  }
}

## The next turn, which must be a `Cancel`.
export proc stopping(owner: runtime.Owner, now: Int) -> Result[runtime.View, Error] {
  if let .Cancel(view) = runtime.next(owner, now)? {
    Ok(view)
  } else {
    fail "expected a Cancel turn"
  }
}

## The next turn, which must be a `Perform`.
export proc perform(owner: runtime.Owner, now: Int) -> Result[runtime.Effect, Error] {
  if let .Perform(effect) = runtime.next(owner, now)? {
    Ok(effect)
  } else {
    fail "expected a Perform turn"
  }
}

## The next turn, which must be a `Reconcile`.
export proc probe(owner: runtime.Owner, now: Int) -> Result[runtime.Effect, Error] {
  if let .Reconcile(effect) = runtime.next(owner, now)? {
    Ok(effect)
  } else {
    fail "expected a Reconcile turn"
  }
}

## The deadline of the next turn, which must be `Idle`.
export proc idle(owner: runtime.Owner, now: Int) -> Result[Int?, Error] {
  if let .Idle(due) = runtime.next(owner, now)? {
    Ok(due)
  } else {
    fail "expected an Idle turn"
  }
}

## Commit the next `Advance` turn with one move, which the rules must accept.
export proc go(owner: runtime.Owner, move: model.Move, now: Int, children: List[model.Child] = []) -> Result[runtime.View, Error] {
  let view = turn(owner, now)?
  match runtime.commit(owner, view, model.Step(children:, move:), now)? {
    runtime.Committed(_) => { invariants.hold(owner.db) }
    runtime.Broke(_, why) => { fail f"refused: {why}" }
  }
  Ok(view)
}

## The row of a task that exists.
export proc row(owner: runtime.Owner, id: Str) -> Result[runtime.Row, Error] {
  let found = runtime.inspect(owner.db, id)?
  if found == null { fail f"no task {id}" }
  Ok(found)
}

## The variant name of an `XdError`, `other` for another failure and `ok` for none.
export pure refusal(answer: Result[Any, Error]) -> Str {
  match answer {
    Ok(_) => "ok"
    Err(model.XdError.Invalid {..}) => "invalid"
    Err(model.XdError.Stale {..}) => "stale"
    Err(model.XdError.Fenced {..}) => "fenced"
    Err(model.XdError.Held {..}) => "held"
    Err(model.XdError.Corrupt {..}) => "corrupt"
    Err(_) => "other"
  }
}
