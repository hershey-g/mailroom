import { beforeAll, describe, expect, it } from "vitest";
import { verifyPubsubJwt, type Jwk, OidcError } from "../src/oidc";
import { b64url, utf8 } from "../src/crypto";
import { enc } from "./helpers";

let priv: CryptoKey;
let jwk: Jwk;
let otherPriv: CryptoKey;

const AUD = "https://push.example.test/pubsub";
const SA = "pusher@p.iam.gserviceaccount.com";
const NOW = 1_800_000_000;

async function rsa() {
  return (await crypto.subtle.generateKey(
    { name: "RSASSA-PKCS1-v1_5", modulusLength: 2048, publicExponent: new Uint8Array([1, 0, 1]), hash: "SHA-256" },
    true,
    ["sign", "verify"],
  )) as CryptoKeyPair;
}

beforeAll(async () => {
  const kp = await rsa();
  priv = kp.privateKey;
  const pub = (await crypto.subtle.exportKey("jwk", kp.publicKey)) as JsonWebKey;
  jwk = { kid: "k1", kty: "RSA", alg: "RS256", n: pub.n!, e: pub.e! };
  otherPriv = (await rsa()).privateKey;
});

async function token(claims: Record<string, unknown>, header: Record<string, unknown> = { alg: "RS256", kid: "k1", typ: "JWT" }, key = priv) {
  const input = `${enc(header)}.${enc(claims)}`;
  const sig = await crypto.subtle.sign("RSASSA-PKCS1-v1_5", key, utf8(input));
  return `${input}.${b64url(sig)}`;
}

const good = () => ({ iss: "https://accounts.google.com", aud: AUD, exp: NOW + 3600, iat: NOW - 10, email: SA, email_verified: true, sub: "1" });
const opts = { audience: AUD, email: SA, keys: async (kid: string) => (kid === "k1" ? jwk : undefined), nowSec: NOW };

describe("Pub/Sub OIDC verification", () => {
  it("accepts a good token", async () => {
    await expect(verifyPubsubJwt(await token(good()), opts)).resolves.toMatchObject({ email: SA });
  });

  it("accepts the short issuer form", async () => {
    await expect(verifyPubsubJwt(await token({ ...good(), iss: "accounts.google.com" }), opts)).resolves.toBeTruthy();
  });

  const bad: [string, () => Promise<string>, RegExp][] = [
    ["wrong audience", () => token({ ...good(), aud: "https://evil.test/pubsub" }), /audience/],
    ["wrong service account", () => token({ ...good(), email: "other@p.iam.gserviceaccount.com" }), /email/],
    ["unverified email", () => token({ ...good(), email_verified: false }), /verified/],
    ["expired", () => token({ ...good(), exp: NOW - 120 }), /expired/],
    ["issued in the future", () => token({ ...good(), iat: NOW + 600 }), /future/],
    ["wrong issuer", () => token({ ...good(), iss: "https://evil.test" }), /issuer/],
    ["signed by another key", () => token(good(), undefined, otherPriv), /signature/],
    ["unknown kid", () => token(good(), { alg: "RS256", kid: "nope" }), /unknown key/],
    ["alg none", async () => `${enc({ alg: "none", kid: "k1" })}.${enc(good())}.`, /alg/],
    ["HS256", async () => `${enc({ alg: "HS256", kid: "k1" })}.${enc(good())}.AAAA`, /alg/],
    ["garbage", async () => "not.a.jwt", /malformed/],
  ];
  for (const [name, make, msg] of bad) {
    it(`rejects: ${name}`, async () => {
      const err = await verifyPubsubJwt(await make(), opts).catch((e) => e);
      expect(err).toBeInstanceOf(OidcError);
      expect(String(err.message)).toMatch(msg);
    });
  }

  it("rejects a token whose claims were swapped after signing", async () => {
    const t = await token(good());
    const [h, , s] = t.split(".");
    const forged = `${h}.${enc({ ...good(), email: "attacker@x.com" })}.${s}`;
    await expect(verifyPubsubJwt(forged, { ...opts, email: "attacker@x.com" })).rejects.toThrow(/signature/);
  });
});
