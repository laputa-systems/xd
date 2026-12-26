##! Writes and checkpoints a WAL database through raw sqlite with synchronous = FULL and no fullfsync.

use sqlite

cli main(path: Path) {
  let db = sqlite.open(path, mode: .Create)?
  let mode = db.query("PRAGMA journal_mode = WAL")?.rows[0][0].require(Str)?
  assert mode == "wal", f"the control needs a write-ahead log, got {mode}"
  let _ = db.execute("PRAGMA synchronous = FULL")?
  let _ = db.execute("CREATE TABLE t (x INTEGER)")?
  let _ = db.execute("INSERT INTO t VALUES (1)")?
  let _ = db.query("PRAGMA wal_checkpoint(TRUNCATE)")?
  db.close()
}
