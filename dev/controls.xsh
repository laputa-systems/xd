##! Break the runtime on purpose, one defect at a time, and check that the tests notice each one.
##!
##!   xsh dev/controls.xsh [NAME-PART]
##!
##! Needs xsht on PATH. Works on copies below TMPDIR; the checkout stays as it is.

use json
use process

type Control = {name: Str, file: Str, find: Str, replace: Str}
type Event = {event: Str, case_id: Str? = null, outcome: Str? = null}
type Verdict = {name: Str, caught: Bool, by: Str}

const SUITE = ["tests/state.xsh", "tests/events.xsh", "tests/effects.xsh", "tests/pi.xsh", "explore_random", "tests/delegate.xsh"]

proc judge(control: Control, xsht: Path) -> Result[Verdict, Error] {
  let source = fs.cwd()?
  tempdir copy {
    for name in ["xd", "fixtures", "tests", "conformance", "xsht-config.ini", "xd.xsh"] {
      let from = source / name
      if from.is_dir() { let _ = fs.copy_tree(from, copy / name)? } else { from.copy(to: copy / name) }
    }
    let target = copy / control.file
    let text = target.read_text()?
    assert text.split(control.find).len() == 2, f"{control.name}: the control does not match once"
    target.write(text.replace(control.find, with: control.replace))
    cd (copy) {
      let checked = run.capture --text --timeout=60s $xsht check xd
      if !checked.status.ok {
        Verdict(name: control.name, caught: false, by: f"does not compile\n{checked.stdout}{checked.stderr}")
      } else {
        let suite = SUITE
        let out = run.capture --text --timeout=300s $xsht test --fail-fast --timeout 20s --events-jsonl events @suite
        let events = [json.decode(line)?.require(Event)? for line in p"events".lines()?]
        let failed = [f"{e.case_id ?? ""} {e.outcome ?? ""}" for e in events if e.event == "case_finished" and (e.outcome == "failed" or e.outcome == "timed_out")]
        Verdict(name: control.name, caught: !out.status.ok and !failed.is_empty(), by: failed.join(" "))
      }
    }?
  }
}

let part = if args.is_empty() { "" } else { args[0] }
let all = json.read(p"conformance/controls.json")?.require(List[Control])?
let chosen = [c for c in all if part in c.name]
assert !chosen.is_empty(), "no control matches"
let xsht = process.which("xsht")?
let untouched = judge(Control(name: "untouched", file: "xd/model.xsh", find: "use json\n", replace: "use json\n"), xsht)?
assert !untouched.caught and untouched.by == "", f"the tests fail without any defect: {untouched.by}"
let verdicts = chosen |> par-map(jobs: 4) { |c| judge(c, xsht)? }
for v in verdicts { print f"{if v.caught { "caught" } else { "MISSED" }}  {v.name}  {v.by}" }
let missed = [v for v in verdicts if !v.caught].len()
print f"{verdicts.len() - missed} of {verdicts.len()} controls caught"
exit 1 if missed > 0
