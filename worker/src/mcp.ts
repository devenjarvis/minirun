import { relayStub, type Env } from "./env";
import { streamKey, type ToolDefinition, type ToolResult } from "./relay";
import { handleSkills, MODERN_INSTRUCTIONS, SKILLS_EXTENSION, SKILLS_EXTENSION_SETTINGS } from "./skills";
import { createTaskResult, isTaskId, taskResult, TASKS_EXTENSION } from "./tasks";
import { compareVersions, VERSION } from "./version";

/**
 * A minimal MCP server over Streamable HTTP (JSON responses, no SSE). Every tool except
 * `mac_status` lives on the Mac; this just forwards `tools/list` and `tools/call` to it.
 *
 * It speaks two eras of the protocol on one endpoint. Legacy clients open with `initialize` and are
 * served by `handleMessage`. Modern ones (2026-07-28 on) say their version and capabilities on
 * every request, and are served by `handleModern` from the METHODS table.
 */

/** The versions with an `initialize` handshake, newest first. */
const LEGACY_VERSIONS = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"];
/** The versions with per-request metadata, newest first. */
const MODERN_VERSIONS = ["2026-07-28"];
const SERVER_INFO = { name: "minirun", title: "minirun — iOS simulators and Mac apps on your Mac", version: VERSION };

const INSTRUCTIONS = `minirun drives iOS simulators, macOS apps and Xcode on the user's Mac.
Typical loop: push your branch to GitHub, call build_and_run with repo + ref, read any errors (they come back with file:line), fix, push, repeat.
Then exercise the app: describe_ui to find elements, tap by id/label (or x,y in points), type_text, swipe, screenshot to look. Once you've seen a screen, prefer run_steps over separate taps: it does a whole flow in one call, with expect steps to check it worked, and stops at the first surprise with the screen as it is.
Long builds return a job_id after at most 50 seconds; call get_job (repeatedly if need be) to wait for it. If a call ever times out, the work keeps running on the Mac: list_jobs finds it. A job of yours that's stuck or no longer needed: cancel_job stops it and frees its simulator. Jobs survive a restart of minirun; one cut off by a restart reports that.

Tests:
- A Swift package that builds for macOS: swift_test {repo, ref, package: "Packages/Core"} runs \`swift test\` with no simulator. Quickest, and use it to watch a test fail before you fix the code.
- iOS tests: run_tests {repo, ref, scheme?, project?}. For a package in a subfolder, project is the package's folder, relative to the checkout: run_tests {repo: "you/app", ref: "my-branch", project: "Packages/Core"}. Leave path out when you pass repo; path is only for a folder on the Mac that isn't a checkout.
- A run that prints nothing for stall_seconds (default 300) is stopped as hung and says so; that's usually the Mac, not your code.
- configure_simulator sets text_size (including accessibility-* sizes), increase_contrast and appearance; don't tap through the Settings app for them.

To show your work in a PR, put a screenshot or recording in the PR description:
- Set configure_simulator {status_bar: "demo"} first, for a clean 9:41 status bar.
- screenshot {device, share: true} for a still, or start_recording {device}, interact, then stop_recording {device} for a recording. Each returns markdown for the description.
- When the repo has a pr-media branch, the file is committed there and the markdown is a github.com embed: paste it. Pass folder (e.g. a ticket id) and name (e.g. "before", "after"); sharing both a before and an after in one folder also gives a before/after table.
- Otherwise it goes to the user's Worker. The GitHub tools turn those links into plain links and they expire, so don't paste them as PR images: follow the repo's own instructions for media, or ask the user to create a pr-media branch.
- Never share screens showing credentials or personal data. Worker links are public to anyone who has them; files on pr-media stay in the repo's history.
- delete_media {id, device} takes back a wrong upload.
- For a Mac app, screenshot {device: "mac-…", share: true} shares its window, and start_recording/stop_recording record one of its windows.

Other Claude sessions may be using the same Mac at the same time, on other apps or other branches of yours. To stay on your own simulator and checkout:
- Always pass the same repo + ref. Each repo + ref has its own checkout and build folder.
- build_and_run picks the simulator reserved for your repo + ref (or reserves one) and its result gives that simulator's UDID. You can also get one up front with boot_simulator {label: "owner/repo@branch"}.
- Pass that UDID as device on every simulator call (tap, screenshot, describe_ui, launch_app, …). Without it, a call fails when several simulators are booted rather than guessing.
- Never shut down or reuse a simulator reserved for something else; list_simulators shows who each one is reserved for.

macOS apps work the same way: pass platform: "macos" to build_and_run (or build, run_tests). The app runs on the Mac itself and the result gives a Mac app id like mac-3f9a2c; pass it as device on later calls (screenshot, describe_ui, tap, type_text, press_key with modifiers, scroll, press_menu_item, app_logs, …). list_mac_apps shows the Mac apps minirun launched and who each is for; only quit your own.
The user can watch and control your simulator or Mac app live in their browser: share the live view link from build_and_run or boot_simulator, or call mac_status with your device.`;

