import { SELF } from "cloudflare:test";
import { beforeAll, describe, expect, it } from "vitest";
import { MODERN_INSTRUCTIONS } from "../src/skills";
import { MAX_TASKS, staleTasks, startsJob, TASK_TTL_MS, taskResult, type JobInfo, type TaskRecord } from "../src/tasks";
import { VERSION } from "../src/version";
import { connectAgent, getAccessToken, ORIGIN, rpc } from "./helpers";

const MODERN = "2026-07-28";
const TASKS = "io.modelcontextprotocol/tasks";
const VERSION_KEY = "io.modelcontextprotocol/protocolVersion";
const CAPABILITIES_KEY = "io.modelcontextprotocol/clientCapabilities";
const WITH_TASKS = { extensions: { [TASKS]: {} } };

let token: string;
beforeAll(async () => { token = await getAccessToken(); });

interface Options {
  capabilities?: Record<string, unknown>;
  /** Changes to the headers a well-behaved client would send; null leaves one out. */
  headers?: Record<string, string | null>;
  /** Replaces `_meta` altogether. */
  meta?: Record<string, unknown>;
}

async function post(body: unknown, headers: Record<string, string>) {
  const response = await SELF.fetch(`${ORIGIN}/mcp`, {
    method: "POST",
    headers: { Authorization: `Bearer ${token}`, "Content-Type": "application/json", Accept: "application/json, text/event-stream", ...headers },
    body: JSON.stringify(body),
  });
  const text = await response.text();
  return { status: response.status, body: (text ? JSON.parse(text) : null) as any };
}

/** Sends one request the way a 2026-07-28 client does. */
function modern(method: string, params: Record<string, unknown> = {}, options: Options = {}) {
  const headers: Record<string, string> = { "MCP-Protocol-Version": MODERN, "Mcp-Method": method };
  const name = params.taskId ?? params.name ?? (method === "resources/read" ? params.uri : undefined);
  if (typeof name === "string") headers["Mcp-Name"] = name;
  for (const [key, value] of Object.entries(options.headers ?? {})) {
    if (value === null) delete headers[key];
    else headers[key] = value;
  }
  const _meta = options.meta ?? { [VERSION_KEY]: MODERN, [CAPABILITIES_KEY]: options.capabilities ?? {} };
  return post({ jsonrpc: "2.0", id: "r1", method, params: { ...params, _meta } }, headers);
}

const callTool = (name: string, args: Record<string, unknown> = {}, capabilities: Record<string, unknown> = WITH_TASKS) =>
  modern("tools/call", { name, arguments: args }, { capabilities });
const taskCall = (method: string, taskId: string, params: Record<string, unknown> = {}) =>
  modern(method, { taskId, ...params }, { capabilities: WITH_TASKS });

const waits = { type: "object", properties: { wait_seconds: { type: "number" } } };
const TOOLS = ["build", "get_job", "tap", "cancel_job", "run_command"].map((name) => ({
  name, description: name, inputSchema: name === "cancel_job" ? { type: "object", properties: {} } : waits,
}));

interface Call { tool: string; arguments: any }
interface Reply { text: string; isError?: boolean; job?: JobInfo }

/** A Mac that answers calls with `reply` and keeps a list of them. `reply` returning null leaves one hanging. */
async function connectMac(reply: (call: Call) => Reply | null, { version = 7, instance = "run-1", answersClose = true } = {}) {
  const socket = (await connectAgent(undefined, { answersClose })) as WebSocket;
  const calls: Call[] = [];
  socket.addEventListener("message", (event) => {
    if (typeof event.data !== "string") return;
    const message = JSON.parse(event.data);
    if (message.type !== "call") return;
    calls.push({ tool: message.tool, arguments: message.arguments });
    const answer = reply(message);
    if (!answer) return;
    const result = { content: [{ type: "text", text: answer.text }], isError: answer.isError ?? false };
    socket.send(JSON.stringify({ type: "result", id: message.id, result, ...(answer.job ? { job: answer.job } : {}) }));
  });
  socket.send(JSON.stringify({ type: "hello", version, instance, host: { name: "Test Mac" }, tools: TOOLS }));
  await pause();
  return { calls, disconnect: async () => { socket.close(); await pause(); } };
}

