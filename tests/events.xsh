##! Signals, deadlines, joins, cancellation, and the owner's sleep.

use fixtures.drive
use fixtures.lab
use process
use unix
use xd.gate
use xd.model
use xd.runtime

pure ended() -> model.Outcome { model.Outcome(verdict: .Completed, value: null) }

test e_a_signal_before_its_wait_is_kept { |ctx|
  let owner = lab.one()?
  assert runtime.signal(owner.db, "a", "k", {n: 1}, 0)? == .Delivered
  assert lab.go(owner, .Await(1, ["j", "k"], null), 0)?.wake == .Started
  assert lab.turn(owner, 0)?.wake == model.Signalled("k", {n: 1})
}

test e_a_repeated_signal_is_harmless { |ctx|
  let owner = lab.one()?
  assert runtime.signal(owner.db, "a", "k", 1, 0)? == .Delivered
  assert runtime.signal(owner.db, "a", "k", 1, 0)? == .Repeated
  assert runtime.signal(owner.db, "a", "k", 2, 0)? == .Differs
  let _ = lab.go(owner, .Await(1, ["k"], null), 0)?
  assert runtime.signal(owner.db, "a", "k", 1, 0)? == .Repeated
  let _ = lab.go(owner, .Await(2, ["l"], null), 0)?
  assert lab.idle(owner, 0)? == null, "one delivery ended two waits"
}

test e_a_key_ends_one_wait { |ctx|
  let owner = lab.one()?
  let _ = runtime.signal(owner.db, "a", "k", 1, 0)?
  let _ = lab.go(owner, .Await(1, ["k"], null), 0)?
  let view = lab.turn(owner, 0)?
  assert runtime.commit(owner, view, drive.just(.Await(2, ["k"], null)), 0)? is .Broke(_, _)
}

test e_the_first_listed_key_wins { |ctx|
  let owner = lab.one()?
  for key in ["z", "y"] { let _ = runtime.signal(owner.db, "a", key, key, 0)? }
  let _ = lab.go(owner, .Await(1, ["x", "y", "z"], null), 0)?
  assert lab.turn(owner, 0)?.wake == model.Signalled("y", "y")
  let _ = lab.go(owner, .Await(2, ["z"], null), 0)?
  assert lab.turn(owner, 0)?.wake == model.Signalled("z", "z"), "the other value was lost"
}

test e_signals_to_nobody_are_answered { |ctx|
  let owner = lab.one()?
  assert runtime.signal(owner.db, "b", "k", 1, 0)? == .Missing
  let _ = lab.go(owner, .Finish(ended()), 0)?
  assert runtime.signal(owner.db, "a", "k", 1, 0)? == .Shut
}

test e_the_inbox_is_bounded { |ctx|
  let owner = lab.one()?
  for n in range(model.SIGNALS) { assert runtime.signal(owner.db, "a", f"k{n}", n, 0)? == .Delivered }
  assert runtime.signal(owner.db, "a", "more", 1, 0)? == .Crowded
  assert runtime.signal(owner.db, "a", "k0", 0, 0)? == .Repeated
}

test e_a_deadline_and_a_signal_never_both_win { |ctx|
  let owner = lab.one()?
  let _ = lab.go(owner, .Await(1, ["k"], 100), 0)?
  assert runtime.signal(owner.db, "a", "k", 1, 100)? == .Shut, "the deadline came first"
  assert lab.turn(owner, 100)?.wake == .Expired
  let other = lab.one()?
  let _ = lab.go(other, .Await(1, ["k"], 100), 0)?
  assert runtime.signal(other.db, "a", "k", 1, 99)? == .Delivered
  assert lab.turn(other, 500)?.wake == model.Signalled("k", 1)
}

test e_an_expired_key_stays_shut { |ctx|
  let owner = lab.one()?
  let _ = lab.go(owner, .Await(1, ["k"], 100), 0)?
  assert lab.turn(owner, 100)?.wake == .Expired
  assert runtime.signal(owner.db, "a", "k", 1, 100)? == .Shut
}

test e_idle_names_the_earliest_deadline { |ctx|
  let owner = lab.one()?
  let _ = runtime.submit(owner.db, lab.task("b"), 0)?
  let _ = lab.go(owner, .SleepUntil(1, 300), 0)?
  let _ = lab.go(owner, .SleepUntil(1, 200), 0)?
  assert lab.idle(owner, 0)? == 200
  assert lab.idle(owner, 199)? == 200
  assert lab.turn(owner, 200)?.id == "b"
}

