# xd

Durable tasks for XSH programs: work that survives a kill, a crash or a reboot and goes on where it was.
One SQLite file, one owning process, no server. Tier 2, not adopted by anything yet.

A task is a small state machine. Its code is a pure function that gets the committed checkpoint and the
reason it runs, and answers with the next step: go on, perform an effect, sleep, wait for signals, join
children, or finish. xd commits each step in one transaction. There is no stack to save and no code to replay.

```sh
eval "PATH=$(dev/acquire):$PATH"
mkdir -p .work && xsh examples/order.xsh .work/orders.xd order-1 &
xsh xd.xsh show .work/orders.xd order-1
kill -9 %1                                  # the task does not mind
xsh examples/order.xsh .work/orders.xd order-1 &
xsh xd.xsh signal .work/orders.xd order-1 delivered '"front door"'
```

[examples/order.xsh](examples/order.xsh) is a complete owner in one short file. The loop is always the same:

| `next` returns | The owner |
| --- | --- |
| `Advance(view)` | decides a step from the view and calls `commit` |
| `Cancel(view)` | lets the task clean up, then finishes it with `commit` |
| `Perform(effect)` | does the effect and calls `settle` with what it learned |
| `Reconcile(effect)` | asks the other side whether it happened and calls `settle` |
| `Idle(due)` | sleeps in `gate.park` until the deadline or a visitor |

xd promises that a committed step is never lost and never applied twice. It does **not** promise that an
effect on another system happens exactly once; nobody can. It gives each effect a stable key, and when it
cannot know whether an effect happened, it says so and waits for a decision. See [the design](docs/design.md).

The CLI resolves `interactive` and `fleet` under a canonical state home (`XD_STATE_HOME`, else
`XDG_STATE_HOME/xd`, else `~/.local/state/xd`); `xd.xsh path NAME` prints it and `xd.xsh adopt NAME LEGACY`
copies an existing store there without removing the original. See [State home](docs/design.md#state-home).

## Checks

```sh
xsh dev/check-runtime.xsh
xsht check .
xsht lint .
xsht test                                   # 178 frozen cases, about a minute
xsh dev/controls.xsh                        # 107 deliberate defects, all of which the control suite must notice
xsh dev/verify.xsh . "$(git rev-parse HEAD)" # score report of a clean checkout
xsh dev/package.xsh                          # out/xd-modules-<sha>.tar.xz (xd/ + xd.xsh), verified with the pinned xsh
sudo env "PATH=$PATH" xsh dev/powercut.xsh DIRECTORY   # Linux, on a disposable machine
xsh dev/reboot.xsh DIRECTORY                # Linux x86_64 with KVM, restarts a real kernel under load
xsh dev/shadow.xsh [DIRECTORY]              # replays sanitized usr fleet traces through xd
xsh dev/pilot.xsh --check-deps              # D6 isolated fleet pilot: real usr, FX and xfx acp on loopback
xsh dev/bench.xsh
```

[Charter](docs/charter.md) · [Design](docs/design.md) · [Semantics compared with Pi Durable](docs/semantics.md) ·
[Qualification](docs/qualification.md) · [Roadmap](docs/roadmap.md)
