##! Intent, attempts, doubt, reconciliation and cancellation of external effects.

use fixtures.drive
use fixtures.invariants
use fixtures.lab
use xd.model
use xd.runtime

# Task `a` has asked for an effect with this policy.
proc asked(policy: model.Policy) -> Result[runtime.Owner, Error] {
  let owner = lab.one()?
  let _ = lab.go(owner, .Perform(1, {...drive.request("op", {x: 1}, policy), attempts: 3}), 0)?
  Ok(owner)
}

proc state(owner: runtime.Owner) -> Result[runtime.EffectState, Error] { Ok(runtime.effects(owner.db, "a")?[0].state) }

proc settle(owner: runtime.Owner, effect: runtime.Effect, finding: model.Finding, now: Int) -> Result[Int, Error] {
  let seq = runtime.settle(owner, effect, finding, now)?
  invariants.hold(owner.db)
  Ok(seq)
}

test f_the_intent_is_stored_before_the_effect { |ctx|
  let owner = asked(.Keyed)?
  assert state(owner)? == .Pending
  let effect = lab.perform(owner, 0)?
  assert state(owner)? == .Begun
  assert effect.payload == {x: 1} and effect.operation == "op" and effect.attempt == 1
  assert lab.idle(owner, 0)? == null, "an effect in flight was handed out twice"
}

test f_the_result_reaches_the_task { |ctx|
  let owner = asked(.Once)?
  let _ = settle(owner, lab.perform(owner, 0)?, .Applied([1, 2]), 0)?
  let view = lab.turn(owner, 0)?
  assert view.wake == model.Settled(.Applied([1, 2])) and view.checkpoint == 1
  let other = asked(.Once)?
  let _ = settle(other, lab.perform(other, 0)?, .Rejected("no"), 0)?
  assert lab.turn(other, 0)?.wake == model.Settled(.Rejected("no"))
}

test f_a_key_is_stable_and_unique { |ctx|
  let owner = asked(.Keyed)?
  let first = lab.perform(owner, 0)?
  let _ = settle(owner, first, .Doubt("timeout"), 0)?
  let again = lab.perform(owner, 100)?
  assert again.key == first.key and again.attempt == 2
  let _ = settle(owner, again, .Applied(1), 100)?
  let _ = lab.go(owner, .Perform(2, drive.request("op", null, .Keyed)), 100)?
  let next = lab.perform(owner, 100)?
  assert next.key != first.key
  assert lab.perform(asked(.Keyed)?, 0)?.key != first.key, "two stores share a key"
}

test f_a_late_answer_is_refused { |ctx|
  let owner = asked(.Keyed)?
  let first = lab.perform(owner, 0)?
  let _ = settle(owner, first, .NotApplied("busy"), 0)?
  assert lab.refusal(try { runtime.settle(owner, first, .Applied(1), 0)? }) == "stale"
  let second = lab.perform(owner, 100)?
  assert lab.refusal(try { runtime.settle(owner, first, .Applied(1), 100)? }) == "stale"
  let _ = settle(owner, second, .Applied(2), 100)?
  assert lab.refusal(try { runtime.settle(owner, second, .Applied(3), 100)? }) == "stale"
  assert lab.turn(owner, 100)?.wake == model.Settled(.Applied(2))
}

test f_known_failures_back_off_and_end { |ctx|
  let owner = asked(.Once)?
  let _ = settle(owner, lab.perform(owner, 0)?, .NotApplied("busy"), 0)?
  assert lab.idle(owner, 0)? == 100
  let _ = settle(owner, lab.perform(owner, 100)?, .NotApplied("busy"), 100)?
  assert lab.idle(owner, 100)? == 300
  let _ = settle(owner, lab.perform(owner, 300)?, .NotApplied("busy"), 300)?
  assert lab.turn(owner, 300)?.wake == model.Settled(.Rejected("gave up after 3 attempts: busy"))
}

