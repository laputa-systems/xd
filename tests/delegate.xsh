##! Durable delegation records: worktree lease claims, takeover and cancellation, and worker supervision.

use fixtures.drive
use fixtures.invariants
use fs
use json
use process
use time
use xd.delegate
use xd.gate
use xd.model
use xd.runtime

const CWD = "/work/tree-a"
const BASE = "0123456789abcdef0123456789abcdef01234567"

pure lease_of(holder: Str, scope_ok = true, reason: Str? = null) -> delegate.LeaseInput {
  delegate.LeaseInput(v: 1, cwd: CWD, holder:, target: "/work/target", base: BASE, writable: ["src"],
    branch: "lane-1", scope_ok:, reason:)
}

pure claim_of(holder: Str, scope_ok = true, reason: Str? = null) -> delegate.Claim {
  delegate.Claim(v: 1, holder:, target: "/work/target", base: BASE, writable: ["src"], branch: "lane-1", scope_ok:, reason:)
}

pure takeover_of(holder: Str, epoch: Int, scope_ok = true, reason: Str? = null) -> delegate.Takeover {
  delegate.Takeover(v: 1, epoch:, holder:, target: "/work/target", base: BASE, writable: ["src"], branch: "lane-1",
    scope_ok:, reason:)
}

proc send_lease(db: SqliteDb, task: Str, kind: Str, body: Any, now: Int) -> Result[runtime.Delivery, Error] {
  delegate.send(db, task, delegate.LeaseCommand(v: 1, kind:, body:), now)
}

proc idle(owner: runtime.Owner, name: Str) -> Result[delegate.Report, Error] {
  let report = delegate.drive(owner, name, delegate.Options(stop_on_idle: true, store_path: null))?
  invariants.hold(owner.db)
  Ok(report)
}

proc until_done(owner: runtime.Owner, name: Str) -> Result[delegate.Report, Error] {
  let report = delegate.drive(owner, name, delegate.Options(stop_on_idle: false, store_path: null))?
  invariants.hold(owner.db)
  Ok(report)
}

proc row_of(owner: runtime.Owner, name: Str) -> Result[runtime.Row, Error] {
  let row = runtime.inspect(owner.db, name)?
  if let found = row {
    Ok(found)
  } else {
    fail f"{name} is missing"
  }
}

proc state_of(owner: runtime.Owner, name: Str) -> Result[delegate.LeaseState, Error] {
  let row = row_of(owner, name)?
  Ok(json.decode(row.checkpoint ?? "null")?.require()?)
}

proc worker_state(owner: runtime.Owner, name: Str) -> Result[delegate.WorkerState, Error] {
  let row = row_of(owner, name)?
  Ok(json.decode(row.checkpoint ?? "null")?.require()?)
}

proc outcome_map(report: delegate.Report) -> Result[Map[Any], Error] {
  Ok(report.outcome.require()?)
}

proc hold(owner: runtime.Owner, cwd: Str, holder: Str) -> Result[Str, Error] {
  let name = delegate.lease_name(cwd)
  let admitted = runtime.submit(owner.db, model.Child(name:, kind: delegate.LEASE_KIND, version: 1, input: lease_of(holder)), 1000)?
  assert admitted == .Admitted
  let report = idle(owner, name)?
  assert report.status == .Idle
  let state = state_of(owner, name)?
  assert state.state == "held" and state.holder == holder and state.epoch == 1
  Ok(name)
}

proc add_worker(owner: runtime.Owner, lease: Str, name: Str, argv: List[Str], cwd: Str, log: Str, poll_ms: Int) -> Result[Str, Error] {
  let request = delegate.WorkerRequest(v: 1, name:, argv:, cwd:, log:, poll_ms:)
  let delivered = send_lease(owner.db, lease, "worker", request, 1001)?
  assert delivered == .Delivered
  let report = idle(owner, lease)?
  assert report.status == .Idle
  let id = f"{lease}/{name}"
  assert runtime.inspect(owner.db, id)? != null, f"{id} was not created"
  Ok(id)
}

proc markers(key: Str) -> Result[Int, Error] {
  var count = 0
  for row in process.list()? {
    let text = row.argv
    if key in text { count += 1 }
  }
  Ok(count)
}

proc gone(pid: Int) -> Result[Bool, Error] {
  for row in process.list()? {
    if row.pid == pid {
      return Ok(true) when row.status.starts_with("Z")
      return Ok(false)
    }
  }
  Ok(true)
}

proc next_advance(owner: runtime.Owner, now: Int) -> Result[runtime.View, Error] {
  if let .Advance(view) = runtime.next(owner, now)? { Ok(view) } else { fail "expected an Advance turn" }
}

proc next_perform(owner: runtime.Owner, now: Int) -> Result[runtime.Effect, Error] {
  if let .Perform(effect) = runtime.next(owner, now)? { Ok(effect) } else { fail "expected a Perform turn" }
}

proc next_reconcile(owner: runtime.Owner, now: Int) -> Result[runtime.Effect, Error] {
  if let .Reconcile(effect) = runtime.next(owner, now)? { Ok(effect) } else { fail "expected a Reconcile turn" }
}

proc committed(owner: runtime.Owner, view: runtime.View, step: model.Step, now: Int) -> Result[Unit, Error] {
  match runtime.commit(owner, view, step, now)? {
    runtime.Committed(_) => Ok(())
    runtime.Broke(_, why) => fail f"refused: {why}"
  }
}

