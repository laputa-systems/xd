##! Seeded and exhaustive event sequences, compared with the reference after every event.

use fixtures.drive
use fixtures.explore
use fixtures.lab
use fixtures.reference
use fs
use json
use xd.model
use xd.runtime

const TASKS = ["a", "b", "a/x", "a/y", "b/x", "a/x/x", "b/x/y"]
const KEYS = ["k", "l"]
const ALPHABET = 11

pure advance(seed: Int) -> Int { (seed * 1103515245 + 12345) % 2147483648 }

pure pick(seed: Int, count: Int) -> Int { seed / 65536 % count }


pure some_try(seed: Int, state: Int, now: Int) -> reference.Try {
  let detail = advance(seed)
  let more = advance(detail)
  match pick(seed, 14) {
    0 => .Go(state)
    1 => .Grow(state, ["x"])
    2 => .Grow(state, ["x", "y"])
    3 => .Nap(state, now + pick(detail, 20))
    4 => .Listen(state, [KEYS[pick(detail, 2)]], null)
    5 => .Listen(state, KEYS, now + pick(detail, 20))
    6 => .Meet(state, ["x"], [model.AllOf, model.FailFast][pick(detail, 2)])
    7 => .Meet(state, ["x", "y"], [model.AllOf, model.AnyOf, model.FailFast][pick(detail, 3)])
    8 => .Act(state, [model.Once, model.Keyed, model.Repeatable][pick(detail, 3)], 1 + pick(more, 3))
    9 => .Act(state, [model.Once, model.Keyed, model.Repeatable][pick(detail, 3)], 1 + pick(more, 3))
    10 => .End(.Completed)
    11 => .End(.Failed)
    12 => .End(.Completed)
    else => .Go(state)
  }
}

pure some_finding(seed: Int) -> model.Finding {
  match pick(seed, 5) {
    0 => .Applied(1)
    1 => .Rejected("no")
    2 => .NotApplied("down")
    3 => .Doubt("lost")
    else => .Applied(2)
  }
}

# One random history. With a file, some events end the owner, cleanly or by dropping it.
proc wander(first: Int, events: Int, file: Path?) -> Result[Int] {
  var owner = if file == null { runtime.ephemeral(explore.KINDS)? } else { runtime.open(file, explore.KINDS)? }
  var world = reference.empty()
  var seed = first
  var now = 0
  var crashes = 0
  for index in range(events) {
    seed = advance(seed)
    let detail = advance(seed)
    let task = TASKS[pick(detail, TASKS.len())]
    let label = f"event {index} of seed {first}"
    match pick(seed, 20) {
      0 => {
        let _ = runtime.submit(owner.db, model.Child(name: "a", kind: "k", version: 1, input: null), now)?
        world = reference.submit(world, "a")
      }
      1 => {
        let _ = runtime.submit(owner.db, model.Child(name: "b", kind: "k", version: 1, input: null), now)?
        world = reference.submit(world, "b")
      }
      2 | 3 | 4 => {
        let key = KEYS[pick(advance(detail), 2)]
        let told = reference.tell(world, task, key, now)
        let answer = f"{runtime.signal(owner.db, task, key, null, now)?}"
        assert answer == told.answer, f"{label}: signal {task} {key} answered {answer}, not {told.answer}"
        world = told.world
      }
      5 => {
        let _ = runtime.cancel(owner.db, task, "test")?
        world = reference.cancel(world, task)
      }
      6 | 7 => { now += pick(detail, 30) }
      8 => {
        if file != null {
          if pick(detail, 2) == 0 or crashes >= 4 {
            runtime.close(owner)
          } else {
            crashes += 1
            owner.db.close()
            let lock = owner.lock
            if lock != null { fs.unlock(lock) }
          }
          owner = runtime.open(file, explore.KINDS)?
          world = reference.reopened(world)
        }
      }
      9 => {
        for effect in runtime.unresolved(owner.db)? {
          runtime.resolve(owner.db, effect.task, effect.number, .Applied(3), now)
          world = reference.found(world, effect.task, .Applied(3), now)
        }
      }
      else => { world = explore.turn(owner, world, some_try(detail, index + 1, now), some_finding(advance(detail)), now)? }
    }
    explore.agree(owner.db, world, label)
  }
  runtime.close(owner)
  Ok(world.nodes.len())
}

