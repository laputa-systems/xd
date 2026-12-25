##! Signals task `a` through the gate, and may die by SIGKILL on either side of its commit.

use process
use xd.gate
use xd.runtime

cli main(path: Path, manner: Str) {
  if manner == "burst" {
    for n in range(60) {
      let visit = gate.enter(path)?
      if n % 3 == 0 { time.sleep(n * 1ms) }
      assert runtime.signal(visit.db, "a", f"k{n}", n, 0)? == .Delivered
      gate.leave(visit)
      if n % 2 == 0 { time.sleep(n * 1ms) }
    }
    exit 0
  }
  let visit = gate.enter(path)?
  if manner == "die-before" { process.kill(process.current_pid()?, "KILL") }
  if manner == "slow" { time.sleep(1s) }
  assert runtime.signal(visit.db, "a", "k", manner, 0)? == .Delivered
  if manner == "die-after" { process.kill(process.current_pid()?, "KILL") }
  gate.leave(visit)
}
