##! The command line on a store that no owner holds.

use fixtures.drive
use fixtures.lab
use json
use process
use xd.model
use xd.runtime

type Said = {code: Int, lines: List[Map[Any]]}

proc xd(ctx: TestContext, words: List[Str]) -> Result[Said, Error] {
  let xsh = ctx.xsh_bin
  let out = run.capture --text --timeout=30s $xsh xd.xsh -- @words
  Ok(Said(code: out.status.exit_code()?, lines: [json.decode(line)?.require(Map[Any])? for line in out.stdout.split("\n") if line != ""]))
}

test x_a_store_can_be_steered_by_hand { |ctx|
  let path = test.temp_dir(ctx)? / "s.xd"
  let store = path.display()
  runtime.close(runtime.open(path, [lab.KIND])?)
  assert xd(ctx, ["submit", store, "a", "t", "1", "{\"n\":1}"])? == Said(code: 0, lines: [{answer: "admitted"}])
  assert xd(ctx, ["submit", store, "a", "t", "1", "{\"n\":1}"])? == Said(code: 0, lines: [{answer: "duplicate"}])
  assert xd(ctx, ["submit", store, "a", "t", "1", "2"])? == Said(code: 1, lines: [{answer: "conflict"}])
  assert xd(ctx, ["signal", store, "a", "k", "5"])? == Said(code: 0, lines: [{answer: "delivered"}])
  assert xd(ctx, ["signal", store, "b", "k", "5"])? == Said(code: 1, lines: [{answer: "not-found"}])
  let owner = runtime.open(path, [lab.KIND])?
  assert lab.go(owner, .Await(1, ["k"], null), 0)?.input == {n: 1}
  assert lab.go(owner, .Perform(1, drive.request("op", null, .Once)), 0)?.wake == model.Signalled("k", 5)
  let _ = runtime.settle(owner, lab.perform(owner, 0)?, .Doubt("lost"), 0)?
  let _ = runtime.settle(owner, lab.probe(owner, 100)?, .Doubt("lost"), 100)?
  runtime.close(owner)
  assert xd(ctx, ["unresolved", store])?.lines[0]["task"] == "a"
  assert xd(ctx, ["resolve", store, "a", "1", "applied", "[1]"])?.code == 0
  assert xd(ctx, ["resolve", store, "a", "1", "applied", "[1]"])?.code != 0
  assert xd(ctx, ["show", store, "a"])?.code == 0
  assert xd(ctx, ["show", store, "b"])?.code == 1
  assert xd(ctx, ["cancel", store, "a", "enough"])? == Said(code: 0, lines: [{answer: "marked"}])
  let last = runtime.open(path, [lab.KIND])?
  assert lab.stopping(last, 0)?.wake == model.Settled(.Applied([1]))
  runtime.close(last)
  assert xd(ctx, ["check", store])? == Said(code: 0, lines: [{integrity: "ok"}])
  assert xd(ctx, ["list", store])?.lines.len() == 1
  assert xd(ctx, ["backup", store, f"{store}.copy"])?.code == 0
  assert xd(ctx, ["list", f"{store}.copy"])?.lines.len() == 1
}

proc sleeps(store: Path) -> Result[Bool, Error] {
  let db = runtime.connect(store) ?? null
  return Ok(false) when db == null
  let row = runtime.inspect(db, "o1")?
  db.close()
  Ok(row != null and row.phase == .Sleeping)
}

test x_the_example_survives_a_kill { |ctx|
  p".work/g".mkdir()
  tempdir dir at p".work/g/example" {
    let store = dir / "s.xd"
    let xsh = ctx.xsh_bin
    let first = spawn run $xsh examples/order.xsh -- $store o1 ?
    let begun = time.monotonic()?
    while !sleeps(store) {
      assert time.monotonic()? - begun < 20000000000, "the example does not reach its wait"
      time.sleep(20ms)
    }
    process.kill(first.pid, "KILL")
    let _ = wait first
    let second = spawn run $xsh examples/order.xsh -- $store o1 ?
    assert xd(ctx, ["signal", store.display(), "o1", "delivered", "\"porch\""])?.code == 0
    assert (wait second).ok
    let db = runtime.connect(store)?
    let row = runtime.inspect(db, "o1")?
    assert row != null and row.verdict == .Completed and row.value == "{\"left_at\":\"porch\"}"
  }
}

test x_mistakes_are_refused { |ctx|
  let dir = test.temp_dir(ctx)?
  assert xd(ctx, [])?.code == 2
  assert xd(ctx, ["list", (dir / "absent").display()])?.code != 0
  assert !(dir / "absent").exists()?
  let path = dir / "s.xd"
  runtime.close(runtime.open(path, [lab.KIND])?)
  assert xd(ctx, ["frobnicate", path.display()])?.code == 2
  assert xd(ctx, ["submit", path.display(), "a", "t", "1", "not json"])?.code != 0
  assert xd(ctx, ["list", path.display(), "--all"])?.lines == []
}

test x_a_long_list_is_complete { |ctx|
  let path = test.temp_dir(ctx)? / "s.xd"
  let owner = runtime.open(path, [lab.KIND])?
  for n in range(230) { assert runtime.submit(owner.db, lab.task(f"t{n}"), 0)? == .Admitted }
  runtime.close(owner)
  assert xd(ctx, ["list", path.display()])?.lines.len() == 230
}
