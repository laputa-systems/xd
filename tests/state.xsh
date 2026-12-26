##! Admission, transitions, ownership and the store file.

use bytes
use fixtures.drive
use fixtures.invariants
use fixtures.lab
use fs
use hash
use json
use process
use sqlite
use xd.model
use xd.observe
use xd.runtime
use xd.state

proc dump(db: SqliteDb) -> Result[List[Str]] {
  Ok([row[0].require(Str)? for row in db.query("SELECT id || phase || revision || turn || coalesce(checkpoint, '') FROM task ORDER BY id")?.rows])
}

test s_admission_is_once { |ctx|
  let owner = lab.one()?
  assert runtime.submit(owner.db, lab.task("a"), 5)? == .Duplicate
  assert runtime.submit(owner.db, drive.child("a", "t", 1), 5)? == .Conflict
  assert runtime.submit(owner.db, drive.child("a", "u", null), 5)? == .Conflict
  let _ = lab.go(owner, .Finish(model.Outcome(verdict: .Completed, value: 1)), 6)?
  assert runtime.submit(owner.db, lab.task("a"), 7)? == .Duplicate, "an ended identity is not reused"
  assert runtime.list(owner.db, finished: true)?.len() == 1
  invariants.hold(owner.db)
}

test s_names_and_sizes_are_bounded { |ctx|
  let owner = lab.one()?
  let long = lab.text(65)
  for name in ["", "a/b", "..", "-a", "a b", "a\n", "é", long] {
    assert lab.refusal(try { runtime.submit(owner.db, lab.task(name), 0)? }) == "invalid", f"accepted name {name}"
    assert lab.refusal(try { runtime.signal(owner.db, "a", name, 1, 0)? }) == "invalid", f"accepted key {name}"
  }
  let big = lab.text(model.VALUE_BYTES)
  assert lab.refusal(try { runtime.submit(owner.db, drive.child("b", "t", big), 0)? }) == "invalid"
  assert lab.refusal(try { runtime.signal(owner.db, "a", "k", big, 0)? }) == "invalid"
  assert runtime.list(owner.db)?.len() == 1
  let view = lab.turn(owner, 0)?
  assert runtime.commit(owner, view, drive.just(.Advance(big)), 0)? is .Broke(_, _)
  assert lab.row(owner, "a")?.verdict == .Faulted
}

test s_a_refused_step_changes_nothing_but_its_task { |ctx|
  let owner = lab.one()?
  let view = lab.turn(owner, 0)?
  let step = model.Step(children: [lab.task("x"), lab.task("x")], move: .Advance(1))
  assert runtime.commit(owner, view, step, 0)? is .Broke(_, _)
  assert [r.id for r in runtime.list(owner.db, finished: true)?] == ["a"]
  let row = lab.row(owner, "a")?
  assert row.phase == .Done and row.verdict == .Faulted
  invariants.hold(owner.db)
}

test s_a_step_with_no_progress_faults { |ctx|
  let owner = lab.one()?
  let _ = lab.go(owner, .Advance(1), 0)?
  assert runtime.commit(owner, lab.turn(owner, 0)?, drive.just(.Advance(1)), 0)? is .Broke(_, _)
}

test s_trees_have_a_floor_and_a_width { |ctx|
  let owner = lab.one()?
  var id = "a"
  for _ in range(model.DEPTH - 1) {
    let _ = lab.go(owner, .Join(1, ["a"], .AllOf), 0, children: [lab.task("a")])?
    id = f"{id}/a"
  }
  let view = lab.turn(owner, 0)?
  assert view.id == id
  assert runtime.commit(owner, view, model.Step(children: [lab.task("a")], move: .Advance(1)), 0)? is .Broke(_, _)
  let wide = lab.one()?
  let many = [lab.task(f"c{n}") for n in range(model.CHILDREN + 1)]
  assert runtime.commit(wide, lab.turn(wide, 0)?, model.Step(children: many, move: .Advance(1)), 0)? is .Broke(_, _)
  assert runtime.list(wide.db)?.is_empty()
}

test s_a_stale_view_cannot_commit { |ctx|
  let owner = lab.one()?
  let old = lab.go(owner, .Advance(1), 0)?
  assert lab.refusal(try { runtime.commit(owner, old, drive.just(.Advance(2)), 0)? }) == "stale"
  let view = lab.turn(owner, 0)?
  assert runtime.cancel(owner.db, "a", "stop")? == .Marked
  assert lab.refusal(try { runtime.commit(owner, view, drive.just(.Advance(2)), 0)? }) == "stale"
  let stopping = lab.stopping(owner, 0)?
  assert stopping.checkpoint == 1 and stopping.cancel_reason == "stop"
}

test s_an_uncommitted_turn_comes_back_unchanged { |ctx|
  let owner = lab.one()?
  assert lab.turn(owner, 0)? == lab.turn(owner, 9)?
}

test s_ready_tasks_take_turns { |ctx|
  let owner = lab.one()?
  for name in ["b", "c"] { let _ = runtime.submit(owner.db, lab.task(name), 0)? }
  var order = [lab.go(owner, .Advance(n), 0)?.id for n in range(9)]
  assert order == ["a", "b", "c", "a", "b", "c", "a", "b", "c"]
}

test s_one_owner_at_a_time { |ctx|
  let path = test.temp_dir(ctx)? / "s.xd"
  let owner = runtime.open(path, [lab.KIND])?
  assert lab.refusal(try { runtime.open(path, [lab.KIND])? }) == "held"
  runtime.close(owner)
  runtime.close(runtime.open(path, [lab.KIND])?)
}