test f_backoff_is_bounded { |ctx|
  assert [model.retry_delay(100, n) for n in [1, 2, 3, 10]] == [100, 200, 400, 51200]
  assert model.retry_delay(100, 100) == 3600000
  assert model.retry_delay(0, 100) == 0
  assert model.retry_delay(3600000, 1) == 3600000
}

test f_a_doubtful_once_effect_is_never_repeated_blindly { |ctx|
  let owner = asked(.Once)?
  let _ = settle(owner, lab.perform(owner, 0)?, .Doubt("connection lost"), 0)?
  let probe = lab.probe(owner, 100)?
  assert probe.note == "connection lost" and probe.attempt == 1
  let _ = settle(owner, probe, .Applied("found"), 100)?
  assert lab.turn(owner, 100)?.wake == model.Settled(.Applied("found"))
}

test f_only_certainty_repeats_a_once_effect { |ctx|
  let owner = asked(.Once)?
  let _ = settle(owner, lab.perform(owner, 0)?, .Doubt("lost"), 0)?
  let _ = settle(owner, lab.probe(owner, 100)?, .NotApplied("no record"), 100)?
  assert lab.perform(owner, 200)?.attempt == 2
}

test f_an_interrupted_attempt_is_in_doubt { |ctx|
  for policy in [model.Once, model.Keyed, model.Repeatable] {
    let path = test.temp_dir(ctx)? / "s.xd"
    let first = runtime.open(path, [lab.KIND])?
    let _ = runtime.submit(first.db, lab.task("a"), 0)?
    let _ = lab.go(first, .Perform(1, drive.request("op", null, policy)), 0)?
    let cut = lab.perform(first, 0)?
    drive.kill(first)
    let next = runtime.open(path, [lab.KIND])?
    invariants.hold(next.db)
    let effect = if policy == .Once { lab.probe(next, 0)? } else { lab.perform(next, 0)? }
    assert effect.key == cut.key and effect.fence == cut.fence + 1
    let _ = settle(next, effect, .Applied(1), 0)?
    assert lab.turn(next, 0)?.wake == model.Settled(.Applied(1))
    runtime.close(next)
    path.remove()
  }
}

test f_an_effect_that_never_started_survives_a_crash { |ctx|
  let path = test.temp_dir(ctx)? / "s.xd"
  let first = runtime.open(path, [lab.KIND])?
  let _ = runtime.submit(first.db, lab.task("a"), 0)?
  let _ = lab.go(first, .Perform(1, drive.request("op", null, .Once)), 0)?
  drive.kill(first)
  assert lab.perform(runtime.open(path, [lab.KIND])?, 0)?.attempt == 1
}

test f_the_last_attempt_is_reconciled_too { |ctx|
  let owner = lab.one()?
  let _ = lab.go(owner, .Perform(1, {...drive.request("op", null, .Keyed), attempts: 1}), 0)?
  let _ = settle(owner, lab.perform(owner, 0)?, .Doubt("lost"), 0)?
  let _ = settle(owner, lab.probe(owner, 100)?, .NotApplied("no"), 100)?
  assert lab.turn(owner, 100)?.wake == model.Settled(.Rejected("gave up after 1 attempts: no"))
}

proc lost(policy: model.Policy) -> Result[runtime.Owner, Error] {
  let owner = asked(policy)?
  let _ = settle(owner, lab.perform(owner, 0)?, .Doubt("lost"), 0)?
  let _ = settle(owner, lab.probe(owner, 100)?, .Doubt("cannot tell"), 100)?
  Ok(owner)
}