test e_a_clock_that_steps_back_only_delays { |ctx|
  let owner = lab.one()?
  let _ = lab.go(owner, .SleepUntil(1, 1000), 900)?
  assert lab.idle(owner, 10)? == 1000
  assert lab.turn(owner, 50000)?.wake == .Elapsed
  assert lab.turn(owner, 10)?.wake == .Elapsed, "a wake is not taken back"
}

test e_many_deadlines_at_once_all_fire { |ctx|
  let owner = lab.one()?
  let _ = lab.go(owner, .SleepUntil(1, 500), 0)?
  for n in range(150) {
    let _ = runtime.submit(owner.db, lab.task(f"t{n}"), 0)?
    let _ = lab.go(owner, .SleepUntil(1, 100 + n), 0)?
  }
  assert lab.turn(owner, 1000)?.wake == .Elapsed
  assert [r for r in runtime.list(owner.db, limit: 1000)? if r.phase == .Ready].len() == 151
}

test e_a_join_reports_every_outcome { |ctx|
  let owner = lab.one()?
  let _ = lab.go(owner, .Join(1, ["y", "x"], .AllOf), 0, children: [lab.task("x"), lab.task("y")])?
  let failed = model.Outcome(verdict: .Failed, value: "no")
  let _ = lab.go(owner, .Finish(failed), 0)?
  let _ = lab.go(owner, .Finish(ended()), 0)?
  assert lab.turn(owner, 0)?.wake == model.Joined([model.Ended(name: "y", outcome: ended()), model.Ended(name: "x", outcome: failed)])
}

test e_a_task_cannot_join_what_is_not_its_child { |ctx|
  let owner = lab.one()?
  let _ = runtime.submit(owner.db, lab.task("b"), 0)?
  assert runtime.commit(owner, lab.turn(owner, 0)?, drive.just(.Join(1, ["b"], .AllOf)), 0)? is .Broke(_, _)
}

test e_cancellation_ends_children_first { |ctx|
  let owner = lab.one()?
  let _ = lab.go(owner, .Join(1, ["x"], .AllOf), 0, children: [lab.task("x")])?
  let _ = lab.go(owner, .Join(1, ["y"], .AllOf), 0, children: [lab.task("y")])?
  let _ = lab.go(owner, .Await(1, ["never"], null), 0)?
  assert runtime.cancel(owner.db, "a", "enough")? == .Marked
  assert runtime.cancel(owner.db, "a", "again")? == .Already
  let order: List[Str] = collect {
    for _ in range(3) {
      let view = lab.stopping(owner, 0)?
      assert view.live == 0
      assert view.cancel_reason == "enough"
      let _ = runtime.commit(owner, view, drive.just(.Finish(model.Outcome(verdict: .Cancelled, value: null))), 0)?
      yield view.id
    }
  }
  assert order == ["a/x/y", "a/x", "a"]
  assert runtime.cancel(owner.db, "a", "late")? == .Over
  assert runtime.cancel(owner.db, "z", "who")? == .Nowhere
}

test e_a_cancelled_task_cannot_wait_or_grow { |ctx|
  for step in [
    drive.just(.SleepUntil(1, 10)), drive.just(.Await(1, ["k"], null)),
    model.Step(children: [lab.task("x")], move: .Advance(1)),
  ] {
    let owner = lab.one()?
    let _ = runtime.cancel(owner.db, "a", "stop")?
    assert runtime.commit(owner, lab.stopping(owner, 0)?, step, 0)? is .Broke(_, _)
    assert lab.row(owner, "a")?.phase == .Done
  }
}

# --- The gate ---------------------------------------------------------------------------------------------

proc visit(ctx: TestContext, path: Path, manner: Str) -> Result[Status, Error] {
  let xsh = ctx.xsh_bin
  let script = p"fixtures/visitor.xsh"
  run.status --timeout=30s $xsh $script -- $path $manner
}

proc near(name: Str) -> Result[Path, Error] {
  # A socket path has about a hundred bytes, so the store of a gate test is not in the temporary directory.
  let dir = p".work/g" / name
  dir.remove()
  dir.mkdir()
  Ok(dir / "s.xd")
}

type Site = {path: Path, owner: runtime.Owner, door: gate.Gate}