test s_a_replaced_owner_is_fenced { |ctx|
  let path = test.temp_dir(ctx)? / "s.xd"
  let old = runtime.open(path, [lab.KIND])?
  let _ = runtime.submit(old.db, lab.task("a"), 0)?
  let view = lab.turn(old, 0)?
  # A lock that the filesystem lost, as when the file sits on a share that dropped its clients.
  let lock = old.lock
  if lock != null { fs.unlock(lock) }
  let new = runtime.open(path, [lab.KIND])?
  assert new.generation == old.generation + 1
  let before = dump(new.db)?
  assert lab.refusal(try { runtime.commit(old, view, drive.just(.Advance(1)), 0)? }) == "fenced"
  assert dump(new.db)? == before
  let _ = lab.go(new, .Perform(1, drive.request("op", null, .Keyed)), 0)?
  assert lab.refusal(try { runtime.next(old, 0)? }) == "fenced", "a replaced owner must not start effects"
  let effect = lab.perform(new, 0)?
  assert lab.refusal(try { runtime.settle(old, effect, .Applied(1), 0)? }) == "fenced"
  old.db.close()
  assert new.db.query("SELECT clean FROM store")?.rows[0][0] == 0
}

test s_a_replaced_owner_cannot_mark_the_store_clean { |ctx|
  let path = test.temp_dir(ctx)? / "s.xd"
  let old = runtime.open(path, [lab.KIND])?
  let lock = old.lock
  if lock != null { fs.unlock(lock) }
  let new = runtime.open(path, [lab.KIND])?
  let _ = change_close(old)
  assert new.db.query("SELECT clean FROM store")?.rows[0][0] == 0
}

proc change_close(owner: runtime.Owner) { runtime.close(runtime.Owner(db: owner.db, lock: null, generation: owner.generation, identity: owner.identity)) }

test s_kind_versions_gate_who_runs_a_task { |ctx|
  let path = test.temp_dir(ctx)? / "s.xd"
  let first = runtime.open(path, [runtime.Kind(name: "t", oldest: 1, current: 1)])?
  let _ = runtime.submit(first.db, lab.task("a"), 0)?
  runtime.close(first)
  for kinds in [[], [runtime.Kind(name: "t", oldest: 2, current: 3)], [runtime.Kind(name: "u", oldest: 1, current: 1)]] {
    let owner = runtime.open(path, kinds)?
    assert lab.idle(owner, 0)? == null, "ran a task that this owner does not understand"
    assert lab.row(owner, "a")?.phase == .Ready
    runtime.close(owner)
  }
  let newer = runtime.open(path, [runtime.Kind(name: "t", oldest: 1, current: 2)])?
  assert lab.go(newer, .Advance(1), 0)?.version == 1
  assert lab.row(newer, "a")?.version == 2, "a commit adopts the owner's version"
  runtime.close(newer)
  let older = runtime.open(path, [lab.KIND])?
  assert lab.idle(older, 0)? == null, "an older owner must not run newer state"
}

test s_a_task_that_keeps_killing_its_owner_faults { |ctx|
  let path = test.temp_dir(ctx)? / "s.xd"
  let first = runtime.open(path, [lab.KIND])?
  let _ = runtime.submit(first.db, lab.task("a"), 0)?
  let _ = lab.go(first, .Advance(1), 0)?
  drive.kill(first)
  for _ in range(runtime.RESTARTS) {
    let owner = runtime.open(path, [lab.KIND])?
    assert lab.turn(owner, 0)?.id == "a"
    drive.kill(owner)
  }
  let last = runtime.open(path, [lab.KIND])?
  assert lab.idle(last, 0)? == null
  assert lab.row(last, "a")?.verdict == .Faulted
}

test s_a_commit_or_a_clean_close_forgives_restarts { |ctx|
  let path = test.temp_dir(ctx)? / "s.xd"
  let first = runtime.open(path, [lab.KIND])?
  let _ = runtime.submit(first.db, lab.task("a"), 0)?
  runtime.close(first)
  for _ in range(runtime.RESTARTS * 2) {
    let owner = runtime.open(path, [lab.KIND])?
    let _ = lab.turn(owner, 0)?
    runtime.close(owner)
  }
  for n in range(runtime.RESTARTS * 2) {
    let owner = runtime.open(path, [lab.KIND])?
    let _ = lab.go(owner, .Advance(n), 0)?
    drive.kill(owner)
  }
  let last = runtime.open(path, [lab.KIND])?
  assert lab.turn(last, 0)?.id == "a"
}

test s_files_that_are_no_store_are_refused_untouched { |ctx|
  let dir = test.temp_dir(ctx)?
  let text = dir / "text"
  text.write("not a database, and long enough to have a header of its own ..............................................", mode: 0o600)
  assert lab.refusal(try { runtime.open(text, [lab.KIND])? }) != "ok"
  assert text.read_text()?.starts_with("not a database")
  let foreign = dir / "foreign"
  let other = sqlite.open(foreign, mode: .Create)?
  let _ = other.execute("CREATE TABLE mine (x INTEGER)")?
  other.close()
  foreign.chmod(0o600)
  assert lab.refusal(try { runtime.open(foreign, [lab.KIND])? }) == "invalid"
  assert lab.refusal(try { runtime.connect(dir / "absent")? }) == "invalid"
  assert !(dir / "absent").exists()?, "a visitor must not create a store"
  let blank = dir / "blank"
  blank.write("", mode: 0o600)
  assert lab.refusal(try { runtime.connect(blank)? }) == "invalid"
  runtime.close(runtime.open(blank, [lab.KIND])?)
}

test s_a_store_readable_by_others_is_refused { |ctx|
  let path = test.temp_dir(ctx)? / "s.xd"
  runtime.close(runtime.open(path, [lab.KIND])?)
  assert fs.stat(path)?.mode % 512 == 0o600
  path.chmod(0o640)
  assert lab.refusal(try { runtime.open(path, [lab.KIND])? }) == "invalid"
  path.chmod(0o600)
  runtime.close(runtime.open(path, [lab.KIND])?)
}

