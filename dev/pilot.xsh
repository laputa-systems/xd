##! Controlled fleet pilot in one isolated namespace: real usr admission, claims, leases and a real bounded
##! worker, compared with the real incumbent usr coordinator and FX worker.
##!
##!   xsh dev/pilot.xsh --check-deps
##!   xsh dev/pilot.xsh --namespace DIR [--scenarios a,b,...] [--all] [--evidence FILE]
##!                    [--usr-src DIR] [--xfx-src DIR] [--xfx-rev REV]
##!
##! Run it from an xd checkout with the pinned pair on PATH:
##!
##!   eval "PATH=$(dev/acquire):$PATH"
##!   xsh dev/pilot.xsh --check-deps
##!   xsh dev/pilot.xsh --all --namespace ~/tmp/xd-d6/run1
##!
##! Everything happens below DIR, which must not exist yet: a private HOME per lab, a copied usr checkout
##! and a copied xd tree, an xfx checkout exported from git and its relocatable artifact built with the
##! running xsh, a private SYNC_XSH_CACHE seeded from the host cache, scratch Git repositories with one lane
##! worktree each, and `<repo>/.work/worker-bridge` state. Nothing reads or writes production ~/.local/bin,
##! ~/.local/state, a real repository or ~/.fx, and nothing here contacts a provider: the only model is a
##! scripted OpenAI chat-completions server on 127.0.0.1. The runner's checkout is only copied, never changed.
##!
##! Each scenario runs the real incumbent path and the pilot path:
##!
##!   baseline           usr start/status with the released FX 0.0.21 worker vs the same usr path launching the
##!                      real `xfx acp` artifact through a lab-only wrapper and a lab-only copy of fx_worker
##!                      (tools list, MAX_STEPS=20, WALL_MS=120000, omlx loopback provider)
##!   coordinator_kill   kill the usr MCP server owner mid-turn and hand off to a second owner; vs SIGKILL the
##!                      xd owner process while its provider request is in flight, restart, reconcile unknown
##!                      and resolve not-applied so the turn retries and ends like a calm run
##!   worker_disconnect  kill the FX ACP child mid-turn and resume; vs kill the XFX ACP child mid-turn and resume
##!   duplicate_result   usr owner endpoint steer command id twice; vs xd runtime signal/submit/settle twice
##!   stale_owner        usr owner generation stale-target refusals and handoff; vs an old xd owner view and
##!                      effect captured before takeover (and a killed owner's captured ones) refused with Fenced
##!   pending_approval   usr shell_guard allow and deny decisions through a lab usr-hook; vs xd Await on
##!                      permit-<sha48> signalled with xd.xsh after the owner was killed and restarted
##!   uncertain_effect   kill the usr worker tree after a shell side effect and observe unknown_or_interrupted;
##!                      vs SIGKILL an xd owner mid-shell, unknown effect, xd.xsh resolve applied and not-applied
##!
##! The incumbent usr worker is the released FX 0.0.21 binary (usr's own pin: sha 689b2a5a on linux-x64,
##! dd461d7f on darwin-arm64), configured like usr's bridge-fx test: the copied checkout's policy_data.xsh
##! points FxGo and baseUrl at the loopback server, policy_json.xsh drops the login command, and
##! session_record.xsh and fx_worker.xsh accept provider `omlx`. The pilot worker is the real xfx artifact
##! from the xfx commit that shares the common XSH pin: `xfx acp` is the worker entrypoint and the D4
##! xd_driver owner is the separate durable path. Lab-only changes in the copied checkout: the wrapper at
##! $HOME/.local/bin/fx answers `--version` with 0.0.21 and `hook` with exit 0 and execs the xfx artifact, the
##! copied policy_data.xsh pins the wrapper's sha in place of FX's, and the copied fx_worker.xsh adds the
##! writer tools list and lowers MAX_STEPS to 20 and WALL_MS to 120000. None of this touches the usr or xfx
##! repositories. Real host admission is used when a lab copy of agent-admit runs in a leaf on this host;
##! otherwise USR_ADMISSION=off as usr's own tests do, and each scenario line says which was used.
##!
##! Not covered: a live provider turn (the only model is scripted), the Pi worker, macOS host admission, and
##! the durable xd path inside ACP (the xd owner is a separate pilot path, not a usr ACP worker).
##!
##! Each selected scenario prints one line `d6 NAME pilot=pass|fail incumbent=pass|fail ... result=pass|fail`,
##! appends JSONL records to the evidence file, and the exit status is 0 only when every selected scenario
##! passed.

use bytes
use env
use fixtures.pilot
use fs
use hash
use json
use net
use process
use time
use unix
use xd.model
use xd.runtime as xdrt

const SCENARIOS = ["baseline", "coordinator_kill", "worker_disconnect", "duplicate_result", "stale_owner", "pending_approval", "uncertain_effect"]
const ROUTES = ["codex", "codex-bridge-worker", "fx", "fx-worker", "opencode-go", "openrouter", "vercel-token-pass"]
const ENABLED = ["fx", "fx-worker", "opencode-go"]
const XFX_DEFAULT = "ecbd186d4744baf7c41ac82f1482907071f65b92"
const USR_DEFAULT = "1ec3e4215d4f5e2a60fc29f5590baead0e47f243"
const XMCP_SHA = "5a3a2660d4c753d26903ddb1c12cc4170b0d530cb4f9765d1a3038bac010daeb"
const FX_DIGESTS: Map[Str] = {
  "darwin-arm64": "dd461d7fc59a1bb9c5ce2be2c2da88ded36b106a4bdcb491d6a39305dfb67597",
  "linux-arm64": "b4498250ac69aca70e6cecc450cb261e789aaaaf7903def1add8c3458dd2706e",
  "linux-x64": "689b2a5a3158c272019575c345a5735f172e3e1e64352b5a851f5d6abed30845",
}
const RULE = r"""#!/bin/sh
case "$(cat)" in *rule-denied*) printf '%s' '{"hookSpecificOutput":{"permissionDecision":"deny","permissionDecisionReason":"d6 lab rule"}}' ;; esac
"""
const USAGE = """usage: xsh dev/pilot.xsh --check-deps
       xsh dev/pilot.xsh --namespace DIR [--scenarios a,b,...] [--all] [--evidence FILE] [--usr-src DIR] [--xfx-src DIR] [--xfx-rev REV]"""

type Said = {code: Int, out: Str, err: Str}
type Target = {artifact: Str, triple: Str, policy: Str}
type Ns = {
  root: Path, home: Path, labs: Path, cache: Path, tmp: Path, usr: Path, xfx_src: Path, xfx: Path, xd: Path,
  xsh: Path, xsh_version: Str, target: Target, usr_sha: Str, xfx_sha: Str, xd_sha: Str, fx_sha: Str, usr_xsh: Str,
  artifact: Path, artifact_sha: Str, artifact_bytes: Int, admission: Str, cache_seeded: Bool, evidence: Path,
}
type Lab = {ns: Ns, name: Str, root: Path, checkout: Path, repository: Path, work: Path, state: Path, mode: Str}
type Model = {listener: TcpListener, format: Str, plan: List[pilot.Step], asked: List[Str], held: List[TcpConnection]}
type Server = {handle: ProcessHandle, input: Int, home: Path, out: Path}
type Settled = {model: Model, status: Any}
type Discovery = {owner_id: Str, owner_generation: Int, pid: Int, socket: Str}
type ProbeView = {id: Str, kind: Str, version: Int, input: Any, checkpoint: Any, cancel_reason: Str?, live: Int, revision: Int}
type ProbeEffect = {task: Str, number: Int, key: Str, operation: Str, payload: Any, attempt: Int, probe: Int, fence: Int, ticket: Int, note: Str?}
type ProbeRecord = {generation: Int, identity: Str, view: ProbeView, effect: ProbeEffect}

var live_handles: List[ProcessHandle] = []
var live_labs: List[Lab] = []

proc env_of(name: Str, default: Str) -> Str {
  env.get_or(name, default) ?? default
}

proc home_dir() -> Path {
  fp"{env_of("HOME", "")}"
}

proc say(argv: List[Str]) -> Result[Said, Error] {
  let command = argv.require(NonEmpty[Str])?
  let ran = run.capture --text --timeout=180s @command
  Ok(Said(code: ran.status.exit_code() ?? -1, out: ran.stdout, err: ran.stderr))
}

proc one_line(ns: Ns, text: Str) -> Str {
  let flat = text.trim().replace(ns.root.display(), with: "$NS").replace("\n", with: " ")
  if flat.byte_len() > 300 { flat.byte_slice(0, length: 300) } else { flat }
}

proc emit(ns: Ns, scenario: Str, component: Str, kind: Str, data: Map[Any]) {
  var record: Map[Any] = {t: "d6", scenario: scenario, component: component, kind: kind}
  for {key, value} in data { record[key] = value }
  let line = json.encode(record)?.replace(ns.root.display(), with: "$NS") + "\n"
  let fd = unix.open_fd(ns.evidence, write: true, flags: ["append"])?
  unix.write_all_fd(fd, bytes.from_text(line))
  unix.close_fd(fd)
  Ok(())
}

proc replace_once(location: Path, old: Str, next: Str) {
  let text = location.read_text()?
  assert text.split(old).len() == 2, f"the lab patch does not match once in {location.name()}: {old}"
  location.write(text.replace(old, with: next))
  Ok(())
}

proc git_at(dir: Path, words: List[Str]) -> Result[Said, Error] {
  say(["git", "-c", "user.name=t", "-c", "user.email=t@example.invalid", "-C", dir.display(), @words])
}

proc git_ok(dir: Path, words: List[Str]) -> Result[Str, Error] {
  let ran = git_at(dir, words)?
  assert ran.code == 0, f"git {words.join(" ")} failed: {ran.err.trim()}"
  Ok(ran.out.trim())
}

proc target_of_host() -> Result[Target, Error] {
  let sm = (run.text uname -sm).trim()
  return Ok(Target(artifact: "linux-x64", triple: "x86_64-unknown-linux-musl", policy: "linux-x64")) when sm == "Linux x86_64"
  return Ok(Target(artifact: "linux-arm64", triple: "aarch64-unknown-linux-musl", policy: "linux-arm64")) when sm == "Linux aarch64" or sm == "Linux arm64"
  return Ok(Target(artifact: "darwin-arm64", triple: "aarch64-apple-darwin", policy: "darwin-arm64")) when sm == "Darwin arm64"
  fail f"no pinned XSH or xfx artifact for host: {sm}"
}

proc export_tree(repo: Path, rev: Str, paths: List[Str], dest: Path) {
  dest.mkdir()
  let listed = paths.join(" ")
  let ran = run.capture --text --timeout=120s sh -c f"git -C '{repo}' archive '{rev}' {listed} | tar -x -C '{dest}'"
  assert ran.status.ok, f"cannot export {repo.name()} at {rev}: {ran.stderr}"
  Ok(())
}

proc runtime_digest(lock: Path, triple: Str) -> Result[Str, Error] {
  var digest = ""
  for line in lock.lines()? {
    let parts = line.split(" ")
    if parts.len() == 5 and parts[0] == triple { digest = parts[3] }
  }
  assert digest != "", f"no runtime pin for {triple} in {lock.name()}"
  Ok(digest)
}

proc seed_cache(lock: Path, triple: Str, cache: Path) -> Result[Bool, Error] {
  let digest = runtime_digest(lock, triple)?
  let source = home_dir() / ".cache/usr-xsh" / digest
  return Ok(false) unless source.exists() ?? false
  let _ = fs.copy_file(source, cache / digest)?
  (cache / digest).chmod(0o755)
  cache.chmod(0o700)
  Ok(true)
}

proc find_fx() -> Result[Path, Error] {
  let candidate = home_dir() / ".local/bin/fx"
  return Ok(candidate) when candidate.exists() ?? false
  process.which("fx")
}

