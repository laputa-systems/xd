##! One durable task: charge a card, then wait for the parcel's delivery or a deadline.
##!
##!   xsh examples/order.xsh STORE NAME
##!   xsh xd.xsh signal STORE NAME delivered '"front door"'
##!
##! Kill it at any point and start it again.

use time
use xd.gate
use xd.model
use xd.runtime

const KINDS = [runtime.Kind(name: "order", oldest: 1, current: 1)]
const WEEK = 604800000

pure ended(verdict: model.Verdict, value: Any) -> model.Move { .Finish(model.Outcome(verdict:, value:)) }

# What to do next, decided from committed state only.
pure decide(view: runtime.View, now: Int) -> model.Step {
  let move: model.Move = match view.wake {
    model.Started => .Perform("charging", model.Request(operation: "charge", payload: view.input, policy: .Keyed, attempts: 5, delay: 1000))
    model.Settled(.Applied(_)) => .Await("shipped", ["delivered"], now + WEEK)
    model.Signalled(_, place) => ended(.Completed, {left_at: place})
    model.Expired => ended(.Failed, "the parcel never arrived")
    else => ended(.Failed, "the card was refused")
  }
  model.Step(children: [], move:)
}

# A real one sends effect.key to the payment service, which charges each key once.
proc charge(effect: runtime.Effect) -> Result[model.Finding, Error] {
  print f"charge with key {effect.key}"
  Ok(.Applied("receipt"))
}

# A visitor may have cancelled the task since `next` returned it. Then `next` has something newer to say.
proc answer(owner: runtime.Owner, view: runtime.View, step: model.Step, now: Int) -> Result[Unit, Error] {
  match runtime.commit(owner, view, step, now) {
    Ok(_) => Ok(())
    Err(model.XdError.Stale {..}) => Ok(())
    Err(failure) => Err(failure)
  }
}

cli main(store: Path, name: Str) {
  let owner = runtime.open(store, KINDS)?
  let door = gate.listen(store)?
  let _ = runtime.submit(owner.db, model.Child(name:, kind: "order", version: 1, input: {cents: 1250}), time.now())?
  while true {
    let now = time.now()
    match runtime.next(owner, now)? {
      runtime.Advance(view) => { answer(owner, view, decide(view, now), now) }
      runtime.Cancel(view) => {
        let step = model.Step(children: [], move: ended(.Cancelled, view.cancel_reason))
        answer(owner, view, step, now)
      }
      runtime.Perform(effect) => { let _ = runtime.settle(owner, effect, charge(effect)?, now)? }
      runtime.Reconcile(effect) => { let _ = runtime.settle(owner, effect, .Doubt("ask the payment service"), now)? }
      runtime.Idle(due) => {
        let row = runtime.inspect(owner.db, name)?
        if row != null and row.phase == .Done {
          print (row.value ?? "")
          break
        }
        gate.park(door, due, now)
      }
    }
  }
  gate.shut(door)
  runtime.close(owner)
}