test s_a_newer_schema_is_refused_unchanged { |ctx|
  let path = test.temp_dir(ctx)? / "s.xd"
  let owner = runtime.open(path, [lab.KIND])?
  let _ = runtime.submit(owner.db, lab.task("a"), 0)?
  let _ = owner.db.execute(f"PRAGMA user_version = {runtime.SCHEMA.len() + 1}")?
  runtime.close(owner)
  assert lab.refusal(try { runtime.open(path, [lab.KIND])? }) != "ok"
  assert lab.refusal(try { runtime.connect(path)? }) != "ok"
  let raw = sqlite.open(path, mode: .ReadWrite)?
  assert raw.query("PRAGMA user_version")?.rows[0][0] == runtime.SCHEMA.len() + 1
  assert raw.query("SELECT count(*) FROM task")?.rows[0][0] == 1
}

test s_damage_after_a_crash_is_reported { |ctx|
  let path = test.temp_dir(ctx)? / "s.xd"
  let owner = runtime.open(path, [lab.KIND])?
  let _ = runtime.submit(owner.db, lab.task("a"), 0)?
  for n in range(100) { let _ = runtime.signal(owner.db, "a", f"k{n}", lab.text(200), 0)? }
  let _ = owner.db.query("PRAGMA wal_checkpoint(TRUNCATE)")?
  # Opening a store reads no signals, so only a deliberate check can notice this.
  let page = owner.db.query("SELECT rootpage FROM sqlite_schema WHERE name = 'signal'")?.rows[0][0].require(Int)?
  drive.kill(owner)
  let file = fs.open_file(path, writable: true)?
  file.write_at((page - 1) * 4096, lab.text(4096))
  file.close()
  assert lab.refusal(try { runtime.open(path, [lab.KIND])? }) == "corrupt"
  # The refusal released the lock and the file, so a restored copy can take their place.
  path.remove()
  runtime.close(runtime.open(path, [lab.KIND])?)
}

test s_a_full_disk_fails_the_call_and_nothing_else { |ctx|
  let path = test.temp_dir(ctx)? / "s.xd"
  let owner = runtime.open(path, [lab.KIND])?
  let _ = runtime.submit(owner.db, lab.task("a"), 0)?
  let view = lab.turn(owner, 0)?
  let pages = owner.db.query("PRAGMA page_count")?.rows[0][0].require(Int)?
  let _ = owner.db.query(f"PRAGMA max_page_count = {pages}")?
  let big = lab.text(60000)
  let before = dump(owner.db)?
  assert lab.refusal(try { runtime.commit(owner, view, drive.just(.Advance(big)), 0)? }) == "other"
  assert dump(owner.db)? == before
  invariants.hold(owner.db)
  let _ = owner.db.query("PRAGMA max_page_count = 100000")?
  assert runtime.commit(owner, view, drive.just(.Advance(big)), 0)? is .Committed(_)
}

test s_every_writer_is_durable { |ctx|
  let path = test.temp_dir(ctx)? / "s.xd"
  let owner = runtime.open(path, [lab.KIND])?
  let visitor = runtime.connect(path)?
  for db in [owner.db, visitor] {
    assert db.query("PRAGMA journal_mode")?.rows[0][0] == "wal"
    assert db.query("PRAGMA synchronous")?.rows[0][0] == 2
    assert db.query("PRAGMA fullfsync")?.rows[0][0] == 1
    assert db.query("PRAGMA checkpoint_fullfsync")?.rows[0][0] == 1
  }
  if system.uname()?.sysname == "Darwin" { traced_flushes(ctx) }
}

const FLUSH_TRACER = r"""#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/syscall.h>
#include <sys/types.h>
#include <unistd.h>

static int raw_fcntl(int fd, int cmd, void *arg) {
  return (int)syscall(SYS_fcntl, fd, cmd, arg);
}

static void record(const char *op, int fd, int result) {
  int saved = errno;
  const char *log = getenv("XD_FLUSH_LOG");
  if (log == NULL) { errno = saved; return; }
  char path[PATH_MAX];
  if (raw_fcntl(fd, F_GETPATH, path) != 0) snprintf(path, sizeof path, "<fd %d>", fd);
  char line[PATH_MAX + 64];
  int n = snprintf(line, sizeof line, "%s\t%d\t%s\n", op, result, path);
  if (n > 0) {
    int out = open(log, O_WRONLY | O_CREAT | O_APPEND, 0600);
    if (out >= 0) {
      ssize_t ignored = write(out, line, (size_t)n);
      (void)ignored;
      close(out);
    }
  }
  errno = saved;
}

int xd_fcntl(int fd, int cmd, ...) {
  void *arg = NULL;
  switch (cmd) {
    case F_GETFD:
    case F_GETFL:
    case F_GETOWN:
    case F_FULLFSYNC:
    case F_BARRIERFSYNC:
      break;
    default: {
      va_list ap;
      va_start(ap, cmd);
      arg = va_arg(ap, void *);
      va_end(ap);
      break;
    }
  }
  int result = raw_fcntl(fd, cmd, arg);
  int saved = errno;
  if (cmd == F_FULLFSYNC) record("F_FULLFSYNC", fd, result);
  else if (cmd == F_BARRIERFSYNC) record("F_BARRIERFSYNC", fd, result);
  errno = saved;
  return result;
}

int xd_fsync(int fd) {
  int result = (int)syscall(SYS_fsync, fd);
  int saved = errno;
  record("fsync", fd, result);
  errno = saved;
  return result;
}

#define DYLD_INTERPOSE(_replacement, _replacee) \
  __attribute__((used)) static struct { const void *replacement; const void *replacee; } \
  _interpose_##_replacee __attribute__((section("__DATA,__interpose"))) = { \
    (const void *)(unsigned long)&_replacement, (const void *)(unsigned long)&_replacee \
  };

DYLD_INTERPOSE(xd_fcntl, fcntl)
DYLD_INTERPOSE(xd_fsync, fsync)
"""