test d_lease_claim_release_and_reclaim { |ctx|
  let path = test.temp_dir(ctx)? / "lease.xd"
  let owner = runtime.open(path, delegate.kinds())?
  let name = delegate.lease_name(CWD)
  assert name.starts_with("w_") and name.byte_len() == 50
  assert runtime.submit(owner.db, model.Child(name:, kind: delegate.LEASE_KIND, version: 1, input: lease_of("h1")), 1000)? == .Admitted
  let first = idle(owner, name)?
  assert first.status == .Idle
  let held = state_of(owner, name)?
  assert held.state == "held" and held.holder == "h1" and held.epoch == 1
  assert held.target == "/work/target" and held.base == BASE and held.writable == ["src"] and held.branch == "lane-1"
  assert held.claimed_at != null
  assert send_lease(owner.db, name, "release", delegate.Release(v: 1, epoch: 2, holder: "h1"), 1001)? == .Delivered
  let _ = idle(owner, name)?
  assert (state_of(owner, name)?).state == "held", "a release at another epoch was honoured"
  assert send_lease(owner.db, name, "release", delegate.Release(v: 1, epoch: 1, holder: "h2"), 1002)? == .Delivered
  let _ = idle(owner, name)?
  assert (state_of(owner, name)?).state == "held", "a release by another holder was honoured"
  assert send_lease(owner.db, name, "release", delegate.Release(v: 1, epoch: 1, holder: "h1"), 1003)? == .Delivered
  let _ = idle(owner, name)?
  let free = state_of(owner, name)?
  assert free.state == "free" and free.holder == null and free.epoch == 1
  assert send_lease(owner.db, name, "claim", claim_of("h2"), 1004)? == .Delivered
  let _ = idle(owner, name)?
  let again = state_of(owner, name)?
  assert again.state == "held" and again.holder == "h2" and again.epoch == 2
  assert send_lease(owner.db, name, "claim", claim_of("h3"), 1005)? == .Delivered
  let _ = idle(owner, name)?
  let still = state_of(owner, name)?
  assert still.state == "held" and still.holder == "h2" and still.epoch == 2 and still.refused != null, "a claim while held took the lane"
  assert runtime.submit(owner.db, model.Child(name:, kind: delegate.LEASE_KIND, version: 1, input: lease_of("h9")), 1006)? == .Conflict
  runtime.close(owner)
}

test d_lease_refused_scope_writes_no_lane { |ctx|
  let path = test.temp_dir(ctx)? / "refused.xd"
  let owner = runtime.open(path, delegate.kinds())?
  let name = delegate.lease_name("/work/tree-b")
  assert runtime.submit(owner.db, model.Child(name:, kind: delegate.LEASE_KIND, version: 1, input: lease_of("h1", false, "outside writable paths")), 1000)? == .Admitted
  let _ = idle(owner, name)?
  assert row_of(owner, name)?.phase != .Done
  let state = state_of(owner, name)?
  assert state.state == "free" and state.holder == null and state.target == null and state.epoch == 0
  assert state.refused == "outside writable paths"
  assert send_lease(owner.db, name, "claim", claim_of("h2", false, "touches outside"), 1001)? == .Delivered
  let _ = idle(owner, name)?
  let refused = state_of(owner, name)?
  assert refused.state == "free" and refused.holder == null and refused.refused == "touches outside"
  assert send_lease(owner.db, name, "claim", claim_of("h3"), 1002)? == .Delivered
  let _ = idle(owner, name)?
  let held = state_of(owner, name)?
  assert held.state == "held" and held.holder == "h3" and held.epoch == 1
  runtime.close(owner)
}

test d_lease_takeover_advances_the_epoch { |ctx|
  let path = test.temp_dir(ctx)? / "takeover.xd"
  let owner = runtime.open(path, delegate.kinds())?
  let name = hold(owner, "/work/tree-t", "h1")?
  assert send_lease(owner.db, name, "takeover", takeover_of("h2", 0), 1001)? == .Delivered
  let _ = idle(owner, name)?
  let stale = state_of(owner, name)?
  assert stale.state == "held" and stale.holder == "h1" and stale.epoch == 1, "a stale takeover was honoured"
  assert send_lease(owner.db, name, "takeover", takeover_of("h2", 1), 1002)? == .Delivered
  let _ = idle(owner, name)?
  let taken = state_of(owner, name)?
  assert taken.state == "held" and taken.holder == "h2" and taken.epoch == 2
  assert send_lease(owner.db, name, "release", delegate.Release(v: 1, epoch: 1, holder: "h1"), 1003)? == .Delivered
  let _ = idle(owner, name)?
  assert (state_of(owner, name)?).holder == "h2", "the old holder released after takeover"
  assert send_lease(owner.db, name, "takeover", takeover_of("h3", 2, false, "touches outside"), 1004)? == .Delivered
  let _ = idle(owner, name)?
  let refused = state_of(owner, name)?
  assert refused.holder == "h2" and refused.epoch == 2 and refused.refused == "touches outside"
  assert send_lease(owner.db, name, "release", delegate.Release(v: 1, epoch: 2, holder: "h2"), 1005)? == .Delivered
  let _ = idle(owner, name)?
  assert (state_of(owner, name)?).state == "free"
  runtime.close(owner)
}

test d_lease_cancel_ends_cancelled { |ctx|
  let path = test.temp_dir(ctx)? / "cancel-lease.xd"
  let owner = runtime.open(path, delegate.kinds())?
  let name = hold(owner, "/work/tree-c", "h1")?
  assert runtime.cancel(owner.db, name, "the lane was abandoned")? == .Marked
  let report = idle(owner, name)?
  assert report.status == .Done and report.verdict == .Cancelled
  let result = outcome_map(report)?
  assert result.get("phase")? == "cancelled" and result.get("holder")? == "h1" and result.get("epoch")? == 1
  assert row_of(owner, name)?.phase == .Done and row_of(owner, name)?.verdict == .Cancelled
  runtime.close(owner)
}

