import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import worker from "../src/index";
import { processNotification, decodePushBody } from "../src/pubsub";
import { saveConnectedAccount } from "../src/accounts";
import { deriveKeys, decryptToken, signBlob, b64url, utf8 } from "../src/crypto";
import { forgetAccessToken } from "../src/gmail";
import { resetApnsTokenCache } from "../src/apns";
import { resetCertCache } from "../src/oidc";
import { b64, ctx, enc, makeEnv } from "./helpers";

const EMAIL = "me@example.com";
const TOKEN = "cd".repeat(32);

type Env = Awaited<ReturnType<typeof makeEnv>>;

interface Mail {
  id: string;
  threadId: string;
  labelIds: string[];
  from: string;
  subject: string;
}

/** Fake Google + APNs. Records every APNs push. */
function fakeServers(opts: { history?: () => Response; mails: Mail[]; unread?: number; refresh?: () => Response }) {
  const pushes: { token: string; body: Record<string, unknown>; headers: Record<string, string> }[] = [];
  const calls: string[] = [];
  vi.stubGlobal("fetch", async (input: string, init: RequestInit = {}) => {
    const url = new URL(input);
    calls.push(url.host + url.pathname);
    if (url.host === "oauth2.googleapis.com") {
      return opts.refresh ? opts.refresh() : Response.json({ access_token: "ya29.access", expires_in: 3600 });
    }
    if (url.host === "gmail.googleapis.com") {
      const path = url.pathname.replace("/gmail/v1/users/me", "");
      if (path === "/history") {
        return opts.history
          ? opts.history()
          : Response.json({
              historyId: "500",
              history: opts.mails.map((m, i) => ({ id: String(400 + i), messagesAdded: [{ message: { id: m.id, threadId: m.threadId, labelIds: m.labelIds } }] })),
            });
      }
      const mm = /^\/messages\/([0-9a-f]+)$/.exec(path);
      if (mm) {
        const m = opts.mails.find((x) => x.id === mm[1]);
        if (!m) return new Response("{}", { status: 404 });
        return Response.json({ id: m.id, threadId: m.threadId, labelIds: m.labelIds, payload: { headers: [{ name: "From", value: m.from }, { name: "Subject", value: m.subject }] } });
      }
      if (path === "/threads") return Response.json({ threads: Array.from({ length: opts.unread ?? 0 }, (_, i) => ({ id: "t" + i })) });
    }
    if (url.host === "api.push.apple.com" || url.host === "api.sandbox.push.apple.com") {
      pushes.push({ token: url.pathname.split("/").pop()!, body: JSON.parse(String(init.body)), headers: init.headers as Record<string, string> });
      return new Response(null, { status: 200 });
    }
    throw new Error("unexpected fetch " + input);
  });
  return { pushes, calls };
}

async function setup(env: Env, opts: { alerts?: boolean; historyId?: string } = {}) {
  await env.DB.prepare("INSERT INTO devices (id, secret_hash, apns_token, created_at, updated_at) VALUES ('dev1', 'x', ?, 0, 0)").bind(TOKEN).run();
  await env.DB.prepare("INSERT INTO device_accounts (device_id, email, label, alerts) VALUES ('dev1', ?, 'Work', ?)").bind(EMAIL, opts.alerts === false ? 0 : 1).run();
  await saveConnectedAccount(env, EMAIL, "1//refresh", opts.historyId ?? "100", Date.now() + 7 * 86400_000, 0);
}

const primary = (id: string, subject = "Lunch?"): Mail => ({
  id,
  threadId: "f" + id,
  labelIds: ["INBOX", "UNREAD", "CATEGORY_PERSONAL"],
  from: "Jane Doe <jane@x.com>",
  subject,
});

beforeEach(() => {
  forgetAccessToken(EMAIL);
  resetApnsTokenCache();
  resetCertCache();
});
afterEach(() => vi.unstubAllGlobals());

