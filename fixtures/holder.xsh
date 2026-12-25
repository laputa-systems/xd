##! Cancels task `a`, whose effect is pending, in a transaction that stays open for half a second.
##!
##! The statements are written out because `runtime.cancel` cannot be held open. `STORE.inside` tells that the
##! transaction has the write lock.

use time
use xd.runtime

cli main(path: Path) {
  let db = runtime.connect(path)?
  db.begin(mode: .Immediate)
  let _ = db.execute("UPDATE store SET seq = seq + 1")?
  let _ = db.execute("UPDATE effect SET state = 'dropped', note = 'cancelled' WHERE task = 'a' AND state = 'pending'")?
  let _ = db.execute("""UPDATE task SET phase = 'ready', cancelled = 1, cancel_reason = 'stop', due = NULL,
    revision = revision + 1, turn = (SELECT seq FROM store), wake = '{"cause":"effect-dropped","names":[]}' WHERE id = 'a'""")?
  fp"{path}.inside".write("")
  time.sleep(500ms)
  db.commit()
}
