import type { ToolDefinition, ToolResult } from "./relay";

/**
 * Long jobs on the Mac as MCP Tasks (the io.modelcontextprotocol/tasks extension, SEP-2663).
 * The Mac's jobs are the tasks: a task id is a job id, and the Mac's job store is where a task's
 * state and result live. This file turns one into the other; the relay does the asking.
 */
export const TASKS_EXTENSION = "io.modelcontextprotocol/tasks";

/** A job as the Mac describes it next to a tool result (relay protocol 7). */
export interface JobInfo {
  id: string;
  title: string;
  status: "running" | "succeeded" | "failed" | "cancelled";
  /** ISO 8601, on the Mac's clock. */
  startedAt: string;
  finishedAt?: string;
}

/** What the relay remembers about a task it handed out, for when the Mac can't be asked. */
export interface TaskRecord {
  id: string;
  title: string;
  startedAt: string;
  /** When the task was handed out, on Cloudflare's clock (the Mac's may be off). */
  createdAt: number;
  /** How the job ended, once the Mac has said so. */
  ended?: "completed" | "cancelled";
  /** The client cancelled it while the Mac couldn't be reached; the Mac is told when it's back. */
  cancelRequested?: boolean;
}

/** What the relay can say about a task right now. */
export type TaskState =
  | { state: "known"; job: JobInfo; result: ToolResult }
  | { state: "unreachable"; record: TaskRecord; reason: string }
  | { state: "unknown" };

/** The first Mac protocol version that describes the job behind a result. */
export const TASK_VERSION = 7;

/** How long a call that may become a task waits first, so quick work still answers inline. */
export const TASK_WAIT_SECONDS = 5;

/** How often a client should ask. Asking costs one short message to the Mac. */
const POLL_INTERVAL_MS = 5000;

/**
 * How long a task is good for. The Mac's longest jobs run about two hours, but a closed laptop
 * pauses them, so this leaves room for a night. After it, a task whose Mac still can't be reached
 * is reported as failed instead of keeping its client polling for ever.
 */
export const TASK_TTL_MS = 24 * 60 * 60 * 1000;

/** The most tasks the relay remembers. The Mac itself keeps its last 50 jobs. */
export const MAX_TASKS = 100;

/**
 * Tools whose wait_seconds isn't about a job, or that must always answer: get_job is how clients
 * without tasks wait, and tap looks for an element that long. A new tool with a wait_seconds of
 * its own belongs here.
 */
const NEVER_TASKS = new Set(["get_job", "tap"]);

export function startsJob(tool: ToolDefinition | undefined): boolean {
  if (!tool || NEVER_TASKS.has(tool.name)) return false;
  const properties = tool.inputSchema.properties;
  return typeof properties === "object" && properties !== null && "wait_seconds" in properties;
}

/** The arguments with wait_seconds cut to TASK_WAIT_SECONDS (a shorter wait is kept). */
export function withTaskWait(args: Record<string, unknown>): Record<string, unknown> {
  const asked = typeof args.wait_seconds === "number" ? args.wait_seconds : TASK_WAIT_SECONDS;
  return { ...args, wait_seconds: Math.min(TASK_WAIT_SECONDS, Math.max(0, asked)) };
}

/** Whether `id` could be a job id at all. Anything else is refused without asking the Mac. */
export function isTaskId(id: unknown): id is string {
  return typeof id === "string" && /^[A-Za-z0-9_-]{1,64}$/.test(id);
}

/** Reads the `job` of a result message, or undefined if the Mac sent none (or one we can't use). */
export function parseJob(value: unknown): JobInfo | undefined {
  if (typeof value !== "object" || value === null) return undefined;
  const job = value as Record<string, unknown>;
  if (!isTaskId(job.id) || typeof job.startedAt !== "string") return undefined;
  if (job.status !== "running" && job.status !== "succeeded" && job.status !== "failed" && job.status !== "cancelled") return undefined;
  return {
    id: job.id,
    title: typeof job.title === "string" ? job.title : job.id,
    status: job.status,
    startedAt: job.startedAt,
    ...(typeof job.finishedAt === "string" ? { finishedAt: job.finishedAt } : {}),
  };
}