test d_lease_refuses_a_worker_without_a_lane { |ctx|
  let path = test.temp_dir(ctx)? / "no-lane.xd"
  let owner = runtime.open(path, delegate.kinds())?
  let name = delegate.lease_name("/work/tree-n")
  assert runtime.submit(owner.db, model.Child(name:, kind: delegate.LEASE_KIND, version: 1, input: lease_of("h1", false, "outside")), 1000)? == .Admitted
  let _ = idle(owner, name)?
  let request = delegate.WorkerRequest(v: 1, name: "w1", argv: ["/bin/true"], cwd: "/tmp", log: "/tmp/x.log", poll_ms: 25)
  assert send_lease(owner.db, name, "worker", request, 1001)? == .Delivered
  let _ = idle(owner, name)?
  assert runtime.inspect(owner.db, f"{name}/w1")? == null, "a worker was added to a free lease"
  let state = state_of(owner, name)?
  assert state.state == "free" and state.refused == "no lane is held"
  runtime.close(owner)
}

test d_worker_ending_does_not_release_a_later_claim { |ctx|
  let dir = test.temp_dir(ctx)?
  let owner = runtime.open(dir / "epoch.xd", delegate.kinds())?
  let lease = hold(owner, "/work/tree-r", "h1")?
  let log = (dir / "w11.log").display()
  let id = add_worker(owner, lease, "w11", ["/bin/sh", "-c", "sleep 60"], dir.display(), log, 5000)?
  let pid = worker_state(owner, id)?.pid ?? 0
  assert send_lease(owner.db, lease, "release", delegate.Release(v: 1, epoch: 1, holder: "h1"), 1001)? == .Delivered
  let _ = idle(owner, lease)?
  assert (state_of(owner, lease)?).state == "free"
  assert send_lease(owner.db, lease, "claim", claim_of("h1"), 1002)? == .Delivered
  let _ = idle(owner, lease)?
  let reclaimed = state_of(owner, lease)?
  assert reclaimed.state == "held" and reclaimed.holder == "h1" and reclaimed.epoch == 2
  assert runtime.cancel(owner.db, id, "w11 ends after the reclaim")? == .Marked
  let stopped = idle(owner, id)?
  assert stopped.status == .Done and stopped.verdict == .Cancelled and outcome_map(stopped)?.get("stopped")? == true
  assert gone(pid)?
  let after = state_of(owner, lease)?
  assert after.state == "held" and after.holder == "h1" and after.epoch == 2, "an epoch-1 worker freed an epoch-2 claim"
  assert send_lease(owner.db, lease, "release", delegate.Release(v: 1, epoch: 2, holder: "h1"), 1003)? == .Delivered
  let _ = idle(owner, lease)?
  assert (state_of(owner, lease)?).state == "free"
  runtime.close(owner)
}

test d_malformed_lease_command_is_refused { |ctx|
  let dir = test.temp_dir(ctx)?
  let owner = runtime.open(dir / "badcmd.xd", delegate.kinds())?
  let lease = hold(owner, "/work/tree-m", "h1")?
  # an unknown kind
  assert delegate.send(owner.db, lease, delegate.LeaseCommand(v: 1, kind: "bogus", body: null), 1001)? == .Delivered
  let _ = idle(owner, lease)?
  assert state_of(owner, lease)?.refused == "unknown lease command bogus"
  # a malformed body for each kind: refused, the record keeps its lane
  assert delegate.send(owner.db, lease, delegate.LeaseCommand(v: 1, kind: "claim", body: {holder: 1}), 1002)? == .Delivered
  let _ = idle(owner, lease)?
  assert state_of(owner, lease)?.refused == "a claim command is malformed"
  assert delegate.send(owner.db, lease, delegate.LeaseCommand(v: 1, kind: "release", body: {epoch: "two"}), 1003)? == .Delivered
  let _ = idle(owner, lease)?
  assert state_of(owner, lease)?.refused == "a release command is malformed"
  assert delegate.send(owner.db, lease, delegate.LeaseCommand(v: 1, kind: "takeover", body: {epoch: 1}), 1004)? == .Delivered
  let _ = idle(owner, lease)?
  assert state_of(owner, lease)?.refused == "a takeover command is malformed"
  assert delegate.send(owner.db, lease, delegate.LeaseCommand(v: 1, kind: "worker", body: {name: 5}), 1005)? == .Delivered
  let _ = idle(owner, lease)?
  let state = state_of(owner, lease)?
  assert state.state == "held" and state.holder == "h1" and state.epoch == 1
  assert state.refused == "a worker command is malformed"
  # a signal under the awaited key that is not a command envelope at all
  let key = delegate.awaiting_key(owner.db, lease)? ?? ""
  assert runtime.signal(owner.db, lease, key, {nonsense: true}, 1006)? == .Delivered
  let _ = idle(owner, lease)?
  let after = state_of(owner, lease)?
  assert after.state == "held" and after.refused == "the lease command envelope is malformed"
  assert send_lease(owner.db, lease, "release", delegate.Release(v: 1, epoch: 1, holder: "h1"), 1007)? == .Delivered
  let _ = idle(owner, lease)?
  assert (state_of(owner, lease)?).state == "free", "the record did not recover from a malformed command"
  runtime.close(owner)
}

