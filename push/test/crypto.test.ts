import { describe, expect, it } from "vitest";
import { decryptToken, deriveKeys, encryptToken, fromB64url, b64url, signBlob, timingSafeEqual, verifyBlob, pkceChallenge, pkceVerifier } from "../src/crypto";

const KEY = Buffer.from(new Uint8Array(32).fill(7)).toString("base64");
const OTHER = Buffer.from(new Uint8Array(32).fill(9)).toString("base64");

describe("refresh token encryption", () => {
  it("round-trips", async () => {
    const k = await deriveKeys(KEY);
    const sealed = await encryptToken(k, "1//refresh-token-value", "a@b.com");
    expect(sealed.startsWith("v1.")).toBe(true);
    expect(sealed).not.toContain("refresh-token-value");
    expect(await decryptToken(k, sealed, "a@b.com")).toBe("1//refresh-token-value");
  });

  it("uses a fresh IV every time", async () => {
    const k = await deriveKeys(KEY);
    const a = await encryptToken(k, "same", "a@b.com");
    const b = await encryptToken(k, "same", "a@b.com");
    expect(a).not.toBe(b);
    expect(fromB64url(a.slice(3)).slice(0, 12)).not.toEqual(fromB64url(b.slice(3)).slice(0, 12));
  });

  it("rejects a tampered ciphertext", async () => {
    const k = await deriveKeys(KEY);
    const raw = fromB64url((await encryptToken(k, "secret", "a@b.com")).slice(3));
    raw[raw.length - 1]! ^= 1;
    await expect(decryptToken(k, "v1." + b64url(raw), "a@b.com")).rejects.toThrow();
  });

  it("is bound to the account (AAD)", async () => {
    const k = await deriveKeys(KEY);
    const sealed = await encryptToken(k, "secret", "a@b.com");
    await expect(decryptToken(k, sealed, "c@d.com")).rejects.toThrow();
  });

  it("fails with another key", async () => {
    const sealed = await encryptToken(await deriveKeys(KEY), "secret", "a@b.com");
    await expect(decryptToken(await deriveKeys(OTHER), sealed, "a@b.com")).rejects.toThrow();
  });

  it("refuses a short TOKEN_KEY", async () => {
    await expect(deriveKeys(Buffer.from("short").toString("base64"))).rejects.toThrow(/32 bytes/);
  });
});

describe("signed blobs", () => {
  it("verifies, and keeps purposes apart", async () => {
    const k = await deriveKeys(KEY);
    const t = await signBlob(k, "ticket", { e: "a@b.com", x: Date.now() + 60_000 });
    expect(await verifyBlob(k, "ticket", t)).toMatchObject({ e: "a@b.com" });
    expect(await verifyBlob(k, "state", t)).toBeNull();
  });

  it("rejects expired, tampered and foreign blobs", async () => {
    const k = await deriveKeys(KEY);
    const expired = await signBlob(k, "state", { x: Date.now() - 1 });
    expect(await verifyBlob(k, "state", expired)).toBeNull();

    const good = await signBlob(k, "state", { e: "a@b.com", x: Date.now() + 60_000 });
    const [body, sig] = good.split(".");
    const forged = b64url(new TextEncoder().encode(JSON.stringify({ e: "evil@b.com", x: Date.now() + 60_000 })));
    expect(await verifyBlob(k, "state", `${forged}.${sig}`)).toBeNull();
    expect(await verifyBlob(k, "state", `${body}.`)).toBeNull();
    expect(await verifyBlob(k, "state", "garbage")).toBeNull();
    expect(await verifyBlob(await deriveKeys(OTHER), "state", good)).toBeNull();
  });

  it("derives a stable PKCE verifier and S256 challenge", async () => {
    const k = await deriveKeys(KEY);
    const v = await pkceVerifier(k, "nonce");
    expect(v).toBe(await pkceVerifier(k, "nonce"));
    expect(v.length).toBeGreaterThanOrEqual(43);
    expect(await pkceChallenge(v)).toMatch(/^[A-Za-z0-9_-]{43}$/);
  });
});

describe("timingSafeEqual", () => {
  it("compares", () => {
    expect(timingSafeEqual("abc", "abc")).toBe(true);
    expect(timingSafeEqual("abc", "abd")).toBe(false);
    expect(timingSafeEqual("abc", "abcd")).toBe(false);
    expect(timingSafeEqual("", "")).toBe(true);
  });
});
