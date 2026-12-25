##! A second implementation of the task rules, written to disagree with the runtime when either is wrong.
##!
##! It keeps every task in one map and, after each event, applies the ownership rules over the whole map
##! until nothing changes. The runtime updates single rows. They share the move types and nothing else.

use xd.model

## The current effect of a task.
export type Deed = {policy: model.Policy, attempts: Int, delay: Int, attempt: Int, probes: Int, state: Str, out: Bool, cleanup: Bool}

## One task.
export type Node = {
  id: Str, owner: Str?, phase: Str, cancelled: Bool, cause: Str?, state: Int, due: Int?, keys: List[Str],
  names: List[Str], gather: Str, verdict: Str?, deed: Deed?,
}

## Every task, and the signals of live ones as `task key` to retained, consumed or lapsed.
export type World = {nodes: Map[Node], signals: Map[Str], restored: Bool}

## An answer to a signal and the world after it.
export type Told = {answer: Str, world: World}

## A step in the reduced vocabulary that the explorers generate. `state` stands for the checkpoint.
export enum Try {
  Go(Int),
  Grow(Int, List[Str]),
  Nap(Int, Int),
  Listen(Int, List[Str], Int?),
  Meet(Int, List[Str], model.Gather),
  Act(Int, model.Policy, Int),
  End(model.Verdict),
}

pure fresh(id: Str, owner: Str?) -> Node {
  Node(id:, owner:, phase: "ready", cancelled: false, cause: "began", state: 0, due: null, keys: [], names: [], gather: "all", verdict: null, deed: null)
}

## Nothing admitted yet.
export pure empty() -> World { World(nodes: {}, signals: {}, restored: false) }

pure kids(world: World, id: Str) -> List[Node] { [node for {value: node} in world.nodes if node.owner == id] }

pure open_kids(world: World, id: Str) -> Bool { kids(world, id) |> any .phase != "done" }

pure put(world: World, node: Node) -> World {
  var nodes = world.nodes
  nodes[node.id] = node
  {...world, nodes: nodes}
}

pure awake(node: Node, cause: Str) -> Node { {...node, phase: "ready", cause: cause, due: null, keys: [], names: []} }

pure stop(world: World, node: Node) -> Node {
  let marked: Node = {...node, cancelled: true}
  let rest = if open_kids(world, node.id) { "closing" } else { "ready" }
  return marked when node.phase == "closing"
  return {...marked, phase: rest} when node.phase == "ready"
  let deed = node.deed
  if node.phase == "performing" and deed != null {
    return marked when deed.out
    if deed.state == "pending" { return {...marked, phase: rest, cause: "effect-dropped", due: null, deed: {...deed, state: "dropped"}} }
    return {...marked, due: 0, deed: {...deed, state: "doubt", probes: if deed.state == "unknown" { 0 } else { deed.probes }}}
  }
  {...awake(marked, "cancel-asked"), phase: rest}
}

pure settled(world: World) -> World {
  var now = world
  var moving = true
  while moving {
    moving = false
    for {key: id} in now.nodes {
      let node = now.nodes[id]
      continue when node.phase == "done"
      let above = node.owner
      if above != null and !node.cancelled {
        let owner = now.nodes[above]
        let doomed = owner.cancelled or (owner.verdict != null and owner.verdict != "completed")
        let siblings = [now.nodes[f"{above}/{n}"] for n in owner.names]
        let failed = owner.phase == "joining" and owner.gather == "fail-fast" and id in [s.id for s in siblings] and ![s.id for s in siblings if s.id != id and s.verdict != null and s.verdict != "completed"].is_empty()
        if doomed or failed {
          now = put(now, stop(now, node))
          moving = true
          continue
        }
      }
      if node.phase == "joining" {
        let ended = [now.nodes[f"{id}/{n}"].phase == "done" for n in node.names]
        let ready = if node.gather == "any" { ended |> any { . } } else { ended |> all { . } }
        if ready {
          now = put(now, awake(node, "children"))
          moving = true
        }
      } else if node.phase == "closing" and !open_kids(now, id) {
        if node.verdict != null {
          now = put(now, {...node, phase: "done", cause: null})
          now = {...now, signals: {[k]: v for {key: k, value: v} in now.signals if !k.starts_with(id + " ")}}
        } else {
          now = put(now, {...node, phase: "ready", cause: node.cause ?? "cancel-asked"})
        }
        moving = true
      }
    }
  }
  now
}

