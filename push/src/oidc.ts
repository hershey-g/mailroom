import { fromB64url, fromUtf8, utf8 } from "./crypto";

/** Verifies the OIDC token Pub/Sub puts on each push request (Authorization: Bearer <jwt>). */

export interface Jwk {
  kid: string;
  kty: string;
  alg?: string;
  n: string;
  e: string;
  use?: string;
}

export interface OidcClaims {
  iss: string;
  aud: string;
  exp: number;
  iat: number;
  email?: string;
  email_verified?: boolean;
  sub?: string;
}

export interface VerifyOptions {
  audience: string;
  email: string;
  keys: (kid: string) => Promise<Jwk | undefined>;
  nowSec?: number;
}

const ISSUERS = new Set(["https://accounts.google.com", "accounts.google.com"]);

export class OidcError extends Error {}

export async function verifyPubsubJwt(token: string, opts: VerifyOptions): Promise<OidcClaims> {
  if (token.length > 4096) throw new OidcError("too long");
  const parts = token.split(".");
  if (parts.length !== 3) throw new OidcError("malformed");
  const [h, p, s] = parts as [string, string, string];
  let header: { alg?: string; kid?: string; typ?: string };
  let claims: OidcClaims;
  try {
    header = JSON.parse(fromUtf8(fromB64url(h)));
    claims = JSON.parse(fromUtf8(fromB64url(p)));
  } catch {
    throw new OidcError("malformed");
  }
  if (header.alg !== "RS256" || !header.kid) throw new OidcError("alg");
  const jwk = await opts.keys(header.kid);
  if (!jwk || jwk.kty !== "RSA") throw new OidcError("unknown key");
  const key = await crypto.subtle.importKey(
    "jwk",
    { kty: "RSA", n: jwk.n, e: jwk.e, alg: "RS256", ext: true },
    { name: "RSASSA-PKCS1-v1_5", hash: "SHA-256" },
    false,
    ["verify"],
  );
  const ok = await crypto.subtle.verify("RSASSA-PKCS1-v1_5", key, fromB64url(s), utf8(h + "." + p));
  if (!ok) throw new OidcError("signature");

  const now = opts.nowSec ?? Math.floor(Date.now() / 1000);
  const skew = 60;
  if (!ISSUERS.has(claims.iss)) throw new OidcError("issuer");
  if (claims.aud !== opts.audience) throw new OidcError("audience");
  if (typeof claims.exp !== "number" || claims.exp + skew < now) throw new OidcError("expired");
  if (typeof claims.iat !== "number" || claims.iat - skew > now) throw new OidcError("issued in future");
  if (claims.email_verified !== true) throw new OidcError("email not verified");
  if ((claims.email ?? "").toLowerCase() !== opts.email.toLowerCase()) throw new OidcError("email");
  return claims;
}

// MARK: Google's signing keys, cached per isolate following Cache-Control.

const CERTS_URL = "https://www.googleapis.com/oauth2/v3/certs";
let certCache: { keys: Jwk[]; until: number; fetchedAt: number } | null = null;

export async function googleKey(kid: string, now = Date.now()): Promise<Jwk | undefined> {
  const fresh = certCache !== null && certCache.until >= now;
  const found = certCache?.keys.find((k) => k.kid === kid);
  if (fresh && found) return found;
  // Unknown kid on a fresh cache: keys may have rotated, but refetch at most once a minute.
  if (fresh && certCache && now - certCache.fetchedAt < 60_000) return undefined;
  const res = await fetch(CERTS_URL);
  if (!res.ok) throw new OidcError("certs " + res.status);
  const body = (await res.json()) as { keys?: Jwk[] };
  const m = /max-age=(\d+)/.exec(res.headers.get("cache-control") ?? "");
  const ttl = Math.min(Number(m?.[1] ?? 3600), 6 * 3600) * 1000;
  certCache = { keys: body.keys ?? [], until: now + ttl, fetchedAt: now };
  return certCache.keys.find((k) => k.kid === kid);
}

export function resetCertCache(): void {
  certCache = null;
}
