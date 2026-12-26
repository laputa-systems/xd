##! Restart a real kernel under a committed store and check that nothing acknowledged is lost.
##!
##!   xsh dev/reboot.xsh DIRECTORY [unsafe]
##!
##! Linux x86_64 with /dev/kvm, qemu-system-x86_64, a kernel with a serial console, and the ext4
##! and virtio-blk modules. It is not run in GitHub CI, whose runners have no KVM. From a checkout
##! on such a host, with the pinned pair on PATH:
##!
##!   eval "PATH=$(dev/acquire):$PATH"
##!   xsh dev/reboot.xsh ~/tmp/xd-reboot
##!
##! The script builds a gzipped cpio initramfs holding the pinned xsh binary, this script, xd/,
##! fixtures/, xsht-config.ini, the ext4 and virtio-blk kernel modules, and the expected calm
##! result. The guest boots it with xsh as PID 1, mounts an ext4 store image and an ext4 ledger
##! image through virtio-blk, checks the store laws and sequence number recovered from the
##! previous boot, then runs the `campaign` consumer against them. The guest forwards its diary
##! of acknowledged sequence numbers to a second serial port, which qemu writes to a host file
##! outside the store image. At a seeded moment after one or more diary lines, the host SIGKILLs
##! qemu, dropping the guest kernel and its page cache, then boots the same disk images in a new
##! kernel. Every sequence number in the captured diary must survive; after the workload ends
##! the guest checks the laws again and compares its results with the calm run. With `unsafe`
##! the guest's copy of xd/runtime.xsh skips flushes and the run must notice a lost commit.
##!
##! Drives use qemu cache=writeback: guest flushes become host fdatasync, and SIGKILL drops the
##! guest kernel, its RAM and page cache. What qemu already handed to the host files stays in
##! the host page cache and survives SIGKILL, so unflushed device writes are neither lost nor
##! torn; host power loss and lying disks are not modeled. The design assumes a disk that keeps
##! what it acknowledged. Defaults: XD_KERNEL=/boot/vmlinuz-lts,
##! XD_MODULES=/lib/modules/7.3.10-0-lts/kernel, XD_QEMU=qemu-system-x86_64 (a name on PATH or a
##! path); mkfs.ext4 is looked up on PATH and in /sbin.
##!
##! DIRECTORY must not exist yet; it is created for the images and serial logs. Remove it when
##! done.

use bytes
use env
use fixtures.consumers
use fixtures.drive
use fixtures.invariants
use fs
use io
use json
use linux
use process
use time
use unix
use xd.runtime

const STORE_SECTORS = 131072
const LEDGER_SECTORS = 65536
const CAMPAIGNS = 5
const CUTS_PER_CAMPAIGN = 8
const MINIMUM_CUTS = 30
const TIMEOUT_NANOS = 20000000000

const MODULE_NAMES = [
  "crc16.ko", "mbcache.ko", "jbd2.ko", "ext4.ko", "virtio_ring.ko", "virtio.ko",
  "virtio_pci_legacy_dev.ko", "virtio_pci_modern_dev.ko", "virtio_pci.ko", "virtio_blk.ko",
]
const MODULE_SOURCES = [
  "lib/crc/crc16.ko.gz", "fs/mbcache.ko.gz", "fs/jbd2/jbd2.ko.gz", "fs/ext4/ext4.ko.gz",
  "drivers/virtio/virtio_ring.ko.gz", "drivers/virtio/virtio.ko.gz",
  "drivers/virtio/virtio_pci_legacy_dev.ko.gz", "drivers/virtio/virtio_pci_modern_dev.ko.gz",
  "drivers/virtio/virtio_pci.ko.gz", "drivers/block/virtio_blk.ko.gz",
]

type Mark = {kind: Str, seq: Int}
type Toll = {cuts: Int, boots: Int, lost: Int}

pure trimmed_lines(text: Str) -> List[Str] {
  [line.trim() for line in text.split("\n")]
}