test explore_random_in_memory {
  let sizes = range(24) |> par-map(jobs: 6) { |n| wander(1000 + n * 7919, 150, null)? }
  assert (sizes |> sum()) > 60
}

test explore_random_with_restarts { |ctx|
  let dir = test.temp_dir(ctx)?
  let sizes = range(6) |> par-map(jobs: 6) { |n| wander(5 + n * 104729, 120, fp"{dir}/{n}.xd")? }
  assert (sizes |> sum()) > 10
}


# Apply event `code` to the store and return the reference's answer.
proc happen(owner: runtime.Owner, world: reference.World, code: Int, state: Int) -> Result[reference.World] {
  match code {
    0 => {
      let _ = runtime.cancel(owner.db, "a", "test")?
      Ok(reference.cancel(world, "a"))
    }
    1 => {
      let _ = runtime.cancel(owner.db, "a/x", "test")?
      Ok(reference.cancel(world, "a/x"))
    }
    2 => {
      let _ = runtime.signal(owner.db, "a/x", "k", null, 0)?
      Ok(reference.tell(world, "a/x", "k", 0).world)
    }
    3 => explore.turn(owner, world, .Grow(state, ["x", "y"]), .Applied(1), 0)
    4 => explore.turn(owner, world, .Meet(state, ["x", "y"], .FailFast), .Applied(1), 0)
    5 => explore.turn(owner, world, .Meet(state, ["x", "y"], .AnyOf), .Rejected("no"), 0)
    6 => explore.turn(owner, world, .End(.Completed), .Applied(1), 0)
    7 => explore.turn(owner, world, .End(.Failed), .NotApplied("down"), 0)
    8 => explore.turn(owner, world, .Act(state, .Once, 1), .Doubt("lost"), 0)
    9 => explore.turn(owner, world, .Listen(state, ["k"], null), .Applied(1), 0)
    else => explore.turn(owner, world, .Go(state), .Applied(1), 0)
  }
}

proc replayed(events: List[Int]) -> Result[reference.World] {
  let owner = runtime.ephemeral(explore.KINDS)?
  defer owner.db.close()
  let _ = runtime.submit(owner.db, model.Child(name: "a", kind: "k", version: 1, input: null), 0)?
  var world = reference.submit(reference.empty(), "a")
  var at = 0
  for code in events {
    at += 1
    world = happen(owner, world, code, at)?
  }
  explore.agree(owner.db, world, f"events {json.encode(events)?}")
  Ok(world)
}

# Every sequence of the small alphabet, extended only from states not seen before.
test explore_every_small_state {
  var known: Set[Str] = set.empty()
  var edge: List[List[Int]] = [[]]
  var checked = 0
  for depth in range((e"XD_DEPTH" ?? "5") as Int) {
    let trials = [[@events, code] for events in edge for code in range(ALPHABET)]
    let worlds = trials |> par-map(jobs: 8) { |events| replayed(events)? }
    checked += trials.len()
    edge = []
    for i in range(trials.len()) {
      let text = explore.expected(worlds[i]).join("\n")
      if text not in known {
        known = known.add(text)
        edge += [trials[i]]
      }
    }
  }
  assert known.len() > 200, f"only {known.len()} states from {checked} sequences"
}