proc check_deps(usr: Path, xfx: Path) -> Result[Int, Error] {
  let home = home_dir()
  var checks: Map[Any] = {}
  let xsh_state = if let Ok(found) = process.which("xsh") {
    let said = say([found.display(), "--version"])?
    said.code == 0 and "xsh" in said.out
  } else {
    false
  }
  checks["xsh"] = if xsh_state { "ok" } else { "missing" }
  checks["xsht"] = if process.which("xsht") is Ok(_) { "ok" } else { "missing" }
  checks["git"] = if process.which("git") is Ok(_) { "ok" } else { "missing" }
  checks["usr"] = if (usr / "tools/subagent-bridge/src/fx_worker.xsh").exists() ?? false { "ok" } else { "missing" }
  checks["xfx_checkout"] = if ((xfx / "src/main.xsh").exists() ?? false) and ((xfx / "conformance/x3/xmcp-modules.zip").exists() ?? false) { "ok" } else { "missing" }
  let fx_state = if let Ok(fx) = find_fx() {
    if fx.exists() ?? false {
      let target = target_of_host()?
      let digest = hash.digest_file(fx, "sha256")?.hex()
      let said = say([fx.display(), "--version"])?
      digest == FX_DIGESTS[target.policy] and said.code == 0 and said.out.trim() == "0.0.21"
    } else {
      false
    }
  } else {
    false
  }
  checks["fx"] = if fx_state { "ok" } else { "missing" }
  let bwrap_state = if let Ok(found) = process.which("bwrap") {
    found.exists() ?? false
  } else {
    (home / ".local/bin/bwrap").exists() ?? false
  }
  checks["bwrap"] = if bwrap_state { "ok" } else { "missing" }
  let admit = usr / "dotfiles/base/.local/bin/agent-admit"
  let admit_state = if admit.exists() ?? false {
    let probe = home / "tmp-d6-probe"
    if probe.exists() ?? false { let _ = probe.remove() }
    let said = say(["env", "-i", f"HOME={probe}", "PATH=/usr/local/bin:/usr/bin:/bin", f"TMPDIR={home}", "/bin/sh", admit.display(),
                    "--class", "agent", "--name", "d6-check", "--memory-max", "4G", "--pids-max", "4096", "--", "/bin/sh", "-c", "true"])?
    let _ = fp"{env_of("USR_ADMISSION_TREE", "/sys/fs/cgroup/experimental")}/agent/d6-check".remove_dir()
    said.code == 0
  } else { false }
  checks["agent_admit"] = if admit_state { "ok" } else { "missing" }
  let loop_state = if let Ok(listener) = net.listen("127.0.0.1", 0) {
    let _ = listener.close()
    true
  } else {
    false
  }
  checks["loopback"] = if loop_state { "ok" } else { "missing" }
  checks["tar"] = if process.which("tar") is Ok(_) { "ok" } else { "missing" }
  checks["xz"] = if process.which("xz") is Ok(_) { "ok" } else { "missing" }
  print (json.encode(checks)?)
  var bad = 0
  for value in checks.values() {
    if value != "ok" { bad += 1 }
  }
  Ok(if bad == 0 { 0 } else { 1 })
}

proc owner_admit_probe(ns: Ns) -> Result[Bool, Error] {
  return Ok(false) when ns.target.policy == "darwin-arm64"
  let admit = ns.usr / "dotfiles/base/.local/bin/agent-admit"
  return Ok(false) unless admit.exists() ?? false
  let probe = ns.tmp / "admit-probe"
  probe.mkdir()
  let leaf = f"d6-lab-{process.current_pid()?}"
  let said = say(["env", "-i", f"HOME={probe}", "PATH=/usr/local/bin:/usr/bin:/bin", f"TMPDIR={ns.tmp}", "/bin/sh",
                  admit.display(), "--class", "agent", "--name", leaf, "--memory-max", "4G", "--pids-max", "4096", "--", "/bin/sh", "-c", "true"])?
  drop_leaf(leaf)
  Ok(said.code == 0)
}

proc build_namespace(dir: Path, usr_src: Path, xfx_src_repo: Path, xfx_rev: Str, evidence_file: Str) -> Result[Ns, Error] {
  assert !(dir.exists() ?? false), f"the namespace {dir} already exists; remove it or pick a fresh one"
  let checkout = fs.cwd()?
  assert (checkout / "xd/runtime.xsh").exists() ?? false, "run this from an xd checkout"
  let target = target_of_host()?
  let xsh = process.which("xsh")?
  let version_said = say([xsh.display(), "--version"])?
  assert version_said.code == 0, "xsh --version failed"
  let xsh_version = version_said.out.trim()
  let root = path.absolute(dir)?
  root.mkdir()
  let home = root / "home"
  let labs = root / "labs"
  let cache = root / "cache/usr-xsh"
  let tmpdir = root / "tmp"
  let usr = root / "usr"
  let xfx_src = root / "xfx-src"
  let xfx = root / "xfx"
  let xd = root / "xd"
  for each in [home, labs, tmpdir, cache, xfx_src, xfx] { each.mkdir() }
  cache.chmod(0o700)
  let wanted_evidence = if evidence_file == "" { root / "evidence.jsonl" } else { fp"{evidence_file}" }
  let evidence = path.absolute(wanted_evidence)?
  if !(evidence.parent().exists() ?? false) { evidence.parent().mkdir() }
  evidence.write("")

  var usr_sha = USR_DEFAULT
  let usr_probe = say(["git", "-C", usr_src.display(), "rev-parse", "--is-inside-work-tree"])?
  if usr_probe.code == 0 and usr_probe.out.trim() == "true" {
    let pinned = say(["git", "-C", usr_src.display(), "rev-parse", "--verify", USR_DEFAULT + "^{commit}"])?
    if pinned.code != 0 { usr_sha = (run.text git -C $usr_src rev-parse HEAD).trim() }
    export_tree(usr_src, usr_sha, ["harnesses.json", "bootstrap/xsh-run", "bootstrap/xsh-runtime.lock", "tools/policy",
                                    "tools/subagent-bridge/src", "tools/sync/hosts.json", "dotfiles/base/.fx/hooks.json",
                                    "dotfiles/base/.local/bin/subagent-bridge", "dotfiles/base/.local/bin/agent-admit"], usr)
  } else {
    assert (usr_src / "tools/subagent-bridge/src/fx_worker.xsh").exists() ?? false, f"{usr_src} is neither a git checkout nor an exported usr tree"
    usr_sha = ((usr_src / "REV").read_text() ?? "exported").trim()
    let _ = fs.copy_tree(usr_src, usr, overwrite: false, follow_symlinks: false)?
  }

  var chosen = ""
  let xfx_probe = say(["git", "-C", xfx_src_repo.display(), "rev-parse", "--is-inside-work-tree"])?
  if xfx_probe.code == 0 and xfx_probe.out.trim() == "true" {
    for candidate in [xfx_rev, XFX_DEFAULT, "origin/feat/xsh-common-pin", "HEAD"] {
      continue when chosen != "" or candidate == ""
      let said = say(["git", "-C", xfx_src_repo.display(), "rev-parse", "--verify", candidate + "^{commit}"])?
      if said.code == 0 { chosen = said.out.trim() }
    }
    assert chosen != "", "cannot resolve an xfx commit that shares the 52c07fac XSH pin"
    export_tree(xfx_src_repo, chosen, ["src", "integrations/xd/src", "dev/artifact.xsh", "bootstrap", "conformance/x3/xmcp-modules.zip"], xfx_src)
  } else {
    assert (xfx_src_repo / "src/main.xsh").exists() ?? false, f"{xfx_src_repo} is neither a git checkout nor an exported xfx tree"
    chosen = if xfx_rev != "" { xfx_rev } else { ((xfx_src_repo / "REV").read_text() ?? "exported").trim() }
    let _ = xfx_src.remove_dir()
    let _ = fs.copy_tree(xfx_src_repo, xfx_src, overwrite: false, follow_symlinks: false)?
  }
  let xmcp = hash.digest_file(xfx_src / "conformance/x3/xmcp-modules.zip", "sha256")?.hex()
  assert xmcp == XMCP_SHA, "the exported xfx module archive does not match its pin"

  let artifact = root / "build" / f"xfx-{target.artifact}.tar.xz"
  artifact.parent().mkdir()
  let built = say(["env", "-i", f"HOME={root}", f"TMPDIR={tmpdir}", "PATH=/usr/bin:/bin", xsh.display(),
                   (xfx_src / "dev/artifact.xsh").display(), "--", xfx_src.display(), target.artifact, xsh.display(), artifact.display()])?
  assert built.code == 0, f"the xfx artifact build failed: {one_line_ns(root, built.err)}"
  let unpacked = say(["tar", "-xJf", artifact.display(), "-C", xfx.display()])?
  assert unpacked.code == 0, f"cannot unpack the xfx artifact: {one_line_ns(root, unpacked.err)}"
  assert (xfx / "xfx").exists() ?? false, "the xfx artifact has no launcher"
  let asked = say(["env", "-i", f"HOME={xfx}", f"TMPDIR={tmpdir}", "PATH=/usr/bin:/bin", (xfx / "xfx").display(), "--version"])?
  assert asked.code == 0 and asked.out.trim() == "0.0.21", f"the xfx artifact does not answer 0.0.21: {one_line_ns(root, asked.out + asked.err)}"

  let _ = fs.copy_tree(checkout / "xd", xd / "xd", parents: true, overwrite: false, follow_symlinks: false)?
  (checkout / "xd.xsh").copy(to: xd / "xd.xsh")
  (xd / "owner.xsh").write(pilot.OWNER_SCRIPT)

  var seeded = seed_cache(usr / "bootstrap/xsh-runtime.lock", target.triple, cache)?
  let wanted_digest = runtime_digest(usr / "bootstrap/xsh-runtime.lock", target.triple)?
  if !seeded and hash.digest_file(xsh, "sha256")?.hex() == wanted_digest {
    let _ = fs.copy_file(xsh, cache / wanted_digest)?
    (cache / wanted_digest).chmod(0o755)
    cache.chmod(0o700)
    seeded = true
  }
  assert seeded, f"the pinned XSH runtime for {target.triple} is not cached; run dev/acquire or place {wanted_digest} in ~/.cache/usr-xsh"
  let fx = find_fx()?
  assert fx.exists() ?? false, "the released FX 0.0.21 binary is not installed at ~/.local/bin/fx"
  let fx_sha = hash.digest_file(fx, "sha256")?.hex()
  assert fx_sha == FX_DIGESTS[target.policy], f"the installed FX binary {fx_sha} does not match the 0.0.21 pin for {target.policy}"
  let probe = owner_admit_probe(Ns(root:, home:, labs:, cache:, tmp: tmpdir, usr:, xfx_src:, xfx:, xd:, xsh:, xsh_version:, target:,
    usr_sha: "", xfx_sha: "", xd_sha: "", fx_sha: "", usr_xsh: "", artifact:, artifact_sha: "", artifact_bytes: 0, admission: "", cache_seeded: false, evidence:))?
  let artifact_sha = hash.digest_file(artifact, "sha256")?.hex()
  let artifact_bytes = fs.stat(artifact, follow_symlinks: true)?.size
  let git_said = say(["git", "-C", checkout.display(), "rev-parse", "HEAD"])?
  let xd_sha = if git_said.code == 0 { git_said.out.trim() } else { ((checkout / "REV").read_text() ?? "exported").trim() }
  Ok(Ns(root:, home:, labs:, cache:, tmp: tmpdir, usr:, xfx_src:, xfx:, xd:, xsh:, xsh_version:, target:, usr_sha:, xfx_sha: chosen, xd_sha:,
       fx_sha:, usr_xsh: wanted_digest, artifact:, artifact_sha:,
       artifact_bytes:, admission: if probe { "" } else { "off" }, cache_seeded: seeded, evidence:))
}

proc one_line_ns(root: Path, text: Str) -> Str {
  let flat = text.trim().replace(root.display(), with: "$NS").replace("\n", with: " ")
  if flat.byte_len() > 300 { flat.byte_slice(0, length: 300) } else { flat }
}

proc model_start(format: Str, plan: List[pilot.Step]) -> Result[Model, Error] {
  Ok(Model(listener: net.listen("127.0.0.1", 0)?, format:, plan:, asked: [], held: []))
}

proc read_request(conn: TcpConnection) -> Result[Str, Error] {
  var raw = b""
  while net.parse_request_head(raw)? == null {
    let part = conn.recv(8192, timeout: 10s)?
    assert !part.is_empty(), "the model connection closed before its request head"
    raw = bytes.concat([raw, part])
  }
  guard let head = net.parse_request_head(raw)? else { fail "missing model request" }
  let sizes = [h.value as Int for h in head.headers if h.name.lower() == "content-length"]
  let wanted = if sizes.is_empty() { 0 } else { sizes[0] }
  var body = raw[head.consumed..]
  while body.len() < wanted {
    let part = conn.recv(8192, timeout: 10s)?
    break when part.is_empty()
    body = bytes.concat([body, part])
  }
  body.utf8()
}

proc respond(conn: TcpConnection, body: Str) {
  let head = f"HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\ncontent-length: {bytes.from_text(body).len()}\r\nconnection: close\r\n\r\n"
  conn.send(bytes.concat([bytes.from_text(head), bytes.from_text(body)]), timeout: 10s)
  let _ = conn.close()
  Ok(())
}

proc served(start: Model) -> Result[Model, Error] {
  var asked = start.asked
  var held = start.held
  loop {
    match start.listener.accept(timeout: 20ms) {
      Ok(conn) => {
        let request = read_request(conn)?
        asked += [request]
        let index = asked.len() - 1
        if index >= start.plan.len() {
          held += [conn]
          continue
        }
        let step = start.plan[index]
        if step.kind == "hold" {
          held += [conn]
        } else {
          let parsed = json.decode(request)?.require(Map[Any])?
          let name = parsed.get("model") ?? "local-model"
          respond(conn, pilot.reply_body(start.format, name, step)?)
        }
      }
      Err(.Timeout {..}) => {
        return Ok(Model(listener: start.listener, format: start.format, plan: start.plan, asked:, held:))
      }
      Err(failure) => { return Err(failure) }
    }
  }
}