pure complete_lines(text: Str) -> List[Str] {
  let lines = text.split("\n")
  [line.trim() for line in lines[0..lines.len() - 1]]
}

pure diary_entries(text: Str) -> List[Int] {
  let lines = text.split("\n")
  [n.trim().parse_int() ?? 0 for n in lines[0..lines.len() - 1] if n.trim() != ""]
}

pure find_mark(text: Str, head: Str) -> Mark {
  var found = Mark(kind: "", seq: 0)
  for line in complete_lines(text) {
    if line.starts_with(head + " ") {
      let parts = line.split(" ")
      if parts.len() >= 2 {
        found = Mark(kind: parts[1], seq: if parts.len() >= 3 { parts[2].parse_int() ?? 0 } else { 0 })
      } else {
        found = Mark(kind: "ok", seq: 0)
      }
    }
  }
  found
}

proc read_or_empty(path: Path) -> Result[Str, Error] {
  guard path.exists() else { return Ok("") }
  Ok(path.read_text() ?? "")
}

proc diagnose(serial: Path, qerr: Path) -> Result[Str, Error] {
  let lines = [line for line in trimmed_lines(read_or_empty(serial)?) if line.starts_with("XD_")]
  let err = read_or_empty(qerr)?.trim()
  Ok(f"{lines.join(" | ")} | {err}")
}

proc wait_for(path: Path) {
  var tries = 0
  while !path.exists() {
    tries += 1
    assert tries < 500, f"{path} did not appear"
    time.sleep(10ms)
  }
  Ok(())
}

proc check_before(store: Path) {
  guard store.exists() else {
    print "XD_VERIFY absent 0"
    io.flush_stdout()
    return Ok(())
  }
  match runtime.connect(store) {
    Err(error) => {
      let encoded = json.encode(error.message)?
      print f"XD_VERIFY fail {encoded}"
      io.flush_stdout()
      fail "the store did not open after recovery"
    },
    Ok(db) => {
      defer db.close()
      let broken = invariants.broken(db)?
      if !broken.is_empty() {
        let encoded = json.encode(broken)?
        print f"XD_VERIFY broken {encoded}"
        io.flush_stdout()
        fail "the store broke a law after recovery"
      }
      let seq = db.query("SELECT seq FROM store")?.rows[0][0].require(Int)?
      print f"XD_VERIFY ok {seq}"
      io.flush_stdout()
    }
  }
  Ok(())
}

proc check_after(store: Path, ledger: Path) {
  match runtime.connect(store) {
    Err(error) => {
      let encoded = json.encode(error.message)?
      print f"XD_FINAL fail {encoded}"
      fail "the store did not open at the end"
    },
    Ok(db) => {
      defer db.close()
      let broken = invariants.broken(db)?
      if !broken.is_empty() {
        let encoded = json.encode(broken)?
        print f"XD_FINAL broken {encoded}"
        fail "the store broke a law at the end"
      }
      let seq = db.query("SELECT seq FROM store")?.rows[0][0].require(Int)?
      let service = drive.ledger(ledger)?
      defer service.close()
      let found = drive.result(store, service)?
      let wanted = json.read(p"/expected.json")?.require(List[Str])?
      if found != wanted {
        let shown = json.encode(found)?
        print f"XD_RESULT fail {shown}"
        fail "the recovered results differ from the calm run"
      }
      print "XD_RESULT ok"
      print f"XD_FINAL ok {seq}"
      io.flush_stdout()
    }
  }
  Ok(())
}

proc run_owner(store: Path, ledger: Path) {
  let diary = p"/run/diary"
  diary.write("")
  let out = unix.open_fd(p"/dev/ttyS1", write: true)?
  defer {
    let _ = try { unix.close_fd(out)? }
  }
  let owner = spawn run p"/xsh" p"/fixtures/owner.xsh" -- campaign $store $ledger $diary > p"/dev/console" 2> p"/dev/console" ?
  var forwarded = 0
  var finished = false
  while !finished {
    let done = process.wait_timeout([owner], 2ms)?
    let text = read_or_empty(diary)?
    let lines = text.split("\n")
    let complete = lines.len() - 1
    while forwarded < complete {
      unix.write_all_fd(out, bytes.from_text(f"{lines[forwarded]}\n"))
      forwarded += 1
    }
    if done != null {
      assert done.status.ok, "the owner exited with a failure"
      finished = true
    }
  }
  let text = read_or_empty(diary)?
  let lines = text.split("\n")
  let complete = lines.len() - 1
  while forwarded < complete {
    unix.write_all_fd(out, bytes.from_text(f"{lines[forwarded]}\n"))
    forwarded += 1
  }
  Ok(())
}