test d_worker_group_stop_kills_descendants { |ctx|
  let dir = test.temp_dir(ctx)?
  let owner = runtime.open(dir / "descendants.xd", delegate.kinds())?
  let lease = hold(owner, "/work/tree-g", "h1")?
  let log = (dir / "w12.log").display()
  let id = add_worker(owner, lease, "w12", ["/bin/sh", "-c", "sleep 60 & wait"], dir.display(), log, 5000)?
  let wrapper = worker_state(owner, id)?.pid ?? 0
  # Wait until the background child is listed under the wrapper.
  var kids = []
  let limit = time.now() + 10000
  while kids.is_empty() and time.now() < limit {
    for row in process.list()? {
      let parent = row.parent_pid
      if parent == wrapper and !row.status.starts_with("Z") { kids += [row.pid] }
    }
    if kids.is_empty() { time.sleep(20ms) }
  }
  assert !kids.is_empty(), "the worker did not start a child process"
  assert runtime.cancel(owner.db, id, "stop the tree")? == .Marked
  let report = idle(owner, id)?
  assert report.verdict == .Cancelled and outcome_map(report)?.get("stopped")? == true
  assert gone(wrapper)?, "the wrapper still runs"
  for child in kids { assert gone(child)?, f"descendant {child} survived the group stop" }
  runtime.close(owner)
}

test d_worker_launches_exits_and_reports_exit_status { |ctx|
  let dir = test.temp_dir(ctx)?
  let owner = runtime.open(dir / "exit.xd", delegate.kinds())?
  let lease = hold(owner, "/work/tree-e", "h1")?
  let log = (dir / "w1.log").display()
  let id = add_worker(owner, lease, "w1", ["/bin/sh", "-c", "echo hello; exit 7"], dir.display(), log, 25)?
  let report = until_done(owner, id)?
  assert report.status == .Done and report.kind == delegate.WORKER_KIND and report.verdict == .Completed
  let result = outcome_map(report)?
  assert result.get("phase")? == "exited" and result.get("exit")? == 7
  assert (fp"{log}".read_text() ?? "") == "hello\n"
  let bytes = result.get("log_bytes")?.require(Int)?
  assert bytes == 6
  assert (state_of(owner, lease)?).state == "free", "the worker's lease was not released when it ended"
  assert row_of(owner, id)?.phase == .Done
  runtime.close(owner)
}

test d_worker_cancel_stops_its_process_group { |ctx|
  let dir = test.temp_dir(ctx)?
  let owner = runtime.open(dir / "stop.xd", delegate.kinds())?
  let lease = hold(owner, "/work/tree-s", "h1")?
  let log = (dir / "w2.log").display()
  let id = add_worker(owner, lease, "w2", ["/bin/sh", "-c", "sleep 60 & wait"], dir.display(), log, 5000)?
  let state = worker_state(owner, id)?
  assert state.phase == "running" and state.pid != null and state.start != null
  let pid = state.pid
  assert !gone(pid)?, "the worker is not running"
  assert runtime.cancel(owner.db, id, "stop the worker")? == .Marked
  let report = idle(owner, id)?
  assert report.status == .Done and report.verdict == .Cancelled
  let result = outcome_map(report)?
  assert result.get("phase")? == "stopped" and result.get("stopped")? == true
  assert gone(pid)?, "the worker still runs after its stop settled"
  assert (state_of(owner, lease)?).state == "free"
  runtime.close(owner)
}

test d_worker_doubtful_launch_reconciles_by_identity { |ctx|
  let dir = test.temp_dir(ctx)?
  let path = dir / "doubt.xd"
  let owner = runtime.open(path, delegate.kinds())?
  let lease = hold(owner, "/work/tree-d", "h1")?
  let log = (dir / "w3.log").display()
  let request = delegate.WorkerRequest(v: 1, name: "w3", argv: ["/bin/sh", "-c", "sleep 60"], cwd: dir.display(), log:, poll_ms: 5000)
  assert send_lease(owner.db, lease, "worker", request, 1001)? == .Delivered
  let lease_view = next_advance(owner, 1002)?
  committed(owner, lease_view, delegate.lease_step(lease_view, 1002)?, 1002)
  let id = f"{lease}/w3"
  let started = next_advance(owner, 1003)?
  assert started.id == id and started.kind == delegate.WORKER_KIND
  committed(owner, started, delegate.worker_step(started, 1003)?, 1003)
  let effect = next_perform(owner, 1004)?
  assert effect.operation == "worker.launch"
  let first = delegate.perform(effect)?
  assert first is .Applied(_)
  let applied = if let .Applied(value) = first { value.require(delegate.LaunchApplied)? } else { fail "the launch was not applied" }
  assert applied.start != null and !gone(applied.pid)?
  assert markers(effect.key)? == 1
  # The owner dies between the spawn and the settle.
  drive.kill(owner)
  let again = runtime.open(path, delegate.kinds())?
  let rec = next_reconcile(again, time.now())?
  assert rec.operation == "worker.launch" and rec.key == effect.key
  let found = delegate.reconcile(rec)?
  assert found is .Applied(_)
  let seen = if let .Applied(value) = found { value.require(delegate.LaunchApplied)? } else { fail "the reconcile did not apply" }
  assert seen.pid == applied.pid and seen.start == applied.start, "the reconcile found another process"
  assert markers(effect.key)? == 1, "a second process was started for the doubtful launch"
  let _ = runtime.settle(again, rec, found, time.now())?
  let report = idle(again, id)?
  assert report.status == .Idle and (worker_state(again, id)?).phase == "running"
  assert markers(effect.key)? == 1
  assert runtime.cancel(again.db, id, "done with the check")? == .Marked
  let stopped = idle(again, id)?
  assert stopped.verdict == .Cancelled and outcome_map(stopped)?.get("stopped")? == true
  assert gone(applied.pid)?, "the recovered worker still runs"
  runtime.close(again)
}