proc rests(name: Str) -> Result[Site, Error] {
  let path = near(name)?
  let owner = runtime.open(path, [lab.KIND])?
  let _ = runtime.submit(owner.db, lab.task("a"), 0)?
  let door = gate.listen(path)?
  let _ = lab.go(owner, .Await(1, ["k"], null), 0)?
  assert lab.idle(owner, 0)? == null
  Ok(Site(path:, owner:, door:))
}

proc woken(ctx: TestContext, manner: Str) -> Result[model.Wake, Error] {
  let at = rests(manner)?
  defer at.path.parent().remove()
  let xsh = ctx.xsh_bin
  let script = p"fixtures/visitor.xsh"
  let path = at.path
  let guest = spawn run $xsh $script -- $path $manner ?
  let begun = time.monotonic()?
  var turns = 0
  while true {
    if let .Advance(view) = runtime.next(at.owner, 0)? {
      assert time.monotonic()? - begun < 10000000000, "the owner woke only at its deadline"
      let _ = wait guest
      gate.shut(at.door)
      runtime.close(at.owner)
      return Ok(view.wake)
    } else {
      turns += 1
      assert turns == 1, "the owner woke before the visitor had left"
      assert time.monotonic()? - begun < 10000000000, "the owner missed the visitor"
      gate.park(at.door, time.now() + 15000, time.now())
    }
  }
}

test e_a_visitor_wakes_the_owner { |ctx| assert woken(ctx, "leave")? == model.Signalled("k", "leave") }

# The visitor knocks a second before it commits, and the owner must not take the knock for the commit.
test e_a_visitor_that_commits_late_wakes_the_owner { |ctx| assert woken(ctx, "slow")? == model.Signalled("k", "slow") }

test e_no_visit_in_a_burst_is_missed { |ctx|
  let at = rests("burst")?
  defer at.path.parent().remove()
  assert runtime.signal(at.owner.db, "a", "k", null, 0)? == .Delivered
  let xsh = ctx.xsh_bin
  let path = at.path
  let _ = lab.go(at.owner, .Await(0, ["k0"], null), 0)?
  let guest = spawn run $xsh fixtures/visitor.xsh -- $path burst ?
  var seen = 0
  while seen < 60 {
    if let .Advance(view) = runtime.next(at.owner, 0)? {
      assert view.wake == model.Signalled(f"k{seen}", seen)
      seen += 1
      let _ = runtime.commit(at.owner, view, drive.just(.Await(seen, [f"k{seen}"], null)), 0)?
    } else {
      let begun = time.monotonic()?
      gate.park(at.door, 20000, 0)
      assert time.monotonic()? - begun < 19000000000, f"visit {seen} was missed"
    }
  }
  assert (wait guest).ok
  gate.shut(at.door)
}

test e_a_visitor_dead_after_commit_wakes_the_owner { |ctx|
  assert woken(ctx, "die-after")? == model.Signalled("k", "die-after")
}

test e_a_visitor_dead_before_commit_changes_nothing { |ctx|
  let at = rests("g0")?
  defer at.path.parent().remove()
  assert !visit(ctx, at.path, "die-before")?.ok
  assert lab.idle(at.owner, 0)? == null
  assert visit(ctx, at.path, "leave")?.ok, "the dead visitor blocks the gate"
  gate.park(at.door, null, 0)
  assert lab.turn(at.owner, 0)?.wake == model.Signalled("k", "leave")
}

test e_a_visit_without_an_owner_is_seen_by_the_next { |ctx|
  let path = near("alone")?
  defer path.parent().remove()
  let first = runtime.open(path, [lab.KIND])?
  let _ = runtime.submit(first.db, lab.task("a"), 0)?
  let _ = lab.go(first, .Await(1, ["k"], null), 0)?
  runtime.close(first)
  assert visit(ctx, path, "leave")?.ok
  let next = runtime.open(path, [lab.KIND])?
  let door = gate.listen(path)?
  assert lab.turn(next, 0)?.wake == model.Signalled("k", "leave")
  gate.shut(door)
}

test e_a_dead_owner_leaves_no_obstacle { |ctx|
  let at = rests("g1")?
  defer at.path.parent().remove()
  drive.kill(at.owner)
  unix.close_fd(at.door.listener)
  assert visit(ctx, at.path, "leave")?.ok, "a stale socket stops visitors"
  let next = runtime.open(at.path, [lab.KIND])?
  let door = gate.listen(at.path)?
  assert lab.turn(next, 0)?.wake == model.Signalled("k", "leave")
  gate.shut(door)
}