pure decided(world: World, node: Node, verdict: Str) -> World {
  settled(put(world, {...node, phase: "closing", verdict: verdict, cause: null, due: null, keys: [], names: []}))
}

## Admit a root.
export pure submit(world: World, id: Str) -> World {
  if id in world.nodes { world } else { put(world, fresh(id, null)) }
}

pure legal(world: World, node: Node, wanted: Try) -> Bool {
  match wanted {
    Go(state) => state != node.state
    Grow(_, names) => !node.cancelled and (names |> all { |n| f"{node.id}/{n}" not in world.nodes })
    Nap(_, _) => !node.cancelled
    Listen(_, keys, _) => !node.cancelled and (keys |> all { |k| (world.signals.get(f"{node.id} {k}") ?? "retained") == "retained" })
    Meet(_, names, _) => !node.cancelled and (names |> all { |n| f"{node.id}/{n}" in world.nodes })
    Act(_, _, _) => true
    End(_) => true
  }
}

## Commit a step of a ready task.
export pure step(world: World, id: Str, wanted: Try, now: Int) -> World {
  let node = world.nodes[id]
  return decided(world, node, "faulted") unless legal(world, node, wanted)
  match wanted {
    Go(state) => put(world, {...awake(node, "progress"), state: state})
    Grow(state, names) => {
      var grown = put(world, {...awake(node, "progress"), state: state})
      for name in names { grown = put(grown, fresh(f"{id}/{name}", id)) }
      grown
    }
    Nap(state, due) => put(world, {...node, phase: "sleeping", state: state, due: due, cause: null})
    Listen(state, keys, due) => {
      for key in keys {
        if f"{id} {key}" in world.signals {
          var signals = world.signals
          signals[f"{id} {key}"] = "consumed"
          return put({...world, signals: signals}, {...awake(node, "signal"), state: state})
        }
      }
      put(world, {...node, phase: "sleeping", state: state, due: due, keys: keys, cause: null})
    }
    Meet(state, names, gather) => {
      let text = match gather {
        model.AllOf => "all"
        model.AnyOf => "any"
        model.FailFast => "fail-fast"
      }
      settled(put(world, {...node, phase: "joining", state: state, names: names, gather: text, cause: null}))
    }
    Act(state, policy, attempts) => {
      let deed = Deed(policy:, attempts:, delay: 10, attempt: 0, probes: 0, state: if world.restored { "doubt" } else { "pending" }, out: false, cleanup: node.cancelled)
      put(world, {...node, phase: "performing", state: state, due: now, deed: deed, cause: null})
    }
    End(verdict) => {
      let text = match verdict {
        model.Completed => "completed"
        model.Failed => "failed"
        model.Cancelled => "cancelled"
        model.Faulted => "faulted"
      }
      decided(world, node, text)
    }
  }
}

## Deliver a signal. Returns the answer and the world after it.
export pure tell(world: World, id: Str, key: Str, now: Int) -> Told {
  return {answer: "not-found", world: world} when id not in world.nodes
  let node = world.nodes[id]
  if node.cancelled or node.phase == "closing" or node.phase == "done" { return {answer: "closed", world: world} }
  let slot = f"{id} {key}"
  if slot in world.signals { return {answer: if world.signals[slot] == "lapsed" { "closed" } else { "duplicate" }, world: world} }
  let awaited = node.phase == "sleeping" and key in node.keys
  let due = node.due
  if awaited and due != null and due <= now { return {answer: "closed", world: lapse(world, id)} }
  var signals = world.signals
  signals[slot] = if awaited { "consumed" } else { "retained" }
  let kept = {...world, signals: signals}
  {answer: "delivered", world: if awaited { put(kept, awake(node, "signal")) } else { kept }}
}

pure lapse(world: World, id: Str) -> World {
  let node = world.nodes[id]
  var signals = world.signals
  for key in node.keys { signals[f"{id} {key}"] = "lapsed" }
  put({...world, signals: signals}, awake(node, if node.keys.is_empty() { "time" } else { "deadline" }))
}