proc flush_faults(records: List[List[Str]], store: Path) -> List[Str] {
  let dir = store.parent().display()
  let database = store.display()
  let log = f"{database}-wal"
  let family = [database, log, f"{database}-shm"]
  var faults = []
  for record in records {
    let op = record[0]
    let result = record[1]
    let path = record[2]
    if path in family {
      if op != "F_FULLFSYNC" { faults += [f"{op} on {path}"] }
    } else if path != dir {
      faults += [f"{op} on {path}"]
    }
    if result != "0" { faults += [f"{op} returned {result} on {path}"] }
  }
  let full = [record[2] for record in records if record[0] == "F_FULLFSYNC"]
  if !(database in full) { faults += ["no F_FULLFSYNC on the database"] }
  if !(log in full) { faults += ["no F_FULLFSYNC on the write-ahead log"] }
  faults
}

proc traced_flushes(ctx: TestContext) {
  let cc = process.which("cc") ?? { |_| fail "the macOS fullfsync check needs cc from the Xcode command line tools" }
  let dir = test.temp_dir(ctx)?
  let source = dir / "flush_tracer.c"
  source.write(FLUSH_TRACER)
  let library = dir / "libflush.dylib"
  let built = run.capture --text --timeout=60s $cc -dynamiclib -Wno-deprecated-declarations -o $library $source
  assert built.status.ok, f"cc could not build the flush tracer: {built.stderr}"
  let store = dir / "s.xd"
  runtime.close(runtime.open(store, [lab.KIND])?)
  let log = dir / "flush.log"
  let xsh = ctx.xsh_bin
  let traced = env ({
    DYLD_INSERT_LIBRARIES: library.display(),
    XSH_PREPARED_CACHE: "off",
    XD_FLUSH_LOG: log.display(),
  }) {
    run.capture --text --timeout=30s $xsh fixtures/fullfsync_store.xsh -- $store
  }?
  assert traced.status.ok, f"the traced store run failed: {traced.stderr}"
  let records = [line.split("\t") for line in log.read_text()?.split("\n") if line != ""]
  let faults = flush_faults(records, store)
  assert faults.is_empty(), f"a store flush bypassed F_FULLFSYNC: {faults.join("; ")}"
  let raw = dir / "raw.xd"
  let control_log = dir / "raw.log"
  let control = env ({
    DYLD_INSERT_LIBRARIES: library.display(),
    XSH_PREPARED_CACHE: "off",
    XD_FLUSH_LOG: control_log.display(),
  }) {
    run.capture --text --timeout=30s $xsh fixtures/fullfsync_raw.xsh -- $raw
  }?
  assert control.status.ok, f"the raw sqlite control failed: {control.stderr}"
  let control_records = [line.split("\t") for line in control_log.read_text()?.split("\n") if line != ""]
  let control_faults = flush_faults(control_records, raw)
  assert !control_faults.is_empty(), "the tracer found no fault in a raw WAL database flushed with plain fsync"
  let plain = [r for r in control_records if r[0] == "fsync" and r[2] == f"{raw}-wal"]
  assert !plain.is_empty(), "the control did not fsync its write-ahead log"
  assert [r for r in control_records if r[0] == "F_FULLFSYNC"].is_empty(), "a raw WAL database issued F_FULLFSYNC"
}

test s_a_torn_log_recovers_to_a_committed_state { |ctx|
  let dir = test.temp_dir(ctx)?
  let path = dir / "s.xd"
  let owner = runtime.open(path, [lab.KIND])?
  let _ = owner.db.query("PRAGMA wal_checkpoint(TRUNCATE)")?
  let _ = owner.db.query("PRAGMA wal_autocheckpoint = 0")?
  var states: List[List[Str]] = [dump(owner.db)?]
  for name in ["a", "b", "c"] {
    let _ = runtime.submit(owner.db, lab.task(name), 0)?
    states += [dump(owner.db)?]
  }
  for n in range(12) {
    if n % 4 == 3 {
      let _ = lab.go(owner, .Join(n, ["x", "y"], .AllOf), 0, children: [lab.task("x"), lab.task("y")])?
    } else { let _ = lab.go(owner, .Advance(n), 0)? }
    states += [dump(owner.db)?]
  }
  let main = path.read_bytes()?
  let log = fp"{path}-wal".read_bytes()?
  drive.kill(owner)
  let seen: List[Int] = collect {
    for n in range(60) {
      let copy = fp"{dir}/cut-{n}.xd"
      copy.write(main, mode: 0o600)
      fp"{copy}-wal".write(log.slice(0, log.len() * n / 59), mode: 0o600)
      let db = runtime.connect(copy)?
      invariants.hold(db)
      let state = dump(db)?
      db.close()
      let place = [i for i in range(states.len()) if states[i] == state]
      assert !place.is_empty(), f"cut {n} recovered to a state that was never committed"
      yield place[0]
    }
  }
  assert seen == (seen |> sort()), "a longer log must not recover to less"
  assert seen[0] == 0 and seen[59] == states.len() - 1
}

test s_prune_keeps_the_receipt { |ctx|
  let owner = lab.one()?
  let _ = lab.go(owner, .Join(1, ["x"], .AllOf), 0, children: [lab.task("x")])?
  assert lab.refusal(try { runtime.prune(owner.db, "a")? }) == "invalid"
  let _ = lab.go(owner, .Perform(1, drive.request("op", null, .Keyed)), 0)?
  let _ = runtime.settle(owner, lab.perform(owner, 0)?, .Applied(1), 0)?
  let _ = lab.go(owner, .Finish(model.Outcome(verdict: .Completed, value: 1)), 0)?
  assert lab.refusal(try { runtime.prune(owner.db, "a/x")? }) == "invalid"
  let _ = lab.go(owner, .Finish(model.Outcome(verdict: .Completed, value: "kept")), 0)?
  assert runtime.prune(owner.db, "a")? == 1
  assert [r.id for r in runtime.list(owner.db, finished: true)?] == ["a"]
  assert lab.row(owner, "a")?.value == "\"kept\""
  assert runtime.submit(owner.db, lab.task("a"), 0)? == .Duplicate
}

