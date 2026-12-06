import { describe, expect, it } from "vitest";
import worker from "../src/index";
import { codeHash, newPairingCode, normalizeCode } from "../src/devices";
import { ctx, makeEnv } from "./helpers";

async function addCode(env: Awaited<ReturnType<typeof makeEnv>>, code: string, expires = Date.now() + 60_000) {
  await env.DB.prepare("INSERT INTO pair_codes (code_hash, expires_at) VALUES (?, ?)").bind(await codeHash(code), expires).run();
}

function call(env: Awaited<ReturnType<typeof makeEnv>>, method: string, path: string, body?: unknown, auth?: string) {
  const headers: Record<string, string> = { "content-type": "application/json" };
  if (auth) headers.authorization = `Bearer ${auth}`;
  return worker.fetch(
    new Request(`https://push.example.test${path}`, { method, headers, body: body === undefined ? undefined : JSON.stringify(body) }),
    env,
    ctx(),
  );
}

const TOKEN = "ab".repeat(32);

describe("pairing codes", () => {
  it("look like XXXX-XXXX-XXXX in Crockford base32", () => {
    const c = newPairingCode();
    expect(c).toMatch(/^[0-9A-HJKMNP-TV-Z]{4}-[0-9A-HJKMNP-TV-Z]{4}-[0-9A-HJKMNP-TV-Z]{4}$/);
  });

  it("forgive case, spaces, dashes and O/I/L typos", async () => {
    expect(normalizeCode(" abcd-efgh 1o1l ")).toBe("ABCDEFGH1011");
    expect(await codeHash("K7QM-2XPA-9TRD")).toBe(await codeHash("k7qm2xpa9trd"));
  });
});

describe("POST /v1/pair", () => {
  it("trades a code for a device secret, once", async () => {
    const env = await makeEnv();
    await addCode(env, "K7QM-2XPA-9TRD");
    const r = await call(env, "POST", "/v1/pair", { code: "k7qm 2xpa 9trd", name: "iPhone" });
    expect(r.status).toBe(201);
    const { deviceId, secret } = (await r.json()) as { deviceId: string; secret: string };
    expect(deviceId).toMatch(/^[0-9a-f-]{36}$/);
    expect(secret.length).toBeGreaterThanOrEqual(43);

    const row = await env.DB.prepare("SELECT secret_hash, name FROM devices WHERE id = ?").bind(deviceId).first<{ secret_hash: string; name: string }>();
    expect(row!.name).toBe("iPhone");
    expect(row!.secret_hash).not.toContain(secret); // only a hash is stored

    const again = await call(env, "POST", "/v1/pair", { code: "K7QM-2XPA-9TRD" });
    expect(again.status).toBe(403);
  });

  it("refuses expired and unknown codes", async () => {
    const env = await makeEnv();
    await addCode(env, "AAAA-BBBB-CCCC", Date.now() - 1);
    expect((await call(env, "POST", "/v1/pair", { code: "AAAA-BBBB-CCCC" })).status).toBe(403);
    expect((await call(env, "POST", "/v1/pair", { code: "ZZZZ-ZZZZ-ZZZZ" })).status).toBe(403);
    expect((await call(env, "POST", "/v1/pair", { code: 12 })).status).toBe(400);
  });

  it("slows down after 20 wrong codes, even for a right one", async () => {
    const env = await makeEnv();
    for (let i = 0; i < 20; i++) await call(env, "POST", "/v1/pair", { code: `WRNG-${String(i).padStart(4, "0")}-0000` });
    await addCode(env, "GOOD-GOOD-GOOD");
    expect((await call(env, "POST", "/v1/pair", { code: "GOOD-GOOD-GOOD" })).status).toBe(429);
  });

  it("refuses bodies over the limit", async () => {
    const env = await makeEnv();
    const r = await call(env, "POST", "/v1/pair", { code: "x".repeat(5000) });
    expect(r.status).toBe(413);
  });
});

async function paired() {
  const env = await makeEnv();
  await addCode(env, "PAIR-PAIR-PAIR");
  const { deviceId, secret } = (await (await call(env, "POST", "/v1/pair", { code: "PAIR-PAIR-PAIR" })).json()) as { deviceId: string; secret: string };
  return { env, deviceId, secret, auth: `${deviceId}.${secret}` };
}

describe("device auth", () => {
  it("rejects missing, wrong and malformed secrets", async () => {
    const { env, deviceId } = await paired();
    expect((await call(env, "POST", "/v1/devices", { accounts: [] })).status).toBe(401);
    expect((await call(env, "POST", "/v1/devices", { accounts: [] }, `${deviceId}.${"A".repeat(43)}`)).status).toBe(401);
    expect((await call(env, "POST", "/v1/devices", { accounts: [] }, `${crypto.randomUUID()}.${"A".repeat(43)}`)).status).toBe(401);
    expect((await call(env, "POST", "/v1/devices", { accounts: [] }, "nonsense")).status).toBe(401);
  });
});

