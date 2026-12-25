##! Commits through an owner and a visitor, checkpoints, and closes a store, for the macOS flush tracer.

use xd.model
use xd.runtime

cli main(path: Path) {
  let kinds = [runtime.Kind(name: "t", oldest: 1, current: 1)]
  let owner = runtime.open(path, kinds)?
  let visitor = runtime.connect(path)?
  let task = model.Child(name: "a", kind: "t", version: 1, input: null)
  let _ = runtime.submit(owner.db, task, 0)?
  assert runtime.signal(visitor, "a", "k", 1, 0)? == .Delivered
  let view = if let .Advance(view) = runtime.next(owner, 0)? {
    view
  } else {
    fail "expected an Advance turn"
  }
  let _ = runtime.commit(owner, view, model.Step(children: [], move: .Advance(1)), 0)?
  let _ = owner.db.query("PRAGMA wal_checkpoint(TRUNCATE)")?
  visitor.close()
  runtime.close(owner)
}
