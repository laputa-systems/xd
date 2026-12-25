// Runs conformance/pi/scenarios.json against the pinned Pi Durable and prints its traces.
// Development only: it is copied into the pinned Pi checkout and never ships with xd.
import { mkdtempSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { defineSignal, defineTask, type TaskId } from "@earendil-works/pi-durable";
import { int } from "@earendil-works/pi-schema";
import { openNodeSqliteStorage } from "../src/storage/sqlite/node.ts";
import { context, flush } from "./session-support.ts";
import { openTasks } from "./task-support.ts";

type Op =
	| { op: "advance" | "stall" }
	| { op: "sleep"; due?: number; keys?: string[] }
	| { op: "spawn"; names: string[] }
	| { op: "join"; policy: "all" | "any" | "fail-fast"; names: string[] }
	| { op: "finish"; verdict: "completed" | "failed" };
type Action =
	| { do: "submit" | "cancel"; task: string }
	| { do: "signal"; task: string; key: string; value: number }
	| { do: "clock"; at: number }
	| { do: "reopen" };
type Scenario = { name: string; tasks: Record<string, Op[]>; actions: Action[] };
type State = { phase: "run"; at: number; ids: Record<string, number> };

const Value = defineSignal({ name: "v", version: 1, schema: int() });
const POLICY = { all: "allSettled", any: "any", "fail-fast": "failFast" } as const;

async function run(scenario: Scenario) {
	const ids: Record<string, TaskId> = {};
	const names = new Map<number, string>();
	let runs: Record<string, string[]> = {};
	let now = 0;
	const log = (name: string, text: string) => {
		runs[name] = [...(runs[name] ?? []), text];
	};
	const Script = defineTask<{ name: string }, State, null>({
		name: "script",
		version: 1,
		initial: () => ({ phase: "run", at: 0, ids: {} }),
		phases: {
			run: async (task, runtime, ctx) => {
				const { name } = task.input;
				const { at, ids: children } = task.state.checkpoint;
				const wake = task.state.wake;
				const why =
					wake === undefined
						? ""
						: wake.reason === "signal"
							? `signal:${wake.key}`
							: wake.reason === "tasks"
								? `children:${wake.ended.map((id) => names.get(id)?.split("/").at(-1)).sort().join(",")}`
								: wake.reason;
				log(name, `${at} ${why}`.trim());
				const op = scenario.tasks[name]![at]!;
				const checkpoint = { phase: "run" as const, at: at + 1, ids: children };
				await runtime.commit(async (tx) => {
					switch (op.op) {
						case "advance":
							return { status: "running", checkpoint };
						case "stall":
							return undefined;
						case "sleep":
							return {
								status: "sleeping",
								checkpoint,
								...(op.due === undefined ? {} : { until: op.due }),
								...(op.keys === undefined ? {} : { signals: op.keys.map((key) => Value.key(key)) }),
							};
						case "spawn": {
							const made: Record<string, number> = {};
							for (const child of op.names) {
								const full = `${name}/${child}`;
								const id = await tx.createTask(Script, { name: full }, { ownership: { kind: "task", taskId: task.id } });
								ids[full] = id;
								names.set(id, full);
								made[child] = id;
							}
							return { status: "running", checkpoint: { ...checkpoint, ids: { ...children, ...made } } };
						}
						case "join":
							return {
								status: "waiting",
								checkpoint,
								on: op.names.map((child) => (children[child] ?? 999_999) as TaskId),
								policy: POLICY[op.policy],
							};
						case "finish":
							return {
								status: "terminal",
								outcome:
									op.verdict === "completed"
										? { status: "completed", result: null }
										: { status: "failed", error: { message: "scripted" } },
							};
					}
				}, ctx);
			},
		},
		abort: async (task, runtime, ctx) => {
			log(task.input.name, "cancel");
			await runtime.commit(() => ({ status: "terminal", outcome: { status: "aborted" } }), ctx);
		},
	});
	const directory = mkdtempSync(join(tmpdir(), "xd-oracle-"));
	const open = async () => {
		const storage = await openNodeSqliteStorage(join(directory, "session.sqlite"));
		return (await openTasks(storage, [Script], { now: () => now, onWake: () => {} })).harness;
	};
	let harness = await open();
	const quiet = async () => {
		harness.resume();
		for (let calm = 0; calm < 3; ) {
			await flush();
			calm = harness.wake().active ? 0 : calm + 1;
		}
	};
	const trace: unknown[] = [];
	for (const action of scenario.actions) {
		runs = {};
		let answer = "";
		switch (action.do) {
			case "submit": {
				const root = await harness.root(context);
				const id = await root.commit(
					(tx) => tx.createTask(Script, { name: action.task }, { ownership: { kind: "conversation" } }),
					context,
				);
				ids[action.task] = id;
				names.set(id, action.task);
				break;
			}
			case "signal":
				answer = await harness.signal(ids[action.task] ?? (999_999 as TaskId), Value, action.key, action.value, context);
				break;
			case "cancel":
				// abortTask() waits for the end; the settled state is what the trace records.
				void harness.abortTask(ids[action.task]!, context).catch(() => {});
				break;
			case "clock":
				now = action.at;
				break;
			case "reopen": {
				await harness.close(context);
				harness = await open();
				break;
			}
		}
		await quiet();
		const states: Record<string, string> = {};
		for (const name of Object.keys(ids).sort()) {
			const state = (await harness.getTask(ids[name]!, context))!.state;
			states[name] = state.status === "terminal" ? state.outcome.status : state.status;
		}
		trace.push({ answer, runs, states });
	}
	await harness.close(context);
	rmSync(directory, { recursive: true });
	return { name: scenario.name, trace };
}

const scenarios = JSON.parse(readFileSync(process.argv[2]!, "utf8")) as Scenario[];
const lines: string[] = [];
for (const scenario of scenarios) lines.push(JSON.stringify(await run(scenario)));
process.stdout.write(`[\n${lines.join(",\n")}\n]\n`);
process.exit(0);