test f_an_unknown_outcome_waits_for_a_decision { |ctx|
  let owner = lost(.Once)?
  assert lab.idle(owner, 999999999)? == null, "an unknown outcome was decided by time"
  let open = runtime.unresolved(owner.db)?
  assert open.len() == 1 and open[0].task == "a" and open[0].note == "cannot tell"
  assert lab.refusal(try { runtime.resolve(owner.db, "a", 1, .Doubt("me neither"), 0)? }) == "invalid"
  assert lab.refusal(try { runtime.resolve(owner.db, "a", 2, .Applied(1), 0)? }) == "stale"
  runtime.resolve(owner.db, "a", 1, .Applied("seen"), 0)
  assert lab.refusal(try { runtime.resolve(owner.db, "a", 1, .Applied("seen"), 0)? }) == "stale"
  assert lab.turn(owner, 0)?.wake == model.Settled(.Applied("seen"))
}

test f_a_decision_can_reject_or_allow_another_attempt { |ctx|
  let owner = lost(.Once)?
  runtime.resolve(owner.db, "a", 1, .Rejected("voided"), 0)
  assert lab.turn(owner, 0)?.wake == model.Settled(.Rejected("voided"))
  let other = lost(.Once)?
  runtime.resolve(other.db, "a", 1, .NotApplied("checked by hand"), 0)
  invariants.hold(other.db)
  assert lab.perform(other, 0)?.attempt == 2
}

test f_reconciliation_that_never_answers_is_bounded { |ctx|
  let path = test.temp_dir(ctx)? / "s.xd"
  let first = runtime.open(path, [lab.KIND])?
  let _ = runtime.submit(first.db, lab.task("a"), 0)?
  let _ = lab.go(first, .Perform(1, drive.request("op", null, .Once)), 0)?
  let _ = lab.perform(first, 0)?
  drive.kill(first)
  for n in range(runtime.PROBES) {
    let owner = runtime.open(path, [lab.KIND])?
    assert lab.probe(owner, 1000000 * (n + 1))?.probe == n + 1
    drive.kill(owner)
  }
  let last = runtime.open(path, [lab.KIND])?
  assert lab.idle(last, 100000000)? == null
  assert runtime.unresolved(last.db)?.len() == 1
}

test f_cancellation_revokes_an_effect_that_has_not_started { |ctx|
  let owner = asked(.Once)?
  let _ = runtime.cancel(owner.db, "a", "stop")?
  invariants.hold(owner.db)
  assert lab.stopping(owner, 0)?.wake == .Dropped
}

test f_cancellation_waits_for_an_effect_in_flight { |ctx|
  let owner = asked(.Once)?
  let effect = lab.perform(owner, 0)?
  let _ = runtime.cancel(owner.db, "a", "stop")?
  assert lab.idle(owner, 0)? == null, "the task stopped with an effect in flight"
  let _ = settle(owner, effect, .Applied(7), 0)?
  assert lab.stopping(owner, 0)?.wake == model.Settled(.Applied(7))
}

test f_a_cancelled_doubt_is_reconciled_and_not_repeated { |ctx|
  for answer in [model.Applied(1), model.NotApplied("no"), model.Doubt("still unknown")] {
    let owner = asked(.Keyed)?
    let _ = settle(owner, lab.perform(owner, 0)?, .Doubt("lost"), 0)?
    let _ = runtime.cancel(owner.db, "a", "stop")?
    let _ = settle(owner, lab.probe(owner, 0)?, answer, 0)?
    let expected = if answer is .NotApplied(_) { model.Dropped } else { .Settled(answer) }
    assert lab.stopping(owner, 0)?.wake == expected
    assert runtime.unresolved(owner.db)?.is_empty()
  }
}

test f_cancelling_reopens_an_unknown_outcome { |ctx|
  let owner = lost(.Once)?
  let _ = runtime.cancel(owner.db, "a", "stop")?
  let _ = settle(owner, lab.probe(owner, 200)?, .Doubt("still unknown"), 200)?
  assert state(owner)? == .Uncertain
  assert lab.stopping(owner, 200)?.wake == model.Settled(.Doubt("still unknown"))
}

