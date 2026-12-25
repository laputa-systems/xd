// Times one task that commits a small checkpoint 500 times on the pinned Pi Durable with its SQLite storage.
// Development only: copy it next to trace.ts in the pinned checkout and run it the same way.
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { defineTask } from "@earendil-works/pi-durable";
import { openNodeSqliteStorage } from "../src/storage/sqlite/node.ts";
import { context } from "./session-support.ts";
import { openTasks } from "./task-support.ts";

type State = { phase: "run"; step: number; note: string };
const STEPS = 500;
const spent: number[] = [];
let finish = () => {};
const finished = new Promise<void>((resolve) => { finish = resolve; });
const Steps = defineTask<null, State, null>({
	name: "steps",
	version: 1,
	initial: () => ({ phase: "run", step: 0, note: "" }),
	phases: {
		run: async (task, runtime, ctx) => {
			const step = task.state.checkpoint.step + 1;
			const begun = process.hrtime.bigint();
			await runtime.commit(async () => {
				if (step > STEPS) return { status: "terminal", outcome: { status: "completed", result: null } };
				return { status: "running", checkpoint: { phase: "run", step, note: "a checkpoint of ordinary size" } };
			}, ctx);
			spent.push(Number(process.hrtime.bigint() - begun) / 1000);
			if (step > STEPS) finish();
		},
	},
	abort: async (_task, runtime, ctx) => {
		await runtime.commit(() => ({ status: "terminal", outcome: { status: "aborted" } }), ctx);
	},
});
const directory = mkdtempSync(join(tmpdir(), "xd-bench-"));
const storage = await openNodeSqliteStorage(join(directory, "session.sqlite"));
const { harness } = await openTasks(storage, [Steps], { now: () => 0, onWake: () => {} });
const root = await harness.root(context);
const begun = process.hrtime.bigint();
await root.commit((tx) => tx.createTask(Steps, null, { ownership: { kind: "conversation" } }), context);
harness.resume();
await finished;
const total = Number(process.hrtime.bigint() - begun) / 1e9;
spent.sort((a, b) => a - b);
const at = (share: number) => Math.round(spent[Math.floor(spent.length * share)]!);
console.log(JSON.stringify({ p50: at(0.5), p95: at(0.95), p99: at(0.99), each_second: Math.round(STEPS / total) }));
rmSync(directory, { recursive: true });
process.exit(0);