test d_worker_unperformed_launch_reconciles_not_applied { |ctx|
  let dir = test.temp_dir(ctx)?
  let path = dir / "never.xd"
  let owner = runtime.open(path, delegate.kinds())?
  let lease = hold(owner, "/work/tree-n", "h1")?
  let log = (dir / "w4.log").display()
  let request = delegate.WorkerRequest(v: 1, name: "w4", argv: ["/bin/sh", "-c", "sleep 60"], cwd: dir.display(), log:, poll_ms: 5000)
  assert send_lease(owner.db, lease, "worker", request, 1001)? == .Delivered
  let lease_view = next_advance(owner, 1002)?
  committed(owner, lease_view, delegate.lease_step(lease_view, 1002)?, 1002)
  let id = f"{lease}/w4"
  let started = next_advance(owner, 1003)?
  committed(owner, started, delegate.worker_step(started, 1003)?, 1003)
  let effect = next_perform(owner, 1004)?
  # The owner dies before it starts anything.
  drive.kill(owner)
  let again = runtime.open(path, delegate.kinds())?
  let rec = next_reconcile(again, time.now())?
  let found = delegate.reconcile(rec)?
  assert found is .NotApplied(_)
  assert markers(effect.key)? == 0
  let _ = runtime.settle(again, rec, found, time.now())?
  let report = idle(again, id)?
  assert report.status == .Done and report.verdict == .Failed
  let result = outcome_map(report)?
  assert result.get("phase")? == "failed"
  assert markers(effect.key)? == 0, "a process was started after the launch reconciled as not applied"
  assert (state_of(again, lease)?).state == "free"
  runtime.close(again)
}

test d_worker_doubt_then_reconcile_keeps_one_process { |ctx|
  let dir = test.temp_dir(ctx)?
  let path = dir / "uncertain.xd"
  let owner = runtime.open(path, delegate.kinds())?
  let lease = hold(owner, "/work/tree-u", "h1")?
  let log = (dir / "w5.log").display()
  let request = delegate.WorkerRequest(v: 1, name: "w5", argv: ["/bin/sh", "-c", "sleep 60"], cwd: dir.display(), log:, poll_ms: 5000)
  assert send_lease(owner.db, lease, "worker", request, 1001)? == .Delivered
  let lease_view = next_advance(owner, 1002)?
  committed(owner, lease_view, delegate.lease_step(lease_view, 1002)?, 1002)
  let id = f"{lease}/w5"
  let started = next_advance(owner, 1003)?
  committed(owner, started, delegate.worker_step(started, 1003)?, 1003)
  let effect = next_perform(owner, 1004)?
  let first = delegate.perform(effect)?
  let applied = if let .Applied(value) = first { value.require(delegate.LaunchApplied)? } else { fail "the launch was not applied" }
  let _ = runtime.settle(owner, effect, .Doubt("the owner lost track"), time.now())?
  let rec = next_reconcile(owner, time.now() + 1000)?
  assert rec.key == effect.key
  let found = delegate.reconcile(rec)?
  let seen = if let .Applied(value) = found { value.require(delegate.LaunchApplied)? } else { fail "the reconcile did not apply" }
  assert seen.pid == applied.pid and seen.start == applied.start
  assert markers(effect.key)? == 1
  let _ = runtime.settle(owner, rec, found, time.now())?
  let report = idle(owner, id)?
  assert report.status == .Idle
  assert markers(effect.key)? == 1, "a second process was started after the doubt"
  assert runtime.cancel(owner.db, id, "done")? == .Marked
  let stopped = idle(owner, id)?
  assert stopped.verdict == .Cancelled and outcome_map(stopped)?.get("stopped")? == true
  assert gone(applied.pid)?
  runtime.close(owner)
}

test d_worker_stop_that_never_ran_keeps_the_process_and_reports_it { |ctx|
  let dir = test.temp_dir(ctx)?
  let path = dir / "stopped.xd"
  let owner = runtime.open(path, delegate.kinds())?
  let lease = hold(owner, "/work/tree-f", "h1")?
  let log = (dir / "w6.log").display()
  let id = add_worker(owner, lease, "w6", ["/bin/sh", "-c", "sleep 60"], dir.display(), log, 5000)?
  let state = worker_state(owner, id)?
  let pid = if let found = state.pid { found } else { fail "the worker has no pid" }
  assert !gone(pid)?
  assert runtime.cancel(owner.db, id, "stop")? == .Marked
  let view = if let .Cancel(found) = runtime.next(owner, time.now())? { found } else { fail "expected a Cancel turn" }
  committed(owner, view, delegate.worker_cancel(view, time.now())?, time.now())
  let effect = next_perform(owner, time.now())?
  assert effect.operation == "worker.stop"
  # The owner dies before the stop is performed.
  drive.kill(owner)
  let again = runtime.open(path, delegate.kinds())?
  let rec = next_reconcile(again, time.now())?
  let found = delegate.reconcile(rec)?
  assert found is .NotApplied(_), "a stop that never ran reconciled as applied"
  let _ = runtime.settle(again, rec, found, time.now())?
  let report = idle(again, id)?
  assert report.status == .Done and report.verdict == .Cancelled
  let result = outcome_map(report)?
  assert result.get("phase")? == "stopped" and result.get("stopped")? == false and result.get("note")? != null
  assert !gone(pid)?, "the process vanished although the stop never ran"
  let _ = process.kill_group(pid, signal: "KILL")
  runtime.close(again)
}