/** What server/discover offers. An extension is offered by adding its settings object here. */
const EXTENSIONS: Record<string, Record<string, unknown>> = {
  [TASKS_EXTENSION]: {},
  [SKILLS_EXTENSION]: SKILLS_EXTENSION_SETTINGS,
};
const CAPABILITIES: Record<string, unknown> = { tools: {}, resources: {}, extensions: EXTENSIONS };

const MAC_STATUS_TOOL: ToolDefinition = {
  name: "mac_status",
  description: "Check whether the Mac is online and which minirun version it and this relay run, and get the link where the user can watch and control a simulator or Mac app live in a browser. Pass your simulator's UDID or your Mac app id as device so the link opens on it. For Xcode, simulator and setup problems on the Mac, call host_info.",
  inputSchema: {
    type: "object",
    properties: { device: { type: "string", description: "UDID of your simulator, or your Mac app id (mac-…). The link opens straight to it." } },
    additionalProperties: false,
  },
};

interface RpcRequest {
  jsonrpc: "2.0";
  id?: string | number | null;
  method: string;
  params?: Record<string, unknown>;
}

type RpcResponse = { jsonrpc: "2.0"; id: string | number | null } & ({ result: unknown } | { error: { code: number; message: string } });

export async function handleMcp(request: Request, env: Env): Promise<Response> {
  if (request.method === "GET" || request.method === "DELETE") {
    // No server-initiated stream and no sessions to end.
    return new Response(null, { status: 405, headers: { Allow: "POST" } });
  }
  if (request.method !== "POST") return new Response(null, { status: 405, headers: { Allow: "POST" } });

  let body: unknown;
  try {
    body = await request.json();
  } catch {
    return json(rpcError(null, -32700, "Parse error"), 400);
  }

  const origin = new URL(request.url).origin;
  if (isModern(request, body)) return handleModern(request, body, env, origin);

  const batch = Array.isArray(body);
  const messages = (batch ? body : [body]) as RpcRequest[];
  const responses: RpcResponse[] = [];
  for (const message of messages) {
    const response = await handleMessage(message, env, origin);
    if (response) responses.push(response);
  }
  if (responses.length === 0) return new Response(null, { status: 202 });
  return json(batch ? responses : responses[0]);
}