proc guest_main() {
  linux.mount(b"proc", p"/proc", fstype: "proc")
  linux.mount(b"sysfs", p"/sys", fstype: "sysfs")
  linux.mount(b"devtmpfs", p"/dev", fstype: "devtmpfs")
  for name in MODULE_NAMES {
    linux.insmod(fp"/modules/{name}")
  }
  wait_for(p"/dev/vda")
  wait_for(p"/dev/vdb")
  linux.mount(b"/dev/vda", p"/mnt/store", fstype: "ext4")
  linux.mount(b"/dev/vdb", p"/mnt/ledger", fstype: "ext4")
  let store = p"/mnt/store/s.xd"
  let ledger = p"/mnt/ledger/books.db"
  check_before(store)
  run_owner(store, ledger)
  check_after(store, ledger)
  Ok(())
}

proc mkfs_ext4() -> Result[Path, Error] {
  if let Ok(found) = process.which("mkfs.ext4") { return Ok(found) }
  for candidate in [p"/sbin/mkfs.ext4", p"/usr/sbin/mkfs.ext4"] {
    return Ok(candidate) when candidate.exists()
  }
  fail "mkfs.ext4 is not on PATH or in /sbin"
}

proc make_disk(path: Path, sectors: Int, mkfs: Path) {
  let file = fs.open_file(path, writable: true, create: true)?
  file.resize(sectors * 512)
  file.close()
  run $mkfs -q $path
  Ok(())
}

proc build_initramfs(dir: Path, source: Path, xsh: Path, modules_root: Path, wanted: List[Str], unsafe: Bool) -> Result[Path, Error] {
  let image = dir / "initramfs"
  image.mkdir()
  for sub in ["dev", "proc", "sys", "tmp", "run", "modules", "mnt"] {
    (image / sub).mkdir()
  }
  (image / "mnt" / "store").mkdir()
  (image / "mnt" / "ledger").mkdir()
  let _ = fs.copy_tree(source / "xd", image / "xd")?
  let _ = fs.copy_tree(source / "fixtures", image / "fixtures")?
  let _ = (source / "xsht-config.ini").copy(to: image / "xsht-config.ini")?
  let _ = (source / "dev/reboot.xsh").copy(to: image / "reboot.xsh")?
  fs.install(xsh, image / "xsh", 0o755)
  let encoded = json.encode(wanted)?
  (image / "expected.json").write(encoded)
  for i in range(MODULE_NAMES.len()) {
    archive.decompress(modules_root / MODULE_SOURCES[i], image / "modules" / MODULE_NAMES[i], .Gzip)
  }
  if unsafe {
    let code = image / "xd/runtime.xsh"
    let text = code.read_text()?
    assert text.split("PRAGMA synchronous = FULL").len() == 2
    code.write(text.replace("PRAGMA synchronous = FULL", with: "PRAGMA synchronous = OFF"))
  }
  let initramfs = dir / "initramfs.gz"
  archive.create(
    initramfs, image,
    [p"dev", p"proc", p"sys", p"tmp", p"run", p"modules", p"mnt", p"xd", p"fixtures",
     p"xsht-config.ini", p"expected.json", p"reboot.xsh", p"xsh"],
    .Cpio, compression: .Gzip,
  )
  Ok(initramfs)
}

