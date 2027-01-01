import { SELF } from "cloudflare:test";
import { expect } from "vitest";

export const ORIGIN = "https://example.com";
export const REDIRECT = "https://claude.test/callback";

export function b64url(bytes: ArrayBuffer | Uint8Array): string {
  const array = bytes instanceof Uint8Array ? bytes : new Uint8Array(bytes);
  return btoa(String.fromCharCode(...array)).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
}

/** Runs the full OAuth flow the way Claude's connector does and returns an access token. */
export async function getAccessToken(password = "test-password"): Promise<string> {
  const registration = await SELF.fetch(`${ORIGIN}/register`, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ redirect_uris: [REDIRECT], client_name: "Claude", token_endpoint_auth_method: "none" }),
  });
  expect(registration.status).toBe(201);
  const { client_id } = (await registration.json()) as { client_id: string };

  const verifier = b64url(crypto.getRandomValues(new Uint8Array(32)));
  const challenge = b64url(await crypto.subtle.digest("SHA-256", new TextEncoder().encode(verifier)));
  const authorizeURL = new URL(`${ORIGIN}/authorize`);
  for (const [k, v] of Object.entries({
    response_type: "code", client_id, redirect_uri: REDIRECT, state: "s1",
    code_challenge: challenge, code_challenge_method: "S256", resource: `${ORIGIN}/mcp`,
  })) authorizeURL.searchParams.set(k, v);

  const consent = await SELF.fetch(authorizeURL);
  expect(consent.status).toBe(200);
  const page = await consent.text();
  expect(page).toContain("Connect Claude?");
  const state = page.match(/name="state" value="([^"]+)"/)?.[1];
  expect(state).toBeTruthy();

  const form = new FormData();
  form.set("state", state!.replace(/&amp;/g, "&"));
  form.set("password", password);
  form.set("action", "approve");
  const approved = await SELF.fetch(`${ORIGIN}/authorize`, { method: "POST", body: form, redirect: "manual" });
  if (password !== "test-password") return String(approved.status);
  expect(approved.status).toBe(302);
  const location = new URL(approved.headers.get("Location")!);
  expect(location.origin + location.pathname).toBe(REDIRECT);
  expect(location.searchParams.get("state")).toBe("s1");
  const code = location.searchParams.get("code")!;

  const token = await SELF.fetch(`${ORIGIN}/token`, {
    method: "POST",
    headers: { "Content-Type": "application/x-www-form-urlencoded" },
    body: new URLSearchParams({ grant_type: "authorization_code", code, redirect_uri: REDIRECT, client_id, code_verifier: verifier, resource: `${ORIGIN}/mcp` }),
  });
  expect(token.status).toBe(200);
  return ((await token.json()) as { access_token: string }).access_token;
}

export async function rpc(token: string, method: string, params: Record<string, unknown> = {}, id = 1) {
  const response = await SELF.fetch(`${ORIGIN}/mcp`, {
    method: "POST",
    headers: { Authorization: `Bearer ${token}`, "Content-Type": "application/json", Accept: "application/json, text/event-stream" },
    body: JSON.stringify({ jsonrpc: "2.0", id, method, params }),
  });
  expect(response.status).toBe(200);
  return (await response.json()) as { result?: any; error?: { code: number; message: string } };
}

export async function connectAgent(token = "test-agent-token", { answersClose = true } = {}): Promise<WebSocket | Response> {
  const response = await SELF.fetch(`${ORIGIN}/agent`, { headers: { Upgrade: "websocket", Authorization: `Bearer ${token}` } });
  if (!response.webSocket) return response;
  // allowHalfOpen: the runtime doesn't answer the other side's close for us.
  (response.webSocket as any).accept({ allowHalfOpen: !answersClose });
  return response.webSocket;
}

export function nextMessage(ws: WebSocket, predicate: (data: string) => boolean = () => true): Promise<string> {
  return new Promise((resolve) => {
    const listener = (event: MessageEvent) => {
      if (typeof event.data === "string" && predicate(event.data)) {
        ws.removeEventListener("message", listener);
        resolve(event.data);
      }
    };
    ws.addEventListener("message", listener);
  });
}
