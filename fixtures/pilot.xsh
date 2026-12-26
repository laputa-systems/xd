##! Scripted loopback model replies and small checks for the controlled fleet pilot in dev/pilot.xsh.
##!
##! The pilot serves OpenAI chat-completions over a loopback socket to a real FX worker (one chunk per
##! reply, the shape usr's bridge-fx test uses) and to a real XFX worker (separate delta, finish and usage
##! chunks, the shape xfx's worker test uses). Nothing here touches the host or reads a secret.

use json

## One tool call that the scripted model asks for.
export type ToolCall = {id: Str, name: Str, arguments: Str}

## One scripted model reply: ask for calls, end the turn with text, or hold the request unanswered.
export type Step = {kind: Str, calls: List[ToolCall], text: Str, inputs: Int, outputs: Int}

## A reply that asks for one tool call, with the usage numbers the reply reports.
export pure tool_step(id: Str, name: Str, arguments: Str, inputs: Int, outputs: Int) -> Step {
  Step(kind: "tool", calls: [ToolCall(id:, name:, arguments:)], text: "", inputs:, outputs:)
}

## A reply that ends the turn with TEXT.
export pure final_step(text: Str, inputs: Int, outputs: Int) -> Step {
  Step(kind: "final", calls: [], text:, inputs:, outputs:)
}

## A request that the pilot keeps open until it closes or answers the connection itself.
export pure hold_step() -> Step {
  Step(kind: "hold", calls: [], text: "", inputs: 0, outputs: 0)
}

pure sse(rows: List[Any]) -> Result[Str, Error] {
  let parts = [f"data: {json.encode(row)?}" for row in rows]
  Ok(parts.join("\n\n") + "\n\ndata: [DONE]\n\n")
}

## One FX reply: a single chunk that carries the delta, the finish reason and the usage, as usr's bridge-fx test serves it.
export proc fx_sse(model: Any, step: Step) -> Result[Str, Error] {
  fail "an FX reply carries one tool call" when step.kind == "tool" and step.calls.len() != 1
  var delta: Map[Any] = {role: "assistant"}
  var reason = "stop"
  if step.kind == "final" {
    delta["content"] = step.text
  } else {
    let call = step.calls[0]
    delta["tool_calls"] = [{index: 0, id: call.id, type: "function", function: {name: call.name, arguments: call.arguments}}]
    reason = "tool_calls"
  }
  let chunk = {
    id: "fixture", object: "chat.completion.chunk", created: 1, model, choices: [{index: 0, delta, finish_reason: reason}],
    usage: {prompt_tokens: step.inputs, completion_tokens: step.outputs, total_tokens: step.inputs + step.outputs},
  }
  Ok(f"data: {json.encode(chunk)?}\n\ndata: [DONE]\n\n")
}

## One XFX tool reply: a chunk per call, a finish chunk and a usage chunk.
export proc xfx_tool_sse(model: Any, step: Step) -> Result[Str, Error] {
  let rows: List[Any] = collect {
    for index in range(step.calls.len()) {
      let call = step.calls[index]
      let entry = {index: index, id: call.id, type: "function", function: {name: call.name, arguments: call.arguments}}
      let row: Any = {id: "chat-tool", model, choices: [{index: 0, delta: {tool_calls: [entry]}, finish_reason: null}]}
      yield row
    }
    let last: Any = {id: "chat-tool", model, choices: [{index: 0, delta: {}, finish_reason: "tool_calls"}]}
    yield last
    let usage: Any = {id: "chat-tool", model, choices: [], usage: {prompt_tokens: step.inputs, completion_tokens: step.outputs, total_tokens: step.inputs + step.outputs}}
    yield usage
  }
  sse(rows)
}

## One XFX text reply: an assistant chunk, a stop chunk and a usage chunk.
export proc xfx_final_sse(model: Any, step: Step) -> Result[Str, Error] {
  let rows: List[Any] = [
    {id: "chat-local", model, choices: [{index: 0, delta: {role: "assistant", content: step.text}, finish_reason: null}]},
    {id: "chat-local", model, choices: [{index: 0, delta: {}, finish_reason: "stop"}]},
    {id: "chat-local", model, choices: [], usage: {prompt_tokens: step.inputs, completion_tokens: step.outputs, total_tokens: step.inputs + step.outputs}},
  ]
  sse(rows)
}