test s_a_backup_of_a_live_store_opens { |ctx|
  let dir = test.temp_dir(ctx)?
  let owner = runtime.open(dir / "s.xd", [lab.KIND])?
  let _ = runtime.submit(owner.db, lab.task("a"), 0)?
  let _ = lab.go(owner, .Advance(1), 0)?
  runtime.backup(owner.db, dir / "copy.xd")
  assert lab.refusal(try { runtime.backup(owner.db, dir / "copy.xd")? }) == "invalid"
  let _ = lab.go(owner, .Advance(2), 0)?
  let copy = runtime.open(dir / "copy.xd", [lab.KIND])?
  assert lab.turn(copy, 0)?.checkpoint == 1
  invariants.hold(copy.db)
}

test s_a_family_with_large_results_ends { |ctx|
  let owner = lab.one()?
  let names = [f"c{n}" for n in range(300)]
  let children = [lab.task(name) for name in names]
  let _ = lab.go(owner, .Join(1, names, .AllOf), 0, children:)?
  let large = lab.text(65000)
  for _ in names { assert runtime.commit(owner, lab.turn(owner, 0)?, drive.done(large), 0)? is .Committed(_) }
  if let .Joined(ended) = lab.turn(owner, 0)?.wake {
    assert ended.len() == 300 and ended[299].outcome.value == large
  } else {
    fail "the owner did not see its children end"
  }
  assert runtime.list(owner.db, limit: 1000, finished: true)?.len() == 301
  let _ = lab.go(owner, .Finish(model.Outcome(verdict: .Completed, value: 1)), 0)?
}

test s_a_full_inbox_does_not_block_its_task { |ctx|
  let owner = lab.one()?
  let large = lab.text(model.VALUE_BYTES - 2)
  for n in range(model.SIGNALS) { assert runtime.signal(owner.db, "a", f"k{n}", large, 0)? == .Delivered }
  let _ = lab.go(owner, .Await(1, ["k255"], null), 0)?
  assert lab.turn(owner, 0)?.wake == model.Signalled("k255", large)
}

test s_oversized_children_and_names_fault_the_task { |ctx|
  let large = lab.text(model.VALUE_BYTES)
  for step in [
    model.Step(children: [drive.child("x", "t", large)], move: .Advance(1)),
    drive.just(.Join(1, [large], .AllOf)),
    drive.just(.Await(1, [large], null)),
  ] {
    let owner = lab.one()?
    assert runtime.commit(owner, lab.turn(owner, 0)?, step, 0)? is .Broke(_, _)
    invariants.hold(owner.db)
    assert lab.row(owner, "a")?.verdict == .Faulted
  }
}

test s_a_backup_spares_the_files_of_others { |ctx|
  let dir = test.temp_dir(ctx)?
  let owner = lab.one()?
  let other = dir / "copy.xd.partial"
  other.mkdir()
  (other / "file").write("mine")
  assert lab.refusal(try { runtime.backup(owner.db, dir / "copy.xd")? }) == "invalid"
  assert (other / "file").read_text()? == "mine" and !(dir / "copy.xd").exists()?
}

test s_a_store_of_an_older_schema_is_migrated { |ctx|
  let path = test.temp_dir(ctx)? / "s.xd"
  path.write("", mode: 0o600)
  let old = sqlite.open(path, mode: .ReadWrite)?
  sqlite.migrate(old, runtime.SCHEMA[..1])
  let _ = old.execute(f"PRAGMA application_id = {runtime.APPLICATION}")?
  let _ = old.execute("INSERT INTO store VALUES (1, 'id', 7, 1, 3, 0, 1)")?
  let _ = old.execute("""INSERT INTO task (id, name, kind, version, input, phase, wake, turn, admitted_at)
    VALUES ('a', 'a', 't', 1, '5', 'ready', '{"cause":"began","names":[]}', 3, 0)""")?
  let _ = old.execute("""INSERT INTO task (id, name, kind, version, input, phase, due, turn, effects, admitted_at)
    VALUES ('b', 'b', 't', 1, 'null', 'performing', 0, 2, 1, 0)""")?
  let _ = old.execute("INSERT INTO effect (task, number, operation, payload, policy, attempts, delay, state, attempt, cleanup) VALUES ('b', 1, 'op', '1', 'once', 3, 0, 'doubt', 1, 0)")?
  let _ = old.execute("UPDATE store SET live = 2")?
  old.close()
  assert lab.refusal(try { runtime.connect(path)? }) == "invalid", "a visitor migrated the store"
  let untouched = sqlite.open(path, mode: .ReadWrite)?
  assert untouched.query("PRAGMA journal_mode")?.rows[0][0] == "delete", "a visitor switched the journal mode"
  assert untouched.query("PRAGMA user_version")?.rows[0][0] == 1
  untouched.close()
  let owner = runtime.open(path, [lab.KIND])?
  assert owner.identity == "id" and owner.generation == 8
  assert owner.db.query("PRAGMA user_version")?.rows[0][0] == runtime.SCHEMA.len()
  invariants.hold(owner.db)
  let open = lab.probe(owner, 0)?
  assert open.key == "id/b#1", "the migration changed the key of an effect that a service may know"
  let _ = runtime.settle(owner, open, .Applied(1), 0)?
  assert lab.turn(owner, 0)?.input == 5
  let _ = lab.go(owner, .Perform(1, drive.request("op", null, .Once)), 0)?
  assert lab.turn(owner, 0)?.id == "b"
}