test f_a_cancelled_task_can_compensate { |ctx|
  let owner = asked(.Once)?
  let effect = lab.perform(owner, 0)?
  let _ = runtime.cancel(owner.db, "a", "stop")?
  let _ = settle(owner, effect, .Applied(1), 0)?
  let undo = drive.just(.Perform("undoing", drive.request("undo", null, .Keyed)))
  assert runtime.commit(owner, lab.stopping(owner, 0)?, undo, 0)? is .Committed(_)
  let _ = settle(owner, lab.perform(owner, 0)?, .NotApplied("busy"), 0)?
  let again = lab.perform(owner, 100)?
  assert again.attempt == 2 and again.operation == "undo"
  let _ = settle(owner, again, .Applied(1), 100)?
  let last = lab.stopping(owner, 100)?
  assert last.checkpoint == "undoing" and last.wake == model.Settled(.Applied(1))
}

test f_bad_requests_are_refused { |ctx|
  let good = drive.request("op", null, .Once)
  for request in [
    {...good, attempts: 0}, {...good, attempts: 101}, {...good, delay: -1}, {...good, delay: 3600001}, {...good, operation: "a b"},
    {...good, payload: lab.text(model.VALUE_BYTES)},
  ] {
    let owner = lab.one()?
    assert runtime.commit(owner, lab.turn(owner, 0)?, drive.just(.Perform(1, request)), 0)? is .Broke(_, _)
    assert runtime.effects(owner.db, "a")?.is_empty()
  }
}

test f_a_cancellation_just_before_the_start_wins { |ctx|
  let path = test.temp_dir(ctx)? / "s.xd"
  let owner = runtime.open(path, [lab.KIND])?
  let _ = runtime.submit(owner.db, lab.task("a"), 0)?
  let _ = lab.go(owner, .Perform(1, drive.request("op", null, .Once)), 0)?
  let xsh = ctx.xsh_bin
  let guest = spawn run $xsh fixtures/holder.xsh -- $path ?
  let begun = time.monotonic()?
  while !fp"{path}.inside".exists() {
    assert time.monotonic()? - begun < 20000000000, "the visitor did not start"
    time.sleep(5ms)
  }
  let turn = runtime.next(owner, 0)?
  assert (wait guest).ok
  invariants.hold(owner.db)
  assert turn is .Cancel(_), "a revoked effect was started"
}

test f_a_slow_reconciliation_can_finish { |ctx|
  let owner = asked(.Once)?
  let _ = settle(owner, lab.perform(owner, 0)?, .Doubt("lost"), 0)?
  let probe = lab.probe(owner, 100)?
  assert lab.idle(owner, 100000000)? == null, "a second reconciliation started beside the first"
  let _ = runtime.cancel(owner.db, "a", "stop")?
  invariants.hold(owner.db)
  assert lab.idle(owner, 100000000)? == null, "cancelling started a second reconciliation"
  let _ = settle(owner, probe, .Applied(1), 100000000)?
  assert lab.stopping(owner, 100000000)?.wake == model.Settled(.Applied(1))
}

test f_an_old_answer_does_not_settle_a_new_probe { |ctx|
  let owner = asked(.Once)?
  let _ = settle(owner, lab.perform(owner, 0)?, .Doubt("lost"), 0)?
  let old = lab.probe(owner, 100)?
  let _ = settle(owner, old, .Doubt("cannot tell"), 100)?
  let _ = runtime.cancel(owner.db, "a", "stop")?
  assert lab.refusal(try { runtime.settle(owner, old, .Applied(1), 200)? }) == "stale"
  let new = lab.probe(owner, 200)?
  assert new.probe == old.probe
  assert lab.refusal(try { runtime.settle(owner, old, .Applied(1), 200)? }) == "stale"
  let _ = settle(owner, new, .NotApplied("no record"), 200)?
}