proc serve_until_asked(start: Model, wanted: Int, limit_ms = 90000) -> Result[Model, Error] {
  var current = start
  let deadline = time.now() + limit_ms
  while current.asked.len() < wanted {
    current = served(current)?
    assert time.now() < deadline, f"the model was asked {current.asked.len()} times, wanted {wanted}"
  }
  Ok(current)
}

proc close_held(start: Model) {
  for conn in start.held { let _ = conn.close() }
  Ok(())
}

proc answer_held(start: Model) -> Result[Model, Error] {
  let index = start.asked.len()
  assert index < start.plan.len(), "no planned reply is left for the held request"
  let step = start.plan[index]
  let model = if start.asked.is_empty() { "local-model" } else { pilot.at(json.decode(start.asked[-1])?, ["model"]) }
  for conn in start.held {
    respond(conn, pilot.reply_body(start.format, model, step)?)
  }
  Ok(Model(listener: start.listener, format: start.format, plan: start.plan, asked: start.asked, held: []))
}

proc lab_create(ns: Ns, name: Str, port: Int, mode: Str) -> Result[Lab, Error] {
  let root = ns.home / name
  let lab = Lab(ns:, name:, root:, checkout: root / "checkout", repository: root / "repository",
                work: root / "repository/.work/wt/a", state: root / "repository/.work/worker-bridge", mode:)
  (root / ".local/bin").mkdir()
  (root / "tmp").mkdir()
  let _ = fs.copy_tree(ns.usr, lab.checkout, parents: true, overwrite: false, follow_symlinks: false)?
  let pd = lab.checkout / "tools/policy/policy_data.xsh"
  replace_once(pd, "baseUrl: \"https://opencode.ai/inference/go/openai/v1\"", f"baseUrl: \"http://127.0.0.1:{port}/v1\"")
  replace_once(pd, "FxGo = \"opencode-go\"", "FxGo = \"omlx\"")
  replace_once(lab.checkout / "tools/policy/policy_json.xsh", "auth: {type: \"command\", command: fx.authCommand}", "auth: {type: \"none\"}")
  replace_once(lab.checkout / "tools/subagent-bridge/src/session_record.xsh", "const FX_WORKER_PROVIDERS = [\"opencode-go\", \"gateway\"]",
               "const FX_WORKER_PROVIDERS = [\"omlx\", \"gateway\"]")
  let fxw = lab.checkout / "tools/subagent-bridge/src/fx_worker.xsh"
  replace_once(fxw, "const PROVIDERS = [\"opencode-go\", GATEWAY]", "const PROVIDERS = [\"omlx\", GATEWAY]")
  let binary = root / ".local/bin/fx"
  if mode == "pilot" {
    let wrapper = "#!/bin/sh\ncase \"$1\" in\n  --version) echo 0.0.21; exit 0 ;;\n  hook) exit 0 ;;\nesac\nexec '" + ns.xfx.display() + "/xfx' \"$@\"\n"
    binary.write(wrapper, mode: 0o755)
    let digest = hash.digest_file(binary, "sha256")?.hex()
    replace_once(pd, FX_DIGESTS[ns.target.policy], digest)
    replace_once(fxw, "  json.decode(json.encode(found)?)?.require(Map[Any])",
                 "  found[\"tools\"] = if request.read_only { [\"read_file\"] } else { [\"read_file\", \"write_file\", \"edit_file\", \"shell\"] }\n  json.decode(json.encode(found)?)?.require(Map[Any])")
    replace_once(fxw, "const MAX_STEPS = 1000", "const MAX_STEPS = 20")
    replace_once(fxw, "const WALL_MS = 14400000", "const WALL_MS = 120000")
  } else {
    let released = find_fx()?
    assert released.exists() ?? false, "the released FX 0.0.21 binary is not installed at ~/.local/bin/fx"
    released.copy(to: binary)
    binary.chmod(0o755)
  }
  (root / ".local/bin/usr-hook").write(RULE, mode: 0o755)
  let harnesses = lab.checkout / "harnesses.json"
  var switches = json.read(harnesses)?.require(Map[Any])?
  for switch_name in ROUTES { switches[switch_name] = switch_name in ENABLED }
  switches["subagent-bridge"] = true
  harnesses.write(json.encode(switches)?)
  lab.repository.mkdir()
  let _ = git_ok(lab.repository, ["init", "-q", "."])?
  (lab.repository / ".gitignore").write(".work/\n")
  (lab.repository / "kept").write("base\n")
  let _ = git_ok(lab.repository, ["add", "."])?
  let _ = git_ok(lab.repository, ["commit", "-qm", "init"])?
  let _ = git_ok(lab.repository, ["worktree", "add", "-qb", "lane-a", lab.work.display()])?
  live_labs += [lab]
  Ok(lab)
}

proc bridge(lab: Lab, argv: List[Str]) -> Result[Said, Error] {
  let launcher = lab.checkout / "dotfiles/base/.local/bin/subagent-bridge"
  say(["env", "-i", f"HOME={lab.root}", f"PATH={lab.root}/.local/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin",
       f"TMPDIR={lab.root}/tmp", f"SYNC_XSH_CACHE={lab.ns.cache}/usr-xsh", f"USR_ADMISSION={lab.ns.admission}",
       f"GIT_CEILING_DIRECTORIES={lab.ns.root}", launcher.display(), @argv])
}

proc bridge_ok(lab: Lab, argv: List[Str]) -> Result[Said, Error] {
  let ran = bridge(lab, argv)?
  assert ran.code == 0, f"subagent-bridge {argv[0]} failed ({ran.code}): {one_line(lab.ns, ran.err)}"
  Ok(ran)
}

proc scope_write(lab: Lab, paths: List[Str], attempts: Int) -> Result[Path, Error] {
  let base = git_ok(lab.work, ["rev-parse", "HEAD"])?
  let scope = lab.root / "scope.json"
  scope.write(json.encode({base_revision: base, writable_paths: paths, acceptance_proof: "d6 pilot check exits 0",
                           attempt_limit: attempts, stop_on: "scope expansion; new dependency"})?)
  (lab.root / "brief.txt").write("d6 pilot task\n")
  Ok(scope)
}

proc scope_words(lab: Lab, paths: List[Str], attempts: Int) -> Result[Map[Any], Error] {
  let base = git_ok(lab.work, ["rev-parse", "HEAD"])?
  Ok({base_revision: base, writable_paths: paths, acceptance_proof: "d6 pilot check exits 0", attempt_limit: attempts,
      stop_on: "scope expansion; new dependency"})
}

proc start_worker(lab: Lab, paths: List[Str], attempts: Int) -> Result[Str, Error] {
  let scope = scope_write(lab, paths, attempts)?
  let ran = bridge_ok(lab, ["start", lab.work.display(), "Lane", "worker", scope.display(), (lab.root / "brief.txt").display()])?
  let answer = json.decode(ran.out.trim())?
  pilot.same("the admission", pilot.at(answer, ["status"]), "admitted")
  let id = pilot.at(answer, ["session_id"])
  pilot.expect(id.starts_with("usrw_"), "the admission returned no session id")
  Ok(id)
}

proc status_of(lab: Lab, id: Str) -> Result[Any, Error] {
  let ran = bridge_ok(lab, ["status", lab.repository.display(), id])?
  json.decode(ran.out.trim())
}

proc wait_terminal(lab: Lab, start: Model, id: Str, limit_ms = 90000) -> Result[Settled, Error] {
  var current = start
  let deadline = time.now() + limit_ms
  loop {
    current = served(current)?
    let status = status_of(lab, id)?
    let state = pilot.at(status, ["state"])
    return Ok(Settled(model: current, status:)) when state not in ["running", "queued"]
    assert time.now() < deadline, f"the worker did not end: state {state}"
    time.sleep(20ms)
  }
}

proc record_of(lab: Lab, id: Str) -> Result[Any, Error] {
  json.read(lab.state / f"{id}.json")
}

proc drop_leaf(name: Str) {
  let tree = env_of("USR_ADMISSION_TREE", "/sys/fs/cgroup/experimental")
  let leaf = fp"{tree}/agent/{name}"
  if leaf.exists() ?? false { let _ = leaf.remove_dir() }
}

proc finish_lab(lab: Lab) {
  guard lab.state.exists() ?? false else { return }
  for entry in fs.children(lab.state) ?? { |_| return } {
    if entry.name.ends_with(".fx.json.job.json") {
      let nonce = entry.name.replace(".fx.json.job.json", with: "")
      drop_leaf(f"bridge-fx-{nonce}")
    }
  }
}

proc wait_not_running(lab: Lab, id: Str, limit_ms = 30000) -> Result[Any, Error] {
  let deadline = time.now() + limit_ms
  loop {
    let status = status_of(lab, id)?
    let state = pilot.at(status, ["state"])
    return Ok(status) unless state in ["running", "queued"]
    assert time.now() < deadline, f"the session stays {state}"
    time.sleep(100ms)
  }
}

proc session_ids(lab: Lab) -> Result[List[Str], Error] {
  return Ok([]) when !(lab.state.exists() ?? false)
  let names = [entry.name[..-5] for entry in fs.children(lab.state)? if entry.name.starts_with("usrw_") and entry.name.ends_with(".json")]
  Ok(names |> sort())
}

proc lease_names(lab: Lab) -> Result[List[Str], Error] {
  return Ok([]) when !(lab.state.exists() ?? false)
  let names = [entry.name for entry in fs.children(lab.state)? if entry.name.starts_with(".active-worktree-")]
  Ok(names |> sort())
}

proc run_output(lab: Lab, id: Str) -> Result[Str, Error] {
  let record = record_of(lab, id)?
  let output = pilot.at(record, ["execution", "run", "output"])
  assert output != "", "the session record has no run output"
  Ok(output)
}

proc child_pid_of(lab: Lab, id: Str) -> Result[Int, Error] {
  let native = json.read(fp"{run_output(lab, id)?}.native.json")?
  Ok(json.get(native, ["child_pid"], null).require()?)
}

proc native_session(lab: Lab, id: Str) -> Result[Str, Error] {
  let native = json.read(fp"{run_output(lab, id)?}.native.json")?
  Ok(pilot.at(native, ["session_id"]))
}

proc kill_pid(pid: Int) {
  process.kill(pid, "KILL")
  Ok(())
}

proc wait_gone(pid: Int, limit_ms = 5000) {
  let deadline = time.now() + limit_ms
  while process.kill(pid, signal: "0") is Ok(_) {
    break when time.now() >= deadline
    time.sleep(20ms)
  }
  Ok(())
}

proc file_count(location: Path) -> Result[Int, Error] {
  guard location.exists() ?? false else { return Ok(0) }
  Ok(pilot.occurrences(location.read_text()?, "x"))
}

proc mcp_start(lab: Lab, name: Str) -> Result[Server, Error] {
  let home = lab.root / f"mcp-{name}"
  home.mkdir()
  let pipe = home / "in"
  fs.mkfifo(pipe, 0o600)
  let reader = unix.open_fd(pipe, nonblock: true)?
  let input = unix.open_fd(pipe, write: true)?
  unix.close_fd(reader)
  var overlay: Map[Str] = {
    HOME: lab.root.display(), PATH: f"{lab.root}/.local/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin",
    TMPDIR: f"{lab.root}/tmp", SYNC_XSH_CACHE: f"{lab.ns.cache}/usr-xsh", USR_ADMISSION: lab.ns.admission,
    GIT_CEILING_DIRECTORIES: f"{lab.ns.root}",
  }
  let values = {key: bytes.from_text(value) for {key, value} in overlay}
  let launcher = lab.checkout / "dotfiles/base/.local/bin/subagent-bridge"
  let argv = [launcher.display(), "mcp", "--repo", lab.repository.display()]
  let child = spawn process.command_argv(argv[0], argv, cwd: home, env: values, env_clear: true, stdin: pipe,
                                          stdout: home / "out", stderr: home / "err")?
  live_handles += [child]
  Ok(Server(handle: child, input:, home:, out: home / "out"))
}

proc mcp_send(server: Server, line: Str) {
  unix.write_all_fd(server.input, bytes.from_text(line + "\n"))
  Ok(())
}

