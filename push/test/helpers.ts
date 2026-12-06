import type { Env } from "../src/env";
import { FakeD1 } from "./d1";
import { b64url } from "../src/crypto";

export async function makeApnsKey(): Promise<{ pem: string; publicKey: CryptoKey }> {
  const kp = (await crypto.subtle.generateKey({ name: "ECDSA", namedCurve: "P-256" }, true, ["sign", "verify"])) as CryptoKeyPair;
  const der = new Uint8Array((await crypto.subtle.exportKey("pkcs8", kp.privateKey)) as ArrayBuffer);
  const b64 = Buffer.from(der).toString("base64").replace(/(.{64})/g, "$1\n");
  return { pem: `-----BEGIN PRIVATE KEY-----\n${b64}\n-----END PRIVATE KEY-----\n`, publicKey: kp.publicKey };
}

export async function makeEnv(overrides: Partial<Env> = {}): Promise<Env & { DB: FakeD1 }> {
  const { pem } = await makeApnsKey();
  return {
    DB: new FakeD1() as never,
    PUBLIC_URL: "https://push.example.test",
    GOOGLE_PUBSUB_TOPIC: "projects/p/topics/t",
    PUBSUB_SERVICE_ACCOUNT: "pusher@p.iam.gserviceaccount.com",
    APNS_ENV: "production",
    APNS_TOPIC: "com.hersheyg.mailroom.ios",
    APNS_TEAM_ID: "3L9KVW55SQ",
    TOKEN_KEY: Buffer.from(crypto.getRandomValues(new Uint8Array(32))).toString("base64"),
    GOOGLE_CLIENT_ID: "client-id",
    GOOGLE_CLIENT_SECRET: "client-secret",
    APNS_KEY_P8: pem,
    APNS_KEY_ID: "ABC123DEFG",
    MS_CLIENT_ID: "ms-client-id",
    MS_CLIENT_SECRET: "ms-client-secret",
    ...overrides,
  } as Env & { DB: FakeD1 };
}

export function ctx(): ExecutionContext & { waits: Promise<unknown>[] } {
  const waits: Promise<unknown>[] = [];
  return { waits, waitUntil: (p: Promise<unknown>) => void waits.push(p), passThroughOnException: () => {}, props: {} } as never;
}

export const b64 = (s: string) => Buffer.from(s).toString("base64");
export const enc = (o: unknown) => b64url(new TextEncoder().encode(JSON.stringify(o)));