async function handleMessage(message: RpcRequest, env: Env, origin: string): Promise<RpcResponse | null> {
  if (!message || message.jsonrpc !== "2.0" || typeof message.method !== "string") {
    return rpcError(message?.id ?? null, -32600, "Invalid request");
  }
  const isNotification = message.id === undefined || message.id === null;
  if (isNotification) return null; // notifications/initialized, cancelled, etc.
  const id = message.id as string | number;

  try {
    switch (message.method) {
      case "initialize": {
        const requested = String(message.params?.protocolVersion ?? "");
        return rpcResult(id, {
          protocolVersion: LEGACY_VERSIONS.includes(requested) ? requested : LEGACY_VERSIONS[0],
          capabilities: { tools: { listChanged: false } },
          serverInfo: SERVER_INFO,
          instructions: INSTRUCTIONS,
        });
      }
      case "ping":
        return rpcResult(id, {});
      case "tools/list": {
        return rpcResult(id, { tools: await listTools(env) });
      }
      case "tools/call": {
        const name = String(message.params?.name ?? "");
        const args = (message.params?.arguments as Record<string, unknown> | undefined) ?? {};
        if (!name) return rpcError(id, -32602, "Missing tool name");
        if (name === MAC_STATUS_TOOL.name) return rpcResult(id, await macStatus(env, origin, args.device));
        const result: ToolResult = await relayStub(env).call(name, args);
        return rpcResult(id, result);
      }
      case "resources/list":
        return rpcResult(id, { resources: [] });
      case "prompts/list":
        return rpcResult(id, { prompts: [] });
      default:
        return rpcError(id, -32601, `Method not found: ${message.method}`);
    }
  } catch (error) {
    return rpcError(id, -32603, error instanceof Error ? error.message : String(error));
  }
}

async function listTools(env: Env): Promise<ToolDefinition[]> {
  return [MAC_STATUS_TOOL, ...(await relayStub(env).tools())];
}

// MARK: Protocol 2026-07-28

const HEADER_MISMATCH = -32020;
const MISSING_CLIENT_CAPABILITY = -32021;
const UNSUPPORTED_VERSION = -32022;
const INVALID_PARAMS = -32602;

/** The `_meta` keys the protocol defines. */
const META = {
  version: "io.modelcontextprotocol/protocolVersion",
  clientCapabilities: "io.modelcontextprotocol/clientCapabilities",
  serverInfo: "io.modelcontextprotocol/serverInfo",
};

type JsonObject = Record<string, unknown>;

/** Thrown by a modern method to answer with a JSON-RPC error. */
class RpcError extends Error {
  constructor(readonly code: number, message: string, readonly options: { status?: number; data?: unknown } = {}) {
    super(message);
  }
}

interface ModernRequest {
  params: JsonObject;
  env: Env;
  /** This Worker's own address, for links. */
  origin: string;
  /** Whether the client declared an extension on this request. */
  supports: (extension: string) => boolean;
}

interface ModernMethod {
  /** The string param the client repeats in the Mcp-Name header. */
  nameParam?: string;
  /**
   * Accepts a request without Mcp-Name (a wrong one is still refused). For the methods of
   * extensions: the core spec has servers insist on the header only for its own.
   */
  nameHeaderOptional?: boolean;
  /** The extension the client must have declared to call this. */
  extension?: string;
  /** How long the client may keep the result. The spec requires it on discover, lists and reads. */
  cache?: { ttlMs: number; cacheScope: "public" | "private" };
  /** Returns the result. `resultType` is "complete" unless it sets another. */
  handle: (request: ModernRequest) => Promise<JsonObject>;
}