test d_worker_identity_mismatch_never_signals { |ctx|
  let dir = test.temp_dir(ctx)?
  let log = (dir / "other.log").display()
  let plan = process.command_argv("/bin/sh", ["/bin/sh", "-c", "sleep 60"], cwd: dir, stdout: fp"{log}", stderr: fp"{log}", detach: true, new_session: true)
  let child = process.spawn(plan)?
  let pid = child.pid
  let start = [row.start_time_ms for row in process.list()? if row.pid == pid]
  assert start.len() == 1
  let other = start[0] + 1
  let stop = runtime.Effect(task: "t", number: 1, key: "k", operation: "worker.stop", payload: delegate.StopPayload(v: 1, pid:, start: other),
    attempt: 1, probe: 0, fence: 1, ticket: 1, note: null)
  let stopped = delegate.perform(stop)?
  let said = if let .Applied(value) = stopped { value.require(delegate.StopApplied)? } else { fail "the stop did not apply" }
  assert said.stopped == false and said.reused == true and said.gone == false
  assert !gone(pid)?, "a process with another start time was signalled"
  let poll = runtime.Effect(task: "t", number: 2, key: "k2", operation: "worker.poll", payload: delegate.PollPayload(v: 1, pid:, start: other, log:, exit: f"{log}.exit"),
    attempt: 1, probe: 0, fence: 1, ticket: 1, note: null)
  let seen = delegate.perform(poll)?
  let observed = if let .Applied(value) = seen { value.require(delegate.PollApplied)? } else { fail "the poll did not apply" }
  assert observed.alive == false
  # Without a recorded start time the identity is unknown: a poll is rejected and a stop signals nothing.
  let nameless = runtime.Effect(task: "t", number: 3, key: "k3", operation: "worker.poll", payload: delegate.PollPayload(v: 1, pid:, start: null,
    log:, exit: f"{log}.exit"), attempt: 1, probe: 0, fence: 1, ticket: 1, note: null)
  let answered = delegate.perform(nameless)?
  assert answered is .Rejected(_), "a poll without a recorded start was answered"
  let blind = runtime.Effect(task: "t", number: 4, key: "k4", operation: "worker.stop", payload: delegate.StopPayload(v: 1, pid:, start: null),
    attempt: 1, probe: 0, fence: 1, ticket: 1, note: null)
  let refused = delegate.perform(blind)?
  assert refused is .Rejected(_), "a stop without a recorded start was answered"
  assert !gone(pid)?, "a stop without a recorded start signalled a process"
  let _ = process.kill_group(pid, signal: "KILL")
  let _ = process.kill(pid, signal: "KILL")
}

test d_worker_zombie_counts_as_gone { |ctx|
  let dir = test.temp_dir(ctx)?
  let log = (dir / "z.log").display()
  let plan = process.command_argv("/bin/sh", ["/bin/sh", "-c", "exit 3"])
  let child = spawn plan?
  let pid = child.pid
  var start = null
  let limit = time.now() + 10000
  while start == null and time.now() < limit {
    for row in process.list()? {
      if row.pid == pid and row.status.starts_with("Z") { start = row.start_time_ms }
    }
    if start == null { time.sleep(20ms) }
  }
  assert start != null, "the child did not become a zombie"
  let poll = runtime.Effect(task: "t", number: 1, key: "k", operation: "worker.poll", payload: delegate.PollPayload(v: 1, pid:, start:, log:,
    exit: f"{log}.exit"), attempt: 1, probe: 0, fence: 1, ticket: 1, note: null)
  let seen = delegate.perform(poll)?
  let observed = if let .Applied(value) = seen { value.require(delegate.PollApplied)? } else { fail "the poll did not apply to a zombie" }
  assert observed.alive == false, "a zombie was reported alive"
  let stop = runtime.Effect(task: "t", number: 2, key: "k2", operation: "worker.stop", payload: delegate.StopPayload(v: 1, pid:, start:),
    attempt: 1, probe: 0, fence: 1, ticket: 1, note: null)
  let stopped = delegate.perform(stop)?
  let said = if let .Applied(value) = stopped { value.require(delegate.StopApplied)? } else { fail "the stop did not apply to a zombie" }
  assert said.stopped == false and said.gone == true, "a zombie was signalled or not seen as gone"
  let _ = wait child
}

test d_lease_cancel_reaches_its_workers { |ctx|
  let dir = test.temp_dir(ctx)?
  let owner = runtime.open(dir / "tree.xd", delegate.kinds())?
  let lease = hold(owner, "/work/tree-x", "h1")?
  let log = (dir / "w7.log").display()
  let id = add_worker(owner, lease, "w7", ["/bin/sh", "-c", "sleep 60"], dir.display(), log, 5000)?
  let pid = worker_state(owner, id)?.pid ?? 0
  assert !gone(pid)?
  assert runtime.cancel(owner.db, lease, "the lane is abandoned")? == .Marked
  let child = idle(owner, id)?
  assert child.status == .Done and child.verdict == .Cancelled
  assert outcome_map(child)?.get("stopped")? == true
  assert gone(pid)?, "the worker survived the cancellation of its lease"
  let report = idle(owner, lease)?
  assert report.status == .Done and report.verdict == .Cancelled
  assert row_of(owner, lease)?.verdict == .Cancelled
  runtime.close(owner)
}

test d_worker_killed_is_observed_exited { |ctx|
  let dir = test.temp_dir(ctx)?
  let owner = runtime.open(dir / "killed.xd", delegate.kinds())?
  let lease = hold(owner, "/work/tree-k", "h1")?
  let log = (dir / "w8.log").display()
  let id = add_worker(owner, lease, "w8", ["/bin/sh", "-c", "sleep 60"], dir.display(), log, 25)?
  let state = worker_state(owner, id)?
  let pid = if let found = state.pid { found } else { fail "the worker has no pid" }
  let _ = process.kill_group(pid, signal: "KILL")
  let report = until_done(owner, id)?
  assert report.status == .Done and report.verdict == .Completed
  let result = outcome_map(report)?
  assert result.get("phase")? == "exited" and result.get("exit")? == null
  assert (state_of(owner, lease)?).state == "free"
  runtime.close(owner)
}

