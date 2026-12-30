import { afterEach, describe, expect, it, vi } from "vitest";
import { apnsHost, importP8, resetApnsTokenCache, sendApns, signApnsJwt } from "../src/apns";
import { fromB64url, fromUtf8, utf8 } from "../src/crypto";
import { makeApnsKey, makeEnv } from "./helpers";
import { push } from "../src/notify";

const TOKEN = "a".repeat(64);

afterEach(() => {
  vi.unstubAllGlobals();
  resetApnsTokenCache();
});

describe("APNs provider JWT", () => {
  it("is a valid ES256 JWT with kid, iss and iat", async () => {
    const { pem, publicKey } = await makeApnsKey();
    const jwt = await signApnsJwt(await importP8(pem), "KEY1234567", "3L9KVW55SQ", 1_700_000_000);
    const [h, p, s] = jwt.split(".") as [string, string, string];
    expect(JSON.parse(fromUtf8(fromB64url(h)))).toEqual({ alg: "ES256", kid: "KEY1234567" });
    expect(JSON.parse(fromUtf8(fromB64url(p)))).toEqual({ iss: "3L9KVW55SQ", iat: 1_700_000_000 });
    const sig = fromB64url(s);
    expect(sig.length).toBe(64); // raw r||s, not DER
    expect(await crypto.subtle.verify({ name: "ECDSA", hash: "SHA-256" }, publicKey, sig, utf8(`${h}.${p}`))).toBe(true);
  });

  it("accepts a .p8 pasted with literal \\n", async () => {
    const { pem } = await makeApnsKey();
    await expect(importP8(pem.replace(/\n/g, "\\n"))).resolves.toBeTruthy();
  });

  it("picks the host from the environment", () => {
    expect(apnsHost("production")).toBe("https://api.push.apple.com");
    expect(apnsHost(undefined)).toBe("https://api.push.apple.com");
    expect(apnsHost("development")).toBe("https://api.sandbox.push.apple.com");
  });
});

describe("sendApns", () => {
  it("sends the right headers and body", async () => {
    const { pem } = await makeApnsKey();
    const calls: { url: string; init: RequestInit }[] = [];
    vi.stubGlobal("fetch", async (url: string, init: RequestInit) => {
      calls.push({ url, init });
      return new Response(null, { status: 200 });
    });
    const r = await sendApns(
      { keyP8: pem, keyId: "K", teamId: "3L9KVW55SQ", topic: "com.hersheyg.mailroom.ios" },
      "development",
      TOKEN,
      { payload: { aps: { badge: 2 } }, pushType: "alert", priority: 10, collapseId: "m1" },
    );
    expect(r.ok).toBe(true);
    expect(calls[0]!.url).toBe(`https://api.sandbox.push.apple.com/3/device/${TOKEN}`);
    const h = calls[0]!.init.headers as Record<string, string>;
    expect(h["apns-topic"]).toBe("com.hersheyg.mailroom.ios");
    expect(h["apns-push-type"]).toBe("alert");
    expect(h["apns-collapse-id"]).toBe("m1");
    expect(h.authorization).toMatch(/^bearer [\w-]+\.[\w-]+\.[\w-]+$/);
  });

  it("retries once with a new token on ExpiredProviderToken", async () => {
    const { pem } = await makeApnsKey();
    let n = 0;
    vi.stubGlobal("fetch", async () => (++n === 1 ? Response.json({ reason: "ExpiredProviderToken" }, { status: 403 }) : new Response(null, { status: 200 })));
    const r = await sendApns({ keyP8: pem, keyId: "K", teamId: "T", topic: "t" }, "production", TOKEN, { payload: {}, pushType: "alert", priority: 5 });
    expect(r.ok).toBe(true);
    expect(n).toBe(2);
  });

  it("marks 410 Unregistered as dead and clears the token on the device", async () => {
    const env = await makeEnv();
    await env.DB.prepare("INSERT INTO devices (id, secret_hash, apns_token, created_at, updated_at) VALUES ('d1', 'x', ?, 0, 0)").bind(TOKEN).run();
    vi.stubGlobal("fetch", async () => Response.json({ reason: "Unregistered" }, { status: 410 }));
    const ok = await push(env, { id: "d1", apns_token: TOKEN, apns_env: null }, { payload: {}, pushType: "alert", priority: 10 }, 1234);
    expect(ok).toBe(false);
    const row = await env.DB.prepare("SELECT apns_token, dead_at FROM devices WHERE id = 'd1'").first<{ apns_token: string | null; dead_at: number }>();
    expect(row).toEqual({ apns_token: null, dead_at: 1234 });
  });

  it("does not mark 429 as dead", async () => {
    const { pem } = await makeApnsKey();
    vi.stubGlobal("fetch", async () => Response.json({ reason: "TooManyRequests" }, { status: 429 }));
    const r = await sendApns({ keyP8: pem, keyId: "K", teamId: "T", topic: "t" }, "production", TOKEN, { payload: {}, pushType: "alert", priority: 5 });
    expect(r).toMatchObject({ ok: false, dead: false, status: 429 });
  });

  it("refuses a malformed device token without calling APNs", async () => {
    const f = vi.fn();
    vi.stubGlobal("fetch", f);
    const r = await sendApns({ keyP8: "", keyId: "K", teamId: "T", topic: "t" }, "production", "../etc", { payload: {}, pushType: "alert", priority: 5 });
    expect(r).toMatchObject({ ok: false, dead: true });
    expect(f).not.toHaveBeenCalled();
  });
});