# One random history in which effects overlap and visitors come between a turn and its answer. With a file, some
# events end the owner while it holds turns, and some of those go on from a backup.
proc juggle(first: Int, events: Int, file: Path?) -> Result[Int] {
  var owner = if file == null { runtime.ephemeral(explore.KINDS)? } else { runtime.open(file, explore.KINDS)? }
  var place = file ?? p""
  var stops = 0
  var world = reference.empty()
  var held: List[runtime.Effect] = []
  var overtaken = 0
  var seed = first
  var now = 0
  for index in range(events) {
    seed = advance(seed)
    let detail = advance(seed)
    let more = advance(detail)
    let task = TASKS[pick(detail, TASKS.len())]
    let key = KEYS[pick(more, 2)]
    let label = f"event {index} of seed {first}"
    match pick(seed, 16) {
      0 | 1 => {
        let root = ["a", "b"][pick(detail, 2)]
        let _ = runtime.submit(owner.db, model.Child(name: root, kind: "k", version: 1, input: null), now)?
        world = reference.submit(world, root)
      }
      2 => {
        let _ = runtime.signal(owner.db, task, key, null, now)?
        world = reference.tell(world, task, key, now).world
      }
      3 => {
        let _ = runtime.cancel(owner.db, task, "test")?
        world = reference.cancel(world, task)
      }
      4 => { now += pick(detail, 30) }
      5 => {
        for effect in runtime.unresolved(owner.db)? {
          runtime.resolve(owner.db, effect.task, effect.number, .Applied(3), now)
          world = reference.found(world, effect.task, .Applied(3), now)
        }
      }
      6 | 7 | 8 => {
        if !held.is_empty() {
          let at = pick(detail, held.len())
          let effect = held[at]
          let finding = some_finding(more)
          held = [held[i] for i in range(held.len()) if i != at]
          let _ = runtime.settle(owner, effect, finding, now)?
          world = reference.found(world, effect.task, finding, now)
          assert lab.refusal(try { runtime.settle(owner, effect, .Applied(9), now)? }) == "stale", f"{label}: {effect.key} was answered twice"
        }
      }
      9 => {
        if file != null and stops < 4 {
          stops += 1
          if pick(detail, 3) == 0 {
            let copy = fp"{file}.{index}"
            runtime.backup(owner.db, copy)
            drive.kill(owner)
            place = copy
            owner = runtime.open(place, explore.KINDS)?
            world = reference.restored(world)
          } else {
            drive.kill(owner)
            owner = runtime.open(place, explore.KINDS)?
            world = reference.reopened(world)
          }
          for effect in held {
            assert lab.refusal(try { runtime.settle(owner, effect, .Applied(9), now)? }) == "stale", f"{label}: a dead owner's turn was settled"
          }
          held = []
        }
      }
      else => {
        world = reference.tick(world, now)
        let turn = runtime.next(owner, now)?
        let {id, name} = explore.turn_name(turn)
        let possible = reference.runnable(world, now)
        assert (possible.get(id) ?? "idle") == name, f"{label}: {name} {id}, but the reference can run {json.encode(possible)?}"
        match turn {
          runtime.Idle(due) => { assert possible.is_empty() and due == reference.deadline(world), label }
          runtime.Perform(effect) | .Reconcile(effect) => {
            world = reference.begun(world, id, now)
            held += [effect]
          }
          runtime.Advance(view) | .Cancel(view) => {
            let before = world.nodes[id]
            if pick(more, 4) == 0 {
              let _ = runtime.cancel(owner.db, task, "test")?
              world = reference.cancel(world, task)
            }
            let wanted = some_try(detail, index + 1, now)
            let answer = try { runtime.commit(owner, view, explore.real(wanted), now)? }
            if world.nodes[id] == before {
              assert lab.refusal(answer) == "ok", f"{label}: the step was refused"
              world = reference.step(world, id, wanted, now)
            } else {
              assert lab.refusal(answer) == "stale", f"{label}: a step on an old view was accepted"
              overtaken += 1
            }
          }
        }
      }
    }
    explore.agree(owner.db, world, label)
  }
  runtime.close(owner)
  Ok(overtaken)
}

test explore_random_with_overlap {
  let overtaken = range(40) |> par-map(jobs: 6) { |n| juggle(77 + n * 15485863, 150, null)? }
  assert (overtaken |> sum()) > 5, "no visitor came between a turn and its answer"
}

test explore_random_with_lost_turns { |ctx|
  let dir = test.temp_dir(ctx)?
  let _ = range(12) |> par-map(jobs: 6) { |n| juggle(3 + n * 32452843, 120, fp"{dir}/{n}.xd")? }
}