## Wake every sleeper whose time has come.
export pure tick(world: World, now: Int) -> World {
  var next = world
  for {key: id, value: node} in world.nodes {
    let due = node.due
    if node.phase == "sleeping" and due != null and due <= now { next = lapse(next, id) }
  }
  next
}

## Ask a task to stop.
export pure cancel(world: World, id: Str) -> World {
  return world when id not in world.nodes
  let node = world.nodes[id]
  return world when node.phase == "done" or node.cancelled
  settled(put(world, stop(world, node)))
}

## The tasks that a turn may name now, each with the kind of turn it must be.
export pure runnable(world: World, now: Int) -> Map[Str] {
  var turns: Map[Str] = {}
  for {key: id, value: node} in world.nodes {
    if node.phase == "ready" { turns[id] = if node.cancelled { "cancel" } else { "advance" } }
    let {deed, due, ..} = node
    if node.phase == "performing" and deed != null and due != null and due <= now {
      let unsure = deed.state == "doubt" and ((node.cancelled and !deed.cleanup) or deed.policy == .Once or deed.attempt >= deed.attempts)
      turns[id] = if unsure { "reconcile" } else { "perform" }
    }
  }
  turns
}

## The next deadline, or null.
export pure deadline(world: World) -> Int? {
  var first = null
  for {value: node} in world.nodes {
    let due = node.due
    if due != null and (first == null or due < first) { first = due }
  }
  first
}

pure waited(delay: Int, attempt: Int) -> Int { if attempt < 1 { 0 } else { delay * ([2 for _ in range(attempt - 1)] |> fold(1) { |acc, x| acc * x }) } }

## An effect turn was handed out.
export pure begun(world: World, id: Str, now: Int) -> World {
  let node = world.nodes[id]
  let deed = node.deed
  return world when deed == null
  if runnable(world, now)[id] == "reconcile" {
    return put(world, {...node, due: null, deed: {...deed, probes: deed.probes + 1, out: true}})
  }
  put(world, {...node, due: null, deed: {...deed, attempt: deed.attempt + 1, probes: 0, state: "started", out: true}})
}

pure answered(world: World, node: Node, deed: Deed, state: Str, cause: Str) -> World {
  let rest = if node.cancelled and open_kids(world, node.id) { "closing" } else { "ready" }
  put(world, {...node, phase: rest, cause: cause, due: null, deed: {...deed, state: state, out: false}})
}

## The handed-out effect was settled.
export pure found(world: World, id: Str, finding: model.Finding, now: Int) -> World {
  let node = world.nodes[id]
  let deed = node.deed
  return world when deed == null
  match finding {
    model.Applied(_) => answered(world, node, deed, "applied", "effect")
    model.Rejected(_) => answered(world, node, deed, "rejected", "effect")
    model.NotApplied(_) => {
      if node.cancelled and !deed.cleanup { return answered(world, node, deed, "dropped", "effect-dropped") }
      if deed.attempt >= deed.attempts { return answered(world, node, deed, "rejected", "effect") }
      put(world, {...node, due: now + waited(deed.delay, deed.attempt), deed: {...deed, state: "pending", probes: 0, out: false}})
    }
    model.Doubt(_) => {
      if deed.probes == 0 { return put(world, {...node, due: now + waited(deed.delay, deed.attempt), deed: {...deed, state: "doubt", out: false}}) }
      if node.cancelled and !deed.cleanup { return answered(world, node, deed, "uncertain", "effect") }
      put(world, {...node, due: null, deed: {...deed, state: "unknown", out: false}})
    }
  }
}

## The owner stopped, cleanly or not, and another took over.
export pure reopened(world: World) -> World {
  var next = world
  for {value: node} in world.nodes {
    let deed = node.deed
    if node.phase == "performing" and deed != null and deed.out {
      next = put(next, {...node, due: 0, deed: {...deed, state: "doubt", out: false}})
    }
  }
  next
}

## A backup was opened in place of the store it was made from.
export pure restored(world: World) -> World {
  var next: World = {...reopened(world), restored: true}
  for {value: node} in next.nodes {
    let deed = node.deed
    if deed != null and deed.state == "pending" { next = put(next, {...node, deed: {...deed, state: "doubt"}}) }
  }
  next
}
