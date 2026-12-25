##! Real owner processes, killed with SIGKILL at moments that nobody chose, against services that remember.

use fixtures.consumers
use fixtures.drive
use fixtures.invariants
use process
use xd.runtime

# A busy host can let an owner finish before the kill, so a run with too few kills is followed by another one.
proc hunt(ctx: TestContext, name: Str, seed: Int, enough = 1) -> Result[Int, Error] {
  var most = 0
  for again in range(8) {
    let kills = chase(ctx, name, seed + again * 1000)?
    if kills > most { most = kills }
    break when most >= enough
  }
  Ok(most)
}

proc chase(ctx: TestContext, name: Str, seed: Int) -> Result[Int, Error] {
  let dir = test.temp_dir(ctx)?
  let work = [w for w in consumers.all() if w.name == name][0]
  let calm = drive.ledger()?
  let _ = drive.play(work, dir / "calm.xd", calm, [])?
  let wanted = drive.result(dir / "calm.xd", calm)?
  let store = dir / "s.xd"
  let books = dir / "ledger.db"
  let diary = dir / "diary"
  diary.write("")
  let xsh = ctx.xsh_bin
  let script = p"fixtures/owner.xsh"
  var luck = seed
  var kills = 0
  while true {
    let before = drive.entries(diary.read_text()?).len()
    let owner = spawn run $xsh $script -- $name $store $books $diary ?
    luck = (luck * 1103515245 + 12345) % 2147483648
    let wanted_lines = before + 1 + luck / 65536 % 4
    let delay = luck / 1024 % 12
    var ended: Bool = false
    while !ended and drive.entries(diary.read_text()?).len() < wanted_lines {
      let done = process.wait_timeout([owner], 1ms)?
      if done != null {
        assert done.status.ok, "an owner failed by itself"
        ended = true
      }
    }
    break when ended
    let done = process.wait_timeout([owner], delay * 1ms + 1ms)?
    if done != null {
      assert done.status.ok, "an owner failed by itself"
      break
    }
    process.kill(owner.pid, "KILL")
    let _ = wait owner
    kills += 1
    assert kills < 400, f"{name} does not end"
    let known = drive.entries(diary.read_text()?)
    let db = runtime.connect(store)?
    invariants.hold(db)
    let seq = db.query("SELECT seq FROM store")?.rows[0][0].require(Int)?
    assert seq >= known[-1], f"commit {known[-1]} was acknowledged, but the store is at {seq}"
    db.close()
  }
  let service = drive.ledger(books)?
  let found = drive.result(store, service)?
  assert found == wanted, f"{name} after {kills} kills\n{found.join("\n")}\nnot\n{wanted.join("\n")}"
  Ok(kills)
}

test k_campaign_survives_sigkill { |ctx| assert hunt(ctx, "campaign", 11, enough: 6)? > 5 }

test k_agent_turn_survives_sigkill { |ctx| for seed in range(4) { assert hunt(ctx, "agent", 21 + seed)? >= 1 } }

test k_coordinator_survives_sigkill { |ctx| for seed in range(2) { assert hunt(ctx, "coordinator", 31 + seed, enough: 2)? > 1 } }

test k_provisioning_survives_sigkill { |ctx| for seed in range(4) { assert hunt(ctx, "provision", 41 + seed)? >= 1 } }