proc endure(
  dir: Path, seed: Int, unsafe: Bool, kernel: Path, initramfs: Path, qemu: Path, mkfs: Path,
) -> Result[Toll, Error] {
  let store_image = dir / f"disk-{seed}-0.img"
  let ledger_image = dir / f"ledger-{seed}.img"
  make_disk(store_image, STORE_SECTORS, mkfs)
  make_disk(ledger_image, LEDGER_SECTORS, mkfs)
  var luck = seed
  var cuts = 0
  var boots = 0
  var known = 0
  var done = false
  while !done {
    boots += 1
    assert boots < 300, "the campaign does not end"
    luck = (luck * 1103515245 + 12345) % 2147483648
    let cutting = cuts < CUTS_PER_CAMPAIGN
    let goal = 1 + luck / 65536 % 4
    let serial = dir / f"serial-{seed}-{boots}.log"
    let diary = dir / f"diary-{seed}-{boots}.log"
    let qout = dir / f"qemu-out-{seed}-{boots}.log"
    let qerr = dir / f"qemu-err-{seed}-{boots}.log"
    let append = "console=ttyS0 quiet panic=-1 rdinit=/xsh -- /reboot.xsh"
    let qargs = [
      "-enable-kvm", "-cpu", "host", "-smp", "2", "-m", "512M", "-display", "none", "-no-reboot",
      "-nic", "none", "-monitor", "none", "-kernel", f"{kernel}", "-initrd", f"{initramfs}",
      "-append", append,
      "-drive", f"file={store_image},if=virtio,format=raw,cache=writeback",
      "-drive", f"file={ledger_image},if=virtio,format=raw,cache=writeback",
      "-serial", f"file:{serial}", "-serial", f"file:{diary}",
    ]
    let guest = spawn run $qemu @qargs > $qout 2> $qerr ?
    var reaped = false
    defer {
      if !reaped { let _ = try { process.kill(guest.pid, "KILL")? } }
    }
    var verified = false
    var ended = false
    var ok_exit = false
    var reached = false
    var loss = false
    let begun = time.monotonic()?
    while !ended and !reached and !loss {
      let done_boot = process.wait_timeout([guest], 2ms)?
      if done_boot != null {
        ended = true
        ok_exit = done_boot.status.ok
        reaped = true
        break
      }
      let serial_text = read_or_empty(serial)?
      if !verified {
        let mark = find_mark(serial_text, "XD_VERIFY")
        if mark.kind != "" {
          if mark.kind == "ok" or mark.kind == "absent" {
            let seq = if mark.kind == "ok" { mark.seq } else { 0 }
            if seq < known {
              if unsafe and cuts > 0 {
                loss = true
              } else {
                assert false, f"cut {cuts} lost commit {known}: the store recovered at {seq}"
              }
            } else {
              verified = true
            }
          } else if mark.kind == "broken" {
            if unsafe and cuts > 0 {
              loss = true
            } else {
              assert false, f"cut {cuts} broke a store law: {diagnose(serial, qerr)?}"
            }
          } else if mark.kind == "fail" {
            if unsafe and cuts > 0 {
              loss = true
            } else {
              assert false, f"cut {cuts} left a store that does not open: {diagnose(serial, qerr)?}"
            }
          }
        }
      } else if cutting {
        if diary_entries(read_or_empty(diary)?).len() >= goal { reached = true }
      }
      assert time.monotonic()? - begun < TIMEOUT_NANOS, f"the guest did not settle: {diagnose(serial, qerr)?}"
    }
    if loss {
      let _ = try { process.kill(guest.pid, "KILL")? }
      let _ = wait guest
      reaped = true
      return Ok(Toll(cuts:, boots:, lost: 1))
    }
    if reached and !ended {
      time.sleep(luck / 1024 % 5 * 1ms)
      let done_boot = process.wait_timeout([guest], 0ms)?
      if done_boot != null {
        ended = true
        ok_exit = done_boot.status.ok
        reaped = true
      }
    }
    if ended {
      let final_text = read_or_empty(serial)?
      let entries = read_or_empty(diary)? |> diary_entries(_)
      for n in entries {
        if n > known { known = n }
      }
      let result = find_mark(final_text, "XD_RESULT")
      let final = find_mark(final_text, "XD_FINAL")
      if unsafe {
        if cuts > 0 and (!ok_exit or result.kind != "ok" or final.kind != "ok") {
          return Ok(Toll(cuts:, boots:, lost: 1))
        }
        assert ok_exit and result.kind == "ok" and final.kind == "ok", f"the unflushed guest failed before its result: {diagnose(serial, qerr)?}"
        assert false, "an unflushed store survived every cut, so this test proves nothing"
      }
      assert ok_exit, f"qemu failed: {diagnose(serial, qerr)?}"
      assert result.kind == "ok", f"the guest did not finish the workload: {diagnose(serial, qerr)?}"
      assert final.kind == "ok", f"the final state check failed: {diagnose(serial, qerr)?}"
      assert final.seq >= known, f"the last commit {known} did not survive: the store is at {final.seq}"
      done = true
    } else {
      let _ = try { process.kill(guest.pid, "KILL")? }
      let _ = wait guest
      reaped = true
      let entries = read_or_empty(diary)? |> diary_entries(_)
      for n in entries {
        if n > known { known = n }
      }
      cuts += 1
    }
  }
  Ok(Toll(cuts:, boots:, lost: 0))
}