test d_worker_cancelled_during_doubtful_launch_is_stopped { |ctx|
  let dir = test.temp_dir(ctx)?
  let path = dir / "cancel-doubt.xd"
  let owner = runtime.open(path, delegate.kinds())?
  let lease = hold(owner, "/work/tree-q", "h1")?
  let log = (dir / "w10.log").display()
  let request = delegate.WorkerRequest(v: 1, name: "w10", argv: ["/bin/sh", "-c", "sleep 60"], cwd: dir.display(), log:, poll_ms: 5000)
  assert send_lease(owner.db, lease, "worker", request, 1001)? == .Delivered
  let lease_view = next_advance(owner, 1002)?
  committed(owner, lease_view, delegate.lease_step(lease_view, 1002)?, 1002)
  let id = f"{lease}/w10"
  let started = next_advance(owner, 1003)?
  committed(owner, started, delegate.worker_step(started, 1003)?, 1003)
  let effect = next_perform(owner, 1004)?
  let first = delegate.perform(effect)?
  let applied = if let .Applied(value) = first { value.require(delegate.LaunchApplied)? } else { fail "the launch was not applied" }
  # The owner dies with the launch in doubt, and the worker is cancelled before anyone reconciles it.
  drive.kill(owner)
  let again = runtime.open(path, delegate.kinds())?
  assert runtime.cancel(again.db, id, "cancel during the doubt")? == .Marked
  let report = idle(again, id)?
  assert report.status == .Done and report.verdict == .Cancelled
  assert outcome_map(report)?.get("phase")? == "stopped" and outcome_map(report)?.get("stopped")? == true
  assert gone(applied.pid)?, "the process started before the doubt was left running"
  assert (state_of(again, lease)?).state == "free"
  runtime.close(again)
}

test d_owner_sigkill_then_new_owner_recovers_the_worker { |ctx|
  let dir = test.temp_dir(ctx)?
  let path = dir / "e2e.xd"
  let script = dir / "owner.xsh"
  script.write(r"""use xd.delegate
use xd.runtime

let store = fp"{args[0]}"
let name = args[1]
let owner = runtime.open(store, delegate.kinds())?
let _ = delegate.drive(owner, name, delegate.Options(stop_on_idle: false, store_path: store))?
runtime.close(owner)?
""")
  let setup = runtime.open(path, delegate.kinds())?
  let lease = hold(setup, "/work/tree-o", "h1")?
  runtime.close(setup)
  let xsh = ctx.xsh_bin
  let argv = [xsh.display(), script.display(), "--", path.display(), lease]
  let plan = process.command_argv(xsh, argv, cwd: fs.cwd()?, env: {XSH_MODULE_PATH: fs.cwd()?.display()})
  let owner_proc = spawn plan?
  # Wait until the owner has taken the lane and parked on its gate.
  var held: Bool = false
  let deadline = time.now() + 20000
  while !held and time.now() < deadline {
    let visit = gate.enter(path)?
    let row = runtime.inspect(visit.db, lease)?
    gate.leave(visit)
    let state = if row == null { "free" } else if row?.checkpoint == null { "free" } else {
      let text = row?.checkpoint ?? "null"
      json.decode(text)?.require(delegate.LeaseState)?.state
    }
    held = state == "held"
    if !held { time.sleep(50ms) }
  }
  assert held, "the owner process did not claim the lane"
  let log = (dir / "w9.log").display()
  let worker_id = f"{lease}/w9"
  let request = delegate.WorkerRequest(v: 1, name: "w9", argv: ["/bin/sh", "-c", "sleep 60"], cwd: dir.display(), log:, poll_ms: 5000)
  let visit = gate.enter(path)?
  assert delegate.send(visit.db, lease, delegate.LeaseCommand(v: 1, kind: "worker", body: request), time.now())? == .Delivered
  gate.leave(visit)
  # Wait until the worker record reports a running process, then kill the owner with SIGKILL.
  var seen_pid = null
  var seen_start = null
  let limit = time.now() + 20000
  while seen_pid == null and time.now() < limit {
    let look = gate.enter(path)?
    let row = runtime.inspect(look.db, worker_id)?
    gate.leave(look)
    if row != null {
      if let text = row?.checkpoint {
        let state = json.decode(text)?.require(delegate.WorkerState)?
        if state.phase == "running" and state.pid != null {
          seen_pid = state.pid
          seen_start = state.start
        }
      }
    }
    if seen_pid == null { time.sleep(50ms) }
  }
  assert seen_pid != null, "the owner did not start the worker"
  let pid = seen_pid
  # The recorded process is the worker: it runs with the recorded start time.
  var live_start = null
  for row in process.list()? {
    if row.pid == pid { live_start = row.start_time_ms }
  }
  assert live_start == (seen_start ?? 0), "the recorded worker is not the running process"
  process.kill(owner_proc.pid, "KILL")
  let ended = wait owner_proc?
  assert ended.signaled(), f"the owner was not killed by the signal: exit {ended.shell_code()?}"
  assert !gone(pid)?, "the worker died with its owner"
  let again = runtime.open(path, delegate.kinds())?
  let report = idle(again, worker_id)?
  assert report.status == .Idle
  let state = worker_state(again, worker_id)?
  assert state.phase == "running" and state.pid == pid
  assert runtime.cancel(again.db, worker_id, "stop after recovery")? == .Marked
  let stopped = idle(again, worker_id)?
  assert stopped.status == .Done and stopped.verdict == .Cancelled and outcome_map(stopped)?.get("stopped")? == true
  assert gone(pid)?, "the recovered worker was not stopped"
  let lease_state = state_of(again, lease)?
  assert lease_state.state == "free", "the lease stayed held after the worker stopped"
  runtime.close(again)
}

