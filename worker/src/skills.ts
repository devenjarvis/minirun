import { SKILLS, type SkillSource } from "./skill-content";

/**
 * Skills over MCP (the io.modelcontextprotocol/skills extension, SEP-2640): guidance most sessions
 * don't need, which Claude loads when a task calls for it instead of reading it at every start.
 */

export const SKILLS_EXTENSION = "io.modelcontextprotocol/skills";

/** Our settings for the extension. Empty because we don't serve resources/directory/read. */
export const SKILLS_EXTENSION_SETTINGS: Record<string, never> = {};

/**
 * The instructions for server/discover. Some clients that use it can't load skills, so everything
 * a session can't do without is here and the skills only add detail. Claude Code cuts instructions
 * at 4,096 characters. Clients that call initialize can't load
 * skills, so they get the full INSTRUCTIONS in mcp.ts instead.
 */
export const MODERN_INSTRUCTIONS = `minirun builds, runs, tests and drives iOS simulator and macOS apps on the user's Mac.

The loop: push your branch to GitHub, call build_and_run {repo: "owner/app", ref: "my-branch"}, fix the errors it returns (file:line), push, repeat. Then use the app: describe_ui to find elements, tap by id or label (or x, y in points), type_text, swipe, and screenshot to look. Once you've seen a screen, prefer run_steps over separate taps: a whole flow in one call, with expect steps that check it worked. app_logs reads its output.

Long work: a long build may continue as a background task whose result arrives by itself, so don't poll it. If the call returns a job_id instead, call get_job to wait; it returns within 50 seconds, so call it again if needed. After a timeout the work keeps running, and list_jobs finds it. cancel_job stops a job of your own.

Other Claude sessions may be using this Mac. To stay on your own simulator and checkout:
- Pass the same repo + ref every time. Each pair has its own checkout, build folder and simulator.
- build_and_run returns your simulator's UDID. Pass it as device on every later call. boot_simulator {label: "owner/app@my-branch"} gets one without building. A simulator or app nobody uses for a while (30 minutes by default) is shut down; call build_and_run again.
- Never use, shut down or cancel what belongs to another session. list_simulators and list_mac_apps show who each one is for.

The user can watch and control the app in a browser: share the live view link from build_and_run or boot_simulator, or from mac_status {device}.

For text size, contrast, or light and dark mode, use configure_simulator (text_size, increase_contrast, appearance), not the Settings app.

Never share a screenshot or recording that shows credentials or personal data. Shared links can be public, and files committed to a repo stay in its history.

Load a skill for the details, before you start on:
- show-work-in-pr: screenshots, recordings and before/after images for a PR. In short: screenshot {device, share: true} returns markdown. Paste it into the PR only if it's a github.com link; other links expire.
- test-mac-apps: macOS apps. In short: build_and_run with platform: "macos", then pass the mac- id it returns as device.
- run-tests: running tests, and runs that hang or fail. In short: swift_test for a package that builds for macOS, run_tests for the rest.
If you can't load skills, read the same text as a resource: ${SKILLS.map((skill) => skillURI(skill.name)).join(", ")}.`;

/** A JSON-RPC result or error, for the caller to wrap with the request's id. */
export type SkillsReply = { result: Record<string, unknown> } | { error: { code: number; message: string } };

/** A skill entry as skills/list and skills/get return it. */
export interface SkillEntry {
  uri: string;
  frontmatter: { name: string; description: string };
  resources: { uri: string; digest: string; size: number }[];
}

const INVALID_PARAMS = -32602;

// Public: the text is the same for everyone and holds nothing about the user or the Mac. It only
// changes with a deploy, and a client holding an old digest refreshes it with skills/get.
const COMPLETE = { resultType: "complete", ttlMs: 300_000, cacheScope: "public" } as const;

/**
 * Answers skills/list, skills/get, resources/list and resources/read. Returns null for any other
 * method, which isn't ours to answer.
 */
export async function handleSkills(method: string, params: Record<string, unknown> = {}): Promise<SkillsReply | null> {
  switch (method) {
    case "skills/list":
      return listed(params, async () => ({ skills: await Promise.all(SKILLS.map(entry)) }));
    case "resources/list":
      // For clients that read resources but don't know skills.
      return listed(params, async () => ({ resources: SKILLS.map(resource) }));
    case "skills/get": {
      const skill = find(params.uri);
      return skill ? { result: { ...COMPLETE, skill: await entry(skill) } } : notFound("skill", params.uri);
    }
    case "resources/read": {
      const skill = find(params.uri);
      if (!skill) return notFound("resource", params.uri);
      return { result: { ...COMPLETE, contents: [{ uri: skillURI(skill.name), mimeType: "text/markdown", text: skillFile(skill) }] } };
    }
    default:
      return null;
  }
}

function skillURI(name: string): string {
  return `skill://${name}/SKILL.md`;
}

/** The SKILL.md. JSON's string quoting is also valid YAML, so any description is safe. */
function skillFile({ name, description, body }: SkillSource): string {
  return `---\nname: ${name}\ndescription: ${JSON.stringify(description)}\n---\n\n${body}`;
}

async function entry(skill: SkillSource): Promise<SkillEntry> {
  const uri = skillURI(skill.name);
  const bytes = new TextEncoder().encode(skillFile(skill));
  const hash = new Uint8Array(await crypto.subtle.digest("SHA-256", bytes));
  const hex = Array.from(hash, (byte) => byte.toString(16).padStart(2, "0")).join("");
  return {
    uri,
    frontmatter: { name: skill.name, description: skill.description },
    resources: [{ uri, digest: `sha256:${hex}`, size: bytes.byteLength }],
  };
}

function resource(skill: SkillSource) {
  return {
    uri: skillURI(skill.name),
    name: skill.name,
    description: skill.description,
    mimeType: "text/markdown",
    size: new TextEncoder().encode(skillFile(skill)).byteLength,
  };
}

/** Everything fits on one page, so we never give out a cursor and any we get back is wrong. */
async function listed(params: Record<string, unknown>, page: () => Promise<Record<string, unknown>>): Promise<SkillsReply> {
  if (params.cursor != null) return { error: { code: INVALID_PARAMS, message: "Invalid cursor" } };
  return { result: { ...COMPLETE, ...(await page()) } };
}

function find(uri: unknown): SkillSource | undefined {
  return SKILLS.find((skill) => skillURI(skill.name) === uri);
}

function notFound(what: string, uri: unknown): SkillsReply {
  return { error: { code: INVALID_PARAMS, message: typeof uri === "string" ? `Unknown ${what}: ${uri}` : "Missing uri" } };
}
