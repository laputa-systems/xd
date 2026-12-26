##! What must hold in every committed state of a store, checked with queries that share no code with the runtime.

use sqlite

type Law = {name: Str, sql: Str}

const LAWS = [
  Law(name: "a task counts its live children", sql: "SELECT id FROM task AS t WHERE live <> (SELECT count(*) FROM task WHERE owner = t.id AND phase <> 'done')"),
  Law(name: "the store counts its live tasks", sql: "SELECT live FROM store WHERE live <> (SELECT count(*) FROM task WHERE phase <> 'done')"),
  Law(name: "no live task has an ended owner", sql: "SELECT c.id FROM task AS c JOIN task AS o ON o.id = c.owner WHERE c.phase <> 'done' AND o.phase = 'done'"),
  Law(name: "an identity is its owner's and its name", sql: "SELECT id FROM task WHERE id <> CASE WHEN owner IS NULL THEN name ELSE owner || '/' || name END"),
  Law(name: "cancelling reaches every live descendant", sql: "SELECT low.id FROM task AS high JOIN task AS low ON low.id > high.id || '/' AND low.id < high.id || '0' WHERE high.phase <> 'done' AND (high.cancelled = 1 OR high.verdict <> 'completed') AND low.phase <> 'done' AND low.cancelled = 0"),
  Law(name: "a cancelled task waits for nothing but its children", sql: "SELECT id FROM task WHERE cancelled = 1 AND phase IN ('sleeping', 'joining')"),
  Law(name: "a cancelled task runs only after its children", sql: "SELECT id FROM task WHERE cancelled = 1 AND phase = 'ready' AND live > 0"),
  Law(name: "a closing task has live children and a reason", sql: "SELECT id FROM task WHERE phase = 'closing' AND (live = 0 OR verdict IS NULL AND cancelled = 0)"),
  Law(name: "a join on all still waits for one", sql: "SELECT id FROM task AS t WHERE phase = 'joining' AND parked ->> 'gather' <> 'any' AND NOT EXISTS (SELECT 1 FROM json_each(t.parked, '$.children') AS j JOIN task AS c ON c.id = t.id || '/' || j.value WHERE c.phase <> 'done')"),
  Law(name: "a join on any has seen none end", sql: "SELECT id FROM task AS t WHERE phase = 'joining' AND parked ->> 'gather' = 'any' AND EXISTS (SELECT 1 FROM json_each(t.parked, '$.children') AS j JOIN task AS c ON c.id = t.id || '/' || j.value WHERE c.phase = 'done')"),
  Law(name: "no sleeper holds a value for a key it waits on", sql: "SELECT id FROM task AS t WHERE phase = 'sleeping' AND EXISTS (SELECT 1 FROM json_each(t.parked, '$.signals') AS j JOIN signal AS s ON s.task = t.id AND s.key = j.value)"),
  Law(name: "a sleeper has something to wake it", sql: "SELECT id FROM task WHERE phase = 'sleeping' AND due IS NULL AND json_array_length(parked, '$.signals') = 0"),
  Law(name: "an ended task keeps only its receipt", sql: "SELECT id FROM task WHERE phase = 'done' AND (checkpoint IS NOT NULL OR parked IS NOT NULL OR wake IS NOT NULL OR EXISTS (SELECT 1 FROM signal WHERE task = task.id))"),
  Law(name: "a performing task has one open effect", sql: "SELECT id FROM task WHERE phase = 'performing' AND NOT EXISTS (SELECT 1 FROM effect AS e WHERE e.task = task.id AND e.number = task.effects AND e.state IN ('pending', 'started', 'doubt', 'unknown'))"),
  Law(name: "no other effect is open", sql: "SELECT e.task FROM effect AS e JOIN task AS t ON t.id = e.task WHERE e.state IN ('pending', 'started', 'doubt', 'unknown') AND (t.phase <> 'performing' OR e.number <> t.effects)"),
  Law(name: "an open effect is due unless it runs or needs a decision", sql: "SELECT e.task FROM effect AS e JOIN task AS t ON t.id = e.task AND e.number = t.effects WHERE t.phase = 'performing' AND (t.due IS NULL) <> (e.state = 'unknown' OR e.ticket > 0)"),
  Law(name: "an open effect has a ticket while it runs", sql: "SELECT task FROM effect WHERE state = 'started' AND ticket = 0 OR state IN ('pending', 'unknown') AND ticket > 0"),
  Law(name: "a cancellation leaves no revoked effect to start or decide", sql: "SELECT e.task FROM effect AS e JOIN task AS t ON t.id = e.task WHERE t.cancelled = 1 AND e.cleanup = 0 AND e.state IN ('pending', 'unknown') AND t.phase = 'performing'"),
  Law(name: "effects are numbered without gaps", sql: "SELECT id FROM task AS t WHERE effects <> (SELECT count(*) FROM effect WHERE task = t.id)"),
  Law(name: "attempts stay within their bound", sql: "SELECT task FROM effect WHERE attempt > attempts"),
  Law(name: "a retained inbox is bounded", sql: "SELECT task FROM signal WHERE state = 'retained' GROUP BY task HAVING count(*) > 256"),
  Law(name: "restarts stay within their bound", sql: "SELECT id FROM task WHERE restarts > 5"),
  Law(name: "a join lists children", sql: "SELECT id FROM task WHERE phase = 'joining' AND json_array_length(parked, '$.children') = 0"),
  Law(name: "a join names its own children", sql: "SELECT id FROM task AS t WHERE phase = 'joining' AND EXISTS (SELECT 1 FROM json_each(t.parked, '$.children') AS j WHERE NOT EXISTS (SELECT 1 FROM task AS c WHERE c.id = t.id || '/' || j.value AND c.owner = t.id))"),
  Law(name: "every reference resolves", sql: "SELECT 'broken' FROM pragma_foreign_key_check"),
]

## The names of the laws that the committed state breaks.
export proc broken(db: SqliteDb) -> Result[List[Str], Error] {
  var found = [law.name for law in LAWS if !db.query(law.sql)?.rows.is_empty()]
  Ok(found)
}

## Fail and name the broken laws.
export proc hold(db: SqliteDb) -> Result[Unit, Error] {
  let found = broken(db)?
  assert found.is_empty(), found.join("; ")
}
