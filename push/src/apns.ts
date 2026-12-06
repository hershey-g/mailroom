import { b64url, fromB64, utf8 } from "./crypto";

/** Token-based APNs auth: an ES256 JWT signed with the .p8 key. Apple wants it refreshed at most every 20 minutes
 *  and at least every 60, so one is reused for 50 minutes per isolate. */
export interface ApnsConfig {
  keyP8: string;
  keyId: string;
  teamId: string;
  topic: string;
}

export function apnsHost(env: string | null | undefined): string {
  return env === "development" || env === "sandbox" ? "https://api.sandbox.push.apple.com" : "https://api.push.apple.com";
}

export async function importP8(pem: string): Promise<CryptoKey> {
  const body = pem
    .replace(/-----BEGIN [A-Z ]+-----/g, "")
    .replace(/-----END [A-Z ]+-----/g, "")
    .replace(/\\n/g, "")
    .replace(/\s+/g, "");
  return crypto.subtle.importKey("pkcs8", fromB64(body), { name: "ECDSA", namedCurve: "P-256" }, false, ["sign"]);
}

/** ES256 JWT. WebCrypto's ECDSA output is already the raw r||s form JWS wants. */
export async function signApnsJwt(key: CryptoKey, keyId: string, teamId: string, nowSec: number): Promise<string> {
  const header = b64url(utf8(JSON.stringify({ alg: "ES256", kid: keyId })));
  const claims = b64url(utf8(JSON.stringify({ iss: teamId, iat: nowSec })));
  const input = header + "." + claims;
  const sig = await crypto.subtle.sign({ name: "ECDSA", hash: "SHA-256" }, key, utf8(input));
  return input + "." + b64url(sig);
}

let cached: { kid: string; jwt: string; at: number } | null = null;
let keyCache: { pem: string; key: Promise<CryptoKey> } | null = null;

export function resetApnsTokenCache(): void {
  cached = null;
}

async function providerToken(cfg: ApnsConfig, now: number): Promise<string> {
  if (cached && cached.kid === cfg.keyId && now - cached.at < 50 * 60 * 1000) return cached.jwt;
  if (!keyCache || keyCache.pem !== cfg.keyP8) keyCache = { pem: cfg.keyP8, key: importP8(cfg.keyP8) };
  const jwt = await signApnsJwt(await keyCache.key, cfg.keyId, cfg.teamId, Math.floor(now / 1000));
  cached = { kid: cfg.keyId, jwt, at: now };
  return jwt;
}

export interface ApnsMessage {
  payload: Record<string, unknown>;
  pushType: "alert" | "background";
  priority: 5 | 10;
  collapseId?: string;
  /** Seconds since epoch after which APNs drops it. 0 = try once. */
  expiration?: number;
}

export type ApnsResult = { ok: true } | { ok: false; status: number; reason: string; dead: boolean };

/** Sends one push. A 410 or a BadDeviceToken / DeviceTokenNotForTopic means the token is dead. */
export async function sendApns(cfg: ApnsConfig, env: string | null | undefined, token: string, msg: ApnsMessage, now = Date.now()): Promise<ApnsResult> {
  if (!/^[0-9a-f]{64,200}$/i.test(token)) return { ok: false, status: 400, reason: "BadDeviceToken", dead: true };
  const body = JSON.stringify(msg.payload);
  if (utf8(body).byteLength > 4096) return { ok: false, status: 413, reason: "PayloadTooLarge", dead: false };

  for (let attempt = 0; attempt < 2; attempt++) {
    const headers: Record<string, string> = {
      authorization: "bearer " + (await providerToken(cfg, now)),
      "apns-topic": cfg.topic,
      "apns-push-type": msg.pushType,
      "apns-priority": String(msg.priority),
      "apns-expiration": String(msg.expiration ?? 0),
      "content-type": "application/json",
    };
    if (msg.collapseId) headers["apns-collapse-id"] = msg.collapseId.slice(0, 64);
    const res = await fetch(`${apnsHost(env)}/3/device/${token}`, { method: "POST", headers, body });
    if (res.status === 200) return { ok: true };
    let reason = "";
    try {
      reason = String(((await res.json()) as { reason?: string }).reason ?? "");
    } catch {
      /* empty body */
    }
    if (res.status === 403 && (reason === "ExpiredProviderToken" || reason === "InvalidProviderToken") && attempt === 0) {
      resetApnsTokenCache();
      continue;
    }
    const dead = res.status === 410 || reason === "BadDeviceToken" || reason === "DeviceTokenNotForTopic" || reason === "Unregistered";
    return { ok: false, status: res.status, reason, dead };
  }
  return { ok: false, status: 403, reason: "ProviderToken", dead: false };
}
