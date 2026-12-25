# Charter

xd is a durable execution runtime for XSH: tasks, waits and effects whose state outlives the process.

It exists so that a coordinator, a provisioning run or a long agent turn can be killed at any moment and
continue, without each program inventing its own journal.

**It knows nothing about its users.** No models, prompts, tokens, agents, fleets, claims or policies. xd
imports nothing from xfx or usr. Whoever needs those things builds them on tasks and effects.

**It stays small.** One storage engine, one owner per store, one host. No workflow language, user interface,
message broker, replication, consensus, plug-in system or callback registry. A feature needs a consumer that
cannot do without it.

**It ships only XSH.** The deployed closure is `xd/`, `xd.xsh` and the pinned XSH runtime. Pi Durable is a
reference that runs in development, never a dependency.

**It says what it does not know.** An effect whose outcome is unknown is reported as unknown. Storage that is
damaged, foreign or newer than the code is refused, not repaired.

xd is a Tier 2 project under the [Fleet Creed](https://github.com/laputa-systems/stuff/blob/main/docs/charter.md).
Joshua Li owns scope, consumers and adoption.
