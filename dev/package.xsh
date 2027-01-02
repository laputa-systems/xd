##! Pack the xd module tree (`xd/*.xsh` and `xd.xsh`) at HEAD for a consumer to ship, and verify the tarball.
##!
##!   xsh dev/package.xsh [--xsh PATH]
##!
##! Writes `out/xd-modules-<12 hex of HEAD>.tar.xz` (built from `git archive HEAD`, never the working tree),
##! its `.sha256`, and `out/xd-modules-<sha>.files.sha256` (one sha256 per file). Then unpacks the tarball into
##! a fresh directory, checks every manifest line, and runs a probe that loads `xd.delegate` from it and drives
##! a `xd.lease` claim plus `xd.xsh check` with PATH's `xsh` (the pinned runtime), and with `--xsh PATH` too
##! when given (a consumer's packaged runtime). The tarball's top level is `xd/` and `xd.xsh`, so its unpack
##! directory is the `XSH_MODULE_PATH` entry.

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

proc verify(archive: Path, digest: Str, manifest: List[Str], xsh: Path, expected: Str, label: Str) {
  fail f"{label}: the archive digest changed while verifying" unless hash.digest_file(archive, "sha256")?.hex() == digest
  tempdir scratch {
    let unpacked = scratch / "modules"
    unpacked.mkdir()
    let _ = say(["tar", "-xJf", archive.display(), "-C", unpacked.display()])?
    for line in manifest {
      let split = line.split("  ")
      if split.len() != 2 { fail f"{label}: bad manifest line {line}" }
      let name = split[1]
      if hash.digest_file(unpacked / name, "sha256")?.hex() != split[0] {
        fail f"{label}: the unpacked {name} does not match its manifest digest"
      }
    }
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
      let done = run.capture --text --timeout=60s env XSH_MODULE_PATH=$unpacked XSH_PREPARED_CACHE=off $xsh $probe $store
      if done.status.exit_code()? != 0 { fail f"{label} probe failed:\n{done.stderr}" }
      let checked = run.capture --text --timeout=30s env XSH_MODULE_PATH=$unpacked XSH_PREPARED_CACHE=off $xsh $unpacked/xd.xsh check $store
      if checked.status.exit_code()? != 0 { fail f"{label} xd.xsh failed:\n{checked.stderr}" }
      assert "\"integrity\":\"ok\"" in checked.stdout, f"{label} xd.xsh check printed {checked.stdout}"
      done.stdout.trim()
    }?
    assert ran == f"{expected} held h1", f"{label} probe printed {ran}, not {expected} held h1"
    print f"verified {label}: {xsh} drives xd.lease from the unpacked tarball and xd.xsh checks the store"
  }
}

let extra = args.len() >= 2 and args[0] == "--xsh"
if args.len() >= 1 and !extra { eprint "usage: xsh dev/package.xsh [--xsh PATH]"; exit 2 }
let pinned = process.which("xsh")?
let asked = run.capture --text --timeout=30s git rev-parse --verify HEAD
if asked.status.exit_code()? != 0 { eprint "dev/package.xsh: this checkout has no HEAD commit to package"; exit 2 }
let rev = asked.stdout
let short = rev.trim()[0..12]
let out = fs.cwd()? / "out"
out.mkdir()
let expected = f"w_{hash.sha256(bytes.from_text("/work/package-probe")).hex()[..48]}"
# Staged on the repository's own filesystem so the final rename is a same-device atomic replace.
let scratch = fs.cwd()? / ".work/tmp"
let _ = scratch.mkdir()
tempdir stage at scratch / f"package-{process.current_pid()?}" {
  let root = stage / "xd-root"
  root.mkdir()
  # The archive is built from HEAD so the packed bytes are exactly what the revision names. `-p` keeps member modes
  # independent of the caller's umask.
  let _ = say(["sh", "-c", f"git archive HEAD xd xd.xsh | tar -xp -C '{root}'"])?
  let tree = root / "xd"
  var names = ["xd.xsh"]
  var manifest = [f"{hash.digest_file(root / "xd.xsh", "sha256")?.hex()}  xd.xsh"]
  for child in fs.children(tree)? {
    if child.name.ends_with(".xsh") {
      names = [@names, f"xd/{child.name}"]
      manifest = [@manifest, f"{hash.digest_file(child.path, "sha256")?.hex()}  xd/{child.name}"]
    }
  }
  let ordered = manifest |> sort()
  let packed = stage / "xd-modules.tar.xz"
  let _ = say(["env", "COPYFILE_DISABLE=1", "tar", "--no-xattrs", "-cJf", packed.display(), "-C", root.display(), @names |> sort()])?
  let digest = hash.digest_file(packed, "sha256")?.hex()
  verify(packed, digest, ordered, pinned, expected, "pinned xsh")
  if extra { verify(packed, digest, ordered, fp"{args[1]}", expected, "consumer xsh") }
  let archive = out / f"xd-modules-{short}.tar.xz"
  packed.rename(to: archive, overwrite: true)
  (out / f"xd-modules-{short}.tar.xz.sha256").write_atomic(f"{digest}  {archive.name}\n")
  (out / f"xd-modules-{short}.files.sha256").write_atomic((ordered |> join("\n")) + "\n")
  print (json.encode({archive: archive.display(), sha256: digest, bytes: (fs.stat(archive)?).size})?)
}