/** Every method modern clients can call. Anything else is a 404. */
const METHODS: Record<string, ModernMethod> = {
  "server/discover": {
    cache: { ttlMs: 5 * 60 * 1000, cacheScope: "private" },
    handle: async () => ({
      supportedVersions: [...MODERN_VERSIONS, ...LEGACY_VERSIONS],
      capabilities: CAPABILITIES,
      instructions: MODERN_INSTRUCTIONS,
    }),
  },
  "tools/list": {
    // The list is whatever the Mac said in its last hello, so it changes when minirun is updated.
    cache: { ttlMs: 30 * 1000, cacheScope: "private" },
    handle: async ({ env }) => ({ tools: await listTools(env) }),
  },
  "tools/call": {
    nameParam: "name",
    handle: async ({ params, env, origin, supports }) => {
      const name = params.name as string;
      const args = params.arguments ?? {};
      if (!isObject(args)) throw new RpcError(INVALID_PARAMS, "arguments must be an object");
      if (name === MAC_STATUS_TOOL.name) return { ...(await macStatus(env, origin, args.device)) };
      if (!supports(TASKS_EXTENSION)) return { ...(await relayStub(env).call(name, args)) };
      const outcome = await relayStub(env).callForTask(name, args);
      return "job" in outcome ? createTaskResult(outcome.job) : { ...outcome.result };
    },
  },
  // The task methods name the Mac's tools themselves (in the relay) and pass only a job id, so
  // they can't be used to reach any other tool.
  "tasks/get": taskMethod(async (taskId, { env }) => {
    const state = await relayStub(env).task(taskId);
    if (state.state === "unknown") throw unknownTask(taskId);
    return taskResult(state);
  }),
  "tasks/cancel": taskMethod(async (taskId, { env }) => {
    if (!(await relayStub(env).cancelTask(taskId))) throw unknownTask(taskId);
    return {};
  }),
  "tasks/update": taskMethod(async (taskId, { params, env }) => {
    if (!isObject(params.inputResponses)) throw new RpcError(INVALID_PARAMS, "Missing inputResponses");
    if ((await relayStub(env).task(taskId)).state === "unknown") throw unknownTask(taskId);
    // No job ever asks for input, so these answer nothing we asked. The spec has such responses
    // ignored, and the request acknowledged.
    return {};
  }),
  // Answered whether or not the client declares the extension: Claude doesn't always name it.
  "skills/list": skillsMethod("skills/list"),
  "skills/get": skillsMethod("skills/get"),
  "resources/list": skillsMethod("resources/list"),
  "resources/read": skillsMethod("resources/read", "uri"),
};

/** A method skills.ts answers. Its results already say how long they may be kept. */
function skillsMethod(name: string, nameParam?: string): ModernMethod {
  return {
    nameParam,
    handle: async ({ params }) => {
      const reply = await handleSkills(name, params);
      if (!reply) throw new RpcError(-32601, `Method not found: ${name}`, { status: 404 });
      if ("error" in reply) throw new RpcError(reply.error.code, reply.error.message);
      return reply.result;
    },
  };
}

function taskMethod(handle: (taskId: string, request: ModernRequest) => Promise<JsonObject>): ModernMethod {
  return {
    nameParam: "taskId",
    nameHeaderOptional: true,
    extension: TASKS_EXTENSION,
    handle: async (request) => {
      const { taskId } = request.params;
      if (!isTaskId(taskId)) throw unknownTask(taskId);
      return handle(taskId, request);
    },
  };
}

function unknownTask(taskId: unknown): RpcError {
  return new RpcError(INVALID_PARAMS, `Task not found: ${String(taskId).slice(0, 100)}`);
}

/**
 * Whether a request belongs to the modern era: it names a version, in the header or in `_meta`,
 * that isn't one of the legacy ones. That includes versions we don't know, so their clients hear
 * which ones we support. Legacy clients send no `_meta` version, and at most a legacy header.
 */
function isModern(request: Request, body: unknown): boolean {
  const header = request.headers.get("MCP-Protocol-Version");
  const version = requestMeta(body)[META.version];
  // initialize without modern metadata always opens a legacy session.
  if (version === undefined && isObject(body) && body.method === "initialize") return false;
  return [header || undefined, version].some((named) => named !== undefined && !LEGACY_VERSIONS.includes(named as string));
}