const pause = (ms = 50) => new Promise((resolve) => setTimeout(resolve, ms));

/** A job store like the Mac's: jobs start running, and the test ends them. */
function fakeJobs() {
  const jobs = new Map<string, { job: JobInfo; text: string }>();
  let next = 0;
  const describeJob = (id: string): Reply => {
    const entry = jobs.get(id);
    if (!entry) return { text: `No job with id ${id}.`, isError: true };
    return { text: entry.text, isError: entry.job.status === "failed" || entry.job.status === "cancelled", job: entry.job };
  };
  const end = (id: string, status: JobInfo["status"], text: string) => {
    const entry = jobs.get(id)!;
    jobs.set(id, { job: { ...entry.job, status, finishedAt: new Date().toISOString() }, text });
  };
  const reply = ({ tool, arguments: args }: Call): Reply => {
    if (tool === "get_job") return describeJob(args.job_id);
    if (tool === "cancel_job") {
      if (jobs.get(args.job_id)?.job.status !== "running") return { text: "already ended", isError: true };
      end(args.job_id, "cancelled", "Cancelled.");
      return { text: "Cancelled" };
    }
    const id = `job_${crypto.randomUUID().slice(0, 6)}${next++}`;
    jobs.set(id, { job: { id, title: `${tool} you/app\n@main`, status: "running", startedAt: new Date(Date.now() - 65_000).toISOString() }, text: "still running" });
    return describeJob(id);
  };
  return { reply, end, forget: (id: string) => jobs.delete(id), status: (id: string) => jobs.get(id)?.job.status };
}

describe("legacy MCP clients", () => {
  it("still get the initialize handshake and results without the new fields", async () => {
    const init = await rpc(token, "initialize", { protocolVersion: MODERN, capabilities: {}, clientInfo: { name: "test", version: "1" } });
    expect(init.result.protocolVersion).toBe("2025-11-25");
    expect(init.result.capabilities).toEqual({ tools: { listChanged: false } });
    const list = await post({ jsonrpc: "2.0", id: 1, method: "tools/list" }, { "MCP-Protocol-Version": "2025-11-25" });
    expect(list.status).toBe(200);
    expect(Object.keys(list.body.result)).toEqual(["tools"]);
    // An unknown method is an ordinary 200 for them.
    expect((await rpc(token, "server/discover")).error?.code).toBe(-32601);
    expect((await rpc(token, "tasks/get", { taskId: "job_1" })).error?.code).toBe(-32601);
  });

  it("can still send batches", async () => {
    const { status, body } = await post([
      { jsonrpc: "2.0", id: 1, method: "ping" },
      { jsonrpc: "2.0", method: "notifications/initialized" },
      { jsonrpc: "2.0", id: 2, method: "resources/list" },
    ], { "MCP-Protocol-Version": "2025-03-26" });
    expect(status).toBe(200);
    expect(body).toEqual([{ jsonrpc: "2.0", id: 1, result: {} }, { jsonrpc: "2.0", id: 2, result: { resources: [] } }]);
  });

  it("never get a task, whatever they declare", async () => {
    const mac = await connectMac(fakeJobs().reply);
    const call = await rpc(token, "tools/call", { name: "build", arguments: {}, _meta: { [CAPABILITIES_KEY]: WITH_TASKS } });
    expect(call.result).toEqual({ content: [{ type: "text", text: "still running" }], isError: false });
    expect(mac.calls[0]!.arguments).toEqual({});
    await mac.disconnect();
  });
});

