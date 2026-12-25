##! Cut the power under a running store, many times, and check that nothing acknowledged is lost.
##!
##!   xsh dev/powercut.xsh DIRECTORY [unsafe]
##!
##! Linux only, as root, on a disposable machine. The store lives on ext4 on a device-mapper target over an
##! image file. Suspending the target without freezing the filesystem stops the disk between two writes: a
##! copy of the image taken then holds what the disk had been given, and nothing that was only in memory.
##! The services and the diary of acknowledged commits live outside the image. With `unsafe` the store does
##! not flush its commits, and the run must notice the loss.

use fixtures.consumers
use fixtures.drive
use fixtures.invariants
use process
use time
use xd.runtime

const TARGET = "xdcut"
const SECTORS = 131072

type Disk = {image: Path, device: Str}

proc attach(image: Path, mount: Path) -> Result[Disk, Error] {
  let device = (run.text losetup --find --show $image).trim()
  let table = f"0 {SECTORS} linear {device} 0"
  run dmsetup create $TARGET --table $table
  run mount -t ext4 "/dev/mapper/$TARGET" $mount
  Ok(Disk(image:, device:))
}

proc detach(disk: Disk, mount: Path) {
  run umount $mount
  run dmsetup remove --retry $TARGET
  let device = disk.device
  run losetup --detach $device
}

type Toll = {cuts: Int, lost: Int}

# One campaign on a fresh disk, cut at moments that depend on `seed`.
proc endure(dir: Path, seed: Int, wanted: List[Str], unsafe: Bool) -> Result[Toll, Error] {
  let mount = dir / "mount"
  let diary = dir / f"diary-{seed}"
  diary.write("")
  let books = dir / f"ledger-{seed}.db"
  let xsh = process.which("xsh")?
  let script = dir / "tree/fixtures/owner.xsh"
  var image = dir / f"disk-{seed}-0.img"
  let file = fs.open_file(image, writable: true, create: true)?
  file.resize(SECTORS * 512)
  file.close()
  run mkfs.ext4 -q $image
  var luck = seed
  var cuts = 0
  var lost = 0
  var over = false
  while !over {
    let disk = attach(image, mount)?
    let store = mount / "s.xd"
    let before = drive.entries(diary.read_text()?).len()
    luck = (luck * 1103515245 + 12345) % 2147483648
    let goal = before + 1 + luck / 65536 % 4
    let owner = spawn run $xsh $script -- campaign $store $books $diary ?
    while !over and drive.entries(diary.read_text()?).len() < goal {
      let done = process.wait_timeout([owner], 1ms)?
      if done != null {
        assert done.status.ok, "an owner failed by itself"
        over = true
      }
    }
    if over {
      let service = drive.ledger(books)?
      let found = drive.result(store, service)?
      if !unsafe { assert found == wanted, f"after {cuts} cuts\n{found.join("\n")}\nnot\n{wanted.join("\n")}" }
      detach(disk, mount)
      break
    }
    # Land inside a transaction as often as between two.
    time.sleep(luck / 1024 % 5 * 1ms)
    let known = drive.entries(diary.read_text()?)
    run dmsetup suspend --nolockfs $TARGET
    cuts += 1
    let next = dir / f"disk-{seed}-{cuts}.img"
    image.copy(to: next)
    # The kill waits until the owner's blocked write returns, so the owner runs no further.
    process.kill(owner.pid, "KILL")
    run dmsetup resume $TARGET
    let _ = wait owner
    detach(disk, mount)
    image.remove()
    image = next
    let after = attach(image, mount)?
    if store.exists() {
      let opened = runtime.connect(store)
      if let Ok(db) = opened {
        invariants.hold(db)
        let seq = db.query("SELECT seq FROM store")?.rows[0][0].require(Int)?
        if seq < known[-1] { lost += 1 }
        db.close()
      } else { lost += 1 }
    } else { lost += 1 }
    detach(after, mount)
    break when unsafe and lost > 0
    assert lost == 0, f"cut {cuts} lost commit {known[-1]}"
    assert cuts < 300, "the campaign does not end"
  }
  image.remove()
  Ok(Toll(cuts:, lost:))
}

fp"{args[0]}".mkdir()
let dir = fp"{args[0]}".resolve()?
let unsafe = args[1..] == ["unsafe"]
let mount = dir / "mount"
mount.mkdir()
let work = [w for w in consumers.all() if w.name == "campaign"][0]
let calm = drive.ledger()?
let _ = drive.play(work, dir / "calm.xd", calm, [])?
let wanted = drive.result(dir / "calm.xd", calm)?

let source = fs.cwd()?
let tree = dir / "tree"
let _ = fs.copy_tree(source / "xd", tree / "xd")?
let _ = fs.copy_tree(source / "fixtures", tree / "fixtures")?
(source / "xsht-config.ini").copy(to: tree / "xsht-config.ini")
if unsafe {
  let code = tree / "xd/runtime.xsh"
  let text = code.read_text()?
  assert text.split("PRAGMA synchronous = FULL").len() == 2
  code.write(text.replace("PRAGMA synchronous = FULL", with: "PRAGMA synchronous = OFF"))
}

if unsafe {
  let toll = endure(dir, 1, wanted, true)?
  assert toll.lost > 0, "an unflushed store survived every cut, so this test proves nothing"
  print f"unsafe store: loss noticed at cut {toll.cuts}"
} else {
  let cuts = [endure(dir, seed, wanted, false)?.cuts for seed in range(1, 7)] |> sum()
  assert cuts >= 30, f"only {cuts} cuts"
  print f"{cuts} power cuts in 6 campaigns, no acknowledged commit lost, same results as without them"
}
