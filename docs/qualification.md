# Qualification

What "correct" means for xd, and how to show it. Results of runs belong in pull requests.

## Frozen cases

`conformance/cases.json` lists every required case by milestone and pins the oracle and its recorded traces. The tests
that run must be exactly the listed ones. `dev/verify.xsh` runs a clean checkout and prints a version 1 score report of the
shared hillclimb tools; compare two reports with their `compare.xsh`. A case that did not run counts as untested, not as passed.

| Group | Prefix | Shows |
| --- | --- | --- |
| Reference | `pi_` | The same traces as Pi Durable |
| State | `s_` | Admission, transitions, ownership, versions, damaged and foreign files, full disk, torn log, macOS flush syscalls |
| Events | `e_` | Signals, deadlines, joins, cancellation, the gate and visitors that die inside it |
| Effects | `f_` | Intent, retry, doubt, reconciliation, late answers, compensation |
| Exploration | `explore_` | Seeded and exhaustive event sequences agree with an independent model after every event, also with overlapping effects and with visitors between a turn and its answer |
| Consumers | `c_` | A campaign, an agent turn, a coordinator and a provisioning run end the same whichever boundary the owner dies at |
| Kills | `k_` | The same with real processes and SIGKILL |
| Delegation | `d_` | Lease claims, takeover, refusals and cancellation; worker launch, launch doubt reconciled by process identity, polling, stop as compensation, identity mismatch never signalling, owner SIGKILL recovery ([delegate](delegate.md)) |
| Command line | `x_` | The CLI and the example |

After every step of the in-process owner loop, and at explicit points in the hand-driven tests and at recovery in the kill,
power-cut and reboot runs, the tests check 25 laws of the stored state with queries that share no code with the runtime
(`fixtures/invariants.xsh`). The services of the consumers keep their own record of what was applied and how often.

Set `XD_DEPTH=6` to explore all sequences of six events instead of five.

## Do the tests notice?

`conformance/controls.json` lists defects. `dev/controls.xsh` puts each into a copy of the runtime and requires a test to
fail, after showing that the untouched copy passes. It runs `tests/state.xsh`, `tests/events.xsh`, `tests/effects.xsh`,
`tests/pi.xsh`, the seeded exploration and `tests/delegate.xsh` (which also checks the 25 laws after every drive); the command line, consumer, kill and exhaustive tests
are not part of that suite. A new rule in the runtime needs a control.

## Power loss

SIGKILL does not test flushing, because the kernel keeps what the process wrote. `dev/powercut.xsh` stops the block
device under a mounted store, copies it, and continues from the copy. With `unsafe` it removes the flush and must then find a
loss. It runs in CI on both Linux architectures. It assumes that the disk keeps what it acknowledged; no test here covers a
disk that lies.

`dev/reboot.xsh` restarts a real kernel under load. It boots a Linux kernel in QEMU/KVM with the pinned `xsh` as PID 1 over
an initramfs, mounts ext4 store and ledger images through virtio-blk, runs the `campaign` consumer, SIGKILLs qemu at seeded
moments after acknowledged commits and boots the same images in a new kernel. The guest forwards its diary of acknowledged
sequence numbers to a second serial port captured by the host outside the images, so a commit acknowledged inside the guest
is never lost by the cut. Every boot checks the 25 laws (`fixtures/invariants.xsh`) and that the recovered sequence number
is at least the highest acknowledged; the final boot also compares the results with a calm run. With `unsafe` the guest copy
of `xd/runtime.xsh` skips flushes and the run must notice a lost commit. It drives the disks with qemu `cache=writeback`,
so a guest flush becomes a host `fdatasync` and SIGKILL drops the guest page cache; writes qemu already handed to the host
survive in the host page cache, so host power loss and a disk that lies are not modeled. It needs Linux x86_64 with
`/dev/kvm` and is not run in GitHub CI; run it on such a host with the pinned pair on PATH as
`xsh dev/reboot.xsh DIRECTORY [unsafe]`.

## Fleet shadow

`dev/shadow.xsh` replays sanitized usr fleet observations into disposable xd stores, read-only and without any worker dispatch. The consumer in `fixtures/fleet.xsh` transcribes the incumbent usr rules at pin `01c0093c` with citations and keeps them apart from the synthetic xd-consumer decisions (task admission, signal delivery labels, signal slots, lease epochs, ledger and effect shapes, and the closed/not-found command and release outcomes that usr's endpoint does not produce); `fixtures/fleet/usr-01c0093c.jsonl` holds real records (admissions, refusals by the transcribed decode subset, counters, terminal results, lease snapshots, generation maxima; no prompts, paths, timestamps or messages) and `fixtures/fleet/protocol.jsonl` holds the synthetic command-journal, dedup, stale-target, unknown, limit, cancel and lease cases that the real records lack; an admitted-without-result `uncertain` receipt is not modeled there, and only the unknown mode injects xd effect doubt. Calm mode compares every decision field with the incumbent transcription and checks the trace's `expect` fields; duplicate, disorder, restart/fencing and unknown modes check the injected behaviour each names and must keep the 25 laws after every committed state (including direct runtime calls and recovered opens) and end with the calm rows and ledger; the unknown mode's differing-hash check runs only where a command slot exists, so the real trace has none. See the roadmap's D5 section for the counts. `xsh dev/shadow.xsh [--faults N] [DIRECTORY] [TRACE...]` and `xsh dev/shadow.xsh --extract DIR` (which fails on a missing, unreadable or empty extract root).

## Not covered

- A power cut on macOS. The flush calls are checked, their effect is not: every file-backed xd connection sets `synchronous = FULL`, `fullfsync = ON` and `checkpoint_fullfsync = ON` (`xd/runtime.xsh`), and with the pinned XSH's bundled SQLite 3.54.1 those pragmas make WAL commit and checkpoint syncs issue `fcntl(F_FULLFSYNC)`. The frozen case `s_every_writer_is_durable` asserts that on Darwin with a syscall trace (`tests/state.xsh::traced_flushes`, fixtures `fullfsync_store.xsh` and `fullfsync_raw.xsh`): every sync on the database and write-ahead log must be `F_FULLFSYNC` returning 0, plain `fsync` is allowed only on the parent directory, and a raw WAL + `synchronous = FULL` control must record plain `fsync` and no `F_FULLFSYNC`. No test here cuts power to a Mac or discards the unified buffer cache, and a VM disk is a host file, so what the drive keeps rests on SQLite's path and the hardware.
- Network filesystems, more than one host, hostile local users with write access to the store.
- Host power loss and a disk that does not keep what it acknowledged: `dev/reboot.xsh` cuts a guest kernel, not the host.
  A real machine reboot is exercised only on Linux x86_64 under KVM, not on arm64 or in CI.

## Controlled fleet pilot

`dev/pilot.xsh` runs D6 in one isolated namespace: the real usr admission, claim, lease and owner endpoint with the released FX 0.0.21 worker as incumbent, and the real `xfx acp` artifact from xfx `ecbd186` as the candidate worker, plus the durable xd owner (`xfx.turn`) for kill, reconnect, duplicate, stale-owner, pending-approval and unknown-effect cases. The model is a scripted loopback OpenAI chat-completions server; both usr and xfx are exported at pinned commits and copied below the namespace, and lab-only edits stay in the copied checkout. On threadripper (linux-x64, 52c07fac XSH, usr `1ec3e421`, FX 0.0.21, real cgroup admission through `agent-admit`) all seven scenarios passed in 64 s; the scenario counters and what is not covered are in [d6-pilot](d6-pilot.md). The incumbent remains the production default and rollback.