/** The records to drop: those past use, then the oldest beyond MAX_TASKS. */
export function staleTasks(records: TaskRecord[], now: number): string[] {
  const newestFirst = [...records].sort((a, b) => b.createdAt - a.createdAt);
  // Kept for a second TTL, so a client that comes back late hears why its task failed.
  return newestFirst.filter((record, index) => index >= MAX_TASKS || now - record.createdAt > 2 * TASK_TTL_MS).map((record) => record.id);
}

/** The answer to a tools/call whose job is still running. */
export function createTaskResult(job: JobInfo, now = Date.now()): Record<string, unknown> {
  return { resultType: "task", ...workingTask(job, now) };
}

/** The answer to tasks/get. */
export function taskResult(state: Exclude<TaskState, { state: "unknown" }>, now = Date.now()): Record<string, unknown> {
  if (state.state === "unreachable") return unreachableTask(state.record, state.reason, now);
  const { job, result } = state;
  if (job.status === "running") return workingTask(job, now);
  const statusMessage = `${oneLine(job.title)}: ${job.status} after ${elapsed(job.startedAt, Date.parse(job.finishedAt ?? "") || now)}`;
  const lastUpdatedAt = job.finishedAt ?? job.startedAt;
  if (job.status === "cancelled") return task(job.id, "cancelled", job.startedAt, lastUpdatedAt, statusMessage);
  // A failed job is a completed task whose tool result has isError. The "failed" status is only
  // for requests that ended in a JSON-RPC error.
  return { ...task(job.id, "completed", job.startedAt, lastUpdatedAt, statusMessage), result };
}

function workingTask(job: JobInfo, now: number) {
  return task(job.id, "working", job.startedAt, job.startedAt, `${oneLine(job.title)}: running for ${elapsed(job.startedAt, now)}`);
}

/** A task whose Mac can't be asked. Its job most likely goes on without us, so this isn't an end. */
function unreachableTask(record: TaskRecord, reason: string, now: number): Record<string, unknown> {
  const { id, startedAt } = record;
  const title = oneLine(record.title);
  if (record.ended === "cancelled") return task(id, "cancelled", startedAt, startedAt, `${title}: cancelled`);
  if (now - record.createdAt > TASK_TTL_MS) {
    const message = `${title}: ${reason}, and the task is more than ${TASK_TTL_MS / 3_600_000} hours old. Once the Mac is back, get_job with job_id ${id} may still have the result.`;
    return { ...task(id, "failed", startedAt, startedAt, message), error: { code: -32603, message } };
  }
  const outlook = record.ended
    ? "It has finished; its result comes once the Mac answers"
    : record.cancelRequested ? "It will be cancelled once the Mac answers" : "It's probably still running";
  return task(id, "working", startedAt, startedAt, `${title}: ${reason}. ${outlook}.`);
}

function task(taskId: string, status: string, createdAt: string, lastUpdatedAt: string, statusMessage: string) {
  return { taskId, status, statusMessage, createdAt, lastUpdatedAt, ttlMs: TASK_TTL_MS, pollIntervalMs: POLL_INTERVAL_MS };
}

/** Titles can hold a whole shell command, line breaks included. */
function oneLine(title: string): string {
  const line = title.replace(/\s+/g, " ").trim();
  return line.length > 100 ? `${line.slice(0, 99)}…` : line;
}

function elapsed(startedAt: string, end: number): string {
  // The clocks may disagree, so never negative.
  const seconds = Math.max(0, Math.floor((end - Date.parse(startedAt)) / 1000)) || 0;
  return seconds < 90 ? `${seconds}s` : `${Math.floor(seconds / 60)}m ${seconds % 60}s`;
}