test s_prune_keeps_the_roots_effects { |ctx|
  let owner = lab.one()?
  let _ = lab.go(owner, .Perform(1, drive.request("op", null, .Keyed)), 0)?
  let _ = runtime.settle(owner, lab.perform(owner, 0)?, .Applied(1), 0)?
  let _ = lab.go(owner, .Join(2, ["x"], .AllOf), 0, children: [lab.task("x")])?
  let child = lab.turn(owner, 0)?
  assert child.id == "a/x"
  let _ = runtime.commit(owner, child, drive.just(.Perform(2, drive.request("op", null, .Keyed))), 0)?
  let child_effect = lab.perform(owner, 0)?
  assert child_effect.task == "a/x"
  let _ = runtime.settle(owner, child_effect, .Applied(2), 0)?
  let _ = lab.go(owner, .Finish(model.Outcome(verdict: .Completed, value: null)), 0)?
  let root = lab.turn(owner, 0)?
  assert root.id == "a"
  let _ = runtime.commit(owner, root, drive.just(.Finish(model.Outcome(verdict: .Completed, value: 1))), 0)?
  invariants.hold(owner.db)
  assert runtime.prune(owner.db, "a")? == 1
  invariants.hold(owner.db)
  assert [r.id for r in runtime.list(owner.db, finished: true)?] == ["a"]
  assert runtime.effects(owner.db, "a")?.len() == 1
  assert runtime.effects(owner.db, "a/x")?.is_empty()
}

test s_a_clean_close_forgives_restarts { |ctx|
  let path = test.temp_dir(ctx)? / "s.xd"
  let first = runtime.open(path, [lab.KIND])?
  let _ = runtime.submit(first.db, lab.task("a"), 0)?
  drive.kill(first)
  for _ in range(runtime.RESTARTS - 2) {
    let owner = runtime.open(path, [lab.KIND])?
    let _ = lab.turn(owner, 0)?
    drive.kill(owner)
  }
  let near = runtime.open(path, [lab.KIND])?
  let _ = lab.turn(near, 0)?
  assert lab.row(near, "a")?.restarts == runtime.RESTARTS - 1
  runtime.close(near)
  let forgiven = runtime.open(path, [lab.KIND])?
  assert lab.row(forgiven, "a")?.restarts == 0
  assert lab.turn(forgiven, 0)?.id == "a"
  drive.kill(forgiven)
  let again = runtime.open(path, [lab.KIND])?
  assert lab.turn(again, 0)?.id == "a"
  drive.kill(again)
  let last = runtime.open(path, [lab.KIND])?
  assert lab.turn(last, 0)?.id == "a"
  assert lab.row(last, "a")?.verdict == null
}

test s_a_newer_schema_keeps_its_journal_mode { |ctx|
  let path = test.temp_dir(ctx)? / "s.xd"
  runtime.close(runtime.open(path, [lab.KIND])?)
  let raw = sqlite.open(path, mode: .ReadWrite)?
  assert raw.query("PRAGMA journal_mode = DELETE")?.rows[0][0] == "delete"
  let _ = raw.execute(f"PRAGMA user_version = {runtime.SCHEMA.len() + 1}")?
  raw.close()
  assert lab.refusal(try { runtime.open(path, [lab.KIND])? }) != "ok"
  let check = sqlite.open(path, mode: .ReadWrite)?
  assert check.query("PRAGMA journal_mode")?.rows[0][0] == "delete"
  assert check.query("PRAGMA user_version")?.rows[0][0] == runtime.SCHEMA.len() + 1
  check.close()
}

test s_an_unclean_old_schema_store_is_checked_before_migrating { |ctx|
  let path = test.temp_dir(ctx)? / "s.xd"
  path.write("", mode: 0o600)
  let old = sqlite.open(path, mode: .ReadWrite)?
  sqlite.migrate(old, runtime.SCHEMA[..1])
  let _ = old.execute(f"PRAGMA application_id = {runtime.APPLICATION}")?
  let _ = old.execute("INSERT INTO store VALUES (1, 'id', 7, 0, 3, 1, 0)")?
  let _ = old.execute("""INSERT INTO task (id, name, kind, version, input, phase, wake, turn, admitted_at)
    VALUES ('a', 'a', 't', 1, '5', 'ready', '{"cause":"began","names":[]}', 3, 0)""")?
  let page = old.query("SELECT rootpage FROM sqlite_schema WHERE name = 'task'")?.rows[0][0].require(Int)?
  old.close()
  let file = fs.open_file(path, writable: true)?
  file.write_at((page - 1) * 4096, lab.text(4096))
  file.close()
  assert lab.refusal(try { runtime.open(path, [lab.KIND])? }) == "corrupt"
  let check = sqlite.open(path, mode: .ReadWrite)?
  assert check.query("PRAGMA user_version")?.rows[0][0] == 1
  check.close()
}

test s_children_need_valid_names_kinds_and_versions { |ctx|
  let good = lab.task("x")
  for children in [
    [model.Child(name: "x y", kind: "t", version: 1, input: null)],
    [model.Child(name: "x", kind: "k k", version: 1, input: null)],
    [model.Child(name: "x", kind: "t", version: 0, input: null)],
    [good, good],
  ] {
    let owner = lab.one()?
    let step = model.Step(children:, move: .Advance(1))
    assert runtime.commit(owner, lab.turn(owner, 0)?, step, 0)? is .Broke(_, _)
    assert lab.row(owner, "a")?.verdict == .Faulted
  }
}

test s_a_cancel_reason_is_bounded { |ctx|
  let owner = lab.one()?
  let big = lab.text(model.VALUE_BYTES)
  assert lab.refusal(try { runtime.cancel(owner.db, "a", big)? }) == "invalid"
  assert lab.row(owner, "a")?.cancelled == 0
  assert runtime.cancel(owner.db, "a", "enough")? == .Marked
  invariants.hold(owner.db)
}

test s_an_invalid_kind_leaves_no_file { |ctx|
  let path = test.temp_dir(ctx)? / "s.xd"
  let bad = runtime.Kind(name: "k k", oldest: 1, current: 1)
  assert lab.refusal(try { runtime.open(path, [bad])? }) == "invalid"
  assert !path.exists()?, "a refused open left a store file"
}


type SeenEffect = {key: Str, operation: Str, state: Str, note: Str?, resolution: Str?}
type SeenWait = {signals: List[Str], children: List[Str], deadline: Int?, parked: Bool}
type SeenRecovery = {attempts: Int, restarts: Int, generation: Int, fence: Int}
type SeenTask = {
  task_id: Str, kind: Str, version: Int, phase: Str, verdict: Str?, wake_reason: model.Reason?,
  waiting: SeenWait, recovery: SeenRecovery, effects: List[SeenEffect], revision: Int, checkpoint_digest: Str?,
}

