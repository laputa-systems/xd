# xd

Read the [charter](docs/charter.md) before adding anything and the [design](docs/design.md) before changing the runtime.

- Ship only XSH. `dev/oracle` is evidence, not a runtime.
- Use the pinned pair from `dev/acquire`. Run check, lint and test before each commit, `dev/controls.xsh` after changing
  `xd/`, and `dev/verify.xsh` on the result.
- Never edit a released entry of `SCHEMA`, a recorded trace or a frozen case to make a change pass. Adding cases is normal;
  removing or changing one needs the owner's word.
- Every state change is one transaction and every rule about it is in `transition` or has a law in `fixtures/invariants.xsh`.
- Keep apart in reports: tests that ran, targets nobody ran, and effects that stay unknown.
- No integration with xfx or usr before the gates in the [roadmap](docs/roadmap.md) open.
