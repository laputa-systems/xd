##! The synthetic consumers end the same way whichever boundary their owner dies at.

use fixtures.consumers
use fixtures.drive

type Known = {name: Str, lines: List[Str]}

proc survive(ctx: TestContext, name: Str, operations: List[Str]) {
  let dir = test.temp_dir(ctx)?
  let work = [w for w in consumers.all() if w.name == name][0]
  let calm = drive.ledger()?
  let whole = drive.play(work, dir / "calm.xd", calm, [])?
  let wanted = drive.result(dir / "calm.xd", calm)?
  calm.close()
  for line in operations { assert line in wanted, f"{name}: no {line} in {wanted.join(", ")}" }
  assert whole.crashes == 0
  let results = range(whole.calls) |> par-map(jobs: 6) { |n|
    let service = drive.ledger()?
    let ran = drive.play(work, fp"{dir}/{n}.xd", service, [n + 1])?
    let seen = drive.result(fp"{dir}/{n}.xd", service)?
    service.close()
    Known(name: f"boundary {n + 1} of {whole.calls}, {ran.crashes} deaths", lines: seen)
  }
  for known in results {
    assert known.lines == wanted, f"{name}, {known.name}\n{known.lines.join("\n")}\nnot\n{wanted.join("\n")}"
    assert "1 deaths" in known.name, known.name
  }
  # Every fifth boundary. With every third, the owner always dies between taking an effect and running it.
  let service = drive.ledger()?
  let ran = drive.play(work, dir / "often.xd", service, [n * 5 for n in range(1, 400)])?
  assert ran.crashes > 1
  assert drive.result(dir / "often.xd", service)? == wanted
}

test c_campaign_survives_every_boundary { |ctx| survive(ctx, "campaign", ["work 9 1"]) }

test c_agent_turn_survives_every_boundary { |ctx| survive(ctx, "agent", ["model 2 1", "tool 1 1"]) }

test c_coordinator_survives_every_boundary { |ctx| survive(ctx, "coordinator", ["dispatch 3 1"]) }

test c_provisioning_survives_every_boundary { |ctx| survive(ctx, "provision", ["add-dns 1 1", "configure 1 1", "create-vm 1 1"]) }