proc observed_tasks(db: SqliteDb) -> Result[List[SeenTask], Error] {
  let raw: Any = observe.tasks(db)?
  Ok(raw.require()?)
}

proc observed_one(db: SqliteDb, id: Str) -> Result[SeenTask, Error] {
  let found = [task for task in observed_tasks(db)? if task.task_id == id]
  fail f"observed {id} {found.len()} times" unless found.len() == 1
  Ok(found[0])
}

test s_observe_reports_tasks_and_effects { |ctx|
  let path = test.temp_dir(ctx)? / "s.xd"
  let owner = runtime.open(path, [lab.KIND])?

  let _ = runtime.submit(owner.db, lab.task("sleep"), 0)?
  let _ = lab.go(owner, .Await("checkpoint-marker", ["permit-1"], 9000000000), 0)?

  let _ = runtime.submit(owner.db, lab.task("done"), 0)?
  let _ = lab.go(owner, .Finish(model.Outcome(verdict: .Completed, value: "result-marker")), 0)?

  let _ = runtime.submit(owner.db, lab.task("multi"), 0)?
  let _ = lab.go(owner, .Perform("multi-cp-1", drive.request("op.one", {secret: "payload-marker-one"}, .Keyed)), 0)?
  let _ = runtime.settle(owner, lab.perform(owner, 0)?, .Applied([1]), 0)?
  let _ = lab.go(owner, .Perform("multi-cp-2", drive.request("op.two", {secret: "payload-marker-two"}, .Keyed)), 0)?
  let _ = runtime.settle(owner, lab.perform(owner, 0)?, .Rejected("refused-note"), 0)?
  let _ = lab.go(owner, .Await("multi-cp-3", ["multi-key"], null), 0)?

  let _ = runtime.submit(owner.db, lab.task("drop"), 0)?
  let _ = lab.go(owner, .Perform("drop-cp", drive.request("op.drop", {secret: "payload-marker-drop"}, .Keyed)), 0)?
  assert runtime.cancel(owner.db, "drop", "stop")? == .Marked
  let drop = lab.stopping(owner, 0)?
  assert runtime.commit(owner, drop, drive.just(.Finish(model.Outcome(verdict: .Cancelled, value: "stopped"))), 0)? is .Committed(_)

  let _ = runtime.submit(owner.db, lab.task("unknown"), 0)?
  let _ = lab.go(owner, .Perform("unknown-cp", drive.request("op.unknown", {secret: "payload-marker-u"}, .Once)), 0)?
  let _ = runtime.settle(owner, lab.perform(owner, 0)?, .Doubt("lost"), 0)?
  let _ = runtime.settle(owner, lab.probe(owner, 100)?, .Doubt("cannot tell"), 100)?

  let _ = runtime.submit(owner.db, lab.task("uncertain"), 0)?
  let _ = lab.go(owner, .Perform("uncertain-cp", drive.request("op.uncertain", {secret: "payload-marker-x"}, .Once)), 0)?
  let _ = runtime.settle(owner, lab.perform(owner, 0)?, .Doubt("lost"), 0)?
  assert runtime.cancel(owner.db, "uncertain", "stop")? == .Marked
  let _ = runtime.settle(owner, lab.probe(owner, 0)?, .Doubt("still unknown"), 0)?
  let uncertain_stop = lab.stopping(owner, 0)?
  assert runtime.commit(owner, uncertain_stop, drive.just(.Finish(model.Outcome(verdict: .Cancelled, value: "stopped"))), 0)? is .Committed(_)

  let _ = runtime.submit(owner.db, lab.task("chg"), 0)?
  let _ = lab.go(owner, .Advance("checkpoint-v1"), 0)?
  let first = observed_one(owner.db, "chg")?
  let _ = lab.go(owner, .Await("checkpoint-v2", ["chg-key"], null), 0)?
  let second = observed_one(owner.db, "chg")?
  assert first.checkpoint_digest == hash.sha256(bytes.from_text(json.encode("checkpoint-v1")?)).hex()
  assert second.checkpoint_digest == hash.sha256(bytes.from_text(json.encode("checkpoint-v2")?)).hex()
  assert first.checkpoint_digest != second.checkpoint_digest

  let _ = runtime.submit(owner.db, lab.task("pending"), 0)?
  let _ = lab.go(owner, .Perform("pending-cp", drive.request("op.pending", {secret: "payload-marker-p"}, .Keyed)), 1000000)?
  let _ = runtime.submit(owner.db, lab.task("started"), 0)?
  let _ = lab.go(owner, .Perform("started-cp", drive.request("op.started", {secret: "payload-marker-s"}, .Keyed)), 0)?
  let flight = lab.perform(owner, 0)?

  let _ = runtime.submit(owner.db, lab.task("parent"), 0)?
  let _ = lab.go(owner, .Join("parent-cp", ["c"], .AllOf), 0, children: [lab.task("c")])?

  let observed = observed_tasks(owner.db)?
  assert [task.task_id for task in observed] ==
    ["chg", "done", "drop", "multi", "parent", "parent/c", "pending", "sleep", "started", "uncertain", "unknown"]
  let encoded = json.encode(observe.tasks(owner.db)?)?
  for marker in ["payload-marker", "secret", "checkpoint-marker", "checkpoint-v1", "result-marker"] {
    assert encoded.split(marker).len() == 1, f"observe leaked {marker}"
  }
  for task in observed {
    let row = runtime.inspect(owner.db, task.task_id)?
    assert row != null and task.revision == row.revision
    assert task.kind == "t" and task.version == 1 and task.recovery.restarts == 0
    assert task.recovery.generation == owner.generation and task.recovery.fence == owner.generation
  }

  let sleep = observed_one(owner.db, "sleep")?
  assert sleep.phase == "sleeping" and sleep.verdict == null and sleep.wake_reason == null
  assert sleep.waiting == SeenWait(signals: ["permit-1"], children: [], deadline: 9000000000, parked: true)
  assert sleep.recovery.attempts == 0 and sleep.effects.is_empty()
  assert sleep.checkpoint_digest == hash.sha256(bytes.from_text(json.encode("checkpoint-marker")?)).hex()

  let done = observed_one(owner.db, "done")?
  assert done.phase == "done" and done.verdict == "completed" and done.wake_reason == null
  assert done.waiting == SeenWait(signals: [], children: [], deadline: null, parked: false)
  assert done.effects.is_empty() and done.checkpoint_digest == null and done.recovery.attempts == 0

  let multi = observed_one(owner.db, "multi")?
  assert multi.phase == "sleeping" and multi.waiting == SeenWait(signals: ["multi-key"], children: [], deadline: null, parked: true)
  assert multi.effects.len() == 2 and multi.recovery.attempts == 1
  let one = hash.sha256(bytes.from_text("op.one\n" + json.encode({secret: "payload-marker-one"})?)).hex()
  assert multi.effects[0] == SeenEffect(key: f"{owner.identity}/multi#1.{one}", operation: "op.one", state: "applied", note: null, resolution: null)
  assert multi.effects[1] == SeenEffect(key: f"{owner.identity}/multi#2.{hash.sha256(bytes.from_text("op.two\n" + json.encode({secret: "payload-marker-two"})?)).hex()}", operation: "op.two", state: "rejected", note: "refused-note", resolution: null)

  let drop_task = observed_one(owner.db, "drop")?
  assert drop_task.phase == "done" and drop_task.verdict == "cancelled"
  assert drop_task.effects == [SeenEffect(key: f"{owner.identity}/drop#1.{hash.sha256(bytes.from_text("op.drop\n" + json.encode({secret: "payload-marker-drop"})?)).hex()}", operation: "op.drop", state: "not_applied", note: "cancelled", resolution: null)]

  let unknown = observed_one(owner.db, "unknown")?
  assert unknown.phase == "performing" and unknown.verdict == null and unknown.wake_reason == null
  assert unknown.waiting == SeenWait(signals: [], children: [], deadline: null, parked: false)
  assert unknown.recovery.attempts == 1 and unknown.effects.len() == 1
  assert unknown.effects[0].state == "unknown" and unknown.effects[0].note == "cannot tell" and unknown.effects[0].resolution == null

  let uncertain = observed_one(owner.db, "uncertain")?
  assert uncertain.phase == "done" and uncertain.verdict == "cancelled"
  assert uncertain.effects[0].state == "resolved" and uncertain.effects[0].note == "still unknown" and uncertain.effects[0].resolution == "still unknown"

  let pending = observed_one(owner.db, "pending")?
  assert pending.phase == "performing" and pending.waiting == SeenWait(signals: [], children: [], deadline: 1000000, parked: false)
  assert pending.recovery.attempts == 0 and pending.effects[0].state == "pending" and pending.effects[0].note == null
  assert pending.effects[0].resolution == null

  let started = observed_one(owner.db, "started")?
  assert started.phase == "performing" and started.waiting == SeenWait(signals: [], children: [], deadline: null, parked: false)
  assert started.recovery.attempts == 1 and started.effects[0].state == "pending" and started.effects[0].key == flight.key

  let parent = observed_one(owner.db, "parent")?
  assert parent.phase == "joining" and parent.waiting == SeenWait(signals: [], children: ["c"], deadline: null, parked: true)
  let child = observed_one(owner.db, "parent/c")?
  assert child.phase == "ready" and child.waiting == SeenWait(signals: [], children: [], deadline: null, parked: false)
  assert child.wake_reason == model.Reason(cause: .Began, names: [])

  let chg = observed_one(owner.db, "chg")?
  assert chg.waiting == SeenWait(signals: ["chg-key"], children: [], deadline: null, parked: true)

  let _ = owner.db.execute("UPDATE effect SET digest = NULL WHERE task = 'multi' AND number = 2")?
  assert observed_one(owner.db, "multi")?.effects[1].key == f"{owner.identity}/multi#2"
  let expected = observed_tasks(owner.db)?

  runtime.close(owner)
  let xsh = ctx.xsh_bin
  let out = run.capture --text --timeout=30s $xsh xd.xsh -- observe $path --jsonl
  assert out.status.exit_code()? == 0
  let printed = [json.decode(line)?.require(SeenTask)? for line in out.stdout.split("\n") if line != ""]
  assert printed == expected
  let plain = run.capture --text --timeout=20s $xsh xd.xsh -- observe $path
  assert plain.status.exit_code()? == 0 and plain.stdout == out.stdout
  let absent = test.temp_dir(ctx)? / "absent"
  let missing = run.capture --text --timeout=10s $xsh xd.xsh -- observe $absent
  assert missing.status.exit_code()? != 0
}

test s_the_state_home_follows_the_xdg_layout { |ctx|
  assert state.state_home("/xd", "/state", "/home/u")? == p"/xd"
  assert state.state_home("", "/state", "/home/u")? == p"/state/xd"
  assert state.state_home(null, "/state", "/home/u")? == p"/state/xd"
  assert state.state_home("", "", "/home/u")? == p"/home/u/.local/state/xd"
  assert state.state_home(null, null, "/home/u")? == p"/home/u/.local/state/xd"
  assert lab.refusal(try { state.state_home("", "", "")? }) == "invalid"
  assert lab.refusal(try { state.state_home(null, null, null)? }) == "invalid"
  let home = p"/state/xd"
  assert state.interactive(home) == p"/state/xd/interactive.sqlite"
  assert state.fleet(home) == p"/state/xd/fleet.sqlite"
  assert state.named(home, "interactive")? == p"/state/xd/interactive.sqlite"
  assert state.named(home, "fleet")? == p"/state/xd/fleet.sqlite"
  assert lab.refusal(try { state.named(home, "other")? }) == "invalid"
}