proc mcp_await(server: Server, wanted: Int, limit_ms = 30000) -> Result[Map[Any], Error] {
  let deadline = time.now() + limit_ms
  loop {
    let text = server.out.read_text() ?? ""
    let lines = text.split("\n")
    for line in lines[..lines.len() - 1] {
      let trimmed = line.trim()
      continue when trimmed == ""
      let message = json.decode(trimmed)?.require(Map[Any])?
      let found = json.get(message, ["id"], null)
      if found is Int {
        return Ok(message) when found == wanted
      }
    }
    assert time.now() < deadline, f"no MCP reply to request {wanted}"
    time.sleep(20ms)
  }
}

proc mcp_request(server: Server, serial: Int, method: Str, params: Any) -> Result[Map[Any], Error] {
  mcp_send(server, json.encode({jsonrpc: "2.0", id: serial, method, params})?)
  mcp_await(server, serial)
}

proc mcp_initialize(server: Server) {
  let _ = mcp_request(server, 1, "initialize", {protocolVersion: "2025-06-18", capabilities: {}, clientInfo: {name: "d6-pilot", version: "1"}})?
  mcp_send(server, json.encode({jsonrpc: "2.0", method: "notifications/initialized"})?)
  Ok(())
}

proc mcp_call(server: Server, serial: Int, name: Str, given: Any) -> Result[Any, Error] {
  let message = mcp_request(server, serial, "tools/call", {name: name, arguments: given})?
  let text = pilot.at(message, ["result", "content", 0, "text"])
  if (json.encode(json.get(message, ["result", "isError"], false)) ?? "false") == "true" { fail text }
  json.decode(text)
}

proc mcp_refusal(server: Server, serial: Int, name: Str, given: Any) -> Result[Str, Error] {
  let message = mcp_request(server, serial, "tools/call", {name: name, arguments: given})?
  let text = pilot.at(message, ["result", "content", 0, "text"])
  assert (json.encode(json.get(message, ["result", "isError"], false)) ?? "false") == "true", f"{name} was not refused: {text}"
  Ok(text)
}

proc mcp_stop(server: Server) {
  let _ = unix.close_fd(server.input)
  stop_handle(server.handle)
}

proc stop_handle(handle: ProcessHandle) {
  if let Ok(done) = process.wait_timeout([handle], 0ms) {
    if done == null {
      let _ = process.kill(handle.pid, "KILL")
      let _ = process.wait_timeout([handle], 2s)
    }
  }
  Ok(())
}

proc cleanup_all() {
  for lab in live_labs { finish_lab(lab) }
  for handle in live_handles { stop_handle(handle) }
  live_labs = []
  live_handles = []
  Ok(())
}

proc discovery_of_pid(lab: Lab, pid: Int) -> Result[Discovery, Error] {
  let directory = lab.state / "owner"
  assert directory.exists() ?? false, "the usr owner directory is missing"
  for entry in fs.children(directory)? {
    continue when !entry.name.ends_with(".json") or entry.name == "generation.json"
    let decoded = json.decode(entry.path.read_text()?)?
    if decoded is Map[Any] {
      let found_pid = json.get(decoded, ["pid"], null)
      let gen = json.get(decoded, ["owner_generation"], null)
      if found_pid is Int and gen is Int {
        if found_pid == pid {
          let found = decoded
          return Ok(Discovery(owner_id: found.get("owner_id")?.require()?, owner_generation: gen, pid: found_pid,
                              socket: found.get("socket")?.require()?))
        }
      }
    }
  }
  fail f"no owner discovery file for pid {pid}"
}

proc wait_owner(lab: Lab, server: Server, limit_ms = 30000) -> Result[Discovery, Error] {
  let deadline = time.now() + limit_ms
  loop {
    let found = discovery_of_pid(lab, server.handle.pid)
    return found when found is Ok(_)
    assert time.now() < deadline, f"no usr owner endpoint appeared for pid {server.handle.pid}"
    time.sleep(20ms)
  }
}

proc owner_jobs(lab: Lab, owner_id: Str) -> Result[List[Any], Error] {
  let ran = bridge_ok(lab, ["owner", "jobs", "--repo", lab.repository.display(), "--owner", owner_id])?
  let decoded = json.decode(ran.out.trim())?
  Ok(decoded.require()?)
}

proc owner_command(lab: Lab, method: Str, owner_id: Str, target: Map[Any], command_id: Str, text = "") -> Result[Any, Error] {
  var words = [method, "--repo", lab.repository.display(), "--owner", owner_id, "--job", pilot.at(target, ["job_id"]),
               "--run", pilot.at(target, ["run_id"]), "--generation", pilot.at(target, ["owner_generation"]), "--command", command_id]
  if method == "steer" { words += ["--note", text] }
  if method == "resume" { words += ["--feedback", text] }
  let ran = bridge(lab, ["owner", @words])?
  assert ran.code == 0, f"the owner {method} client failed ({ran.code}): {one_line(lab.ns, ran.err)}"
  json.decode(ran.out.trim())
}

