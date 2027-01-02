##! Pack the xd module tree (`xd/*.xsh` and `xd.xsh`) for a consumer to ship, and verify the tarball.
##!
##!   xsh dev/package.xsh [--xsh PATH]
##!
##! Writes `out/xd-modules-<12 hex of HEAD>.tar.xz` and its `.sha256`, unpacks the tarball into a fresh
##! directory and runs a probe that loads `xd.delegate` from it with the pinned `xsh` (or PATH's `xsh` when
##! `--xsh` is given, for checking a consumer's packaged runtime). The tarball's top level is `xd/` and
##! `xd.xsh`, so its unpack directory is the `XSH_MODULE_PATH` entry.

use bytes
use fs
use hash
use json
use process

proc say(argv: List[Str]) -> Result[Str, Error] {
  let command = argv.require(NonEmpty[Str])?
  let ran = run.capture --text --timeout=120s @command
  if ran.status.exit_code()? != 0 { fail f"command failed: {argv.join(" ")}\n{ran.stderr}" }
  Ok(ran.stdout)
}

proc verify(archive: Path, program: Path, expected: Str, label: Str) {
  tempdir scratch {
    let unpacked = scratch / "modules"
    unpacked.mkdir()
    let _ = say(["tar", "-xJf", archive.display(), "-C", unpacked.display()])?
    let probe = scratch / "probe.xsh"
    probe.write(r"""use json
use time
use xd.delegate
use xd.model
use xd.runtime
let store = fp"{args[0]}"
let name = delegate.lease_name("/work/package-probe")
let owner = runtime.open(store, delegate.kinds())?
let input = delegate.LeaseInput(v: 1, cwd: "/work/package-probe", holder: "h1", target: "/work/t", base: "0123456789abcdef0123456789abcdef01234567", writable: ["src"], branch: "lane-1", scope_ok: true, reason: null)
let _ = runtime.submit(owner.db, model.Child(name:, kind: delegate.LEASE_KIND, version: 1, input:), time.now())?
let _ = delegate.drive(owner, name, delegate.Options(stop_on_idle: true, store_path: null))?
let row = runtime.inspect(owner.db, name)?
let state = json.decode(row?.checkpoint ?? "null")?.require(delegate.LeaseState)?
print f"{name} {state.state} {state.holder ?? "-"}"
runtime.close(owner)
""")
    let store = scratch / "probe.xd"
    let ran = cd (scratch) {
      let done = run.capture --text --timeout=60s env XSH_MODULE_PATH=$unpacked XSH_PREPARED_CACHE=off $program $probe $store
      if done.status.exit_code()? != 0 { fail f"{label} probe failed:\n{done.stderr}" }
      let checked = run.capture --text --timeout=30s env XSH_MODULE_PATH=$unpacked XSH_PREPARED_CACHE=off $program $unpacked/xd.xsh check $store
      if checked.status.exit_code()? != 0 { fail f"{label} xd.xsh failed:\n{checked.stderr}" }
      assert "\"integrity\":\"ok\"" in checked.stdout, f"{label} xd.xsh check printed {checked.stdout}"
      done.stdout.trim()
    }?
    assert ran == f"{expected} held h1", f"{label} probe printed {ran}, not {expected} held h1"
    print f"verified {label}: {program} drives xd.lease from the unpacked tarball and xd.xsh checks the store"
  }
}

let extra = args.len() >= 2 and args[0] == "--xsh"
if args.len() >= 1 and !extra { eprint "usage: xsh dev/package.xsh [--xsh PATH]"; exit 2 }
let program = if extra { fp"{args[1]}" } else { process.which("xsh")? }
let rev = (say(["git", "rev-parse", "HEAD"])?).trim()
let short = rev[0..12]
let out = fs.cwd()? / "out"
out.mkdir()
let archive = out / f"xd-modules-{short}.tar.xz"
let stage = fs.cwd()? / ".work/tmp" / f"package-{process.current_pid()?}"
stage.mkdir()
let root = stage / "xd-root"
root.mkdir()
let tree = root / "xd"
tree.mkdir()
var names = ["xd.xsh"]
var manifest = [f"{hash.digest_file(fs.cwd()? / "xd.xsh", "sha256")?.hex()}  xd.xsh"]
for child in fs.children(fs.cwd()? / "xd")? {
  if child.name.ends_with(".xsh") {
    let _ = fs.copy_file(child.path, tree / child.name)?
    names = [@names, f"xd/{child.name}"]
    manifest = [@manifest, f"{hash.digest_file(child.path, "sha256")?.hex()}  xd/{child.name}"]
  }
}
let _ = fs.copy_file(fs.cwd()? / "xd.xsh", root / "xd.xsh")?
let _ = say(["env", "COPYFILE_DISABLE=1", "tar", "-cJf", archive.display(), "-C", root.display(), @names |> sort()])?
let digest = hash.digest_file(archive, "sha256")?.hex()
(out / f"xd-modules-{short}.tar.xz.sha256").write(f"{digest}  {archive.name}\n")
# Per-file digests are independent of the tar metadata, so a consumer can pin them on any host.
let listing = (manifest |> sort() |> join("\n")) + "\n"
(out / f"xd-modules-{short}.files.sha256").write(listing)
let expected = f"w_{hash.sha256(bytes.from_text("/work/package-probe")).hex()[..48]}"
verify(archive, program, expected, "pinned xsh")
if extra { verify(archive, process.which("xsh")?, expected, "PATH xsh") }
print (json.encode({archive: archive.display(), sha256: digest, bytes: (fs.stat(archive)?).size})?)