## The event-stream body of one scripted reply for FORMAT, which is `fx` or `xfx`.
export proc reply_body(format: Str, model: Any, step: Step) -> Result[Str, Error] {
  if format == "xfx" {
    return xfx_tool_sse(model, step) when step.kind == "tool"
    return xfx_final_sse(model, step)
  }
  fx_sse(model, step)
}

## The text of a value inside decoded JSON; the JSON of anything else, and nothing when it is missing.
export proc at(value: Any, place: List[Any]) -> Str {
  let found = json.get(value, place, null)
  if found is Str { found } else if found == null { "" } else { json.encode(found) ?? "" }
}

## Refuses unless GOT equals WANTED.
export proc same(label: Str, got: Str, wanted: Str) -> Result[Unit, Error] {
  fail f"{label}: [{got}] is not [{wanted}]" when got != wanted
  Ok(())
}

## Refuses unless CONDITION holds.
export proc expect(condition: Bool, message: Str) -> Result[Unit, Error] {
  fail message when !condition
  Ok(())
}

## How many times TEXT contains NEEDLE, without overlap.
export pure occurrences(text: Str, needle: Str) -> Int {
  var found = 0
  var rest = text
  loop {
    guard let index = rest.find(needle) else { return found }
    found += 1
    rest = rest[index + needle.byte_len()..]
  }
}

