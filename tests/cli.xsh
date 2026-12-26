##! The command line on a store that no owner holds.

use fixtures.drive
use fixtures.lab
use fs
use json
use process
use sqlite
use xd.model
use xd.runtime

type Said = {code: Int, lines: List[Map[Any]]}
type Raw = {code: Int, stdout: Str, stderr: Str}

proc xd(ctx: TestContext, words: List[Str]) -> Result[Said, Error] {
  let xsh = ctx.xsh_bin
  let out = run.capture --text --timeout=30s $xsh xd.xsh -- @words
  Ok(Said(code: out.status.exit_code()?, lines: [json.decode(line)?.require(Map[Any])? for line in out.stdout.split("\n") if line != ""]))
}

proc xd_raw(ctx: TestContext, words: List[Str], overrides: Map[Str]) -> Result[Raw, Error] {
  let xsh = ctx.xsh_bin
  let out = env (overrides) { run.capture --text --timeout=30s $xsh xd.xsh -- @words }
  Ok(Raw(code: out.status.exit_code()?, stdout: out.stdout, stderr: out.stderr))
}

proc xd_json(ctx: TestContext, words: List[Str], overrides: Map[Str]) -> Result[Said, Error] {
  let out = xd_raw(ctx, words, overrides)?
  Ok(Said(code: out.code, lines: [json.decode(line)?.require(Map[Any])? for line in out.stdout.split("\n") if line != ""]))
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

test x_the_state_home_resolves_and_adopts { |ctx|
  let base = test.temp_dir(ctx)?
  let home = base / "home"
  home.mkdir()
  let legacy = base / "legacy.xd"
  let owner = runtime.open(legacy, [lab.KIND])?
  let original_generation = owner.generation
  let _ = runtime.submit(owner.db, lab.task("a"), 0)?
  runtime.close(owner)
  let original = legacy.read_bytes()?
  let chosen = base / "state"
  let chosen_env: Map[Str] = {
    XD_STATE_HOME: f"{chosen}",
    XDG_STATE_HOME: f"{base}/xdg",
    HOME: f"{home}",
  }
  let canonical = chosen / "interactive.sqlite"
  let printed = xd_raw(ctx, ["path", "interactive"], chosen_env)?
  assert printed.code == 0 and printed.stdout.trim() == f"{canonical}"
  assert xd_raw(ctx, ["path", "fleet"], chosen_env)?.stdout.trim() == f"{chosen}/fleet.sqlite"
  let xdg_only: Map[Str] = {XD_STATE_HOME: "", XDG_STATE_HOME: f"{base}/xdg", HOME: f"{home}"}
  assert xd_raw(ctx, ["path", "fleet"], xdg_only)?.stdout.trim() == f"{base}/xdg/xd/fleet.sqlite"
  let home_only: Map[Str] = {XD_STATE_HOME: "", XDG_STATE_HOME: "", HOME: f"{home}"}
  assert xd_raw(ctx, ["path", "interactive"], home_only)?.stdout.trim() == f"{home}/.local/state/xd/interactive.sqlite"
  let no_home: Map[Str] = {XD_STATE_HOME: "", XDG_STATE_HOME: "", HOME: ""}
  let missing = xd_raw(ctx, ["path", "interactive"], no_home)?
  assert missing.code != 0 and missing.stdout == "" and "state home" in missing.stderr
  assert xd_raw(ctx, ["path", "other"], chosen_env)?.code != 0
  assert xd_raw(ctx, ["path"], chosen_env)?.code == 2
  assert xd_raw(ctx, ["adopt", "interactive"], chosen_env)?.code == 2
  assert !chosen.exists()?
  let copied = xd_json(ctx, ["adopt", "interactive", f"{legacy}"], chosen_env)?
  assert copied == Said(code: 0, lines: [{answer: "copied", target: f"{canonical}"}])
  assert canonical.exists()? and legacy.exists()?
  assert legacy.read_bytes()? == original
  assert fs.stat(chosen)?.mode % 512 == 0o700
  assert fs.stat(canonical)?.mode % 512 == 0o600
  let listed = xd_json(ctx, ["list", "interactive"], chosen_env)?
  assert listed.code == 0 and listed.lines.len() == 1 and listed.lines[0]["id"] == "a"
  let copy = runtime.open(canonical, [lab.KIND])?
  assert copy.generation > original_generation
  assert runtime.inspect(copy.db, "a")? != null
  assert copy.db.query("SELECT restored FROM store")?.rows[0][0] == 2
  runtime.close(copy)
  let kept = canonical.read_bytes()?
  let again = xd_json(ctx, ["adopt", "interactive", f"{legacy}"], chosen_env)?
  assert again == Said(code: 0, lines: [{answer: "already", target: f"{canonical}"}])
  assert canonical.read_bytes()? == kept and legacy.read_bytes()? == original
  let fresh = base / "fresh"
  let fresh_env: Map[Str] = {XD_STATE_HOME: f"{fresh}", XDG_STATE_HOME: "", HOME: f"{home}"}
  let absent = xd_json(ctx, ["adopt", "fleet", f"{base}/gone.xd"], fresh_env)?
  assert absent == Said(code: 0, lines: [{answer: "absent", target: f"{fresh}/fleet.sqlite"}])
  assert !fresh.exists()?
  let garbage = "not a database, and long enough to have a header of its own .............................................."
  let torn = base / "torn.xd"
  torn.write(garbage, mode: 0o600)
  let damaged = xd_raw(ctx, ["adopt", "interactive", f"{torn}"], fresh_env)?
  assert damaged.code != 0 and damaged.stdout == ""
  assert torn.read_text()? == garbage
  assert !fresh.exists()? and !(fresh / "interactive.sqlite").exists()? and !(fresh / "interactive.sqlite.partial").exists()?
  let foreign = base / "foreign.xd"
  let other = sqlite.open(foreign, mode: .Create)?
  let _ = other.execute("CREATE TABLE mine (x INTEGER)")?
  other.close()
  foreign.chmod(0o600)
  let refused = xd_raw(ctx, ["adopt", "fleet", f"{foreign}"], fresh_env)?
  assert refused.code != 0 and refused.stdout == ""
  assert !fresh.exists()?
}
