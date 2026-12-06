// Small WebCrypto helpers. Nothing here logs.

const enc = new TextEncoder();
const dec = new TextDecoder();

export function utf8(s: string): Uint8Array {
  return enc.encode(s);
}

export function fromUtf8(b: ArrayBuffer | Uint8Array): string {
  return dec.decode(b);
}

export function b64url(data: ArrayBuffer | Uint8Array): string {
  const bytes = data instanceof Uint8Array ? data : new Uint8Array(data);
  let s = "";
  for (let i = 0; i < bytes.length; i++) s += String.fromCharCode(bytes[i]!);
  return btoa(s).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
}

export function fromB64url(s: string): Uint8Array {
  if (!/^[A-Za-z0-9_-]*={0,2}$/.test(s)) throw new Error("bad base64url");
  const b64 = s.replace(/-/g, "+").replace(/_/g, "/").replace(/=+$/, "");
  const padded = b64 + "=".repeat((4 - (b64.length % 4)) % 4);
  const bin = atob(padded);
  const out = new Uint8Array(bin.length);
  for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
  return out;
}

export function fromB64(s: string): Uint8Array {
  const bin = atob(s.replace(/\s+/g, ""));
  const out = new Uint8Array(bin.length);
  for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
  return out;
}

export function hex(data: ArrayBuffer | Uint8Array): string {
  const bytes = data instanceof Uint8Array ? data : new Uint8Array(data);
  return Array.from(bytes, (b) => b.toString(16).padStart(2, "0")).join("");
}

export function randomBytes(n: number): Uint8Array {
  const b = new Uint8Array(n);
  crypto.getRandomValues(b);
  return b;
}

export async function sha256Hex(s: string): Promise<string> {
  return hex(await crypto.subtle.digest("SHA-256", utf8(s)));
}

/** Constant-time compare for two strings. Length differences return false without an early exit on content. */
export function timingSafeEqual(a: string, b: string): boolean {
  const x = utf8(a);
  const y = utf8(b);
  const len = Math.max(x.length, y.length);
  let diff = x.length ^ y.length;
  for (let i = 0; i < len; i++) diff |= (x[i] ?? 0) ^ (y[i] ?? 0);
  return diff === 0;
}

// MARK: Keys derived from TOKEN_KEY

export interface Keys {
  /** AES-256-GCM key for refresh tokens. */
  aes: CryptoKey;
  /** HMAC-SHA256 key for OAuth state and connect tickets. */
  mac: CryptoKey;
}

const keyCache = new Map<string, Promise<Keys>>();

/** TOKEN_KEY is 32 random bytes, base64 (`openssl rand -base64 32`). Two subkeys come out of it with HKDF. */
export function deriveKeys(tokenKey: string): Promise<Keys> {
  let p = keyCache.get(tokenKey);
  if (!p) {
    p = (async () => {
      const raw = fromB64(tokenKey);
      if (raw.length < 32) throw new Error("TOKEN_KEY must be at least 32 bytes, base64");
      const ikm = await crypto.subtle.importKey("raw", raw, "HKDF", false, ["deriveKey"]);
      const salt = utf8("mailroom-push v1");
      const aes = await crypto.subtle.deriveKey(
        { name: "HKDF", hash: "SHA-256", salt, info: utf8("refresh-token") },
        ikm,
        { name: "AES-GCM", length: 256 },
        false,
        ["encrypt", "decrypt"],
      );
      const mac = await crypto.subtle.deriveKey(
        { name: "HKDF", hash: "SHA-256", salt, info: utf8("hmac") },
        ikm,
        { name: "HMAC", hash: "SHA-256", length: 256 },
        false,
        ["sign", "verify"],
      );
      return { aes, mac };
    })();
    keyCache.set(tokenKey, p);
  }
  return p;
}

// MARK: Token encryption

/** AES-GCM with a fresh 96-bit IV. The account email is bound in as additional data. Output: "v1.<b64url(iv|ct)>". */
export async function encryptToken(keys: Keys, plaintext: string, aad: string): Promise<string> {
  const iv = randomBytes(12);
  const ct = await crypto.subtle.encrypt({ name: "AES-GCM", iv, additionalData: utf8(aad) }, keys.aes, utf8(plaintext));
  const out = new Uint8Array(iv.length + ct.byteLength);
  out.set(iv, 0);
  out.set(new Uint8Array(ct), iv.length);
  return "v1." + b64url(out);
}

export async function decryptToken(keys: Keys, sealed: string, aad: string): Promise<string> {
  if (!sealed.startsWith("v1.")) throw new Error("unknown token format");
  const raw = fromB64url(sealed.slice(3));
  if (raw.length < 12 + 16) throw new Error("token too short");
  const pt = await crypto.subtle.decrypt(
    { name: "AES-GCM", iv: raw.slice(0, 12), additionalData: utf8(aad) },
    keys.aes,
    raw.slice(12),
  );
  return fromUtf8(pt);
}

// MARK: Signed blobs (OAuth state, connect tickets)

/** "<b64url(json)>.<b64url(hmac)>". `purpose` is mixed into the MAC so a ticket can never pass as a state. */
export async function signBlob(keys: Keys, purpose: string, payload: object): Promise<string> {
  const body = b64url(utf8(JSON.stringify(payload)));
  const mac = await crypto.subtle.sign("HMAC", keys.mac, utf8(purpose + "." + body));
  return body + "." + b64url(mac);
}

/** Returns the payload if the MAC checks out and `x` (expiry, ms) is in the future; otherwise null. */
export async function verifyBlob<T extends { x: number }>(
  keys: Keys,
  purpose: string,
  token: string,
  now = Date.now(),
): Promise<T | null> {
  if (token.length > 2048) return null;
  const parts = token.split(".");
  if (parts.length !== 2) return null;
  const [body, sig] = parts as [string, string];
  let sigBytes: Uint8Array;
  try {
    sigBytes = fromB64url(sig);
  } catch {
    return null;
  }
  // crypto.subtle.verify compares in constant time.
  const ok = await crypto.subtle.verify("HMAC", keys.mac, sigBytes, utf8(purpose + "." + body));
  if (!ok) return null;
  let payload: T;
  try {
    payload = JSON.parse(fromUtf8(fromB64url(body))) as T;
  } catch {
    return null;
  }
  if (typeof payload.x !== "number" || payload.x < now) return null;
  return payload;
}

/** PKCE verifier derived from the state nonce, so the flow stays stateless. */
export async function pkceVerifier(keys: Keys, nonce: string): Promise<string> {
  return b64url(await crypto.subtle.sign("HMAC", keys.mac, utf8("pkce." + nonce)));
}

export async function pkceChallenge(verifier: string): Promise<string> {
  return b64url(await crypto.subtle.digest("SHA-256", utf8(verifier)));
}
