#!/usr/bin/env xsh
##! Inspect and steer an xd store from a terminal. Output is JSON, one value for each line.

use json
use xd.gate
use xd.model
use xd.observe
use xd.runtime

const USAGE = """usage: xd.xsh COMMAND STORE [ARGUMENT...]

  list STORE [--all]                     live tasks, or finished ones too
  show STORE TASK                        one task with its effects
  unresolved STORE                       effects that wait for resolve
  submit STORE NAME KIND VERSION JSON    admit a root task once
  signal STORE TASK KEY JSON             deliver a value under a key
  cancel STORE TASK REASON               stop a task and everything below it
  resolve STORE TASK NUMBER applied JSON
  resolve STORE TASK NUMBER rejected|not-applied NOTE
  prune STORE TASK                       delete what a finished root left below it
  check STORE                            verify the database file
  backup STORE FILE                      copy the store into a new file
  observe STORE [--jsonl]                read-only task and effect elements, one JSON per line
"""

proc finding(kind: Str, text: Str) -> Result[model.Finding] {
  match kind {
    "applied" => Ok(.Applied(json.decode(text)?))
    "rejected" => Ok(.Rejected(text))
    "not-applied" => Ok(.NotApplied(text))
    else => fail f"unknown finding {kind}"
  }
}

proc print_tasks(db: SqliteDb, finished: Bool) {
  var rows = runtime.list(db, finished:)?
  while !rows.is_empty() {
    for row in rows { print (json.encode(row)?) }
    rows = runtime.list(db, after: rows[-1].id, finished:)?
  }
}

proc perform(db: SqliteDb, words: List[Str]) -> Result[Int] {
  let now = time.now()
  match words {
    ["list"] => { print_tasks(db, false) }
    ["list", "--all"] => { print_tasks(db, true) }
    ["show", task] => {
      let row = runtime.inspect(db, task)?
      if row == null {
        eprint f"no task {task}"
        return Ok(1)
      }
      print (json.encode({task: row, effects: runtime.effects(db, task)?})?)
    }
    ["unresolved"] => { for row in runtime.unresolved(db)? { print (json.encode(row)?) } }
    ["submit", name, kind, version, input] => {
      let root = model.Child(name:, kind:, version: version as Int, input: json.decode(input)?)
      let answer = runtime.submit(db, root, now)?
      print (json.encode({answer: answer})?)
      return Ok(1) when answer == .Conflict or answer == .Full
    }
    ["signal", task, key, value] => {
      let answer = runtime.signal(db, task, key, json.decode(value)?, now)?
      print (json.encode({answer: answer})?)
      return Ok(1) when answer != .Delivered and answer != .Repeated
    }
    ["cancel", task, why] => {
      let answer = runtime.cancel(db, task, why)?
      print (json.encode({answer: answer})?)
      return Ok(1) when answer == .Nowhere
    }
    ["resolve", task, number, kind, text] => { runtime.resolve(db, task, number as Int, finding(kind, text)?, now) }
    ["prune", task] => { print (json.encode({removed: runtime.prune(db, task)?})?) }
    ["check"] => {
      let answer = db.query("PRAGMA integrity_check(20)")?.rows[0][0].require(Str)?
      print (json.encode({integrity: answer})?)
      return Ok(1) when answer != "ok"
    }
    ["backup", target] => { runtime.backup(db, fp"{target}") }
    else => {
      eprint $USAGE
      return Ok(2)
    }
  }
  Ok(0)
}

if args.len() < 2 {
  eprint $USAGE
  exit 2
}
if args[0] == "observe" {
  for word in args[2..] {
    guard word == "--jsonl" else {
      eprint $USAGE
      exit 2
    }
  }
  let db = runtime.connect(fp"{args[1]}")?
  for element in observe.tasks(db)? { print (json.encode(element)?) }
  db.close()
  exit 0
}

let visit = gate.enter(fp"{args[1]}")?
let status = try { perform(visit.db, [args[0], @args[2..]])? }
gate.leave(visit)
exit status?