/** Serves one modern request. There are no sessions, so everything it needs is in the request. */
async function handleModern(request: Request, body: unknown, env: Env, origin: string): Promise<Response> {
  // Modern requests come one per POST. A body that isn't a request has no id to answer to.
  if (!isObject(body) || body.jsonrpc !== "2.0" || typeof body.method !== "string") {
    return modernError(undefined, new RpcError(-32600, "Invalid request: expected a single JSON-RPC request", { status: 400 }));
  }
  if (body.id === undefined) return new Response(null, { status: 202 }); // a notification; none matter here
  const { id } = body;
  if (typeof id !== "string" && !Number.isInteger(id)) {
    return modernError(undefined, new RpcError(-32600, "Invalid request: id must be a string or an integer", { status: 400 }));
  }
  try {
    const { method, params, capabilities } = validate(request, body.method, body.params);
    const extensions = isObject(capabilities.extensions) ? capabilities.extensions : {};
    const supports = (extension: string) => isObject(extensions[extension]);
    if (method.extension && !supports(method.extension)) {
      throw new RpcError(MISSING_CLIENT_CAPABILITY, `This method needs the client to support ${method.extension}`, {
        status: 400, data: { requiredCapabilities: { extensions: { [method.extension]: {} } } },
      });
    }
    const result = await method.handle({ params, env, origin, supports });
    return json({
      jsonrpc: "2.0",
      id,
      result: {
        resultType: "complete",
        ...result,
        ...method.cache,
        _meta: { ...(isObject(result._meta) ? result._meta : {}), [META.serverInfo]: SERVER_INFO },
      },
    });
  } catch (error) {
    return modernError(id as string | number, error);
  }
}

/** Checks a request's metadata and headers against its body, in the order that gives the most useful error. */
function validate(request: Request, name: string, rawParams: unknown): { method: ModernMethod; params: JsonObject; capabilities: JsonObject } {
  const badRequest = (code: number, message: string, data?: unknown) => new RpcError(code, message, { status: 400, data });
  const params = isObject(rawParams) ? rawParams : {};
  const meta = requestMeta({ params });
  const version = meta[META.version];

  const header = request.headers.get("MCP-Protocol-Version");
  if (!header) throw badRequest(HEADER_MISMATCH, "Header mismatch: the MCP-Protocol-Version header is missing");
  if (version !== undefined && version !== header) {
    throw badRequest(HEADER_MISMATCH, `Header mismatch: MCP-Protocol-Version is '${header}' but the body says '${String(version)}'`);
  }
  if (!MODERN_VERSIONS.includes(header)) {
    throw badRequest(UNSUPPORTED_VERSION, "Unsupported protocol version", { supported: [...MODERN_VERSIONS, ...LEGACY_VERSIONS], requested: header });
  }
  if (version === undefined) throw badRequest(INVALID_PARAMS, `Missing _meta["${META.version}"]`);
  const capabilities = meta[META.clientCapabilities];
  if (!isObject(capabilities)) throw badRequest(INVALID_PARAMS, `Missing _meta["${META.clientCapabilities}"]`);

  const methodHeader = request.headers.get("Mcp-Method");
  if (methodHeader !== name) {
    throw badRequest(HEADER_MISMATCH, `Header mismatch: Mcp-Method is ${methodHeader === null ? "missing" : `'${methodHeader}'`} but the body says '${name}'`);
  }
  if (!Object.hasOwn(METHODS, name)) throw new RpcError(-32601, `Method not found: ${name}`, { status: 404 });
  const method = METHODS[name]!;

  if (method.nameParam) {
    const value = params[method.nameParam];
    if (typeof value !== "string" || !value) throw badRequest(INVALID_PARAMS, `Missing ${method.nameParam}`);
    const nameHeader = request.headers.get("Mcp-Name");
    if (nameHeader === null) {
      if (!method.nameHeaderOptional) throw badRequest(HEADER_MISMATCH, "Header mismatch: the Mcp-Name header is missing");
    } else if (decodeHeader(nameHeader) !== value) {
      throw badRequest(HEADER_MISMATCH, `Header mismatch: Mcp-Name header value '${nameHeader}' does not match body value '${value}'`);
    }
  }
  return { method, params, capabilities };
}

