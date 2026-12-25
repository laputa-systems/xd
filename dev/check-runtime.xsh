##! Check that both commands on PATH are the exact paired products in sources.lock.json.

use hash
use json
use process

proc accepted(inputs: List[Map[Any]], product: Str) -> Result[List[Str]] {
  let executable = process.which(product)?
  let digest = hash.sha256(executable)?.hex()
  var targets = []
  for item in inputs {
    let name = item.get("name")?.require(Str)?
    if name.starts_with(product + "-") and item.get("sha256")? == digest {
      targets = [@targets, item.get("target")?.require(Str)?]
    }
  }

  targets
}

let lock = json.read(p"sources.lock.json")?.require(Map[Any])?
assert lock.get("schema_version")? == 1
let inputs = lock.get("inputs")?.require(List[Map[Any]])?
let runtimes = accepted(inputs, "xsh")?
let testers = accepted(inputs, "xsht")?
assert runtimes.len() == 1 and runtimes == testers, "use a matching pinned xsh and xsht pair on PATH"