describe("decodePushBody", () => {
  it("decodes Gmail's notification", () => {
    expect(decodePushBody({ message: { data: b64(JSON.stringify({ emailAddress: "Me@Example.com", historyId: 1234 })) } })).toEqual({
      emailAddress: "me@example.com",
      historyId: "1234",
    });
  });
  it("rejects junk", () => {
    expect(() => decodePushBody({})).toThrow();
    expect(() => decodePushBody({ message: { data: b64("{}") } })).toThrow();
    expect(() => decodePushBody({ message: { data: b64(JSON.stringify({ emailAddress: "x@y.z", historyId: "1; DROP" })) } })).toThrow();
  });
});

describe("processNotification", () => {
  it("alerts for new Primary mail with sender, label, subject, thread and badge", async () => {
    const env = await makeEnv();
    await setup(env);
    const promo: Mail = { ...primary("bb0002"), labelIds: ["INBOX", "UNREAD", "CATEGORY_PROMOTIONS"] };
    const read: Mail = { ...primary("bb0003"), labelIds: ["INBOX", "CATEGORY_PERSONAL"] };
    const s = fakeServers({ mails: [primary("bb0001"), promo, read], unread: 4 });

    const r = await processNotification(env, { emailAddress: EMAIL, historyId: "500" });
    expect(r).toMatchObject({ alerted: 1, unread: 4 });
    expect(s.pushes).toHaveLength(1);
    expect(s.pushes[0]!.token).toBe(TOKEN);
    expect(s.pushes[0]!.body).toEqual({
      aps: { alert: { title: "Jane Doe", subtitle: "Work", body: "Lunch?" }, badge: 4, sound: "default", "thread-id": EMAIL, "mutable-content": 1 },
      account: EMAIL,
      provider: "google",
      threadId: "fbb0001",
      messageId: "bb0001",
    });
    // Promotions were dropped before any metadata call.
    expect(s.calls.filter((c) => c.includes("/messages/bb0002"))).toHaveLength(0);

    const acct = await env.DB.prepare("SELECT history_id, unread FROM accounts WHERE email = ?").bind(EMAIL).first();
    expect(acct).toEqual({ history_id: "500", unread: 4 });
    const dev = await env.DB.prepare("SELECT badge FROM devices WHERE id = 'dev1'").first();
    expect(dev).toEqual({ badge: 4 });
  });

  it("never alerts twice for a redelivered notification", async () => {
    const env = await makeEnv();
    await setup(env);
    const s = fakeServers({ mails: [primary("cc0001")], unread: 1 });
    await processNotification(env, { emailAddress: EMAIL, historyId: "500" });
    // Same history again (e.g. Pub/Sub redelivery, or our history id hadn't moved yet).
    await env.DB.prepare("UPDATE accounts SET history_id = '100'").run();
    await processNotification(env, { emailAddress: EMAIL, historyId: "500" });
    expect(s.pushes.filter((p) => (p.body.aps as { alert?: unknown }).alert)).toHaveLength(1);
  });

  it("sends one summary for a burst", async () => {
    const env = await makeEnv();
    await setup(env);
    const mails = ["dd0001", "dd0002", "dd0003", "dd0004", "dd0005"].map((id) => primary(id));
    const s = fakeServers({ mails, unread: 5 });
    const r = await processNotification(env, { emailAddress: EMAIL, historyId: "500" });
    expect(r.alerted).toBe(5);
    expect(s.pushes).toHaveLength(1);
    expect(s.pushes[0]!.body).toMatchObject({ aps: { alert: { body: "5 new emails in Primary" }, badge: 5 } });
  });

  it("only updates the badge when alerts are off for that account", async () => {
    const env = await makeEnv();
    await setup(env, { alerts: false });
    await env.DB.prepare("UPDATE devices SET badge = 3").run();
    const s = fakeServers({ mails: [primary("ee0001")], unread: 2 });
    await processNotification(env, { emailAddress: EMAIL, historyId: "500" });
    // Badge counts only accounts with alerts on, so it drops to 0.
    expect(s.pushes).toHaveLength(1);
    expect(s.pushes[0]!.body).toEqual({ aps: { badge: 0 } });
    expect(s.pushes[0]!.headers["apns-priority"]).toBe("5");
  });

  it("sends a badge-only update when mail is read elsewhere", async () => {
    const env = await makeEnv();
    await setup(env);
    await env.DB.prepare("UPDATE devices SET badge = 3").run();
    await env.DB.prepare("UPDATE accounts SET unread = 3").run();
    const s = fakeServers({ mails: [], unread: 1 });
    await processNotification(env, { emailAddress: EMAIL, historyId: "500" });
    expect(s.pushes.map((p) => p.body)).toEqual([{ aps: { badge: 1 } }]);
  });

  it("resyncs without alerting when the stored history id is too old", async () => {
    const env = await makeEnv();
    await setup(env);
    const s = fakeServers({ mails: [primary("ff0001")], unread: 2, history: () => Response.json({ error: { status: "NOT_FOUND" } }, { status: 404 }) });
    const r = await processNotification(env, { emailAddress: EMAIL, historyId: "900" });
    expect(r.resynced).toBe(true);
    expect(s.pushes.every((p) => !(p.body.aps as { alert?: unknown }).alert)).toBe(true);
    expect(await env.DB.prepare("SELECT history_id FROM accounts").first()).toEqual({ history_id: "900" });
  });

  it("marks the account for reconnect when Google revoked the token, and says so once", async () => {
    const env = await makeEnv();
    await setup(env);
    const s = fakeServers({ mails: [], refresh: () => Response.json({ error: "invalid_grant" }, { status: 400 }) });
    await processNotification(env, { emailAddress: EMAIL, historyId: "500" });
    await processNotification(env, { emailAddress: EMAIL, historyId: "501" });
    expect(await env.DB.prepare("SELECT status FROM accounts").first()).toEqual({ status: "reconnect" });
    expect(s.pushes).toHaveLength(1);
    expect(s.pushes[0]!.body).toMatchObject({ kind: "reconnect", aps: { alert: { title: "Alerts paused" } } });
  });

  it("ignores accounts it doesn't know", async () => {
    const env = await makeEnv();
    const s = fakeServers({ mails: [] });
    expect(await processNotification(env, { emailAddress: "who@x.com", historyId: "1" })).toMatchObject({ alerted: 0 });
    expect(s.calls).toHaveLength(0);
  });

  it("stores the refresh token encrypted", async () => {
    const env = await makeEnv();
    await setup(env);
    const row = await env.DB.prepare("SELECT refresh_token FROM accounts").first<{ refresh_token: string }>();
    expect(row!.refresh_token).not.toContain("1//refresh");
    expect(await decryptToken(await deriveKeys(env.TOKEN_KEY), row!.refresh_token, EMAIL)).toBe("1//refresh");
  });
});

