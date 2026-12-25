##! Signals task `a` through the gate, and may die by SIGKILL on either side of its commit.

use process
use xd.gate
use xd.runtime

cli main(path: Path, manner: Str) {
  let visit = gate.enter(path)?
  if manner == "die-before" { process.kill(process.current_pid()?, "KILL") }
  if manner == "slow" { time.sleep(1s) }
  assert runtime.signal(visit.db, "a", "k", manner, 0)? == .Delivered
  if manner == "die-after" { process.kill(process.current_pid()?, "KILL") }
  gate.leave(visit)
}