describe("POST /v1/devices", () => {
  it("stores the APNs token and account list, and reports status", async () => {
    const { env, auth, deviceId } = await paired();
    const r = await call(
      env,
      "POST",
      "/v1/devices",
      {
        apnsToken: TOKEN,
        environment: "development",
        accounts: [
          { email: "Work@Example.com", label: "Work", alerts: true },
          { email: "me@gmail.com", label: "Personal", alerts: false },
        ],
      },
      auth,
    );
    expect(r.status).toBe(200);
    const body = (await r.json()) as { accounts: { email: string; status: string }[]; badge: number };
    expect(body.accounts).toEqual([
      { email: "work@example.com", connected: false, status: "not_connected", provider: "google" },
      { email: "me@gmail.com", connected: false, status: "not_connected", provider: "google" },
    ]);
    expect(body.badge).toBe(0);
    const d = await env.DB.prepare("SELECT apns_token, apns_env FROM devices WHERE id = ?").bind(deviceId).first();
    expect(d).toEqual({ apns_token: TOKEN, apns_env: "development" });

    // Dropping an account from the list unlinks it.
    await call(env, "POST", "/v1/devices", { accounts: [{ email: "me@gmail.com", label: "Personal", alerts: true }] }, auth);
    const rows = await env.DB.prepare("SELECT email, alerts FROM device_accounts WHERE device_id = ?").bind(deviceId).all();
    expect(rows.results).toEqual([{ email: "me@gmail.com", alerts: 1 }]);
  });

  it("moves a reused APNs token off the old device", async () => {
    const a = await paired();
    await call(a.env, "POST", "/v1/devices", { apnsToken: TOKEN, accounts: [] }, a.auth);
    await addCode(a.env, "SECO-NDSE-COND");
    const b = (await (await call(a.env, "POST", "/v1/pair", { code: "SECO-NDSE-COND" })).json()) as { deviceId: string; secret: string };
    await call(a.env, "POST", "/v1/devices", { apnsToken: TOKEN, accounts: [] }, `${b.deviceId}.${b.secret}`);
    const old = await a.env.DB.prepare("SELECT apns_token FROM devices WHERE id = ?").bind(a.deviceId).first<{ apns_token: string | null }>();
    expect(old!.apns_token).toBeNull();
  });

  it("validates input", async () => {
    const { env, auth } = await paired();
    expect((await call(env, "POST", "/v1/devices", { apnsToken: "zz", accounts: [] }, auth)).status).toBe(400);
    expect((await call(env, "POST", "/v1/devices", { accounts: [{ email: "nope" }] }, auth)).status).toBe(400);
    expect((await call(env, "POST", "/v1/devices", { accounts: Array(21).fill({ email: "a@b.co" }) }, auth)).status).toBe(400);
  });
});

describe("DELETE /v1/devices/:id", () => {
  it("only deletes itself", async () => {
    const a = await paired();
    const other = crypto.randomUUID();
    expect((await call(a.env, "DELETE", `/v1/devices/${other}`, undefined, a.auth)).status).toBe(403);
    expect((await call(a.env, "DELETE", `/v1/devices/${a.deviceId}`, undefined, a.auth)).status).toBe(204);
    expect(await a.env.DB.prepare("SELECT id FROM devices WHERE id = ?").bind(a.deviceId).first()).toBeNull();
    expect((await call(a.env, "POST", "/v1/devices", { accounts: [] }, a.auth)).status).toBe(401);
  });
});

describe("connect flow", () => {
  it("hands out a ticketed /connect link that redirects to Google with PKCE and login_hint", async () => {
    const { env, auth, deviceId } = await paired();
    const r = await call(env, "POST", "/v1/connect", { email: "Me@Gmail.com", label: "Personal" }, auth);
    const { url } = (await r.json()) as { url: string };
    const u = new URL(url);
    expect(u.origin + u.pathname).toBe("https://push.example.test/connect");
    expect(u.searchParams.get("email")).toBe("me@gmail.com");
    expect(u.searchParams.get("device")).toBe(deviceId);

    const go = await worker.fetch(new Request(url), env, ctx());
    expect(go.status).toBe(302);
    const g = new URL(go.headers.get("location")!);
    expect(g.host).toBe("accounts.google.com");
    expect(g.searchParams.get("scope")).toBe("https://www.googleapis.com/auth/gmail.metadata");
    expect(g.searchParams.get("access_type")).toBe("offline");
    expect(g.searchParams.get("prompt")).toBe("consent");
    expect(g.searchParams.get("login_hint")).toBe("me@gmail.com");
    expect(g.searchParams.get("code_challenge_method")).toBe("S256");
    expect(g.searchParams.get("redirect_uri")).toBe("https://push.example.test/oauth/callback");

    // A ticket for one address doesn't work for another.
    const tampered = new URL(url);
    tampered.searchParams.set("email", "other@gmail.com");
    expect((await worker.fetch(new Request(tampered.toString()), env, ctx())).status).toBe(403);
  });

  it("rejects a callback without a valid state", async () => {
    const env = await makeEnv();
    const r = await worker.fetch(new Request("https://push.example.test/oauth/callback?code=x&state=forged.sig"), env, ctx());
    expect(r.status).toBe(403);
  });
});