proc journal_lines(lab: Lab, owner_id: Str, command_id: Str) -> Result[List[Any], Error> {
  let location = lab.state / "owner" / owner_id / "commands.jsonl"
  var found = []
  return Ok(found) when !(location.exists() ?? false)
  for line in location.lines()? {
    continue when line.trim() == ""
    let parsed = json.decode(line)?
    if pilot.at(parsed, ["command_id"]) == command_id { found += [parsed] }
  }
  Ok(found)
}

proc xd_say(ns: Ns, words: List[Str]) -> Result[Said, Error] {
  say(["env", "-i", f"HOME={ns.root}", f"TMPDIR={ns.tmp}", "PATH=/usr/local/bin:/usr/bin:/bin", f"XSH_MODULE_PATH={ns.xd}",
       ns.xsh.display(), (ns.xd / "xd.xsh").display(), @words])
}

proc xd_ok(ns: Ns, words: List[Str]) -> Result[Said, Error] {
  let ran = xd_say(ns, words)?
  assert ran.code == 0, f"xd.xsh {words[0]} failed ({ran.code}): {one_line(ns, ran.err)}"
  Ok(ran)
}

proc xd_lines(said: Said) -> Result[List[Any], Error> {
  let out: List[Any] = collect {
    for line in said.out.split("\n") {
      continue when line.trim() == ""
      yield json.decode(line.trim())?
    }
  }
  Ok(out)
}

proc owner_spawn(ns: Ns, args: List[Str], out_file: Path, err_file: Path) -> Result[ProcessHandle, Error] {
  let module_path = f"{ns.xfx}/src:{ns.xfx}/modules:{ns.xfx_src}/integrations/xd/src:{ns.xd}"
  let handle = spawn run env -i HOME=$ns.root TMPDIR=$ns.tmp PATH=/usr/local/bin:/usr/bin:/bin XSH_MODULE_PATH=$module_path $ns.xsh $ns.xd/owner.xsh @args > $out_file 2> $err_file ?
  live_handles += [handle]
  Ok(handle)
}

proc spec_write(directory: Path, session: Str, prompt: Str, port: Int, workspace: Path, tools: List[Str], policy: Map[Any],
                steps: Int) -> Result[Path, Error] {
  let file = directory / "spec.json"
  let fxhome = directory / "fxhome"
  fxhome.mkdir()
  file.write(json.encode({home: f"{fxhome}", session: session, prompt: prompt, url: f"http://127.0.0.1:{port}/v1", provider: "omlx",
                          model: "local-model", effort: "low", steps: steps, timeout_ms: 10000, workspace: f"{workspace}", tools: tools, policy})?)
  Ok(file)
}

proc knobs_write(directory: Path, store: Path, stop_on_idle: Bool, permission_timeout_ms: Int?) -> Result[Path, Error] {
  let file = directory / "knobs.json"
  file.write(json.encode({stop_on_idle: stop_on_idle, store_path: f"{store}", permission_timeout_ms: permission_timeout_ms})?)
  Ok(file)
}

proc read_json_line(location: Path) -> Result[Any, Error] {
  let text = (location.read_text() ?? "").trim()
  assert text != "", f"{location.name()} is empty"
  json.decode(text)
}

proc serve_until_owner(start: Model, location: Path, limit_ms = 90000) -> Result[Model, Error] {
  var current = start
  let deadline = time.now() + limit_ms
  while (location.read_text() ?? "").trim() == "" {
    current = served(current)?
    assert time.now() < deadline, f"the owner never wrote {location.name()}"
    time.sleep(10ms)
  }
  Ok(current)
}

proc effect_of(shown: Any, operation: Str) -> Any {
  let effects = json.get(shown, ["effects"], []).require(List[Any])?
  for entry in effects {
    return entry when pilot.at(entry, ["operation"]) == operation
  }
  fail f"no {operation} effect in the task"
}

proc show_task(ns: Ns, store: Path, task: Str) -> Result[Any, Error] {
  let said = xd_ok(ns, ["show", store.display(), task])?
  let lines = xd_lines(said)?
  assert !lines.is_empty(), "xd.xsh show printed nothing"
  Ok(lines[0])
}

proc pilot_outcome(ran: Any, names: List[Str]) -> Str {
  [pilot.at(ran, ["outcome", name]) for name in names].join("|")
}

proc scenario_baseline(ns: Ns) -> Result[Str, Error] {
  let paths = ["pilot.txt"]
  let plan_steps = [
    pilot.tool_step("call-read", "read_file", "{\"path\":\"kept\"}", 10, 5),
    pilot.tool_step("call-write", "write_file", "{\"path\":\"pilot.txt\",\"content\":\"pilot\\n\"}", 10, 5),
    pilot.final_step("proof\nACCEPTANCE: met", 12, 3),
  ]
  let inc_model = model_start("fx", plan_steps)?
  let inc_lab = lab_create(ns, "a-inc", inc_model.listener.port, "incumbent")?
  let inc_id = start_worker(inc_lab, paths, 1)?
  let inc_end = wait_terminal(inc_lab, inc_model, inc_id)?
  let _ = inc_model.listener.close()
  pilot.same("incumbent state", pilot.at(inc_end.status, ["state"]), "succeeded")
  pilot.same("incumbent claim", pilot.at(inc_end.status, ["acceptance_claim"]), "met")
  pilot.same("incumbent out of scope", pilot.at(inc_end.status, ["out_of_scope_paths"]), "[]")
  pilot.same("incumbent content", (inc_lab.work / "pilot.txt").read_text()?.trim(), "pilot")
  pilot.expect(lease_names(inc_lab)?.is_empty(), "the incumbent left a worktree lease")
  pilot.same("incumbent admissions", f"{session_ids(inc_lab)?.len()}", "1")
  let inc_state: Map[Any] = {state: pilot.at(inc_end.status, ["state"]), claim: pilot.at(inc_end.status, ["acceptance_claim"]),
                   changed: pilot.at(inc_end.status, ["changed_paths"]), backend: pilot.at(inc_end.status, ["backend"]),
                   admissions: "1", leases: "0"}
  emit(ns, "baseline", "incumbent", "session", inc_state)
  finish_lab(inc_lab)

  let pilot_plan = [
    pilot.tool_step("call-read", "read_file", "{\"path\":\"kept\"}", 10, 5),
    pilot.tool_step("call-write", "write_file", "{\"path\":\"pilot.txt\",\"content\":\"pilot\\n\"}", 10, 5),
    pilot.final_step("proof\nACCEPTANCE: met", 12, 3),
  ]
  let pilot_model = model_start("xfx", pilot_plan)?
  let pilot_lab = lab_create(ns, "a-pilot", pilot_model.listener.port, "pilot")?
  let pilot_id = start_worker(pilot_lab, paths, 1)?
  let pilot_end = wait_terminal(pilot_lab, pilot_model, pilot_id)?
  let _ = pilot_model.listener.close()
  pilot.same("pilot state", pilot.at(pilot_end.status, ["state"]), "succeeded")
  pilot.same("pilot claim", pilot.at(pilot_end.status, ["acceptance_claim"]), "met")
  pilot.same("pilot out of scope", pilot.at(pilot_end.status, ["out_of_scope_paths"]), "[]")
  pilot.same("pilot content", (pilot_lab.work / "pilot.txt").read_text()?.trim(), "pilot")
  pilot.expect(lease_names(pilot_lab)?.is_empty(), "the pilot left a worktree lease")
  pilot.same("pilot admissions", f"{session_ids(pilot_lab)?.len()}", "1")
  pilot.same("pilot tool requests", f"{pilot_end.model.asked.len()}", "3")
  let output = run_output(pilot_lab, pilot_id)?
  let job = json.read(fp"{output}.job.json")?
  let fxhome = pilot.at(job, ["fxHome"])
  pilot.same("pilot budget steps", pilot.at(job, ["maxSteps"]), "20")
  let native = native_session(pilot_lab, pilot_id)?
  let receipt = json.read(fp"{output}")?
  pilot.same("pilot xfx stop", pilot.at(receipt, ["reason"]), "end_turn")
  pilot.same("pilot xfx text", pilot.at(receipt, ["final_text"]), "proof\nACCEPTANCE: met")
  pilot.same("pilot termination", pilot.at(receipt, ["termination"]), "verified")
  pilot.same("pilot receipt session", pilot.at(receipt, ["session_id"]), native)
  let log_text = fp"{fxhome}/sessions/v2/{native}/log.jsonl".read_text()?
  pilot.expect("\"kind\":\"turn_committed\"" in log_text, "the xfx session has no committed turn")
  let log_head = json.decode(log_text.lines()[0])?
  pilot.same("pilot session log", pilot.at(log_head, ["kind"]), "session_created")
  pilot.same("pilot provider", pilot.at(record_of(pilot_lab, pilot_id)?, ["execution", "selection", "provider"]), "omlx")
  let pilot_state: Map[Any] = {state: pilot.at(pilot_end.status, ["state"]), claim: pilot.at(pilot_end.status, ["acceptance_claim"]),
                     changed: pilot.at(pilot_end.status, ["changed_paths"]), backend: pilot.at(pilot_end.status, ["backend"]),
                     admissions: "1", leases: "0", xfx_stop: "end_turn", steps: "20"}
  emit(ns, "baseline", "pilot", "session", pilot_state)
  finish_lab(pilot_lab)
  pilot.same("backends", pilot.at(pilot_state, ["backend"]), "fx")
  pilot.same("the two states", pilot.at(pilot_state, ["state"]), pilot.at(inc_state, ["state"]))
  pilot.same("the two claims", pilot.at(pilot_state, ["claim"]), pilot.at(inc_state, ["claim"]))
  pilot.same("the two files", pilot.at(pilot_state, ["changed"]), pilot.at(inc_state, ["changed"]))
  Ok(f"d6 baseline pilot=pass incumbent=pass admissions=1,1 duplicate_admissions=0 lease_released=true,true changed=pilot.txt xfx_stop=end_turn steps=20 admission={admission_name(ns)} result=pass")
}

proc admission_name(ns: Ns) -> Str {
  if ns.admission == "off" { "off" } else { "real" }
}

proc scenario_coordinator_kill(ns: Ns) -> Result[Str, Error] {
  let paths = ["out/"]
  let plan_steps = [
    pilot.tool_step("call-read", "read_file", "{\"path\":\"kept\"}", 10, 5),
    pilot.hold_step(),
    pilot.final_step("proof\nACCEPTANCE: met", 12, 3),
  ]
  let inc_model = model_start("fx", plan_steps)?
  let lab = lab_create(ns, "b-inc", inc_model.listener.port, "incumbent")?
  let server_a = mcp_start(lab, "a")?
  let owner_a = wait_owner(lab, server_a)?
  mcp_initialize(server_a)
  let scope = scope_words(lab, paths, 1)?
  let admitted = mcp_call(server_a, 2, "worker_start", {cwd: lab.work.display(), title: "Lane", tier: "worker", scope: scope, brief: "d6 pilot task\n"})?
  pilot.same("incumbent admission", pilot.at(admitted, ["status"]), "admitted")
  let id = pilot.at(admitted, ["session_id"])
  var m = serve_until_asked(inc_model, 2)?
  let jobs_a = owner_jobs(lab, owner_a.owner_id)?
  pilot.same("owner jobs", f"{jobs_a.len()}", "1")
  let target_a: Map[Any] = {job_id: id, run_id: pilot.at(jobs_a[0], ["run_id"]), owner_generation: owner_a.owner_generation}
  emit(ns, "coordinator_kill", "incumbent", "before_kill", {owner_generation: f"{owner_a.owner_generation}", jobs: "1", asked: f"{m.asked.len()}"})
  kill_pid(server_a.handle.pid)
  let _ = process.wait_timeout([server_a.handle], 2s)?
  let server_b = mcp_start(lab, "b")?
  let owner_b = wait_owner(lab, server_b)?
  pilot.expect(owner_b.owner_generation > owner_a.owner_generation,
               f"the incumbent owner generation {owner_b.owner_generation} did not advance past {owner_a.owner_generation}")
  mcp_initialize(server_b)
  let handed = mcp_call(server_b, 2, "worker_handoff", {cwd: lab.repository.display(), session_id: id})?
  pilot.same("handoff changed", pilot.at(handed, ["changed"]), "true")
  pilot.same("handoff generation", pilot.at(handed, ["owner", "owner_generation"]), f"{owner_b.owner_generation}")
  let jobs_b = owner_jobs(lab, owner_b.owner_id)?
  pilot.same("the new owner's job", f"{jobs_b.len()}", "1")
  let stale = owner_command(lab, "steer", owner_b.owner_id, target_a, "b-stale-1", "stale owner write")?
  pilot.same("the old target", pilot.at(stale, ["receipt"]), "rejected")
  pilot.same("the old target reason", pilot.at(stale, ["reason"]), "stale-target")
  m = answer_held(m)?
  let ended = wait_terminal(lab, m, id)?
  mcp_stop(server_b)
  let _ = inc_model.listener.close()
  pilot.same("the recovered state", pilot.at(ended.status, ["state"]), "succeeded")
  pilot.same("the recovered claim", pilot.at(ended.status, ["acceptance_claim"]), "met")
  pilot.same("the owner generation", pilot.at(record_of(lab, id)?, ["owner", "owner_generation"]), f"{owner_b.owner_generation}")
  pilot.same("no duplicate admission", f"{session_ids(lab)?.len()}", "1")
  pilot.expect(lease_names(lab)?.is_empty(), "the incumbent left a worktree lease")
  finish_lab(lab)
  emit(ns, "coordinator_kill", "incumbent", "recovered", {state: pilot.at(ended.status, ["state"]), owner_generation: f"{owner_b.owner_generation}",
       stale_rejected: "1", admissions: "1"})

  var calm = ""
  var recovered = ""
  var gen_after_kill = 0
  var gen_final = 0
  for variant in ["kill", "calm"] {
    let dir = ns.labs / f"b-p-{variant}"
    dir.mkdir()
    let workspace = dir / "work"
    workspace.mkdir()
    (workspace / "kept").write("base\n")
    let store = dir / "turn.xd"
    let plan = if variant == "kill" { [pilot.hold_step(), pilot.final_step("calm reply done", 12, 3)] } else { [pilot.final_step("calm reply done", 12, 3)] }
    var mm = model_start("xfx", plan)?
    let spec = spec_write(dir, "11111111111111111111111111111111", "calm reply", mm.listener.port, workspace, ["read_file"],
                          {read: "allow", "*": "deny"}, 4)?
    let knobs = knobs_write(dir, store, variant == "kill", null)?
    let out1 = dir / "out1.json"
    let first = owner_spawn(ns, ["run", store.display(), spec.display(), knobs.display(), out1.display()], dir / "stdout1", dir / "err1")?
    if variant == "kill" {
      mm = serve_until_asked(mm, 1)?
      let shown = show_task(ns, store, "turn")?
      let effects = json.get(shown, ["effects"], []).require(List[Any])?
      pilot.same("the effect in flight", pilot.at(effects[0], ["state"]), "started")
      pilot.same("the provider request", pilot.at(effects[0], ["operation"]), "provider.submit")
      kill_pid(first.pid)
      let _ = wait first
      close_held(mm)
      emit(ns, "coordinator_kill", "pilot", "killed", {effect_state: pilot.at(effects[0], ["state"]), effects: f"{effects.len()}"})
      let out2 = dir / "out2.json"
      let knobs_idle = knobs_write(dir, store, true, null)?
      let second = owner_spawn(ns, ["run", store.display(), spec.display(), knobs_idle.display(), out2.display()], dir / "stdout2", dir / "err2")?
      let _ = wait second
      let ran2 = read_json_line(out2)?
      gen_after_kill = json.get(ran2, ["generation"], 0).require(Int)?
      pilot.expect(gen_after_kill > 1, f"the second owner generation {gen_after_kill} did not advance past the killed owner's")
      pilot.same("the second owner report", pilot.at(ran2, ["status"]), "idle")
      pilot.same("the second owner did not resubmit", pilot.at(ran2, ["submitted"]), "false")
      let open = xd_lines(xd_ok(ns, ["unresolved", store.display()])?)?
      pilot.same("unresolved effects", f"{open.len()}", "1")
      pilot.same("unknown operation", pilot.at(open[0], ["operation"]), "provider.submit")
      pilot.same("unknown state", pilot.at(open[0], ["state"]), "unknown")
      let _ = xd_ok(ns, ["resolve", store.display(), "turn", pilot.at(open[0], ["number"]), "not-applied",
                         "d6 pilot: the owner was killed while the provider request was in flight"])?
      let out3 = dir / "out3.json"
      let knobs_final = knobs_write(dir, store, true, null)?
      let third = owner_spawn(ns, ["run", store.display(), spec.display(), knobs_final.display(), out3.display()], dir / "stdout3", dir / "err3")?
      mm = serve_until_owner(mm, out3)?
      let _ = process.wait_timeout([third], 10s)?
      let ran3 = read_json_line(out3)?
      gen_final = json.get(ran3, ["generation"], 0).require(Int)?
      pilot.expect(gen_final > gen_after_kill, f"the final owner generation {gen_final} did not advance past {gen_after_kill}")
      pilot.same("the recovered status", pilot.at(ran3, ["status"]), "done")
      pilot.same("the recovered verdict", pilot.at(ran3, ["verdict"]), "completed")
      recovered = pilot_outcome(ran3, ["stop", "text", "steps", "inputs", "outputs"])
      emit(ns, "coordinator_kill", "pilot", "recovered", {generation: f"{gen_final}", status: "done", outcome: recovered,
           unknown_resolved: "1", requests: f"{mm.asked.len()}"})
    } else {
      mm = serve_until_owner(mm, out1)?
      let _ = process.wait_timeout([first], 10s)?
      let ran = read_json_line(out1)?
      pilot.same("the calm status", pilot.at(ran, ["status"]), "done")
      pilot.same("the calm verdict", pilot.at(ran, ["verdict"]), "completed")
      calm = pilot_outcome(ran, ["stop", "text", "steps", "inputs", "outputs"])
    }
    let _ = mm.listener.close()
  }
  pilot.same("the recovered outcome", recovered, calm)
  Ok(f"d6 coordinator_kill pilot=pass incumbent=pass generations=1->{gen_after_kill}->{gen_final} restarts=2 unknown=1 resolved_not_applied=1 recovered_outcome=calm inc_handoff=ok inc_stale_rejected=1 inc_admissions=1 admission={admission_name(ns)} result=pass")
}

proc scenario_worker_disconnect(ns: Ns) -> Result[Str, Error] {
  let paths = ["d6-noreplay.txt"]
  var summary = ""
  for mode in ["incumbent", "pilot"] {
    let format = if mode == "pilot" { "xfx" } else { "fx" }
    let name = if mode == "pilot" { "c-p" } else { "c-inc" }
    let marker = "d6-noreplay.txt"
    let command = "printf x >> d6-noreplay.txt"
    let plan = [
      pilot.tool_step("call-1", "shell", json.encode({action: "run", command})?, 10, 5),
      pilot.hold_step(),
      pilot.final_step("proof\nACCEPTANCE: met", 12, 3),
    ]
    let mm = model_start(format, plan)?
    let lab = lab_create(ns, name, mm.listener.port, mode)?
    let id = start_worker(lab, paths, 2)?
    var current = serve_until_asked(mm, 2)?
    pilot.same(f"{mode} side effect", (lab.work / marker).read_text()?, "x")
    let child = child_pid_of(lab, id)?
    let native_before = native_session(lab, id)?
    kill_pid(child)
    wait_gone(child)
    close_held(current)
    let deadline = time.now() + 20000
    loop {
      let output = run_output(lab, id)?
      break when fp"{output}".exists() ?? false
      assert time.now() < deadline, f"{mode}: the supervisor wrote no receipt after its child was killed"
      time.sleep(50ms)
    }
    let status = wait_not_running(lab, id)?
    let state_after = pilot.at(status, ["state"])
    pilot.expect(state_after in ["failed", "cancelled", "unknown_or_interrupted"], f"{mode} state after kill: {state_after}")
    pilot.same(f"{mode} no replay after kill", f"{file_count(lab.work / marker)?}", "1")
    let feedback = lab.root / "feedback.txt"
    feedback.write("go on after the disconnect\n")
    let resumed = bridge(lab, ["resume", lab.repository.display(), id, feedback.display()])?
    var final_state = state_after
    var resume_accepted = false
    var resume_note = "accepted"
    if resumed.code == 0 {
      resume_accepted = true
      let answer = json.decode(resumed.out.trim())?
      pilot.same(f"{mode} resume admission", pilot.at(answer, ["status"]), "admitted")
      let ended = wait_terminal(lab, current, id)?
      current = ended.model
      final_state = pilot.at(ended.status, ["state"])
      if final_state == "succeeded" {
        pilot.same(f"{mode} final claim", pilot.at(ended.status, ["acceptance_claim"]), "met")
        pilot.same(f"{mode} native session kept", native_session(lab, id)?, native_before)
        pilot.same(f"{mode} no blind replay", f"{file_count(lab.work / marker)?}", "1")
      } else {
        resume_note = pilot.at(ended.status, ["error"])
        pilot.expect(final_state in ["failed", "interrupted", "unknown_or_interrupted"],
                     f"{mode}: the resumed run ended in an unexpected state {final_state}")
        pilot.same(f"{mode} no blind replay after a refused resume", f"{file_count(lab.work / marker)?}", "1")
      }
      if mode == "pilot" {
        pilot.same("pilot resume final state", final_state, "failed")
        let error_text = pilot.at(ended.status, ["error"])
        pilot.expect("protocol" in error_text, f"pilot: the resume refusal was not a protocol error: {error_text}")
      }
      if mode == "incumbent" {
        pilot.same("incumbent resume final state", final_state, "succeeded")
        pilot.same("incumbent native session kept", native_session(lab, id)?, native_before)
      }
    } else {
      resume_accepted = false
      resume_note = one_line(ns, resumed.err)
      pilot.expect(state_after == "unknown_or_interrupted" and "not known complete" in resumed.err,
                   f"{mode}: resume was refused for another reason: {resume_note}")
    }
    pilot.expect(lease_names(lab)?.is_empty(), f"{mode}: the lease was not released after the session ended")
    pilot.same(f"{mode} admissions", f"{session_ids(lab)?.len()}", "1")
    finish_lab(lab)
    emit(ns, "worker_disconnect", mode, "disconnect", {signal: "KILL", state_after_kill: state_after, resume_accepted: f"{resume_accepted}",
         resume_note: resume_note, final_state: final_state, marker_count: f"{file_count(lab.work / marker)?}", native_session: native_before, admissions: "1"})
    summary += f" {mode}_after_kill={state_after} {mode}_resume_accepted={resume_accepted} {mode}_final={final_state}"
    let _ = mm.listener.close()
  }
  Ok(f"d6 worker_disconnect pilot=pass incumbent=pass{summary} no_replay=1,1 admissions=1,1 lease_released=true,true admission={admission_name(ns)} result=pass")
}

proc scenario_duplicate_result(ns: Ns) -> Result[Str, Error] {
  let paths = ["out/"]
  let plan = [
    pilot.tool_step("call-read", "read_file", "{\"path\":\"kept\"}", 10, 5),
    pilot.hold_step(),
    pilot.final_step("proof\nACCEPTANCE: met", 12, 3),
  ]
  let mm = model_start("fx", plan)?
  let lab = lab_create(ns, "d-inc", mm.listener.port, "incumbent")?
  let server = mcp_start(lab, "a")?
  let owner = wait_owner(lab, server)?
  mcp_initialize(server)
  let scope = scope_words(lab, paths, 1)?
  let admitted = mcp_call(server, 2, "worker_start", {cwd: lab.work.display(), title: "Lane", tier: "worker", scope: scope, brief: "d6 pilot task\n"})?
  let id = pilot.at(admitted, ["session_id"])
  var current = serve_until_asked(mm, 2)?
  let jobs = owner_jobs(lab, owner.owner_id)?
  let target: Map[Any] = {job_id: id, run_id: pilot.at(jobs[0], ["run_id"]), owner_generation: owner.owner_generation}
  let native_before = native_session(lab, id)?
  let first = owner_command(lab, "steer", owner.owner_id, target, "dup-steer-1", "look at kept")?
  pilot.same("the first steer", pilot.at(first, ["receipt"]), "accepted")
  close_held(current)
  let second = owner_command(lab, "steer", owner.owner_id, target, "dup-steer-1", "look at kept")?
  pilot.same("the duplicate steer receipt", json.encode(second)?, json.encode(first)?)
  current = serve_until_asked(current, 3)?
  let ended = wait_terminal(lab, current, id)?
  let _ = mm.listener.close()
  mcp_stop(server)
  pilot.same("the final state", pilot.at(ended.status, ["state"]), "succeeded")
  pilot.same("the steers count", pilot.at(record_of(lab, id)?, ["steers"]), "1")
  pilot.same("the native session", native_session(lab, id)?, native_before)
  let journal = journal_lines(lab, owner.owner_id, "dup-steer-1")?
  var admitted_entries = 0
  var result_entries = 0
  for entry in journal {
    match pilot.at(entry, ["type"]) {
      "admitted" => { admitted_entries += 1 }
      "result" => { result_entries += 1 }
      else => ()
    }
  }
  pilot.same("one admitted journal entry", f"{admitted_entries}", "1")
  pilot.same("one result journal entry", f"{result_entries}", "1")
  let job_files = [entry.name for entry in fs.children(lab.state)? if entry.name.ends_with(".fx.json")]
  pilot.same("two worker launches", f"{job_files.len()}", "2")
  pilot.same("one admission", f"{session_ids(lab)?.len()}", "1")
  pilot.expect(lease_names(lab)?.is_empty(), "the incumbent left a worktree lease")
  finish_lab(lab)
  emit(ns, "duplicate_result", "incumbent", "duplicate_steer", {receipt: pilot.at(first, ["receipt"]), journal_admitted: f"{admitted_entries}",
       journal_result: f"{result_entries}", launches: f"{job_files.len()}", steers: "1", admissions: "1"})

  let dir = ns.labs / "d-p"
  dir.mkdir()
  let store = dir / "dup.xd"
  let kinds = [xdrt.Kind(name: "pilot.probe", oldest: 1, current: 1)]
  let owner_d = xdrt.open(store, kinds)?
  let now = time.now()
  let root = model.Child(name: "dup", kind: "pilot.probe", version: 1, input: {n: 1})
  pilot.same("the first admission", f"{xdrt.submit(owner_d.db, root, now)?}", "admitted")
  pilot.same("the duplicate admission", f"{xdrt.submit(owner_d.db, root, now)?}", "duplicate")
  let other = model.Child(name: "dup", kind: "pilot.probe", version: 1, input: {n: 2})
  pilot.same("the conflicting admission", f"{xdrt.submit(owner_d.db, other, now)?}", "conflict")
  pilot.same("the first signal", f"{xdrt.signal(owner_d.db, "dup", "k1", 1, now)?}", "delivered")
  pilot.same("the repeated signal", f"{xdrt.signal(owner_d.db, "dup", "k1", 1, now)?}", "duplicate")
  pilot.same("the differing signal", f"{xdrt.signal(owner_d.db, "dup", "k1", 2, now)?}", "conflict")
  let view = if let .Advance(found) = xdrt.next(owner_d, now)? {
    found
  } else {
    fail "expected an Advance turn"
  }
  let request = model.Request(operation: "pilot.op", payload: {n: 2}, policy: .Keyed, attempts: 2, delay: 0)
  let committed = xdrt.commit(owner_d, view, model.Step(children: [], move: .Perform({x: 1}, request)), now)?
  match committed {
    xdrt.Committed(_) => ()
    xdrt.Broke(_, why) => fail f"the step was refused: {why}"
  }
  let effect = if let .Perform(found) = xdrt.next(owner_d, now)? {
    found
  } else {
    fail "expected a Perform turn"
  }
  let _ = xdrt.settle(owner_d, effect, .Applied({ok: true}), now)?
  let duplicate_settle = match xdrt.settle(owner_d, effect, .Applied({ok: true}), now) {
    Ok(_) => "accepted",
    Err(model.XdError.Stale {..}) => "stale",
    Err(_) => "other",
  }
  pilot.same("the duplicate settle", duplicate_settle, "stale")
  let effects = xdrt.effects(owner_d.db, "dup")?
  pilot.same("one effect", f"{effects.len()}", "1")
  pilot.same("the effect state", f"{effects[0].state}", "applied")
  xdrt.close(owner_d)
  emit(ns, "duplicate_result", "pilot", "duplicates", {duplicate_submits: "1", conflicting_submits: "1", repeated_signals: "1",
       differing_signals: "1", duplicate_settles_refused: "1", accepted_duplicate_effects: "0", admissions: "1"})
  Ok(f"d6 duplicate_result pilot=pass incumbent=pass inc_journal_admitted=1 inc_journal_result=1 inc_launches=2 inc_steers=1 duplicate_admissions=1 repeated_signals=1 differing_signals=1 duplicate_settle=stale accepted_duplicate_effects=0 admissions=1,1 admission={admission_name(ns)} result=pass")
}

proc scenario_stale_owner(ns: Ns) -> Result[Str, Error] {
  let paths = ["out/"]
  let plan = [
    pilot.tool_step("call-read", "read_file", "{\"path\":\"kept\"}", 10, 5),
    pilot.hold_step(),
    pilot.final_step("proof\nACCEPTANCE: met", 12, 3),
  ]
  let mm = model_start("fx", plan)?
  let lab = lab_create(ns, "e-inc", mm.listener.port, "incumbent")?
  let server_a = mcp_start(lab, "a")?
  let owner_a = wait_owner(lab, server_a)?
  mcp_initialize(server_a)
  let scope = scope_words(lab, paths, 1)?
  let admitted = mcp_call(server_a, 2, "worker_start", {cwd: lab.work.display(), title: "Lane", tier: "worker", scope: scope, brief: "d6 pilot task\n"})?
  let id = pilot.at(admitted, ["session_id"])
  var current = serve_until_asked(mm, 2)?
  let jobs_a = owner_jobs(lab, owner_a.owner_id)?
  let target_a: Map[Any] = {job_id: id, run_id: pilot.at(jobs_a[0], ["run_id"]), owner_generation: owner_a.owner_generation}
  let native_before = native_session(lab, id)?
  let server_b = mcp_start(lab, "b")?
  let owner_b = wait_owner(lab, server_b)?
  mcp_initialize(server_b)
  pilot.expect(owner_b.owner_generation > owner_a.owner_generation, "the second owner took no newer generation")
  let jobs_b = owner_jobs(lab, owner_b.owner_id)?
  pilot.same("the new owner owns nothing yet", f"{jobs_b.len()}", "0")
  let refused = mcp_refusal(server_b, 2, "worker_handoff", {cwd: lab.repository.display(), session_id: id})?
  pilot.expect("still running" in refused, f"the handoff refusal did not name the live owner: {refused}")
  let stale_one = owner_command(lab, "steer", owner_b.owner_id, target_a, "e-stale-1", "stale owner write")?
  pilot.same("the first stale target", pilot.at(stale_one, ["receipt"]), "rejected")
  pilot.same("the first stale reason", pilot.at(stale_one, ["reason"]), "stale-target")
  kill_pid(server_a.handle.pid)
  let _ = process.wait_timeout([server_a.handle], 2s)?
  let handed = mcp_call(server_b, 3, "worker_handoff", {cwd: lab.repository.display(), session_id: id})?
  pilot.same("handoff changed", pilot.at(handed, ["changed"]), "true")
  pilot.same("handoff generation", pilot.at(handed, ["owner", "owner_generation"]), f"{owner_b.owner_generation}")
  pilot.same("handoff verification", pilot.at(handed, ["verification"]), "recorded owner process is gone")
  let jobs_b2 = owner_jobs(lab, owner_b.owner_id)?
  pilot.same("the rebounded job", f"{jobs_b2.len()}", "1")
  pilot.same("the rebounded generation", pilot.at(jobs_b2[0], ["owner_generation"]), f"{owner_b.owner_generation}")
  let stale_two = owner_command(lab, "steer", owner_b.owner_id, target_a, "e-stale-2", "stale owner write")?
  pilot.same("the second stale target", pilot.at(stale_two, ["receipt"]), "rejected")
  pilot.same("the second stale reason", pilot.at(stale_two, ["reason"]), "stale-target")
  current = answer_held(current)?
  let ended = wait_terminal(lab, current, id)?
  mcp_stop(server_b)
  let _ = mm.listener.close()
  pilot.same("the final state", pilot.at(ended.status, ["state"]), "succeeded")
  pilot.same("the final claim", pilot.at(ended.status, ["acceptance_claim"]), "met")
  pilot.same("the recorded owner", pilot.at(record_of(lab, id)?, ["owner", "owner_generation"]), f"{owner_b.owner_generation}")
  pilot.same("the native session", native_session(lab, id)?, native_before)
  pilot.same("one admission", f"{session_ids(lab)?.len()}", "1")
  pilot.expect(lease_names(lab)?.is_empty(), "the incumbent left a worktree lease")
  finish_lab(lab)
  emit(ns, "stale_owner", "incumbent", "generations", {handoff_while_alive_refused: "1", stale_rejected: "2", stale_accepted: "0",
       handoff_generation: f"{owner_b.owner_generation}", final_state: "succeeded", admissions: "1"})

  let kinds = [xdrt.Kind(name: "pilot.probe", oldest: 1, current: 1)]
  let dir = ns.labs / "e-p"
  dir.mkdir()
  let now = time.now()
  let store = dir / "fence.xd"
  let old = xdrt.open(store, kinds)?
  let root = model.Child(name: "probe", kind: "pilot.probe", version: 1, input: {n: 1})
  pilot.same("the probe admission", f"{xdrt.submit(old.db, root, now)?}", "admitted")
  let old_view = if let .Advance(found) = xdrt.next(old, now)? {
    found
  } else {
    fail "expected an Advance turn"
  }
  let request = model.Request(operation: "pilot.probe.op", payload: {n: 2}, policy: .Once, attempts: 2, delay: 0)
  let committed = xdrt.commit(old, old_view, model.Step(children: [], move: .Perform({x: 1}, request)), now)?
  match committed {
    xdrt.Committed(_) => ()
    xdrt.Broke(_, why) => fail f"the probe step was refused: {why}"
  }
  let old_effect = if let .Perform(found) = xdrt.next(old, now)? {
    found
  } else {
    fail "expected a Perform turn"
  }
  let {generation: gen_old, identity: old_identity, lock: old_lock, ..} = old
  if old_lock != null { let _ = fs.unlock(old_lock) }
  let replacement = xdrt.open(store, kinds)?
  let gen_new = replacement.generation
  pilot.same("the replacement generation", f"{gen_new}", f"{gen_old + 1}")
  let stale_db = xdrt.connect(store)?
  let stale = xdrt.Owner(db: stale_db, lock: null, generation: gen_old, identity: old_identity)
  let seq_before = replacement.db.query("SELECT seq FROM store")?.rows[0][0].require(Int)?
  let commit_answer = match xdrt.commit(stale, old_view, model.Step(children: [], move: .Advance({x: 1})), now) {
    Err(model.XdError.Fenced {..}) => "fenced",
    Ok(_) => "accepted",
    Err(_) => "other",
  }
  let settle_answer = match xdrt.settle(stale, old_effect, .Applied(null), now) {
    Err(model.XdError.Fenced {..}) => "fenced",
    Ok(_) => "accepted",
    Err(_) => "other",
  }
  let seq_after = replacement.db.query("SELECT seq FROM store")?.rows[0][0].require(Int)?
  stale_db.close()
  pilot.same("the old commit", commit_answer, "fenced")
  pilot.same("the old settle", settle_answer, "fenced")
  pilot.same("no stale write took", f"{seq_after == seq_before}", "true")
  xdrt.close(replacement)

  let store2 = dir / "killed.xd"
  let pout = dir / "probe.json"
  let handle = owner_spawn(ns, ["probe", store2.display(), pout.display()], dir / "probe.out", dir / "probe.err")?
  let deadline = time.now() + 30000
  while (pout.read_text() ?? "").trim() == "" {
    assert time.now() < deadline, "the probe owner never reported"
    time.sleep(20ms)
  }
  let probe = json.decode(pout.read_text()?.trim())?.require(ProbeRecord)?
  kill_pid(handle.pid)
  let _ = wait handle
  let recovered = xdrt.open(store2, kinds)?
  pilot.same("the killed owner generation", f"{recovered.generation}", f"{probe.generation + 1}")
  let effect_rows = xdrt.effects(recovered.db, "probe")?
  pilot.same("the abandoned effect", f"{effect_rows[0].state}", "doubt")
  let reconcile = if let .Reconcile(found) = xdrt.next(recovered, now)? {
    found
  } else {
    fail "expected a Reconcile turn"
  }
  let stale2_db = xdrt.connect(store2)?
  let stale2 = xdrt.Owner(db: stale2_db, lock: null, generation: probe.generation, identity: probe.identity)
  let old_view2 = xdrt.View(id: probe.view.id, kind: probe.view.kind, version: probe.view.version, input: probe.view.input,
                            checkpoint: probe.view.checkpoint, wake: model.Started, cancel_reason: probe.view.cancel_reason,
                            live: probe.view.live, revision: probe.view.revision)
  let old_effect2 = xdrt.Effect(task: probe.effect.task, number: probe.effect.number, key: probe.effect.key, operation: probe.effect.operation,
                                payload: probe.effect.payload, attempt: probe.effect.attempt, probe: probe.effect.probe, fence: probe.effect.fence,
                                ticket: probe.effect.ticket, note: probe.effect.note)
  let seq_before2 = recovered.db.query("SELECT seq FROM store")?.rows[0][0].require(Int)?
  let commit_two = match xdrt.commit(stale2, old_view2, model.Step(children: [], move: .Advance({x: 1})), now) {
    Err(model.XdError.Fenced {..}) => "fenced",
    Ok(_) => "accepted",
    Err(_) => "other",
  }
  let settle_two = match xdrt.settle(stale2, old_effect2, .Applied(null), now) {
    Err(model.XdError.Fenced {..}) => "fenced",
    Ok(_) => "accepted",
    Err(_) => "other",
  }
  let seq_after2 = recovered.db.query("SELECT seq FROM store")?.rows[0][0].require(Int)?
  stale2_db.close()
  pilot.same("the killed owner's commit", commit_two, "fenced")
  pilot.same("the killed owner's settle", settle_two, "fenced")
  pilot.same("no stale write took after the kill", f"{seq_after2 == seq_before2}", "true")
  let _ = xdrt.settle(recovered, reconcile, .NotApplied("d6 stale-owner probe: the owner was killed"), now)?
  xdrt.close(recovered)
  emit(ns, "stale_owner", "pilot", "fenced", {generation_before: f"{gen_old}", generation_after: f"{gen_new}", fenced_commit: "1",
       fenced_settle: "1", killed_generation_before: f"{probe.generation}",
       killed_generation_after: f"{probe.generation + 1}", killed_fenced_commit: "1", killed_fenced_settle: "1",
       accepted_stale: "0", restarts: "1", reconciled: "1"})
  Ok(f"d6 stale_owner pilot=pass incumbent=pass inc_stale_rejected=2 inc_stale_accepted=0 inc_handoff_refused_alive=1 pilot_fenced=4 pilot_accepted_stale=0 pilot_generations={gen_old}->{gen_new},{probe.generation}->{probe.generation + 1} pilot_restarts=1 admission={admission_name(ns)} result=pass")
}

proc pending_case(ns: Ns, decision: Str) -> Result[Map[Any], Error] {
  let dir = ns.labs / f"f-p-{decision}"
  dir.mkdir()
  let workspace = dir / "work"
  workspace.mkdir()
  let store = dir / "turn.xd"
  let command = "printf x > approved.txt"
  let reply = if decision == "allow" { "approved reply" } else { "denied reply" }
  let plan = [
    pilot.tool_step("call-1", "shell", json.encode({action: "run", command})?, 5, 2),
    pilot.final_step(reply, 8, 2),
  ]
  var mm = model_start("xfx", plan)?
  let spec = spec_write(dir, "22222222222222222222222222222222", "approve shell", mm.listener.port, workspace, ["shell"],
                        {shell: "ask", "*": "deny"}, 4)?
  let knobs = knobs_write(dir, store, false, 60000)?
  let out1 = dir / "out1.json"
  let first = owner_spawn(ns, ["run", store.display(), spec.display(), knobs.display(), out1.display()], dir / "stdout1", dir / "err1")?
  let approved_file = workspace / "approved.txt"
  var shown: Any = null
  var permission_key = ""
  let deadline = time.now() + 40000
  loop {
    mm = served(mm)?
    let said = xd_say(ns, ["show", store.display(), "turn"])?
    if said.code != 0 {
      assert time.now() < deadline, "the owner never parked on the permission"
      time.sleep(20ms)
      continue
    }
    let lines = xd_lines(said)?
    if !lines.is_empty() {
      let task = json.get(lines[0], ["task"], null)
      if pilot.at(task, ["phase"]) == "sleeping" {
        shown = lines[0]
        let ref = json.decode(pilot.at(task, ["checkpoint"]))?.require(Map[Any])?
        permission_key = pilot.at(ref, ["permission_key"])
        break
      }
    }
    assert time.now() < deadline, "the owner never parked on the permission"
    time.sleep(20ms)
  }
  pilot.expect(permission_key.starts_with("permit-"), "no permission key was stored")
  pilot.same("the permission key length", f"{permission_key.byte_len()}", "55")
  pilot.expect(!(approved_file.exists() ?? false), "an unapproved tool ran before the decision")
  let _ = shown
  emit(ns, "pending_approval", f"pilot_{decision}", "await", {permission_key: permission_key, phase: "sleeping", ran_before: "false"})
  kill_pid(first.pid)
  let _ = wait first
  close_held(mm)
  pilot.expect(!(approved_file.exists() ?? false), "the tool ran while no decision was made")
  let delivered = xd_ok(ns, ["signal", store.display(), "turn", permission_key, if decision == "allow" { "\"allow\"" } else { "\"deny\"" }])?
  let delivery = xd_lines(delivered)?
  pilot.same("the early signal", pilot.at(delivery[0], ["answer"]), "delivered")
  pilot.expect(!(approved_file.exists() ?? false), "the tool ran on a signal before the owner restarted")
  let out2 = dir / "out2.json"
  let knobs2 = knobs_write(dir, store, true, 60000)?
  let second = owner_spawn(ns, ["run", store.display(), spec.display(), knobs2.display(), out2.display()], dir / "stdout2", dir / "err2")?
  mm = serve_until_owner(mm, out2)?
  let _ = process.wait_timeout([second], 10s)?
  let ran = read_json_line(out2)?
  pilot.same("the verdict", pilot.at(ran, ["verdict"]), "completed")
  pilot.same("the outcome text", pilot.at(ran, ["outcome", "text"]), reply)
  if decision == "allow" {
    pilot.same("the approved file", (approved_file.read_text() ?? "").trim(), "x")
  } else {
    pilot.expect(!(approved_file.exists() ?? false), "a denied tool ran")
  }
  let _ = mm.listener.close()
  emit(ns, "pending_approval", f"pilot_{decision}", "decided", {decision: decision, verdict: "completed", ran: if decision == "allow" { "1" } else { "0" },
       early_signal: "delivered", decision_count: "1"})
  Ok({decision: decision, verdict: "completed", text: reply, ran: if decision == "allow" { "1" } else { "0" }, early_signal: "delivered"})
}

proc scenario_pending_approval(ns: Ns) -> Result[Str, Error] {
  let paths = ["approved.txt", "rule-denied.txt"]
  let allow_command = "printf ok > approved.txt"
  let deny_command = "touch rule-denied.txt; echo rule-denied"
  let plan = [
    pilot.tool_step("call-1", "shell", json.encode({action: "run", command: allow_command})?, 10, 5),
    pilot.tool_step("call-2", "shell", json.encode({action: "run", command: deny_command})?, 10, 5),
    pilot.final_step("proof\nACCEPTANCE: met", 12, 3),
  ]
  let mm = model_start("fx", plan)?
  let lab = lab_create(ns, "f-inc", mm.listener.port, "incumbent")?
  let id = start_worker(lab, paths, 1)?
  let ended = wait_terminal(lab, mm, id)?
  let _ = mm.listener.close()
  pilot.same("incumbent state", pilot.at(ended.status, ["state"]), "succeeded")
  pilot.same("incumbent claim", pilot.at(ended.status, ["acceptance_claim"]), "met")
  pilot.same("the allowed file", (lab.work / "approved.txt").read_text()?.trim(), "ok")
  pilot.expect(!((lab.work / "rule-denied.txt").exists() ?? false), "the denied shell command ran")
  let output = run_output(lab, id)?
  let receipt = json.read(fp"{output}")?
  pilot.expect(pilot.at(receipt, ["permission_requests"]) != "0", "the supervisor decided no permission request")
  pilot.same("termination", pilot.at(receipt, ["termination"]), "verified")
  var allowed_decisions = 0
  var rejected_decisions = 0
  var hook_blocks = 0
  for line in fp"{output}.events.ndjson".lines()? {
    continue when line.trim() == ""
    let entry = json.decode(line)?
    let kind = pilot.at(entry, ["update", "sessionUpdate"])
    if kind == "permission_request_decided" {
      if pilot.at(entry, ["update", "decision", "optionId"]) == "allow_once" { allowed_decisions += 1 } else { rejected_decisions += 1 }
    }
    if kind == "tool_call_update" and pilot.at(entry, ["update", "status"]) == "failed" and "d6 lab rule" in line { hook_blocks += 1 }
  }
  pilot.same("the allowed decision", f"{allowed_decisions}", "1")
  pilot.same("the deny reached the supervisor or the FX hook", f"{rejected_decisions + hook_blocks}", "1")
  pilot.same("incumbent admissions", f"{session_ids(lab)?.len()}", "1")
  finish_lab(lab)
  emit(ns, "pending_approval", "incumbent", "shell_guard", {permission_requests: pilot.at(receipt, ["permission_requests"]),
       allow_decisions: f"{allowed_decisions}", reject_decisions: f"{rejected_decisions}", hook_blocks: f"{hook_blocks}", allow_ran: "1",
       deny_ran: "0", state: "succeeded"})
  let allowed = pending_case(ns, "allow")?
  let denied = pending_case(ns, "deny")?
  pilot.same("the allow decision", pilot.at(allowed, ["ran"]), "1")
  Ok(f"d6 pending_approval pilot=pass incumbent=pass inc_permission_requests={pilot.at(receipt, ["permission_requests"])} inc_allow_decisions={allowed_decisions} inc_reject_decisions={rejected_decisions} inc_hook_blocks={hook_blocks} inc_allow_ran=1 inc_deny_ran=0 pilot_allow_ran={pilot.at(allowed, ["ran"])} pilot_deny_ran={pilot.at(denied, ["ran"])} pilot_early_signal=delivered,delivered unapproved_runs=0 admission={admission_name(ns)} result=pass")
}

proc scenario_uncertain_effect(ns: Ns) -> Result[Str, Error] {
  let paths = ["d6-marker.txt"]
  let command = "printf x >> d6-marker.txt; sleep 2"
  let plan = [
    pilot.tool_step("call-1", "shell", json.encode({action: "run", command})?, 10, 5),
    pilot.hold_step(),
  ]
  let mm = model_start("fx", plan)?
  let lab = lab_create(ns, "g-inc", mm.listener.port, "incumbent")?
  let id = start_worker(lab, paths, 1)?
  var current = mm
  let marker = lab.work / "d6-marker.txt"
  let deadline = time.now() + 20000
  while !(marker.exists() ?? false) {
    current = serve_until_asked(current, 1, 5000)?
    if !(marker.exists() ?? false) {
      assert time.now() < deadline, "the incumbent shell side effect never appeared"
      time.sleep(20ms)
    }
  }
  let record = record_of(lab, id)?
  let supervisor_pid = json.get(record, ["execution", "run", "pid"], null).require(Int)?
  let fx_child = child_pid_of(lab, id)?
  kill_pid(fx_child)
  kill_pid(supervisor_pid)
  wait_gone(fx_child)
  wait_gone(supervisor_pid)
  close_held(current)
  let status = wait_not_running(lab, id)?
  pilot.same("incumbent state after the kill", pilot.at(status, ["state"]), "unknown_or_interrupted")
  pilot.same("incumbent marker", f"{file_count(marker)?}", "1")
  let feedback = lab.root / "feedback.txt"
  feedback.write("go on after the crash\n")
  let resumed = bridge(lab, ["resume", lab.repository.display(), id, feedback.display()])?
  pilot.expect(resumed.code != 0, "the incumbent resumed an unknown_or_interrupted run")
  pilot.expect("not known complete" in resumed.err or "unknown_or_interrupted" in resumed.err or "interrupted" in resumed.err,
               f"the incumbent resume refusal named something else: {one_line(ns, resumed.err)}")
  let cancelled = bridge_ok(lab, ["cancel", lab.repository.display(), id])?
  let answer = json.decode(cancelled.out.trim())?
  pilot.same("cancel released", pilot.at(answer, ["released"]), "false")
  pilot.expect("uncommitted changes" in pilot.at(answer, ["note"]), f"cancel kept the lease for another reason: {pilot.at(answer, ["note"])}")
  pilot.expect(!lease_names(lab)?.is_empty(), "the incumbent lease was released over an unknown effect")
  pilot.same("incumbent admissions", f"{session_ids(lab)?.len()}", "1")
  let _ = mm.listener.close()
  finish_lab(lab)
  emit(ns, "uncertain_effect", "incumbent", "killed", {state: "unknown_or_interrupted", marker_count: "1", resume_refused: "true",
       cancel_released: "false", lease_kept: "true", admissions: "1"})

  var applied_ran = 0
  var retry_ran = 0
  for variant in ["applied", "not-applied"] {
    let dir = ns.labs / f"g-p-{variant}"
    dir.mkdir()
    let workspace = dir / "work"
    workspace.mkdir()
    let store = dir / "turn.xd"
    let marker_path = workspace / "marker.txt"
    let shell_command = "printf x >> marker.txt; sleep 1"
    let tool_plan = [
      pilot.tool_step("call-1", "shell", json.encode({action: "run", command: shell_command})?, 5, 2),
      pilot.final_step("done after effect", 7, 2),
    ]
    var gm = model_start("xfx", tool_plan)?
    let spec = spec_write(dir, "33333333333333333333333333333333", "run shell once", gm.listener.port, workspace, ["shell"],
                          {shell: "allow", "*": "deny"}, 4)?
    let knobs = knobs_write(dir, store, false, null)?
    let out1 = dir / "out1.json"
    let first = owner_spawn(ns, ["run", store.display(), spec.display(), knobs.display(), out1.display()], dir / "stdout1", dir / "err1")?
    let deadline1 = time.now() + 30000
    while !(marker_path.exists() ?? false) {
      gm = served(gm)?
      assert time.now() < deadline1, "the pilot shell side effect never appeared"
      time.sleep(10ms)
    }
    kill_pid(first.pid)
    let _ = wait first
    close_held(gm)
    pilot.same(f"{variant}: one side effect before recovery", f"{file_count(marker_path)?}", "1")
    let out2 = dir / "out2.json"
    let knobs_idle = knobs_write(dir, store, true, null)?
    let second = owner_spawn(ns, ["run", store.display(), spec.display(), knobs_idle.display(), out2.display()], dir / "stdout2", dir / "err2")?
    let _ = wait second
    let ran2 = read_json_line(out2)?
    pilot.same(f"{variant}: the second owner", pilot.at(ran2, ["status"]), "idle")
    let open = xd_lines(xd_ok(ns, ["unresolved", store.display()])?)?
    pilot.same(f"{variant}: unresolved effects", f"{open.len()}", "1")
    pilot.same(f"{variant}: unresolved state", pilot.at(open[0], ["state"]), "unknown")
    pilot.same(f"{variant}: unresolved operation", pilot.at(open[0], ["operation"]), "tool.shell")
    pilot.same(f"{variant}: no replay while unresolved", f"{file_count(marker_path)?}", "1")
    let number = pilot.at(open[0], ["number"])
    if variant == "applied" {
      let outcome_text = json.encode({exit_code: 0, signal: null, stdout: "", stderr: "", truncated: false})?
      let applied_value = json.encode({arguments: {action: "run", command: shell_command}, success: true, text: outcome_text})?
      let _ = xd_ok(ns, ["resolve", store.display(), "turn", number, "applied", applied_value])?
    } else {
      let _ = xd_ok(ns, ["resolve", store.display(), "turn", number, "not-applied", "d6 pilot: the shell side effect was not applied"])?
    }
    let out3 = dir / "out3.json"
    let third = owner_spawn(ns, ["run", store.display(), spec.display(), knobs_idle.display(), out3.display()], dir / "stdout3", dir / "err3")?
    gm = serve_until_owner(gm, out3)?
    let _ = process.wait_timeout([third], 10s)?
    let ran3 = read_json_line(out3)?
    pilot.same(f"{variant}: the final status", pilot.at(ran3, ["status"]), "done")
    pilot.same(f"{variant}: the final verdict", pilot.at(ran3, ["verdict"]), "completed")
    pilot.same(f"{variant}: the final text", pilot.at(ran3, ["outcome", "text"]), "done after effect")
    let shown = show_task(ns, store, "turn")?
    let shell_effect = effect_of(shown, "tool.shell")
    pilot.same(f"{variant}: the effect state", pilot.at(shell_effect, ["state"]), "applied")
    if variant == "applied" {
      pilot.same("applied: no replay", f"{file_count(marker_path)?}", "1")
      pilot.same("applied: one attempt", pilot.at(shell_effect, ["attempt"]), "1")
      applied_ran = file_count(marker_path)?
    } else {
      pilot.same("not-applied: one retry ran", f"{file_count(marker_path)?}", "2")
      pilot.same("not-applied: two attempts", pilot.at(shell_effect, ["attempt"]), "2")
      retry_ran = file_count(marker_path)?
    }
    let _ = gm.listener.close()
    emit(ns, "uncertain_effect", f"pilot_{variant}", "resolved", {resolution: variant, unknown: "1", resolved: "1",
         marker_count: f"{file_count(marker_path)?}", attempts: pilot.at(shell_effect, ["attempt"]), verdict: "completed"})
  }
  Ok(f"d6 uncertain_effect pilot=pass incumbent=pass inc_state=unknown_or_interrupted inc_marker=1 inc_resume_refused=true inc_cancel_released=false pilot_unknown=1 resolved_applied=1 resolved_not_applied=1 applied_markers={applied_ran} retry_markers={retry_ran} blind_replays=0 admission={admission_name(ns)} result=pass")
}

proc run_scenario(ns: Ns, name: Str) -> Result[Str, Error] {
  defer { let _ = cleanup_all() }
  match name {
    "baseline" => scenario_baseline(ns)
    "coordinator_kill" => scenario_coordinator_kill(ns)
    "worker_disconnect" => scenario_worker_disconnect(ns)
    "duplicate_result" => scenario_duplicate_result(ns)
    "stale_owner" => scenario_stale_owner(ns)
    "pending_approval" => scenario_pending_approval(ns)
    "uncertain_effect" => scenario_uncertain_effect(ns)
    else => fail f"unknown scenario {name}"
  }
}

let usr_src_default = f"{env_of("HOME", "")}/repos/usr"
let xfx_src_default = f"{env_of("HOME", "")}/repos/xfx"
var check_only = false
var namespace_arg = ""
var usr_src_arg = usr_src_default
var xfx_src_arg = xfx_src_default
var xfx_rev_arg = ""
var evidence_arg = ""
var scenarios_arg = ""
var all_flag = true
var index = 0
while index < args.len() {
  let word = args[index]
  if word == "--check-deps" { check_only = true; index += 1; continue }
  if word == "--all" { all_flag = true; scenarios_arg = ""; index += 1; continue }
  if word == "--namespace" and index + 1 < args.len() { namespace_arg = args[index + 1]; index += 2; continue }
  if word == "--scenarios" and index + 1 < args.len() { scenarios_arg = args[index + 1]; all_flag = false; index += 2; continue }
  if word == "--usr-src" and index + 1 < args.len() { usr_src_arg = args[index + 1]; index += 2; continue }
  if word == "--xfx-src" and index + 1 < args.len() { xfx_src_arg = args[index + 1]; index += 2; continue }
  if word == "--xfx-rev" and index + 1 < args.len() { xfx_rev_arg = args[index + 1]; index += 2; continue }
  if word == "--evidence" and index + 1 < args.len() { evidence_arg = args[index + 1]; index += 2; continue }
  eprint $USAGE
  exit 2
}
if check_only {
  exit check_deps(fp"{usr_src_arg}", fp"{xfx_src_arg}")?
}
if namespace_arg == "" {
  eprint $USAGE
  exit 2
}
var selected: List[Str] = []
if all_flag or scenarios_arg == "" {
  selected = SCENARIOS
} else {
  for word in scenarios_arg.split(",") {
    let name = word.trim()
    assert name in SCENARIOS, f"unknown scenario {name}; expected one of {SCENARIOS.join(", ")}"
    selected += [name]
  }
}
let ns = build_namespace(fp"{namespace_arg}", fp"{usr_src_arg}", fp"{xfx_src_arg}", xfx_rev_arg, evidence_arg)?
print f"d6 namespace root=$NS admission={admission_name(ns)} xsh={ns.xsh_version} usr={ns.usr_sha} xfx={ns.xfx_sha} xd={ns.xd_sha} fx={ns.fx_sha} usr_xsh={ns.usr_xsh} artifact={ns.artifact_sha} artifact_bytes={ns.artifact_bytes} cache_seeded={ns.cache_seeded}"
emit(ns, "namespace", "setup", "pins", {admission: admission_name(ns), xsh: ns.xsh_version, usr_sha: ns.usr_sha, xfx_sha: ns.xfx_sha,
     xd_sha: ns.xd_sha, fx_sha: ns.fx_sha, usr_xsh: ns.usr_xsh, artifact_sha: ns.artifact_sha, artifact_bytes: ns.artifact_bytes, target: ns.target.artifact,
     cache_seeded: ns.cache_seeded, evidence: f"{ns.evidence}"})
var failures = 0
for chosen in selected {
  match run_scenario(ns, chosen) {
    Ok(line) => {
      print $line
      emit(ns, chosen, "summary", "line", {line: line, result: "pass"})
    }
    Err(failure) => {
      let line = f"d6 {chosen} pilot=fail incumbent=n/a error={one_line(ns, failure.message)} result=fail"
      print $line
      emit(ns, chosen, "summary", "line", {line: line, result: "fail", error: one_line(ns, failure.message)})
      failures += 1
    }
  }
}
cleanup_all()
if failures > 0 { exit 1 }
exit 0