describe("MCP 2026-07-28", () => {
  it("answers server/discover", async () => {
    const { status, body } = await modern("server/discover");
    expect(status).toBe(200);
    expect(body.id).toBe("r1");
    expect(body.result).toMatchObject({
      resultType: "complete",
      capabilities: { tools: {}, extensions: { [TASKS]: {} } },
      cacheScope: "private",
      _meta: { "io.modelcontextprotocol/serverInfo": { name: "minirun", version: VERSION } },
    });
    expect(body.result.supportedVersions).toContain(MODERN);
    expect(body.result.supportedVersions).toContain("2025-11-25");
    expect(body.result.instructions).toContain("minirun");
    expect(body.result.ttlMs).toBeGreaterThan(0);
  });

  it("lists and calls tools without a handshake", async () => {
    const list = (await modern("tools/list")).body.result;
    expect(list.resultType).toBe("complete");
    expect(list.cacheScope).toBe("private");
    expect(list.ttlMs).toBeLessThanOrEqual(60_000);
    expect(list.tools[0].name).toBe("mac_status");

    const call = await callTool("mac_status");
    expect(call.status).toBe(200);
    expect(call.body.result.resultType).toBe("complete");
    expect(call.body.result.content[0].text).toContain("The Mac is");
  });

  it("refuses versions it doesn't know, and says which it does", async () => {
    const { status, body } = await modern("tools/list", {}, { headers: { "MCP-Protocol-Version": "1900-01-01" }, meta: { [VERSION_KEY]: "1900-01-01", [CAPABILITIES_KEY]: {} } });
    expect(status).toBe(400);
    expect(body.error.code).toBe(-32022);
    expect(body.error.data.requested).toBe("1900-01-01");
    expect(body.error.data.supported).toContain(MODERN);
  });

  it.each<[string, Options["headers"]]>([
    ["no version", { "MCP-Protocol-Version": null }],
    ["another version than the body", { "MCP-Protocol-Version": "2025-11-25" }],
    ["no method", { "Mcp-Method": null }],
    ["another method than the body", { "Mcp-Method": "tools/list" }],
    ["a method in the wrong case", { "Mcp-Method": "Tools/Call" }],
    ["no name", { "Mcp-Name": null }],
    ["another name than the body", { "Mcp-Name": "run_command" }],
    ["another name in base64", { "Mcp-Name": `=?base64?${btoa("run_command")}?=` }],
    ["broken base64", { "Mcp-Name": "=?base64?%%%?=" }],
  ])("refuses headers with %s", async (_, headers) => {
    const { status, body } = await modern("tools/call", { name: "mac_status", arguments: {} }, { headers });
    expect(status).toBe(400);
    expect(body.error.code).toBe(-32020);
    expect(body.id).toBe("r1");
  });

  it("reads names sent as base64", async () => {
    const plain = await modern("tools/call", { name: "mac_status" }, { headers: { "Mcp-Name": `=?base64?${btoa("mac_status")}?=` } });
    expect(plain.status).toBe(200);
    // "世界", which can't be sent as is. The Mac doesn't have it, but the request is sound.
    const unicode = await modern("tools/call", { name: "世界" }, { headers: { "Mcp-Name": "=?base64?5LiW55WM?=" } });
    expect(unicode.status).toBe(200);
    expect(unicode.body.result.isError).toBe(true);
  });

  it("refuses requests without the required metadata", async () => {
    for (const meta of [{}, { [VERSION_KEY]: MODERN }]) {
      const { status, body } = await modern("tools/list", {}, { meta });
      expect(status).toBe(400);
      expect(body.error.code).toBe(-32602);
    }
  });

  it("answers 404 for methods it doesn't have", async () => {
    // ping and initialize are gone from this version, and constructor never was a method.
    for (const method of ["ping", "initialize", "prompts/list", "tasks/result", "constructor"]) {
      const { status, body } = await modern(method);
      expect(status).toBe(404);
      expect(body.error.code).toBe(-32601);
    }
  });

  it("takes notifications, but no batches or null ids", async () => {
    const headers = { "MCP-Protocol-Version": MODERN };
    expect(await post({ jsonrpc: "2.0", method: "notifications/cancelled" }, headers)).toEqual({ status: 202, body: null });
    for (const body of [[{ jsonrpc: "2.0", id: 1, method: "tools/list" }], { jsonrpc: "2.0", id: null, method: "tools/list" }, { jsonrpc: "2.0", id: 1, result: {} }]) {
      const refused = await post(body, headers);
      expect(refused.status).toBe(400);
      expect(refused.body.error.code).toBe(-32600);
      expect("id" in refused.body).toBe(false);
    }
  });
});

