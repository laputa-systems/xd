##! Measure one host: commits, wakes, recovery, a dormant store and disk writes. Prints one JSON object.
##!
##!   xsh dev/bench.xsh
##!
##! Latencies are in microseconds. Compare only runs of one session on one quiet host.

use fixtures.drive
use fs
use json
use process
use time
use xd.gate
use xd.model
use xd.runtime

const KIND = runtime.Kind(name: "t", oldest: 1, current: 1)
const COMMITS = 500
const WAKES = 30
const DORMANT = 10000

type Spread = {p50: Int, p95: Int, p99: Int, each_second: Int}

proc clock() -> Result[Int, Error] { time.boottime() }

pure spread(nanoseconds: List[Int]) -> Spread {
  let sorted = nanoseconds |> sort()
  let count = sorted.len()
  let total = sorted |> sum()
  Spread(
    p50: sorted[count / 2] / 1000, p95: sorted[count * 95 / 100] / 1000, p99: sorted[count * 99 / 100] / 1000,
    each_second: count * 1000000000 / total,
  )
}

# Bytes this process sent to the block layer; only Linux counts them.
proc written() -> Result[Int?, Error] {
  let source = p"/proc/self/io"
  return Ok(null) unless source.exists()
  for line in source.lines()? {
    return Ok(line.split(" ")[1] as Int) when line.starts_with("write_bytes: ")
  }
  Ok(null)
}

proc advance(owner: runtime.Owner, step: model.Step, now: Int) -> Result[Unit, Error] {
  if let .Advance(view) = runtime.next(owner, now)? {
    let _ = runtime.commit(owner, view, step, now)?
  } else { fail "expected an Advance turn" }
}

if args.len() == 3 and args[0] == "signal" {
  let begun = clock()?
  let visit = gate.enter(fp"{args[1]}")?
  let _ = runtime.signal(visit.db, "a", args[2], begun, 0)?
  gate.leave(visit)
  exit 0
}
if args.len() == 3 and args[0] == "idle" {
  let owner = runtime.open(fp"{args[1]}", [KIND])?
  let door = gate.listen(fp"{args[1]}")?
  let limit = time.now() + args[2] as Int
  while time.now() < limit {
    if let .Idle(_) = runtime.next(owner, 0)? { gate.park(door, limit, time.now()) } else { assert false, "the store is not dormant" }
  }
  gate.shut(door)
  runtime.close(owner)
  exit 0
}

p".work".mkdir()
let xsh = process.which("xsh")?
let script = process.script_path()?
let report = tempdir dir at p".work/bench" {
  let path = dir / "s.xd"
  let owner = runtime.open(path, [KIND])?
  let admissions = [drive.child(f"r{n}", "t", null) for n in range(COMMITS)]
  var spent: List[Int] = []
  for root in admissions {
    let begun = clock()?
    let _ = runtime.submit(owner.db, root, 0)?
    spent += [clock()? - begun]
  }
  let submit = spread(spent)
  for _ in range(COMMITS) { advance(owner, drive.done(null), 0) }

  # One task that only checkpoints a small value.
  let _ = runtime.submit(owner.db, drive.child("steps", "t", null), 0)?
  let _ = owner.db.query("PRAGMA wal_checkpoint(TRUNCATE)")?
  let _ = owner.db.query("PRAGMA wal_autocheckpoint = 0")?
  let io = written()?
  spent = []
  for n in range(COMMITS) {
    let begun = clock()?
    advance(owner, drive.just(.Advance({step: n, note: "a checkpoint of ordinary size"})), 0)
    spent += [clock()? - begun]
  }
  let step = spread(spent)
  let log_bytes = fs.stat(fp"{path}-wal")?.size / COMMITS
  let after = written()?
  let disk_bytes: Int? = if io == null or after == null { null } else { (after - io) / COMMITS }
  let _ = owner.db.query("PRAGMA wal_autocheckpoint = 1000")?
  for n in range(COMMITS) { advance(owner, drive.just(.Advance(n)), 0) }
  let log_peak = fs.stat(fp"{path}-wal")?.size
  advance(owner, drive.done(null), 0)

  # Another process signals a sleeping owner.
  let door = gate.listen(path)?
  let _ = runtime.submit(owner.db, drive.child("a", "t", null), 0)?
  spent = []
  for n in range(WAKES) {
    advance(owner, drive.just(.Await(n, [f"k{n}"], null)), 0)
    let visitor = spawn run $xsh $script -- signal $path "k$n" ?
    var woken = false
    while !woken {
      if let .Advance(view) = runtime.next(owner, 0)? {
        let now = clock()?
        if let .Signalled(_, sent) = view.wake {
          spent += [now - sent.require(Int)?]
        } else {
          assert false, "woke for another reason"
        }
      
        woken = true
      } else {
        gate.park(door, null, 0)
      }
    }
    assert (wait visitor).ok
  }
  let wake = spread(spent)
  advance(owner, drive.done(null), 0)
  gate.shut(door)
  runtime.close(owner)

  # A store full of sleepers. Filling it does not need to be durable.
  let big = dir / "big.xd"
  let filler = runtime.open(big, [KIND])?
  let _ = filler.db.execute("PRAGMA synchronous = OFF")?
  for n in range(DORMANT) {
    let _ = runtime.submit(filler.db, drive.child(f"r{n}", "t", null), 0)?
    advance(filler, drive.just(.Await(1, ["wake"], 4000000000000)), 0)
  }
  let _ = filler.db.query("PRAGMA wal_checkpoint(TRUNCATE)")?
  let size = fs.stat(big)?.size
  drive.kill(filler)
  let begun = clock()?
  let again = runtime.open(big, [KIND])?
  let _ = runtime.next(again, 0)?
  let recovery = (clock()? - begun) / 1000
  spent = []
  for _ in range(200) {
    let start = clock()?
    let _ = runtime.next(again, 0)?
    spent += [clock()? - start]
  }
  let idle_next = spread(spent).p50
  runtime.close(again)
  let short = (run.status $xsh $script -- idle $big 0).usage()?
  let long = (run.status $xsh $script -- idle $big 10000).usage()?
  {
    submit: submit, step: step, signal_to_wake: wake, log_bytes_each_step: log_bytes, disk_bytes_each_step: disk_bytes,
    log_bytes_peak: log_peak, dormant: DORMANT, dormant_bytes: size, dormant_recovery: recovery, dormant_next: idle_next,
    dormant_rss_bytes: long.max_rss_bytes,
    dormant_cpu_each_10s: (long.user_ns + long.system_ns - short.user_ns - short.system_ns) / 1000,
  }
}?
print (json.encode(report)?)