test d_worker_cancel_before_launch_runs { |ctx|
  let dir = test.temp_dir(ctx)?
  let path = dir / "cancel-early.xd"
  let owner = runtime.open(path, delegate.kinds())?
  let lease = hold(owner, "/work/tree-e", "h1")?
  let log = (dir / "w12.log").display()
  let request = delegate.WorkerRequest(v: 1, name: "w12", argv: ["/bin/sh", "-c", "sleep 60"], cwd: dir.display(), log:, poll_ms: 5000)
  assert send_lease(owner.db, lease, "worker", request, 1001)? == .Delivered
  let lease_view = next_advance(owner, 1002)?
  committed(owner, lease_view, delegate.lease_step(lease_view, 1002)?, 1002)
  let id = f"{lease}/w12"
  let started = next_advance(owner, 1003)?
  committed(owner, started, delegate.worker_step(started, 1003)?, 1003)
  # The worker is cancelled while its launch effect is recorded but has not begun.
  assert runtime.cancel(owner.db, id, "never mind")? == .Marked
  let report = idle(owner, id)?
  assert report.status == .Done and report.verdict == .Cancelled
  let result = outcome_map(report)?
  assert result.get("phase")? == "cancelled" and result.get("note")? == "the launch did not apply; nothing was started"
  assert (state_of(owner, lease)?).state == "free"
  runtime.close(owner)
}

test d_worker_cancel_after_refused_launch_reports_why { |ctx|
  let dir = test.temp_dir(ctx)?
  let path = dir / "cancel-refused.xd"
  let owner = runtime.open(path, delegate.kinds())?
  let lease = hold(owner, "/work/tree-f", "h1")?
  let log = (dir / "w13.log").display()
  let request = delegate.WorkerRequest(v: 1, name: "w13", argv: ["/bin/sh", "-c", "sleep 60"], cwd: dir.display(), log:, poll_ms: 5000)
  assert send_lease(owner.db, lease, "worker", request, 1001)? == .Delivered
  let lease_view = next_advance(owner, 1002)?
  committed(owner, lease_view, delegate.lease_step(lease_view, 1002)?, 1002)
  let id = f"{lease}/w13"
  let started = next_advance(owner, 1003)?
  committed(owner, started, delegate.worker_step(started, 1003)?, 1003)
  let effect = next_perform(owner, 1004)?
  # A launch that could not run is settled not applied; cancelled before the worker consumes it.
  let _ = runtime.settle(owner, effect, .NotApplied("this host lists no processes"), 1005)?
  assert runtime.cancel(owner.db, id, "cancel after the refusal")? == .Marked
  let report = idle(owner, id)?
  assert report.status == .Done and report.verdict == .Cancelled
  let result = outcome_map(report)?
  assert result.get("phase")? == "cancelled" and result.get("note")? == "gave up after 1 attempts: this host lists no processes"
  assert markers(effect.key)? == 0
  runtime.close(owner)
}

test d_witness_two_lanes_takeover_and_cancel { |ctx|
  let dir = test.temp_dir(ctx)?
  let owner = runtime.open(dir / "witness.xd", delegate.kinds())?
  let lane_a = hold(owner, "/work/witness-a", "parent-1")?
  let lane_b = hold(owner, "/work/witness-b", "parent-1")?
  let id_a = add_worker(owner, lane_a, "w1", ["/bin/sh", "-c", "sleep 60"], dir.display(), (dir / "a1.log").display(), 5000)?
  let id_b = add_worker(owner, lane_b, "w1", ["/bin/sh", "-c", "sleep 60"], dir.display(), (dir / "b1.log").display(), 5000)?
  let pid_a = worker_state(owner, id_a)?.pid ?? 0
  let pid_b = worker_state(owner, id_b)?.pid ?? 0
  assert !gone(pid_a)? and !gone(pid_b)?
  # The parent session dies; a new parent session takes over lane A and abandons lane B.
  assert send_lease(owner.db, lane_a, "takeover", takeover_of("parent-2", 1), 2000)? == .Delivered
  let _ = idle(owner, lane_a)?
  let taken = state_of(owner, lane_a)?
  assert taken.state == "held" and taken.holder == "parent-2" and taken.epoch == 2
  # The old worker is stopped by identity and a fresh worker is admitted under the new holder at epoch 2.
  assert runtime.cancel(owner.db, id_a, "ownership moved to parent-2")? == .Marked
  let first = idle(owner, id_a)?
  assert first.status == .Done and first.verdict == .Cancelled and outcome_map(first)?.get("stopped")? == true
  assert gone(pid_a)?, "the old worker survived the takeover of its lane"
  let still = state_of(owner, lane_a)?
  assert still.state == "held" and still.holder == "parent-2" and still.epoch == 2, "the old worker's end released the new holder's lane"
  let id_a2 = add_worker(owner, lane_a, "w2", ["/bin/sh", "-c", "sleep 60"], dir.display(), (dir / "a2.log").display(), 5000)?
  let pid_a2 = worker_state(owner, id_a2)?.pid ?? 0
  assert !gone(pid_a2)? and pid_a2 != pid_a
  # Lane B is abandoned: its worker stops and the lane ends cancelled.
  assert runtime.cancel(owner.db, lane_b, "abandoned on handoff")? == .Marked
  let other = idle(owner, id_b)?
  assert other.status == .Done and other.verdict == .Cancelled and outcome_map(other)?.get("stopped")? == true
  assert gone(pid_b)?, "the worker of the abandoned lane survived"
  let ended = idle(owner, lane_b)?
  assert ended.status == .Done and ended.verdict == .Cancelled and row_of(owner, lane_b)?.verdict == .Cancelled
  # The new holder stops its worker and releases lane A at its own epoch.
  assert runtime.cancel(owner.db, id_a2, "session settled")? == .Marked
  let last = idle(owner, id_a2)?
  assert last.status == .Done and outcome_map(last)?.get("stopped")? == true and gone(pid_a2)?
  let held = state_of(owner, lane_a)?
  assert held.state == "free", "the lane was not released when the worker ended at its holder and epoch"
  runtime.close(owner)
}