proc host_main(arguments: List[Str]) {
  let requested = fp"{arguments[0]}"
  let present = requested.exists()?
  assert !present, f"{requested} already exists; use a fresh directory"
  requested.mkdir()
  let dir = requested.resolve()?
  let unsafe = arguments[1..] == ["unsafe"]
  let source = fs.cwd()?
  let xsh = process.which("xsh")?
  let mkfs = mkfs_ext4()?
  let kernel = fp"{env.get_or("XD_KERNEL", "/boot/vmlinuz-lts")?.trim()}"
  let modules_root = fp"{env.get_or("XD_MODULES", "/lib/modules/7.3.10-0-lts/kernel")?.trim()}"
  assert kernel.exists()?, f"no kernel at {kernel}"
  assert modules_root.exists()?, f"no modules at {modules_root}"
  let configured = env.get_or("XD_QEMU", "")?.trim()
  let qemu_name = if configured == "" { "qemu-system-x86_64" } else { configured }
  let qemu = if qemu_name.split("/").len() == 1 { process.which(qemu_name)? } else { fp"{qemu_name}" }
  assert qemu.exists()?, f"no qemu at {qemu}"

  let work = [w for w in consumers.all() if w.name == "campaign"][0]
  let calm = drive.ledger()?
  let _ = drive.play(work, dir / "calm.xd", calm, [])?
  let wanted = drive.result(dir / "calm.xd", calm)?
  calm.close()

  let initramfs = build_initramfs(dir, source, xsh, modules_root, wanted, unsafe)?
  if unsafe {
    let toll = endure(dir, 1, true, kernel, initramfs, qemu, mkfs)?
    assert toll.lost > 0, "an unflushed store survived every cut, so this test proves nothing"
    print f"unsafe store: loss noticed at cut {toll.cuts}"
  } else {
    var cuts = 0
    var boots = 0
    for seed in range(1, CAMPAIGNS + 1) {
      let toll = endure(dir, seed, false, kernel, initramfs, qemu, mkfs)?
      cuts += toll.cuts
      boots += toll.boots
    }
    assert cuts >= MINIMUM_CUTS, f"only {cuts} cuts"
    print f"{cuts} power cuts in {CAMPAIGNS} campaigns over {boots} boots, no acknowledged commit lost, same results as without them"
  }
  Ok(())
}

if process.current_pid()? == 1 {
  match guest_main() {
    Ok(_) => (),
    Err(error) => {
      let encoded = json.encode(error.message)?
      print f"XD_INIT_FAIL {encoded}"
    }
  }
  io.flush_stdout()
  time.sleep(200ms)
  match linux.poweroff() {
    Ok(_) => (),
    Err(_) => {
      let _ = linux.reboot()
    }
  }
} else {
  host_main(args)
}