describe("POST /pubsub", () => {
  async function signer() {
    const kp = (await crypto.subtle.generateKey(
      { name: "RSASSA-PKCS1-v1_5", modulusLength: 2048, publicExponent: new Uint8Array([1, 0, 1]), hash: "SHA-256" },
      true,
      ["sign", "verify"],
    )) as CryptoKeyPair;
    const pub = (await crypto.subtle.exportKey("jwk", kp.publicKey)) as JsonWebKey;
    const sign = async (claims: Record<string, unknown>) => {
      const input = `${enc({ alg: "RS256", kid: "g1" })}.${enc(claims)}`;
      return `${input}.${b64url(await crypto.subtle.sign("RSASSA-PKCS1-v1_5", kp.privateKey, utf8(input)))}`;
    };
    return { sign, jwk: { kid: "g1", kty: "RSA", alg: "RS256", n: pub.n, e: pub.e } };
  }

  it("rejects requests without a valid Google token, and processes good ones", async () => {
    const env = await makeEnv();
    await setup(env);
    const { sign, jwk } = await signer();
    const servers = fakeServers({ mails: [primary("ab0001")], unread: 1 });
    const inner = globalThis.fetch;
    vi.stubGlobal("fetch", async (input: string, init?: RequestInit) =>
      input === "https://www.googleapis.com/oauth2/v3/certs" ? Response.json({ keys: [jwk] }, { headers: { "cache-control": "max-age=3600" } }) : inner(input, init),
    );
    const body = JSON.stringify({ message: { data: b64(JSON.stringify({ emailAddress: EMAIL, historyId: "500" })), messageId: "1" }, subscription: "s" });
    const now = Math.floor(Date.now() / 1000);
    const claims = { iss: "https://accounts.google.com", aud: "https://push.example.test/pubsub", email: env.PUBSUB_SERVICE_ACCOUNT, email_verified: true, iat: now, exp: now + 3600 };
    const post = (auth?: string) =>
      worker.fetch(
        new Request("https://push.example.test/pubsub", { method: "POST", headers: auth ? { authorization: `Bearer ${auth}` } : {}, body }),
        env,
        ctx(),
      );

    expect((await post()).status).toBe(401);
    expect((await post(await sign({ ...claims, aud: "https://elsewhere/pubsub" }))).status).toBe(401);
    expect((await post(await sign({ ...claims, email: "someone@else.com" }))).status).toBe(401);
    expect(servers.pushes).toHaveLength(0);

    expect((await post(await sign(claims))).status).toBe(204);
    expect(servers.pushes).toHaveLength(1);
  });
});