describe("tasks", () => {
  it("hands out a long job as a task and follows it to a result with an error", async () => {
    const jobs = fakeJobs();
    const mac = await connectMac(jobs.reply);
    const created = (await callTool("build", { repo: "you/app" })).body.result;
    expect(mac.calls[0]).toEqual({ tool: "build", arguments: { repo: "you/app", wait_seconds: 5 } });
    expect(created).toMatchObject({ resultType: "task", status: "working", statusMessage: "build you/app @main: running for 65s", pollIntervalMs: 5000, ttlMs: TASK_TTL_MS });
    expect(created.content).toBeUndefined();
    expect(Date.parse(created.createdAt)).toBeLessThan(Date.now());
    expect(created.lastUpdatedAt).toBeTruthy();
    const { taskId } = created;

    const working = (await taskCall("tasks/get", taskId)).body.result;
    expect(mac.calls[1]).toEqual({ tool: "get_job", arguments: { job_id: taskId, wait_seconds: 0 } });
    expect(working).toMatchObject({ resultType: "complete", taskId, status: "working", createdAt: created.createdAt });
    expect(working.result).toBeUndefined();

    jobs.end(taskId, "failed", "App.swift:3: error");
    const done = (await taskCall("tasks/get", taskId)).body.result;
    expect(done).toMatchObject({
      resultType: "complete", taskId, status: "completed", createdAt: created.createdAt,
      result: { content: [{ type: "text", text: "App.swift:3: error" }], isError: true },
    });
    expect(done.error).toBeUndefined();
    expect(done.statusMessage).toContain("failed after");
    await mac.disconnect();
  });

  it("answers inline when the job is quick, and keeps a shorter wait", async () => {
    const job: JobInfo = { id: "job_quick", title: "build", status: "succeeded", startedAt: new Date().toISOString(), finishedAt: new Date().toISOString() };
    const mac = await connectMac(() => ({ text: "built", job }));
    const { result } = (await callTool("build", { wait_seconds: 2 })).body;
    expect(result).toMatchObject({ resultType: "complete", content: [{ text: "built" }] });
    expect(result.job).toBeUndefined();
    await callTool("build", { wait_seconds: 45 });
    expect(mac.calls.map((call) => call.arguments.wait_seconds)).toEqual([2, 5]);
    await mac.disconnect();
  });

  it("leaves get_job and tap alone", async () => {
    const jobs = fakeJobs();
    const mac = await connectMac(jobs.reply);
    const { taskId } = (await callTool("build")).body.result;
    const waited = (await callTool("get_job", { job_id: taskId, wait_seconds: 50 })).body.result;
    expect(waited).toMatchObject({ resultType: "complete", content: [{ text: "still running" }] });
    // tap's wait_seconds is how long to look for an element, not a job's.
    await callTool("tap", { label: "OK" });
    await callTool("tap", { label: "OK", wait_seconds: 20 });
    expect(mac.calls.slice(1).map((call) => call.arguments)).toEqual([{ job_id: taskId, wait_seconds: 50 }, { label: "OK" }, { label: "OK", wait_seconds: 20 }]);
    await mac.disconnect();
  });

  it("gives clients without tasks the job id flow, and refuses them tasks/*", async () => {
    const mac = await connectMac(fakeJobs().reply);
    for (const capabilities of [{}, { tasks: {} }, { extensions: {} }]) {
      expect((await callTool("build", {}, capabilities)).body.result).toMatchObject({ resultType: "complete", content: [{ text: "still running" }] });
    }
    expect(mac.calls.every((call) => call.arguments.wait_seconds === undefined)).toBe(true);
    for (const method of ["tasks/get", "tasks/cancel", "tasks/update"]) {
      const { status, body } = await modern(method, { taskId: "job_1", inputResponses: {} });
      expect(status).toBe(400);
      expect(body.error).toMatchObject({ code: -32021, data: { requiredCapabilities: { extensions: { [TASKS]: {} } } } });
    }
    expect(mac.calls).toHaveLength(3);
    await mac.disconnect();
  });

  it("keeps the normal wait with a Mac too old for tasks", async () => {
    const mac = await connectMac(() => ({ text: "[job_1] still running" }), { version: 6 });
    const { result } = (await callTool("build", {})).body;
    expect(result).toMatchObject({ resultType: "complete", content: [{ text: "[job_1] still running" }] });
    expect(mac.calls).toEqual([{ tool: "build", arguments: {} }]);
    expect((await taskCall("tasks/get", "job_1")).body.error.code).toBe(-32602);
    await mac.disconnect();
  });

  it("refuses unknown tasks, and only ever reaches jobs", async () => {
    const mac = await connectMac(fakeJobs().reply);
    for (const method of ["tasks/get", "tasks/cancel", "tasks/update"]) {
      const { status, body } = await taskCall(method, "job_none", { inputResponses: {}, name: "run_command", tool: "run_command", arguments: { command: "ls" } });
      expect(status).toBe(200);
      expect(body.error.code).toBe(-32602);
    }
    expect(mac.calls).toEqual(Array(3).fill({ tool: "get_job", arguments: { job_id: "job_none", wait_seconds: 0 } }));
    // An id that can't be a job's isn't passed on at all.
    expect((await modern("tasks/get", { taskId: "job 1; ls" }, { capabilities: WITH_TASKS })).body.error.code).toBe(-32602);
    expect((await modern("tasks/get", {}, { capabilities: WITH_TASKS })).body.error.code).toBe(-32602);
    expect(mac.calls).toHaveLength(3);
    // The name header is the task id: missing is tolerated, wrong is not.
    expect((await modern("tasks/get", { taskId: "job_none" }, { capabilities: WITH_TASKS, headers: { "Mcp-Name": null } })).body.error.code).toBe(-32602);
    expect((await modern("tasks/get", { taskId: "job_none" }, { capabilities: WITH_TASKS, headers: { "Mcp-Name": "job_other" } })).body.error.code).toBe(-32020);
    await mac.disconnect();
  });

  it("cancels, and acknowledges a cancel that comes too late", async () => {
    const jobs = fakeJobs();
    const mac = await connectMac(jobs.reply);
    const { taskId } = (await callTool("build")).body.result;
    const update = (await taskCall("tasks/update", taskId, { inputResponses: { name: {} } })).body.result;
    expect(Object.keys(update).sort()).toEqual(["_meta", "resultType"]);

    const ack = (await taskCall("tasks/cancel", taskId)).body.result;
    expect(ack.resultType).toBe("complete");
    expect(Object.keys(ack).sort()).toEqual(["_meta", "resultType"]);
    expect(jobs.status(taskId)).toBe("cancelled");
    const cancelled = (await taskCall("tasks/get", taskId)).body.result;
    expect(cancelled).toMatchObject({ resultType: "complete", status: "cancelled" });
    expect(cancelled.result).toBeUndefined();

    expect((await taskCall("tasks/cancel", taskId)).body.result.resultType).toBe("complete");
    expect(mac.calls.filter((call) => call.tool === "cancel_job")).toHaveLength(1);
    await mac.disconnect();
  });

  it("keeps a task working while the Mac is away, and catches up when it's back", async () => {
    const jobs = fakeJobs();
    let mac = await connectMac(jobs.reply);
    const { taskId } = (await callTool("build")).body.result;
    await mac.disconnect();

    const away = (await taskCall("tasks/get", taskId)).body.result;
    expect(away).toMatchObject({ resultType: "complete", taskId, status: "working", pollIntervalMs: 5000 });
    expect(away.statusMessage).toContain("the Mac is offline");
    // One it never handed out is still unknown.
    expect((await taskCall("tasks/get", "job_none")).body.error.code).toBe(-32602);

    jobs.end(taskId, "succeeded", "built");
    mac = await connectMac(jobs.reply);
    expect((await taskCall("tasks/get", taskId)).body.result).toMatchObject({ status: "completed", result: { isError: false } });

    // The Mac has dropped the job from its list: now the task really is unknown, for good.
    jobs.forget(taskId);
    expect((await taskCall("tasks/get", taskId)).body.error.code).toBe(-32602);
    await mac.disconnect();
    expect((await taskCall("tasks/get", taskId)).body.error.code).toBe(-32602);
  });

  it("doesn't take a poll lost to a reconnect for an unknown task", async () => {
    const jobs = fakeJobs();
    let mac = await connectMac((call) => call.tool === "get_job" ? null : jobs.reply(call));
    const { taskId } = (await callTool("build")).body.result;
    const poll = taskCall("tasks/get", taskId);
    while (mac.calls.length < 2) await pause(5);
    await mac.disconnect();

    // The same run of minirun comes back, and says it never got the call.
    const socket = (await connectAgent()) as WebSocket;
    socket.addEventListener("message", (event) => {
      const message = JSON.parse(event.data as string);
      for (const id of message.type === "pending" ? message.ids : []) {
        socket.send(JSON.stringify({ type: "result", id, result: { content: [{ type: "text", text: "The Mac never got this call" }], isError: true } }));
      }
    });
    socket.send(JSON.stringify({ type: "hello", version: 7, instance: "run-1", host: {}, tools: TOOLS }));
    expect((await poll).body.result).toMatchObject({ status: "working" });
    socket.close();
    await pause();
    mac = await connectMac(jobs.reply);
    expect((await taskCall("tasks/get", taskId)).body.result.status).toBe("working");
    await mac.disconnect();
  });

  it("uses the new connection while a replaced one lingers", async () => {
    const jobs = fakeJobs();
    // A Mac that lost its network never answers the close, so its old socket stays half open.
    const old = await connectMac(jobs.reply, { answersClose: false });
    const mac = await connectMac(jobs.reply);
    const { taskId } = (await callTool("build")).body.result;
    expect((await taskCall("tasks/get", taskId)).body.result.statusMessage).toContain("running for");
    await taskCall("tasks/cancel", taskId);
    expect(jobs.status(taskId)).toBe("cancelled");
    expect(old.calls).toEqual([]);

    await mac.disconnect();
    expect((await callTool("build")).body.result.content[0].text).toContain("The Mac is offline");
    await old.disconnect();
  });

  it("cancels a task on an offline Mac once it's back", async () => {
    const jobs = fakeJobs();
    let mac = await connectMac(jobs.reply);
    const { taskId } = (await callTool("build")).body.result;
    await mac.disconnect();

    expect((await taskCall("tasks/cancel", taskId)).body.result.resultType).toBe("complete");
    expect((await taskCall("tasks/get", taskId)).body.result.statusMessage).toContain("will be cancelled");
    mac = await connectMac(jobs.reply);
    await pause();
    expect(jobs.status(taskId)).toBe("cancelled");
    await mac.disconnect();

    // Told once is enough.
    mac = await connectMac(jobs.reply);
    await pause();
    expect(mac.calls).toEqual([]);
    await mac.disconnect();
  });

  it("gives up on a Mac that stays away past the task's time to live", () => {
    const record: TaskRecord = { id: "job_1", title: "build", startedAt: "2026-07-28T10:00:00Z", createdAt: Date.parse("2026-07-28T10:00:05Z") };
    const at = (ms: number, more: Partial<TaskRecord> = {}) => taskResult({ state: "unreachable", record: { ...record, ...more }, reason: "the Mac is offline" }, record.createdAt + ms);
    expect(at(TASK_TTL_MS)).toMatchObject({ status: "working" });
    expect(at(TASK_TTL_MS + 1)).toMatchObject({ status: "failed", error: { code: -32603 } });
    expect(at(0, { ended: "cancelled" })).toMatchObject({ status: "cancelled" });
    expect(at(0, { ended: "completed" }).statusMessage).toContain("has finished");
  });

  it("remembers a bounded number of tasks", () => {
    const now = 10 * TASK_TTL_MS;
    const record = (id: string, age: number): TaskRecord => ({ id, title: "", startedAt: "", createdAt: now - age });
    const recent = Array.from({ length: MAX_TASKS }, (_, i) => record(`r${i}`, i));
    expect(staleTasks(recent, now)).toEqual([]);
    expect(staleTasks([record("oldest", MAX_TASKS), ...recent], now)).toEqual(["oldest"]);
    expect(staleTasks([record("expired", 2 * TASK_TTL_MS + 1), record("kept", TASK_TTL_MS)], now)).toEqual(["expired"]);
  });

  it("knows which tools start jobs", () => {
    expect(TOOLS.filter(startsJob).map((tool) => tool.name)).toEqual(["build", "run_command"]);
    expect(startsJob(undefined)).toBe(false);
  });
});

