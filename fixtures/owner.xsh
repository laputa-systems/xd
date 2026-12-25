##! Runs one consumer workload to its end, or until someone kills it.

use fixtures.consumers
use fixtures.drive
use fs

cli main(name: Str, store: Path, ledger: Path, diary: Path) {
  let work = [w for w in consumers.all() if w.name == name][0]
  let service = drive.ledger(ledger)?
  let _ = service.query("PRAGMA journal_mode = WAL")?
  let log = fs.open_file(diary, writable: true, create: true)?
  let _ = drive.play(work, store, service, [], diary: log)?
}
