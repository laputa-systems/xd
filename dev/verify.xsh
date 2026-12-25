##! Run the frozen cases on one checkout and print a version 1 hillclimb score report.
##!
##!   xsh dev/verify.xsh TREE HEAD [PROFILE:ID]
##!
##! TREE must be a clean checkout of HEAD. The report always covers every frozen case. A case that did not
##! run is untested, never native. Exits 1 unless every case is native, after printing the report.

use bytes
use hash
use json
use process

type Frozen = {version: Int, corpus: Map[Str], cases: Map[List[Str]]}
type Event = {event: Str, case_id: Str? = null, outcome: Str? = null}
type Case = {
  profile: Str, id: Str, reference: Str, expected: Str, artifact: Str, observed: Str, applicable: Bool, outcome: Str, reason: Str,
}

const EXPECTED = "passed"

pure digest(text: Str) -> Str { hash.sha256(bytes.from_text(text)).hex() }

pure portable(id: Str) -> Str { id.replace("::", with: "/") }

proc tracked(folders: List[Str]) -> Result[Str] {
  let names = run.text git ls-files -s -- @folders
  Ok(digest(names))
}

if args.len() < 2 { eprint "usage: xsh dev/verify.xsh TREE HEAD [PROFILE:ID]" }
exit 2 if args.len() < 2
let head = args[1]
let focus = if args.len() > 2 { args[2] } else { "" }
let xsht = process.which("xsht")?
let good = cd (fp"{args[0]}") {
  assert (run.text git rev-parse HEAD).trim() == head, "TREE is not a checkout of HEAD"
  let dirt = run.text git status --porcelain
  assert dirt.trim() == "", "TREE has changes that HEAD does not have"
  let frozen = json.read(p"conformance/cases.json")?.require(Frozen)?
  assert frozen.version == 1
  for {key, value} in frozen.corpus {
    assert hash.sha256(fp"{key}")?.hex() == value, f"{key} is not the frozen corpus"
  }
  let wanted = [f"{profile}:{id}" for profile in frozen.cases.keys() for id in frozen.cases[profile]]
  assert focus == "" or focus in wanted, f"{focus} is not a frozen case"
  var outcomes: Map[Str] = {}
  tempdir scratch {
    let events = scratch / "events.jsonl"
    let _ = run.capture --text --timeout=280s $xsht test --events-jsonl $events
    for line in events.lines()? {
      let event = json.decode(line)?.require(Event)?
      let {case_id: id, outcome, ..} = event
      if event.event == "case_finished" and id != null and outcome != null { outcomes[id] = outcome }
    }
  }?
  let known = [id for profile in frozen.cases.keys() for id in frozen.cases[profile]]
  let strays = [id for id in outcomes.keys() if !(id in known)]
  assert strays.is_empty(), f"tests outside the frozen cases: {strays.join(", ")}"
  var cases: List[Case] = []
  for {key, value} in frozen.cases {
    for id in value {
      let observed = outcomes.get(id) ?? ""
      let native = observed == EXPECTED
      cases += [Case(
        profile: key, id: portable(id), reference: digest(f"{id} {EXPECTED}"), expected: EXPECTED,
        artifact: if observed == "" { "" } else { digest(f"{id} {observed}") }, observed:, applicable: true,
        outcome: if native { "native" } else if observed == "" { "untested" } else { "incorrect" },
        reason: if native { "" } else if observed == "" { "the case did not run" } else { f"the test {observed}" },
      )]
    }
  }
  print (json.encode({
    version: 1, subject: head, evaluator: tracked(["dev/verify.xsh", "sources.lock.json", "xsht-config.ini"])?,
    corpus: tracked(["conformance", "fixtures", "tests"])?, cases: cases,
  })?)
  cases |> all .outcome == "native"
}?
exit 1 if !good