## One real xd owner script the pilot writes into its isolated namespace. It runs one XFX turn through
## the XFX durable driver (xd_driver) on a store, or commits one probe effect and reports what it captured
## before waiting to be killed. It needs the xfx source modules and the xd modules on XSH_MODULE_PATH, so
## it lives here as text rather than as a checked xd module.
export const OWNER_SCRIPT = r"""##! One real xd owner process for the controlled fleet pilot in dev/pilot.xsh.
##!
##!   xsh owner.xsh run STORE SPEC KNOBS OUT
##!   xsh owner.xsh probe STORE OUT
##!
##! `run` opens STORE with the xfx.turn kind, admits the root task once from SPEC and drives it with the
##! XFX durable driver (xd_driver). `probe` opens STORE with the pilot.probe kind, admits one task, commits
##! a non-repeatable effect and reports the owner generation, identity, captured view and captured effect
##! before waiting to be killed. Both write one JSON line to OUT and never touch a host service: the
##! loopback provider runs in the pilot process.

use config.identity as identity
use json
use mcp.children
use permission.rules as permission
use time
use turn.step
use xd.model
use xd.runtime as xdrt
use xd_driver

type Spec = {
  home: Str, session: Str, prompt: Str, url: Str, provider: Str, model: Str, effort: Str, steps: Int,
  timeout_ms: Int, workspace: Str, tools: List[Str], policy: Map[Any],
}
type Knobs = {stop_on_idle: Bool, store_path: Str?, permission_timeout_ms: Int?}
type ViewFields = {
  id: Str, kind: Str, version: Int, input: Any, checkpoint: Any, cancel_reason: Str?, live: Int, revision: Int,
}
type EffectFields = {
  task: Str, number: Int, key: Str, operation: Str, payload: Any, attempt: Int, probe: Int, fence: Int, ticket: Int,
  note: Str?,
}
type Probe = {generation: Int, identity: Str, view: ViewFields, effect: EffectFields}
type Ran = {generation: Int, submitted: Bool, status: Str, verdict: Str?, outcome: Any, due: Int?}

proc spec_of(location: Path) -> Result[Spec, Error] {
  json.decode(location.read_text()?)?.require(Spec)
}

proc route_for(provider: Str) -> identity.Route {
  match provider {
    "opencode-go" => identity.Go
    "openrouter" => identity.Router
    "gateway" => identity.Gateway
    "omlx" => identity.Local
    else => identity.Configured
  }
}

proc ask_of(spec: Spec) -> Result[identity.Ask, Error] {
  let rules = permission.decode(spec.policy.get("read") ?? "deny")
  Ok(identity.Ask(home: fp"{spec.home}", provider: spec.provider, route: route_for(spec.provider), url: spec.url, model: spec.model,
    effort: identity.effort_of(spec.effort)?, prompt: spec.prompt, mode: identity.Acp, resume: spec.session, save: false,
    steps: spec.steps, timeout: time.millis(spec.timeout_ms), timeout_ms: spec.timeout_ms, rules: rules, policy: spec.policy,
    workspace: spec.workspace, mcp_limit: 8, system: "", tools: spec.tools))
}

proc options_of(knobs: Knobs) -> xd_driver.Options {
  let path: Path? = if knobs.store_path == null { null } else { fp"{knobs.store_path ?? ""}" }
  xd_driver.Options(crash_at: null, crash_operation: null, stop_on_idle: knobs.stop_on_idle, store_path: path,
                    permission_timeout_ms: knobs.permission_timeout_ms)
}

proc run_turn(store: Path, spec: Spec, knobs: Knobs) -> Result[Ran, Error] {
  let owner = xdrt.open(store, xd_driver.kinds())?
  let generation = owner.generation
  var submitted = false
  if xdrt.inspect(owner.db, "turn")? == null {
    let ask = ask_of(spec)?
    let host = children.prepare([], 8)?
    let config = step.config_of(ask, spec.session, spec.workspace, children.schemas(host))?
    children.close(host)
    let input = xd_driver.turn_input(spec.session, spec.prompt, fp"{spec.home}", config)?
    let root = model.Child(name: "turn", kind: xd_driver.KIND, version: xd_driver.VERSION, input: input)
    let admitted = xdrt.submit(owner.db, root, time.now())?
    assert admitted == xdrt.Admitted, "the root task was not admitted"
    submitted = true
  }
  let report = cd (fp"{spec.workspace}") { xd_driver.drive(owner, "turn", options_of(knobs)) }?
  let _ = xdrt.close(owner)
  let verdict = if let found = report.verdict { f"{found}" } else { null }
  Ok(Ran(generation: generation, submitted: submitted, status: f"{report.status}", verdict: verdict, outcome: report.outcome, due: report.due))
}

proc probe(store: Path) -> Result[Probe, Error] {
  let kinds = [xdrt.Kind(name: "pilot.probe", oldest: 1, current: 1)]
  let owner = xdrt.open(store, kinds)?
  let root = model.Child(name: "probe", kind: "pilot.probe", version: 1, input: {n: 1})
  let admitted = xdrt.submit(owner.db, root, time.now())?
  assert admitted == xdrt.Admitted, "the probe task was not admitted"
  let view = match xdrt.next(owner, time.now())? {
    xdrt.Advance(found) => found
    else => { fail "expected an Advance turn" }
  }
  let request = model.Request(operation: "pilot.probe.op", payload: {n: 2}, policy: .Once, attempts: 2, delay: 0)
  let committed = xdrt.commit(owner, view, model.Step(children: [], move: model.Perform({x: 1}, request)), time.now())?
  match committed {
    xdrt.Committed(_) => ()
    xdrt.Broke(_, why) => fail f"the probe step was refused: {why}"
  }
  let effect = match xdrt.next(owner, time.now())? {
    xdrt.Perform(found) => found
    else => { fail "expected a Perform turn" }
  }
  let fields = ViewFields(id: view.id, kind: view.kind, version: view.version, input: view.input, checkpoint: view.checkpoint,
    cancel_reason: view.cancel_reason, live: view.live, revision: view.revision)
  let captured = EffectFields(task: effect.task, number: effect.number, key: effect.key, operation: effect.operation,
    payload: effect.payload, attempt: effect.attempt, probe: effect.probe, fence: effect.fence, ticket: effect.ticket, note: effect.note)
  Ok(Probe(generation: owner.generation, identity: owner.identity, view: fields, effect: captured))
}

match args {
  ["run", store, spec_file, knobs_file, out_file] => {
    let ran = run_turn(fp"{store}", spec_of(fp"{spec_file}")?, json.decode(fp"{knobs_file}".read_text()?)?.require(Knobs)?)?
    fp"{out_file}".write(json.encode(ran)? + "\n")?
  }
  ["probe", store, out_file] => {
    let found = probe(fp"{store}")?
    fp"{out_file}".write(json.encode(found)? + "\n")?
    while true { time.sleep(60s)? }
  }
  else => {
    eprint "usage: xsh owner.xsh run|probe STORE ..."
    exit 2
  }
}
"""


