# Qualification

What "correct" means for xd, and how to show it. Results of runs belong in pull requests.

## Frozen cases

`conformance/cases.json` lists every required case by milestone and pins the oracle and its recorded traces. The tests
that run must be exactly the listed ones. `dev/verify.xsh` runs a clean checkout and prints a version 1 score report of the
shared hillclimb tools; compare two reports with their `compare.xsh`. A case that did not run counts as untested, not as passed.

| Group | Prefix | Shows |
| --- | --- | --- |
| Reference | `pi_` | The same traces as Pi Durable |
| State | `s_` | Admission, transitions, ownership, versions, damaged and foreign files, full disk, torn log |
| Events | `e_` | Signals, deadlines, joins, cancellation, the gate and visitors that die inside it |
| Effects | `f_` | Intent, retry, doubt, reconciliation, late answers, compensation |
| Exploration | `explore_` | Seeded and exhaustive event sequences agree with an independent model after every event, also with overlapping effects and with visitors between a turn and its answer |
| Consumers | `c_` | A campaign, an agent turn, a coordinator and a provisioning run end the same whichever boundary the owner dies at |
| Kills | `k_` | The same with real processes and SIGKILL |
| Command line | `x_` | The CLI and the example |

After every step the tests check 21 laws of the stored state with queries that share no code with the runtime
(`fixtures/invariants.xsh`). The services of the consumers keep their own record of what was applied and how often.

Set `XD_DEPTH=6` to explore all sequences of six events instead of five.

## Do the tests notice?

`conformance/controls.json` lists defects. `dev/controls.xsh` puts each into a copy of the runtime and requires a test to
fail, after showing that the untouched copy passes. A new rule in the runtime needs a control.

## Power loss

SIGKILL does not test flushing, because the kernel keeps what the process wrote. `dev/powercut.xsh` stops the block
device under a mounted store, copies it, and continues from the copy. With `unsafe` it removes the flush and must then find a
loss. It runs in CI on both Linux architectures. It assumes that the disk keeps what it acknowledged; no test here covers a
disk that lies.

## Not covered

- A power cut on macOS. The flush settings are checked there, their effect is not.
- Network filesystems, more than one host, hostile local users with write access to the store.
