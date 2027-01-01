/// <reference types="vite/types/importMeta.d.ts" />
import { describe, expect, it } from "vitest";
import { handleSkills, MODERN_INSTRUCTIONS, SKILLS_EXTENSION, SKILLS_EXTENSION_SETTINGS, type SkillEntry } from "../src/skills";

// Vite inlines these when it compiles the test, so they're readable even though it runs in workerd.
const swift = Object.values(
  import.meta.glob<string>("../../Sources/{MiniRunCore,MiniRunKit}/*.swift", { query: "?raw", import: "default", eager: true }),
).join("\n");

/** Tools the Mac registers, plus the one the Worker answers itself. */
const TOOLS = new Set([...[...swift.matchAll(/ToolDefinition\(\s*name: "([a-z_]+)"/g)].map((match) => match[1]!), "mac_status"]);
/** Every parameter any tool takes. */
const PARAMETERS = new Set([...swift.matchAll(/"([a-z_]+)": (?:Schema\.|\["type"|Self\.\w+Properties\[|source\[)/g)].map((match) => match[1]!));

async function result(method: string, params?: Record<string, unknown>): Promise<Record<string, any>> {
  const reply = await handleSkills(method, params);
  if (!reply || !("result" in reply)) throw new Error(`${method} gave no result: ${JSON.stringify(reply)}`);
  return reply.result;
}

const entries = async () => (await result("skills/list")).skills as SkillEntry[];
const read = async (uri: string) => (await result("resources/read", { uri })).contents[0] as { uri: string; mimeType: string; text: string };

describe("skills", () => {
  it("declares the extension without directory reads", () => {
    expect(SKILLS_EXTENSION).toBe("io.modelcontextprotocol/skills");
    expect(SKILLS_EXTENSION_SETTINGS).toEqual({});
  });

  it("lists three skills whose digests and sizes match the files", async () => {
    const skills = await entries();
    expect(skills.map((skill) => skill.frontmatter.name)).toEqual(["show-work-in-pr", "test-mac-apps", "run-tests"]);
    for (const skill of skills) {
      const contents = await read(skill.uri);
      const bytes = new TextEncoder().encode(contents.text);
      const hash = new Uint8Array(await crypto.subtle.digest("SHA-256", bytes));
      const digest = "sha256:" + [...hash].map((byte) => byte.toString(16).padStart(2, "0")).join("");
      expect(contents.uri).toBe(skill.uri);
      expect(skill.resources).toEqual([{ uri: skill.uri, digest, size: bytes.byteLength }]);
      // A character count would differ here, so this proves the size is in bytes.
      if (skill.frontmatter.name === "test-mac-apps") expect(bytes.byteLength).toBeGreaterThan(contents.text.length);
    }
  });

  it("writes frontmatter that matches the entry", async () => {
    for (const skill of await entries()) {
      const { text } = await read(skill.uri);
      const [, name, description, body] = text.match(/^---\nname: ([a-z0-9-]+)\ndescription: (".*")\n---\n\n([^]*)$/) ?? [];
      expect({ name, description: JSON.parse(description ?? "null") }).toEqual(skill.frontmatter);
      expect(body).toMatch(/^# /);
      expect(body!.endsWith("\n")).toBe(true);
    }
  });

  it("keeps to Claude's rules and limits", async () => {
    const skills = await entries();
    expect(new Set(skills.map((skill) => skill.uri)).size).toBe(skills.length);
    for (const { uri, frontmatter, resources } of skills) {
      expect(frontmatter.name).toMatch(/^[a-z0-9]+(-[a-z0-9]+)*$/);
      expect(frontmatter.name.length).toBeLessThanOrEqual(64);
      expect(frontmatter.name).not.toBe("anthropic-skills");
      expect(uri).toBe(`skill://${frontmatter.name}/SKILL.md`);
      // The Agent Skills specification's limit.
      expect(frontmatter.description.length).toBeLessThanOrEqual(1024);
      expect(frontmatter.description).toContain("Use ");
      expect(frontmatter.description).not.toContain("---");
      expect(frontmatter.description).not.toMatch(/&\S/);
      expect(resources[0]!.size).toBeLessThan(1_000_000);
    }
  });

  it("includes what the protocol requires in every result", async () => {
    const uri = "skill://run-tests/SKILL.md";
    for (const [method, params] of [["skills/list"], ["skills/get", { uri }], ["resources/list"], ["resources/read", { uri }]] as const) {
      expect(await result(method, params)).toMatchObject({ resultType: "complete", ttlMs: 300_000, cacheScope: "public" });
    }
  });

  it("gets each skill's entry by URI", async () => {
    for (const skill of await entries()) expect((await result("skills/get", { uri: skill.uri })).skill).toEqual(skill);
  });

  it("lists the same files as resources", async () => {
    const { resources } = await result("resources/list");
    expect(resources).toEqual((await entries()).map(({ uri, frontmatter, resources: [file] }) => (
      { uri, ...frontmatter, mimeType: "text/markdown", size: file!.size }
    )));
  });

  it("refuses unknown URIs and cursors", async () => {
    for (const method of ["skills/get", "resources/read"]) {
      for (const uri of [undefined, "", "skill://nope/SKILL.md", "skill://run-tests", "skill://RUN-TESTS/SKILL.md"]) {
        expect(await handleSkills(method, { uri })).toMatchObject({ error: { code: -32602 } });
      }
      expect(await handleSkills(method)).toEqual({ error: { code: -32602, message: "Missing uri" } });
    }
    expect(await handleSkills("skills/list", { cursor: "x" })).toMatchObject({ error: { code: -32602 } });
  });

  it("leaves other methods alone", async () => {
    for (const method of ["tools/list", "resources/directory/read", "resources/templates/list", ""]) {
      expect(await handleSkills(method)).toBeNull();
    }
  });
});

describe("what the skills and instructions say", () => {
  it("names only tools and parameters that exist", async () => {
    // Guards the patterns above: if they stop matching, everything below would fail confusingly.
    expect(TOOLS.size).toBeGreaterThanOrEqual(40);
    expect(PARAMETERS.size).toBeGreaterThan(40);

    const texts = await Promise.all((await entries()).map(async ({ uri }) => [uri, (await read(uri)).text] as const));
    for (const [where, text] of [...texts, ["MODERN_INSTRUCTIONS", MODERN_INSTRUCTIONS] as const]) {
      // Anything_like_this, in backticks or not. The one-word tools (tap, swipe, scroll, screenshot,
      // build) are ordinary words too, so they only count in call syntax, below.
      for (const [word] of text.matchAll(/\b[a-z]+(?:_[a-z]+)+\b/g)) {
        expect(TOOLS.has(word) || PARAMETERS.has(word), `${where}: ${word}`).toBe(true);
      }
      // tool {parameter: value, parameter}
      for (const [call, tool, args] of text.matchAll(/\b([a-z_]+) \{([^{}]*)\}/g)) {
        expect(TOOLS.has(tool!), `${where}: ${call}`).toBe(true);
        const names = args!.replace(/"[^"]*"|\[[^\]]*\]/g, "").split(",").map((part) => part.split(":")[0]!.trim());
        for (const name of names) expect(PARAMETERS.has(name), `${where}: ${name} in ${call}`).toBe(true);
      }
      // `word` and `word: value`: a tool or a parameter, or one of these.
      const others = ["gh", "star"];
      for (const [, word] of text.matchAll(/`([a-z_]+)(?::[^`]*)?`/g)) {
        expect(TOOLS.has(word!) || PARAMETERS.has(word!) || others.includes(word!), `${where}: ${word}`).toBe(true);
      }
    }
  });

  it("points to every skill from the instructions, within Claude Code's 4,096 characters", async () => {
    expect(MODERN_INSTRUCTIONS.length).toBeLessThan(4096);
    for (const { uri, frontmatter } of await entries()) {
      expect(MODERN_INSTRUCTIONS).toContain(`- ${frontmatter.name}: `);
      expect(MODERN_INSTRUCTIONS).toContain(uri);
    }
  });
});