test f_an_oversized_answer_leaves_the_turn_open { |ctx|
  let owner = asked(.Once)?
  let effect = lab.perform(owner, 0)?
  let large = lab.text(model.VALUE_BYTES)
  for finding in [model.Applied(large), model.Rejected(large), model.NotApplied(large), model.Doubt(large)] {
    assert lab.refusal(try { runtime.settle(owner, effect, finding, 0)? }) == "invalid"
  }
  let _ = settle(owner, effect, .Applied("stored elsewhere"), 0)?
}

test f_cancelling_after_a_crash_in_a_reconciliation_ends { |ctx|
  let path = test.temp_dir(ctx)? / "s.xd"
  let first = runtime.open(path, [lab.KIND])?
  let _ = runtime.submit(first.db, lab.task("a"), 0)?
  let _ = lab.go(first, .Perform(1, drive.request("op", null, .Once)), 0)?
  let _ = settle(first, lab.perform(first, 0)?, .Doubt("lost"), 0)?
  let _ = lab.probe(first, 100)?
  drive.kill(first)
  let next = runtime.open(path, [lab.KIND])?
  invariants.hold(next.db)
  let _ = runtime.cancel(next.db, "a", "stop")?
  let _ = settle(next, lab.probe(next, 100)?, .Applied(1), 100)?
  assert lab.stopping(next, 100)?.wake == model.Settled(.Applied(1))
}

# A store whose backup was taken while task `a` was ready, and the restored copy after the original went on.
type Split = {origin: runtime.Owner, copy: runtime.Owner}

proc split(ctx: TestContext) -> Result[Split, Error] {
  let dir = test.temp_dir(ctx)?
  let origin = runtime.open(dir / "s.xd", [lab.KIND])?
  let _ = runtime.submit(origin.db, lab.task("a"), 0)?
  runtime.backup(origin.db, dir / "b.xd")
  Ok(Split(origin:, copy: runtime.open(dir / "b.xd", [lab.KIND])?))
}

test f_a_restored_store_asks_before_it_repeats { |ctx|
  let {origin, copy} = split(ctx)?
  let request = drive.request("charge", {cents: 5}, .Once)
  let _ = lab.go(origin, .Perform(1, request), 0)?
  let done = lab.perform(origin, 0)?
  let _ = lab.go(copy, .Perform(1, request), 0)?
  let probe = lab.probe(copy, 0)?
  assert probe.key == done.key and probe.attempt == 0
  let _ = settle(copy, probe, .NotApplied("no record"), 0)?
  let own = lab.perform(copy, 0)?
  assert own.attempt == 1 and own.key == done.key
  let _ = settle(copy, own, .Applied(1), 0)?
}

test f_a_restored_store_repeats_what_may_be_repeated { |ctx|
  let {copy, ..} = split(ctx)?
  let _ = lab.go(copy, .Perform(1, drive.request("put", 1, .Keyed)), 0)?
  let _ = settle(copy, lab.perform(copy, 0)?, .Applied(1), 0)?
  let _ = lab.go(copy, .Perform(2, drive.request("put", 2, .Keyed)), 0)?
  let _ = runtime.cancel(copy.db, "a", "stop")?
  let _ = settle(copy, lab.probe(copy, 0)?, .Applied("before the restore"), 0)?
  assert lab.stopping(copy, 0)?.wake == model.Settled(.Applied("before the restore"))
}

test f_a_key_never_stands_for_two_requests { |ctx|
  let {origin, copy} = split(ctx)?
  let _ = lab.go(origin, .Perform(1, drive.request("put", 1, .Keyed)), 0)?
  let _ = lab.go(copy, .Perform(1, drive.request("put", 2, .Keyed)), 0)?
  let one = lab.perform(origin, 0)?
  let two = lab.perform(copy, 0)?
  assert one.number == two.number and one.key != two.key
  assert two.fence > one.fence + 1000, "a service cannot tell the restored owner from the lost one"
}