describe("GET /oauth/callback", () => {
  async function state(env: Env, email: string, device = "dev1") {
    return signBlob(await deriveKeys(env.TOKEN_KEY), "state", { e: email, d: device, n: "nonce", x: Date.now() + 60_000 });
  }

  function google(profileEmail: string, scope = "https://www.googleapis.com/auth/gmail.metadata") {
    const seen: string[] = [];
    vi.stubGlobal("fetch", async (input: string, init: RequestInit = {}) => {
      const u = new URL(input);
      seen.push(u.pathname);
      if (u.host === "oauth2.googleapis.com") {
        const p = new URLSearchParams(String(init.body));
        expect(p.get("code_verifier")).toBeTruthy();
        return Response.json({ access_token: "ya29.a", refresh_token: "1//r", expires_in: 3600, scope });
      }
      if (u.pathname.endsWith("/profile")) return Response.json({ emailAddress: profileEmail, historyId: "10" });
      if (u.pathname.endsWith("/watch")) {
        expect(JSON.parse(String(init.body))).toEqual({ topicName: "projects/p/topics/t", labelIds: ["INBOX"], labelFilterBehavior: "INCLUDE" });
        return Response.json({ historyId: "11", expiration: String(Date.now() + 7 * 86400_000) });
      }
      if (u.pathname.endsWith("/threads")) return Response.json({ threads: [{ id: "a" }, { id: "b" }] });
      if (u.host.includes("push.apple.com")) return new Response(null, { status: 200 });
      throw new Error("unexpected " + input);
    });
    return seen;
  }

  it("stores the account, starts the watch, and returns to the app", async () => {
    const env = await makeEnv();
    await env.DB.prepare("INSERT INTO devices (id, secret_hash, created_at, updated_at) VALUES ('dev1', 'x', 0, 0)").run();
    google("Me@Example.com");
    const r = await worker.fetch(new Request(`https://push.example.test/oauth/callback?code=abc&state=${await state(env, EMAIL)}`), env, ctx());
    expect(r.status).toBe(302);
    expect(r.headers.get("location")).toBe("mailroom://connected?email=me%40example.com&ok=1");
    const row = await env.DB.prepare("SELECT history_id, unread, status FROM accounts WHERE email = ?").bind(EMAIL).first();
    expect(row).toEqual({ history_id: "11", unread: 2, status: "ok" });
    expect(await env.DB.prepare("SELECT email FROM device_accounts WHERE device_id = 'dev1'").first()).toEqual({ email: EMAIL });
  });

  it("refuses when the person signed in to a different Google account", async () => {
    const env = await makeEnv();
    await env.DB.prepare("INSERT INTO devices (id, secret_hash, created_at, updated_at) VALUES ('dev1', 'x', 0, 0)").run();
    google("someone-else@example.com");
    const r = await worker.fetch(new Request(`https://push.example.test/oauth/callback?code=abc&state=${await state(env, EMAIL)}`), env, ctx());
    expect(r.headers.get("location")).toBe("mailroom://connected?email=me%40example.com&error=wrong_account");
    expect(await env.DB.prepare("SELECT * FROM accounts").first()).toBeNull();
  });

  it("refuses when the Gmail scope was unticked", async () => {
    const env = await makeEnv();
    await env.DB.prepare("INSERT INTO devices (id, secret_hash, created_at, updated_at) VALUES ('dev1', 'x', 0, 0)").run();
    google(EMAIL, "openid");
    const r = await worker.fetch(new Request(`https://push.example.test/oauth/callback?code=abc&state=${await state(env, EMAIL)}`), env, ctx());
    expect(r.headers.get("location")).toContain("error=scope");
  });

  it("sends a Google failure (e.g. missing topic permission) back to the app", async () => {
    const env = await makeEnv();
    await env.DB.prepare("INSERT INTO devices (id, secret_hash, created_at, updated_at) VALUES ('dev1', 'x', 0, 0)").run();
    vi.stubGlobal("fetch", async (input: string) => {
      const u = new URL(input);
      if (u.host === "oauth2.googleapis.com") return Response.json({ access_token: "a", refresh_token: "r", expires_in: 3600, scope: "https://www.googleapis.com/auth/gmail.metadata" });
      if (u.pathname.endsWith("/profile")) return Response.json({ emailAddress: EMAIL, historyId: "1" });
      if (u.pathname.endsWith("/watch")) return Response.json({ error: { status: "PERMISSION_DENIED" } }, { status: 403 });
      throw new Error("unexpected " + input);
    });
    const r = await worker.fetch(new Request(`https://push.example.test/oauth/callback?code=abc&state=${await state(env, EMAIL)}`), env, ctx());
    expect(r.headers.get("location")).toContain("error=failed");
    expect(await env.DB.prepare("SELECT * FROM accounts").first()).toBeNull();
  });

  it("passes a denial back to the app", async () => {
    const env = await makeEnv();
    const r = await worker.fetch(new Request(`https://push.example.test/oauth/callback?error=access_denied&state=${await state(env, EMAIL)}`), env, ctx());
    expect(r.headers.get("location")).toContain("error=denied");
  });
});

describe("daily cron", () => {
  it("renews watches and drops accounts no device wants", async () => {
    const env = await makeEnv();
    await setup(env);
    await saveConnectedAccount(env, "orphan@example.com", "1//o", "5", 0, 0);
    const stopped: string[] = [];
    vi.stubGlobal("fetch", async (input: string) => {
      const u = new URL(input);
      if (u.host === "oauth2.googleapis.com") return Response.json({ access_token: "ya29", expires_in: 3600 });
      if (u.pathname.endsWith("/stop")) {
        stopped.push(u.pathname);
        return new Response(null, { status: 204 });
      }
      if (u.pathname.endsWith("/watch")) return Response.json({ historyId: "777", expiration: "1999999999999" });
      throw new Error("unexpected " + input);
    });
    const { daily } = await import("../src/cron");
    const r = await daily(env);
    expect(r).toEqual({ renewed: 1, dropped: 1, failed: 0 });
    expect(stopped).toHaveLength(1);
    expect(await env.DB.prepare("SELECT email, watch_expires, history_id FROM accounts").all()).toMatchObject({
      results: [{ email: EMAIL, watch_expires: 1999999999999, history_id: "100" }],
    });
  });
});
