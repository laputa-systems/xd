##! Runs a workload to the end while an owner dies at a chosen boundary, against services with their own memory.

use fixtures.invariants
use fs
use sqlite
use xd.model
use xd.runtime

## A workload: its task code, how its effects run and are looked up, and what the outside world does
## when the store is idle. `outside` returns false when it has nothing left to do.
export type Workload = {
  name: Str,
  kinds: List[runtime.Kind],
  root: model.Child,
  decide: pure(view: runtime.View) -> model.Step,
  stop: pure(view: runtime.View) -> model.Step,
  perform: proc(ledger: SqliteDb, effect: runtime.Effect) [fs, error] -> Result[model.Finding, Error],
  find: proc(ledger: SqliteDb, effect: runtime.Effect) [fs, error] -> Result[model.Finding, Error],
  outside: proc(store: SqliteDb, ledger: SqliteDb, now: Int) [fs, error] -> Result[Bool, Error],
}

## How a run went.
export type Ran = {calls: Int, turns: Int, idles: Int, crashes: Int, seq: Int}

## A step without children.
export pure just(move: model.Move) -> model.Step { model.Step(children: [], move:) }

## A completed outcome.
export pure done(value: Any) -> model.Step { just(.Finish(model.Outcome(verdict: .Completed, value:))) }

## A child of a workload.
export pure child(name: Str, kind: Str, input: Any) -> model.Child { model.Child(name:, kind:, version: 1, input:) }

## An effect request that is tried often enough for owners that die often, 100 ms apart at first.
export pure request(operation: Str, payload: Any, policy: model.Policy) -> model.Request {
  model.Request(operation:, payload:, policy:, attempts: 20, delay: 100)
}

## An external service. `applied` counts what really happened, whoever asked.
export proc ledger(path: Path? = null) -> Result[SqliteDb, Error] {
  let db = if path == null { sqlite.memory()? } else { sqlite.open(path, mode: .Create)? }
  let _ = db.execute("CREATE TABLE IF NOT EXISTS applied (key TEXT PRIMARY KEY, operation TEXT NOT NULL, payload TEXT NOT NULL, times INTEGER NOT NULL, told INTEGER NOT NULL DEFAULT 0) STRICT")?
  Ok(db)
}

## Apply an operation. A service that `remembers` keys applies each once; another applies it every time.
export proc apply(db: SqliteDb, effect: runtime.Effect, remembers: Bool) -> Result[Unit, Error] {
  let again = if remembers { "times" } else { "times + 1" }
  let _ = db.execute(f"INSERT INTO applied (key, operation, payload, times) VALUES (?, ?, ?, 1) ON CONFLICT (key) DO UPDATE SET times = {again}",
    [effect.key, effect.operation, json.encode(effect.payload)?])?
}

## Whether the service has seen a key.
export proc seen(db: SqliteDb, key: Str) -> Result[Bool, Error] {
  Ok(!db.query("SELECT 1 FROM applied WHERE key = ?", [key])?.rows.is_empty())
}

## End an owner the way a kill does: nothing is marked clean, and the kernel drops the lock.
export proc kill(owner: runtime.Owner) -> Result[Unit, Error] {
  owner.db.close()
  let lock = owner.lock
  if lock != null { fs.unlock(lock) }
}

## The acknowledged sequence numbers in the text of a diary. A kill may cut the last line short, so it does not count.
export pure entries(text: Str) -> List[Int] {
  let lines = text.split("\n")
  [n.parse_int() ?? 0 for n in lines[0..lines.len() - 1]]
}

## Run `work` at `path`. The owner dies at each boundary number in `deaths`: after a turn is handed out,
## after an effect ran, or after an answer was committed. Checks the state laws after every call. With a
## `diary`, it adds a line with the acknowledged sequence number after each answer.
export proc play(work: Workload, path: Path, service: SqliteDb, deaths: List[Int], diary: FsFile? = null) -> Result[Ran, Error] {
  var owner = runtime.open(path, work.kinds)?
  var now = 1000
  let _ = runtime.submit(owner.db, work.root, now)?
  var calls = 0
  var turns = 0
  var idles = 0
  var crashes = 0
  var acknowledged = 0
  var decisions: Map[Str] = {}
  while true {
    let offered = runtime.next(owner, now)?
    turns += 1
    assert turns < 5000, f"{work.name} does not end"
    var died = false
    calls += 1
    if calls in deaths { died = true }
    if !died {
      match offered {
        runtime.Advance(view) => {
          let at = f"{view.id} {view.revision}"
          let step = work.decide(view)
          let text = json.encode(view.checkpoint)?
          assert (decisions.get(at) ?? text) == text, f"{at} was offered with two checkpoints"
          decisions[at] = text
          if let .Committed(seq) = runtime.commit(owner, view, step, now)? { acknowledged = seq } else { fail f"{view.id} broke the rules" }
        }
        runtime.Cancel(view) => { if let .Committed(seq) = runtime.commit(owner, view, work.stop(view), now)? { acknowledged = seq } }
        runtime.Perform(effect) => {
          let finding = work.perform(service, effect)?
          calls += 1
          if calls in deaths { died = true } else { acknowledged = runtime.settle(owner, effect, finding, now)? }
        }
        runtime.Reconcile(effect) => {
          let finding = work.find(service, effect)?
          calls += 1
          if calls in deaths { died = true } else { acknowledged = runtime.settle(owner, effect, finding, now)? }
        }
        runtime.Idle(due) => {
          idles += 1
          let root = runtime.inspect(owner.db, work.root.name)?
          if root != null and root.phase == .Done {
            runtime.close(owner)
            return Ok(Ran(calls:, turns:, idles:, crashes:, seq: acknowledged))
          }
          if !work.outside(owner.db, service, now) {
            assert due != null, f"{work.name} waits for nothing"
            now = due ?? now
          }
        }
      }
      if diary != null { diary.write_at(diary.size()?, f"{acknowledged}\n") }
      if !died {
        calls += 1
        if calls in deaths { died = true }
      }
    }
    if diary == null { invariants.hold(owner.db) }
    if died {
      crashes += 1
      kill(owner)
      owner = runtime.open(path, work.kinds)?
      let seq = owner.db.query("SELECT seq FROM store")?.rows[0][0].require(Int)?
      assert seq > acknowledged, f"commit {acknowledged} was acknowledged, but the store is at {seq}"
      now += 1
    }
  }
}

## A run that no owner death changed must leave this: every task's outcome, and how often each operation ran.
export proc result(path: Path, service: SqliteDb) -> Result[List[Str], Error] {
  let db = runtime.connect(path)?
  defer db.close()
  let tasks = [f"{row.id} {json.encode(row.verdict)?} {row.value ?? ""}" for row in runtime.list(db, finished: true)?]
  let effects = [f"{row["operation"]} {row["total"]} {row["most"]}" for row in sqlite.rows(service, "SELECT operation, CAST(count(*) AS TEXT) AS total, CAST(max(times) AS TEXT) AS most FROM applied GROUP BY operation ORDER BY operation")?.require(List[Map[Str]])?]
  Ok(tasks + effects)
}
