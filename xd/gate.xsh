##! Calls into a store from other processes, and the owner's sleep until one arrives.
##!
##! A visitor locks `STORE.gate`, connects to `STORE.wake`, commits and leaves. The owner sleeps on the
##! socket. The connection is made before the transaction and the lock is dropped after it, both by the
##! kernel if the visitor dies, so a committed change always ends the owner's sleep. Nothing polls.

use fs
use sqlite
use unix
use xd.model
use xd.runtime

# Longest wait for a visitor that is inside the gate, longer than SQLite's own busy timeout.
const STALL = 10s

## The owner's end of the gate.
export type Gate = {listener: Int, path: Path}

## A visitor inside the gate. Commit through `db`, then `leave`.
export type Visit = {db: SqliteDb, lock: FsLock, notice: Int?}

pure socket(path: Path) -> Path { fp"{path}.wake" }

pure barrier(path: Path) -> Path { fp"{path}.gate" }

# Wait until no visitor is inside, `limit` at most. Returns whether one is still there.
proc occupied(path: Path, limit: Duration) -> Result[Bool, Error] {
  let result = within limit { fs.lock(barrier(path), mode: 0o600)? }
  match result {
    Ok(lock) => {
      fs.unlock(lock)
      Ok(false)
    }
    Err(failure) => {
      return Ok(true) when failure is Timeout
      Err(failure)
    }
  }
}

## Start to accept visitors. Call it with the store open and before the first `next`: visitors that came
## before the socket existed have left once this returns, so that `next` sees what they committed.
export proc listen(path: Path) -> Result[Gate, Error] {
  let place = socket(path)
  place.remove()
  let listener = unix.listen_stream(place)?
  let stuck = occupied(path, STALL)?
  if stuck {
    unix.close_fd(listener)
    place.remove()
    return Err(model.XdError.Held("a visitor has been inside the gate for too long"))
  }
  Ok(Gate(listener:, path:))
}

## Sleep until a visitor has come or `due` is reached. It may return early, so ask `next` again.
export proc park(gate: Gate, due: Int?, now: Int) -> Result[Unit, Error] {
  let left: Duration? = if due == null { null } else if due <= now { 0ms } else { (due - now) * 1ms }
  let inside = fs.lock(barrier(gate.path), nonblocking: true, mode: 0o600)
  match inside {
    Ok(lock) => { fs.unlock(lock) }
    Err(failure) => {
      guard failure is WouldBlock else { return Err(failure) }
      let limit = if left != null and left < STALL { left } else { STALL }
      let _ = occupied(gate.path, limit)?
      return Ok(())
    }
  }
  let events = unix.poll_fds([{fd: gate.listener, events: ["readable"]}], left)?
  return Ok(()) when events.is_empty()
  while true {
    match unix.accept_stream(gate.listener, 0ms) {
      Ok(peer) => { unix.close_fd(peer) }
      Err(failure) => {
        return Ok(()) when failure is Timeout or failure is WouldBlock
        return Err(failure)
      }
    }
  }
}

## Stop accepting visitors. They can still commit; the next owner sees it.
export proc shut(gate: Gate) -> Result[Unit, Error] {
  unix.close_fd(gate.listener)
  socket(gate.path).remove()
}

## Enter the gate of an existing store. With no owner running, the visit still commits.
export proc enter(path: Path) -> Result[Visit, Error] {
  let lock = within STALL { fs.lock(barrier(path), mode: 0o600)? } ?? { |failure|
    if failure is Timeout { return Err(model.XdError.Held("another visitor has been inside the gate for too long")) }
    return Err(failure)
  }
  let notice: Int? = if let Ok(peer) = unix.connect_stream(socket(path), 1s) { peer } else { null }
  match runtime.connect(path) {
    Ok(db) => Ok(Visit(db:, lock:, notice:))
    Err(failure) => {
      if notice != null { unix.close_fd(notice) }
      fs.unlock(lock)
      Err(failure)
    }
  }
}

## Leave the gate.
export proc leave(visit: Visit) -> Result[Unit, Error] {
  visit.db.close()
  let notice = visit.notice
  if notice != null { unix.close_fd(notice) }
  fs.unlock(visit.lock)
}