test e_a_park_ends_at_its_deadline { |ctx|
  let at = rests("g2")?
  defer at.path.parent().remove()
  let begun = time.monotonic()?
  gate.park(at.door, 1200, 1000)
  let spent = (time.monotonic()? - begun) / 1000000
  assert spent >= 195 and spent < 5000, f"slept {spent} ms"
  gate.park(at.door, 900, 1000)
}

test e_used_keys_do_not_fill_the_inbox { |ctx|
  let owner = lab.one()?
  for n in range(model.SIGNALS) {
    let _ = lab.go(owner, .Await(n, [f"k{n}"], n), n)?
    let _ = lab.turn(owner, n)?
  }
  let _ = lab.go(owner, .Await("last", ["wanted"], null), 1000)?
  for n in range(model.SIGNALS) { assert runtime.signal(owner.db, "a", f"early{n}", n, 1000)? == .Delivered }
  assert runtime.signal(owner.db, "a", "more", 1, 1000)? == .Crowded
  assert runtime.signal(owner.db, "a", "wanted", 1, 1000)? == .Delivered
}

test e_a_far_deadline_does_not_stop_the_owner { |ctx|
  let at = rests("far")?
  defer at.path.parent().remove()
  for due in [2592000000, 253402300799000, 9223372036854775807] {
    # A visitor that has left makes each park return at once.
    gate.leave(gate.enter(at.path)?)
    gate.park(at.door, due, 0)
  }
  gate.shut(at.door)
}

test e_a_store_path_can_be_long { |ctx|
  let dir = test.temp_dir(ctx)? / lab.text(120)
  dir.mkdir()
  let path = dir / "s.xd"
  let owner = runtime.open(path, [lab.KIND])?
  let door = gate.listen(path)?
  let guest = gate.enter(path)?
  assert guest.notice != null, "the visitor did not reach the owner"
  gate.leave(guest)
  gate.park(door, null, 0)
  gate.shut(door)
  runtime.close(owner)
}

test e_a_wrong_path_is_left_alone { |ctx|
  let dir = test.temp_dir(ctx)?
  assert lab.refusal(try { gate.enter(dir / "absent")? }) == "invalid"
  assert !(dir / "absent.gate").exists()?
}

test e_an_owner_with_a_deadline_looks_at_the_clock_each_minute { |ctx|
  assert gate.nap(null, 5) == null
  assert gate.nap(4, 5) == 0ms and gate.nap(5, 5) == 0ms
  assert gate.nap(1005, 5) == 1s and gate.nap(60005, 5) == 60s
  assert gate.nap(60006, 5) == 60s and gate.nap(9223372036854775807, 0) == 60s
}

test e_a_wait_and_a_join_need_valid_keys_and_deadlines { |ctx|
  for step in [
    drive.just(.SleepUntil(1, -1)),
    drive.just(.Await(1, ["k"], -1)),
    drive.just(.Await(1, [], null)),
    drive.just(.Await(1, ["k", "k"], null)),
    drive.just(.Await(1, ["k k"], null)),
    drive.just(.Await(1, [f"k{n}" for n in range(model.SIGNALS + 1)], null)),
    drive.just(.Join(1, [], .AllOf)),
    drive.just(.Join(1, ["x", "x"], .AllOf)),
    drive.just(.Join(1, ["x y"], .AllOf)),
  ] {
    let owner = lab.one()?
    assert runtime.commit(owner, lab.turn(owner, 0)?, step, 0)? is .Broke(_, _)
    assert lab.row(owner, "a")?.verdict == .Faulted
  }
}

test e_a_cancelled_task_cannot_join { |ctx|
  let owner = lab.one()?
  let _ = lab.go(owner, .Join(1, ["x"], .AllOf), 0, children: [lab.task("x")])?
  assert runtime.cancel(owner.db, "a", "stop")? == .Marked
  let child = lab.stopping(owner, 0)?
  assert child.id == "a/x"
  let _ = runtime.commit(owner, child, drive.just(.Finish(model.Outcome(verdict: .Cancelled, value: null))), 0)?
  let root = lab.stopping(owner, 0)?
  assert root.id == "a"
  assert runtime.commit(owner, root, drive.just(.Join(2, ["x"], .AllOf)), 0)? is .Broke(_, _)
  assert lab.row(owner, "a")?.verdict == .Faulted
}