describe("skills", () => {
  it("offers them in server/discover, with the shorter instructions", async () => {
    const { result } = (await modern("server/discover")).body;
    expect(result.capabilities).toMatchObject({ resources: {}, extensions: { "io.modelcontextprotocol/skills": {} } });
    expect(result.instructions).toBe(MODERN_INSTRUCTIONS);
    expect((await rpc(token, "initialize", { protocolVersion: "2025-11-25" })).result.instructions.length).toBeGreaterThan(MODERN_INSTRUCTIONS.length);
  });

  it("lists, gets and reads each one, for clients that don't declare the extension too", async () => {
    const list = (await modern("skills/list")).body.result;
    expect(list).toMatchObject({ resultType: "complete", ttlMs: expect.any(Number), cacheScope: "public" });
    expect(list.skills.length).toBe(3);
    for (const skill of list.skills) {
      expect((await modern("skills/get", { uri: skill.uri })).body.result.skill).toEqual(skill);
      const [file] = (await modern("resources/read", { uri: skill.uri })).body.result.contents;
      const bytes = new TextEncoder().encode(file.text);
      const hex = [...new Uint8Array(await crypto.subtle.digest("SHA-256", bytes))].map((b) => b.toString(16).padStart(2, "0")).join("");
      expect(skill.resources).toEqual([{ uri: skill.uri, digest: `sha256:${hex}`, size: bytes.length }]);
    }
    expect((await modern("resources/list")).body.result.resources.map((r: { uri: string }) => r.uri)).toEqual(list.skills.map((s: { uri: string }) => s.uri));
  });

  it("refuses unknown skills and reads whose Mcp-Name is wrong", async () => {
    expect((await modern("skills/get", { uri: "skill://nope/SKILL.md" })).body.error.code).toBe(-32602);
    expect((await modern("resources/read", { uri: "skill://nope/SKILL.md" })).body.error.code).toBe(-32602);
    const wrong = await modern("resources/read", { uri: "skill://run-tests/SKILL.md" }, { headers: { "Mcp-Name": "skill://other/SKILL.md" } });
    expect([wrong.status, wrong.body.error.code]).toEqual([400, -32020]);
  });
});