/**
 * A header value as the client meant it: values that don't fit in a header come as
 * `=?base64?…?=`, holding UTF-8. Returns null for anything malformed.
 */
function decodeHeader(value: string): string | null {
  const encoded = /^=\?base64\?(.*)\?=$/.exec(value)?.[1];
  if (encoded === undefined) return /^[\t\x20-\x7e]*$/.test(value) ? value : null;
  try {
    const bytes = Uint8Array.from(atob(encoded), (char) => char.charCodeAt(0));
    // ignoreBOM keeps a leading BOM, which is part of the value.
    return new TextDecoder("utf-8", { fatal: true, ignoreBOM: true }).decode(bytes);
  } catch {
    return null;
  }
}

function modernError(id: string | number | undefined, error: unknown): Response {
  const { code, options } = error instanceof RpcError ? error : { code: -32603, options: {} as RpcError["options"] };
  const message = error instanceof Error ? error.message : String(error);
  return json({ jsonrpc: "2.0", id, error: { code, message, data: options.data } }, options.status ?? 200);
}

/** The `_meta` of a single request's params, or nothing. */
function requestMeta(body: unknown): JsonObject {
  const params = isObject(body) ? body.params : undefined;
  return isObject(params) && isObject(params._meta) ? params._meta : {};
}

function isObject(value: unknown): value is JsonObject {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

// MARK: Shared by both eras

async function macStatus(env: Env, origin: string, device: unknown): Promise<ToolResult> {
  const status = await relayStub(env).status();
  const key = streamKey(device);
  if (key === null) return { content: [{ type: "text", text: "device must be a simulator UDID (from build_and_run, boot_simulator or list_simulators) or a Mac app id (from build_and_run or list_mac_apps)." }], isError: true };
  const link = key ? `${origin}/?device=${encodeURIComponent(key)}` : `${origin}/`;
  const what = key.startsWith("mac-") ? `Mac app ${key}` : `simulator ${key}`;
  const lines = [
    status.online ? `The Mac is online${status.host?.name ? ` (${status.host.name})` : ""}.` : "The Mac is offline.",
    versionLine(status.host?.minirun),
    key
      ? `Live view of ${what}: ${link} — the user can watch and control it there (they'll be asked for the minirun password).`
      : `Live view: ${link} — the user can watch and control a simulator there and switch between booted ones and Mac apps (they'll be asked for the minirun password). Pass device to get a link that opens on yours.`,
    `Viewers connected: ${status.viewers}. Tools available: ${status.toolCount}.` + (status.location ? ` The relay runs in Cloudflare's ${status.location} data center.` : ""),
  ];
  if (!status.online) {
    lines.push("Ask the user to check that the Mac is awake and that `minirun serve` is running.");
  }
  return { content: [{ type: "text", text: lines.join("\n") }], isError: false };
}

/** Which minirun the Mac runs (as of its last connection) and the relay runs, and what to do if they differ. */
function versionLine(mac: string | undefined): string {
  if (!mac) return `Relay: minirun ${VERSION}. The Mac hasn't said which minirun it runs.`;
  const order = compareVersions(mac, VERSION);
  if (order === 0) return `minirun ${VERSION} on the Mac and the relay.`;
  const fix = order > 0
    ? "Ask the user to update the Worker: Update Worker in minirun's Settings → Cloudflare, or `minirun worker deploy`."
    : "Ask the user to update minirun on the Mac (Check for Updates in minirun's Settings).";
  return `minirun ${mac} on the Mac, but the relay is from minirun ${VERSION}. ${fix}`;
}

function rpcResult(id: string | number, result: unknown): RpcResponse {
  return { jsonrpc: "2.0", id, result };
}

function rpcError(id: string | number | null, code: number, message: string): RpcResponse {
  return { jsonrpc: "2.0", id, error: { code, message } };
}

function json(value: unknown, status = 200): Response {
  return new Response(JSON.stringify(value), { status, headers: { "Content-Type": "application/json" } });
}
