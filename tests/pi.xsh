##! xd against traces recorded from Pi Durable by dev/oracle/trace.ts, one test for each scenario.

use fixtures.invariants
use fixtures.script
use json

proc replay(ctx: TestContext, name: Str) {
  let scenarios = json.read(p"conformance/pi/scenarios.json")?.require(List[script.Scenario])? |> where .name == name
  let traces = json.read(p"conformance/pi/traces.json")?.require(List[script.Trace])? |> where .name == name
  assert scenarios.len() == 1 and traces.len() == 1, f"{name} needs one scenario and one trace"
  let seen = script.play(test.temp_dir(ctx)? / "store.xd", scenarios[0], invariants.hold)?
  assert seen == traces[0], f"xd {json.encode(seen)?}\npi {json.encode(traces[0])?}"
}

# Pi 5.1 phases run until an outcome.
test pi_complete { |ctx| replay(ctx, "complete") }

# Pi 5.1 a task can fail.
test pi_fail { |ctx| replay(ctx, "fail") }

# Pi 5.1 rule 6: an unchanged checkpoint faults.
test pi_stall { |ctx| replay(ctx, "stall") }

# Pi 5.6 a sleep ends at its time with wake time.
test pi_sleep { |ctx| replay(ctx, "sleep") }

# Pi 5.6 a deadline survives reopening.
test pi_sleep_reopen { |ctx| replay(ctx, "sleep-reopen") }

# Pi 5.6 a deadline in the past wakes at once.
test pi_sleep_past { |ctx| replay(ctx, "sleep-past") }

# Pi 5.7 a value wakes the sleep on its key.
test pi_signal { |ctx| replay(ctx, "signal") }

# Pi 5.7 a value delivered before the sleep is kept.
test pi_signal_early { |ctx| replay(ctx, "signal-early") }

# Pi 5.7 one value per key, also after its use.
test pi_signal_duplicate { |ctx| replay(ctx, "signal-duplicate") }

# Pi 5.7 keys arrive in any order.
test pi_signal_order { |ctx| replay(ctx, "signal-order") }

# Pi 5.6 the first listed key that holds a value wakes.
test pi_signal_first_listed { |ctx| replay(ctx, "signal-first-listed") }

# Pi 5.6 the other keys stay open for a later sleep.
test pi_signal_rest_kept { |ctx| replay(ctx, "signal-rest-kept") }

# Pi 5.7 a key that woke a wait cannot be waited on again.
test pi_signal_reuse { |ctx| replay(ctx, "signal-reuse") }

# Pi 5.7 delivery to a missing task.
test pi_signal_unknown { |ctx| replay(ctx, "signal-unknown") }

# Pi 5.7 delivery to an ended task.
test pi_signal_closed { |ctx| replay(ctx, "signal-closed") }

# Pi 5.7 a kept value survives reopening.
test pi_signal_reopen { |ctx| replay(ctx, "signal-reopen") }

# Pi 5.6 the deadline closes the keys it waited for.
test pi_deadline { |ctx| replay(ctx, "deadline") }

# Pi 5.7 a value before the deadline wins.
test pi_deadline_lost { |ctx| replay(ctx, "deadline-lost") }

# Pi 5.7 an expired key cannot be waited on again.
test pi_deadline_reuse { |ctx| replay(ctx, "deadline-reuse") }

# Pi 5.5 all listed children end first, whatever their outcome.
test pi_join_all { |ctx| replay(ctx, "join-all") }

# Pi 5.5 any resumes at the first and names it.
test pi_join_any { |ctx| replay(ctx, "join-any") }

# Pi 5.5 a join on ended children resumes at once.
test pi_join_ended { |ctx| replay(ctx, "join-ended") }

# Pi 5.5 a failure aborts the other listed children.
test pi_join_fail_fast { |ctx| replay(ctx, "join-fail-fast") }

# Pi 5.5 a join survives reopening.
test pi_join_reopen { |ctx| replay(ctx, "join-reopen") }

# Pi 5.5 a completed owner waits for its children.
test pi_hold_completed { |ctx| replay(ctx, "hold-completed") }

# Pi 5.5 a failed owner aborts its children first.
test pi_hold_failed { |ctx| replay(ctx, "hold-failed") }

# Pi 5.5 a held outcome survives reopening.
test pi_hold_reopen { |ctx| replay(ctx, "hold-reopen") }

# Pi 5.7 a held owner takes no signal.
test pi_hold_closed { |ctx| replay(ctx, "hold-closed") }

# Pi 5.5 cancelling a held owner cancels below and keeps its outcome.
test pi_hold_cancel { |ctx| replay(ctx, "hold-cancel") }

# Pi 5.4 an abort ends a sleep through the abort handler.
test pi_cancel_sleep { |ctx| replay(ctx, "cancel-sleep") }

# Pi 5.5 an abort runs bottom-up through a tree.
test pi_cancel_tree { |ctx| replay(ctx, "cancel-tree") }

# Pi 5.5 cancelling a child leaves its owner running.
test pi_cancel_child { |ctx| replay(ctx, "cancel-child") }

# Pi 5.7 a cancelled task takes no signal.
test pi_cancel_signal { |ctx| replay(ctx, "cancel-signal") }

# Pi 5.4 cancelling an ended task changes nothing.
test pi_cancel_ended { |ctx| replay(ctx, "cancel-ended") }

# Pi 5.1 a wait on a missing task faults.
test pi_join_missing { |ctx| replay(ctx, "join-missing") }

# Pi 5.5 owners end in order from the leaf up.
test pi_nested_hold { |ctx| replay(ctx, "nested-hold") }

# Pi 5.5 a child that failed before the join aborts the others too.
test pi_join_fail_fast_ended { |ctx| replay(ctx, "join-fail-fast-ended") }