## A scripted OpenAI chat-completions upstream for the live harness self-test. It serves PLAN's scripted
## reply (format `fx` or `xfx`), writes its port to PORT_FILE and one JSON line per request to LOG_FILE
## with only method, target, whether an Authorization header was present, content type and body length.
export const UPSTREAM_SCRIPT = r"""##! Scripted OpenAI chat-completions upstream for the D6 live harness self-test.
##!
##!   xsh upstream.xsh PLAN PORT_FILE LOG_FILE

use bytes
use json
use net

type Plan = {format: Str, text: Str, inputs: Int, outputs: Int, count: Int}

proc sse_for(format: Str, model: Str, plan: Plan) -> Result[Str, Error] {
  if format == "xfx" {
    let rows: List[Any] = [
      {id: "fixture", model: model, choices: [{index: 0, delta: {role: "assistant", content: plan.text}, finish_reason: null}]},
      {id: "fixture", model: model, choices: [{index: 0, delta: {}, finish_reason: "stop"}]},
      {id: "fixture", model: model, choices: [], usage: {prompt_tokens: plan.inputs, completion_tokens: plan.outputs, total_tokens: plan.inputs + plan.outputs}},
    ]
    return Ok([f"data: {json.encode(row)?}" for row in rows].join("\n\n") + "\n\ndata: [DONE]\n\n")
  }
  let chunk = {id: "fixture", object: "chat.completion.chunk", created: 1, model: model, choices: [{index: 0, delta: {role: "assistant", content: plan.text}, finish_reason: "stop"}], usage: {prompt_tokens: plan.inputs, completion_tokens: plan.outputs, total_tokens: plan.inputs + plan.outputs}}
  Ok(f"data: {json.encode(chunk)?}\n\ndata: [DONE]\n\n")
}

proc serve_one(listener: TcpListener, plan: Plan) -> Result[Any, Error] {
  let conn = listener.accept(timeout: 120s)?
  var raw = b""
  while net.parse_request_head(raw)? == null {
    let part = conn.recv(8192, timeout: 10s)?
    assert !part.is_empty(), "the upstream connection closed before its request head"
    raw = bytes.concat([raw, part])
  }
  guard let head = net.parse_request_head(raw)? else { fail "missing request head" }
  var authorization = false
  var content_type = ""
  for h in head.headers {
    if h.name.lower() == "authorization" { authorization = h.value.trim() != "" }
    if h.name.lower() == "content-type" { content_type = h.value.trim() }
  }
  let sizes = [h.value as Int for h in head.headers if h.name.lower() == "content-length"]
  let wanted = if sizes.is_empty() { 0 } else { sizes[0] }
  var body = raw[head.consumed..]
  while body.len() < wanted {
    let part = conn.recv(65536, timeout: 10s)?
    break when part.is_empty()
    body = bytes.concat([body, part])
  }
  let asked = json.decode(body.utf8() ?? "")?.require(Map[Any])?
  let model_name = if let Ok(found) = (asked.get("model") ?? null).require(Str) { found } else { "selftest-model" }
  let sse = sse_for(plan.format, model_name, plan)?
  let reply = bytes.from_text(sse)
  let head_out = f"HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: {reply.len()}\r\nConnection: close\r\n\r\n"
  let _ = conn.send(bytes.concat([bytes.from_text(head_out), reply]), timeout: 10s)
  let _ = conn.close()
  Ok({method: head.method, target: head.target, authorization: authorization, content_type: content_type, body_len: body.len()})
}

match args {
  [plan_path, port_path, log_path] => {
    let plan = json.decode(fp"{plan_path}".read_text()?)?.require(Plan)?
    let listener = net.listen("127.0.0.1", 0)?
    fp"{log_path}".write("")
    fp"{port_path}".write(f"{listener.port}\n")
    var lines: List[Str] = []
    for _ in range(plan.count) {
      lines += [json.encode(serve_one(listener, plan)?)?]
      fp"{log_path}".write(lines.join("\n") + "\n")
    }
    exit 0
  }
  else => {
    eprint "usage: xsh upstream.xsh PLAN PORT_FILE LOG_FILE"
    exit 2
  }
}
"""