test f_an_effect_that_waits_in_a_backup_is_in_doubt { |ctx|
  let dir = test.temp_dir(ctx)?
  let origin = runtime.open(dir / "s.xd", [lab.KIND])?
  let _ = runtime.submit(origin.db, lab.task("a"), 0)?
  let _ = lab.go(origin, .Perform(1, drive.request("op", null, .Once)), 0)?
  runtime.backup(origin.db, dir / "b.xd")
  let copy = runtime.open(dir / "b.xd", [lab.KIND])?
  invariants.hold(copy.db)
  let _ = settle(copy, lab.probe(copy, 0)?, .Applied(1), 0)?
  runtime.close(copy)
  let again = runtime.open(dir / "b.xd", [lab.KIND])?
  assert again.generation == copy.generation + 1
  assert lab.perform(origin, 0)?.attempt == 1, "the backup changed the original"
}

test f_a_cancellation_in_an_unopened_backup_assumes_nothing { |ctx|
  let dir = test.temp_dir(ctx)?
  let origin = runtime.open(dir / "s.xd", [lab.KIND])?
  let _ = runtime.submit(origin.db, lab.task("a"), 0)?
  let _ = lab.go(origin, .Perform(1, drive.request("op", null, .Once)), 0)?
  runtime.backup(origin.db, dir / "b.xd")
  let visitor = runtime.connect(dir / "b.xd")?
  assert runtime.cancel(visitor, "a", "stop")? == .Marked
  visitor.close()
  let copy = runtime.open(dir / "b.xd", [lab.KIND])?
  invariants.hold(copy.db)
  let _ = settle(copy, lab.probe(copy, 0)?, .Applied(1), 0)?
  assert lab.stopping(copy, 0)?.wake == model.Settled(.Applied(1))
}

test f_a_given_up_note_is_bounded { |ctx|
  let owner = lab.one()?
  let _ = lab.go(owner, .Perform(1, {...drive.request("op", {x: 1}, .Once), attempts: 1}), 0)?
  let effect = lab.perform(owner, 0)?
  let long = lab.text(model.VALUE_BYTES - 2)
  assert lab.refusal(try { runtime.settle(owner, effect, .NotApplied(long), 0)? }) == "invalid"
  invariants.hold(owner.db)
  assert state(owner)? == .Begun
  let _ = settle(owner, effect, .NotApplied("no record"), 0)?
  assert lab.turn(owner, 0)?.wake == model.Settled(.Rejected("gave up after 1 attempts: no record"))
}

test f_a_decision_gives_a_last_attempt_room { |ctx|
  let owner = lab.one()?
  let _ = lab.go(owner, .Perform(1, {...drive.request("op", {x: 1}, .Once), attempts: 1}), 0)?
  let _ = settle(owner, lab.perform(owner, 0)?, .Doubt("lost"), 0)?
  let _ = settle(owner, lab.probe(owner, 100)?, .Doubt("cannot tell"), 100)?
  assert state(owner)? == .Unknown
  runtime.resolve(owner.db, "a", 1, .NotApplied("checked by hand"), 0)
  invariants.hold(owner.db)
  let again = lab.perform(owner, 0)?
  invariants.hold(owner.db)
  assert again.attempt == 2
  let _ = settle(owner, again, .Applied("done"), 0)?
}

test f_a_decision_with_a_large_note_is_refused { |ctx|
  let owner = lost(.Once)?
  let big = lab.text(model.VALUE_BYTES)
  for finding in [model.Applied(big), model.Rejected(big), model.NotApplied(big)] {
    assert lab.refusal(try { runtime.resolve(owner.db, "a", 1, finding, 0)? }) == "invalid"
  }
  invariants.hold(owner.db)
  assert runtime.unresolved(owner.db)?.len() == 1
  runtime.resolve(owner.db, "a", 1, .Rejected("voided"), 0)
  assert lab.turn(owner, 0)?.wake == model.Settled(.Rejected("voided"))
}
