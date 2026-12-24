import { asProvider, type Env, type Provider } from "./env";
import { b64url, randomBytes, sha256Hex, timingSafeEqual } from "./crypto";
import { HttpError, isEmail, normEmail } from "./http";

/** Pairing codes: 12 Crockford base32 characters (60 bits), shown as XXXX-XXXX-XXXX, valid 30 minutes, one use. */
export const CODE_ALPHABET = "0123456789ABCDEFGHJKMNPQRSTVWXYZ";

export function normalizeCode(raw: string): string {
  return raw
    .toUpperCase()
    .replace(/[\s-]+/g, "")
    .replace(/O/g, "0")
    .replace(/[IL]/g, "1");
}

export function newPairingCode(): string {
  const bytes = randomBytes(12);
  let s = "";
  for (const b of bytes) s += CODE_ALPHABET[b & 31];
  return `${s.slice(0, 4)}-${s.slice(4, 8)}-${s.slice(8, 12)}`;
}

export async function codeHash(code: string): Promise<string> {
  return sha256Hex("pair:" + normalizeCode(code));
}

/** Fixed-window counter. Returns false once `limit` is reached inside the window. */
export async function underLimit(env: Env, bucket: string, limit: number, now: number): Promise<boolean> {
  const row = await env.DB.prepare("SELECT count, reset_at FROM throttle WHERE bucket = ?").bind(bucket).first<{ count: number; reset_at: number }>();
  return !row || row.reset_at <= now || row.count < limit;
}

export async function bump(env: Env, bucket: string, windowMs: number, now: number): Promise<void> {
  await env.DB.prepare(
    `INSERT INTO throttle (bucket, count, reset_at) VALUES (?1, 1, ?2)
     ON CONFLICT(bucket) DO UPDATE SET
       count = CASE WHEN throttle.reset_at <= ?3 THEN 1 ELSE throttle.count + 1 END,
       reset_at = CASE WHEN throttle.reset_at <= ?3 THEN ?2 ELSE throttle.reset_at END`,
  )
    .bind(bucket, now + windowMs, now)
    .run();
}

const PAIR_FAIL_LIMIT = 20; // failed attempts per hour, across all callers

/** Trades a one-time pairing code for a device id and secret. The code is gone after the first try that matches. */
export async function pair(env: Env, body: { code?: unknown; name?: unknown }, now = Date.now()): Promise<{ deviceId: string; secret: string }> {
  if (typeof body.code !== "string" || body.code.length > 40) throw new HttpError(400, "bad_code");
  const bucket = "pair-fail";
  if (!(await underLimit(env, bucket, PAIR_FAIL_LIMIT, now))) throw new HttpError(429, "slow_down");

  const hash = await codeHash(body.code);
  const hit = await env.DB.prepare("DELETE FROM pair_codes WHERE code_hash = ? AND expires_at > ? RETURNING code_hash")
    .bind(hash, now)
    .first<{ code_hash: string }>();
  if (!hit) {
    await bump(env, bucket, 60 * 60 * 1000, now);
    throw new HttpError(403, "bad_code");
  }

  const deviceId = crypto.randomUUID();
  const secret = b64url(randomBytes(32));
  const name = typeof body.name === "string" ? body.name.slice(0, 80) : "";
  await env.DB.prepare("INSERT INTO devices (id, secret_hash, name, created_at, updated_at) VALUES (?, ?, ?, ?, ?)")
    .bind(deviceId, await sha256Hex(secret), name, now, now)
    .run();
  return { deviceId, secret };
}

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;

/** `Authorization: Bearer <deviceId>.<secret>`. Returns the device id or throws 401. */
export async function authenticate(env: Env, request: Request): Promise<string> {
  const h = request.headers.get("authorization") ?? "";
  const m = /^Bearer ([0-9a-f-]{36})\.([A-Za-z0-9_-]{20,100})$/.exec(h);
  if (!m || !UUID.test(m[1]!)) throw new HttpError(401, "unauthorized");
  const [, id, secret] = m as unknown as [string, string, string];
  const row = await env.DB.prepare("SELECT secret_hash FROM devices WHERE id = ?").bind(id).first<{ secret_hash: string }>();
  const given = await sha256Hex(secret);
  // Compare against a dummy when the device is unknown so both paths do the same work.
  const ok = timingSafeEqual(given, row?.secret_hash ?? "0".repeat(64));
  if (!row || !ok) throw new HttpError(401, "unauthorized");
  return id;
}

export interface DeviceAccountInput {
  email: string;
  label: string;
  alerts: boolean;
  /** Optional; null keeps what the server already knows. */
  provider: Provider | null;
}

export interface RegisterBody {
  apnsToken?: unknown;
  environment?: unknown;
  name?: unknown;
  accounts?: unknown;
}

export function parseAccounts(raw: unknown): DeviceAccountInput[] {
  if (!Array.isArray(raw) || raw.length > 20) throw new HttpError(400, "bad_accounts");
  const out: DeviceAccountInput[] = [];
  const seen = new Set<string>();
  for (const a of raw) {
    if (!a || typeof a !== "object") throw new HttpError(400, "bad_accounts");
    const { email, label, alerts, provider } = a as Record<string, unknown>;
    if (!isEmail(email)) throw new HttpError(400, "bad_email");
    const e = normEmail(email);
    if (seen.has(e)) continue;
    seen.add(e);
    out.push({
      email: e,
      label: typeof label === "string" ? label.slice(0, 60) : "",
      alerts: alerts !== false,
      provider: provider === "google" || provider === "microsoft" || provider === "icloud" ? provider : null,
    });
  }
  return out;
}

export interface AccountStatus {
  email: string;
  connected: boolean;
  status: "ok" | "reconnect" | "not_connected";
  provider: Provider;
}

/** Saves the APNs token and the device's account list (labels, order, alerts on/off). Accounts not listed are unlinked. */
export async function register(env: Env, deviceId: string, body: RegisterBody, now = Date.now()) {
  const accounts = parseAccounts(body.accounts ?? []);
  let token: string | null = null;
  if (body.apnsToken !== undefined && body.apnsToken !== null) {
    if (typeof body.apnsToken !== "string" || !/^[0-9a-f]{64,200}$/i.test(body.apnsToken)) throw new HttpError(400, "bad_token");
    token = body.apnsToken.toLowerCase();
  }
  const environment = body.environment === "development" ? "development" : body.environment === "production" ? "production" : null;
  const name = typeof body.name === "string" ? body.name.slice(0, 80) : null;

  const stmts: D1PreparedStatement[] = [];
  if (token) {
    // A reinstall pairs again with the same token; the old row must stop getting pushes.
    stmts.push(env.DB.prepare("UPDATE devices SET apns_token = NULL WHERE apns_token = ? AND id != ?").bind(token, deviceId));
    stmts.push(
      env.DB.prepare("UPDATE devices SET apns_token = ?, apns_env = ?, dead_at = NULL, updated_at = ?, name = COALESCE(?, name) WHERE id = ?").bind(
        token,
        environment,
        now,
        name,
        deviceId,
      ),
    );
  } else {
    stmts.push(env.DB.prepare("UPDATE devices SET updated_at = ?, name = COALESCE(?, name) WHERE id = ?").bind(now, name, deviceId));
  }
  const keep = accounts.map((a) => a.email);
  stmts.push(
    env.DB.prepare(
      `DELETE FROM device_accounts WHERE device_id = ? AND email NOT IN (SELECT value FROM json_each(?))`,
    ).bind(deviceId, JSON.stringify(keep)),
  );
  accounts.forEach((a, i) => {
    stmts.push(
      env.DB.prepare(
        `INSERT INTO device_accounts (device_id, email, label, alerts, position, provider) VALUES (?, ?, ?, ?, ?, ?)
         ON CONFLICT(device_id, email) DO UPDATE SET label = excluded.label, alerts = excluded.alerts, position = excluded.position,
           provider = COALESCE(excluded.provider, device_accounts.provider)`,
      ).bind(deviceId, a.email, a.label, a.alerts ? 1 : 0, i, a.provider),
    );
  });
  await env.DB.batch(stmts);
  return { deviceId, accounts: await statuses(env, deviceId), badge: await badgeFor(env, deviceId) };
}

export async function statuses(env: Env, deviceId: string): Promise<AccountStatus[]> {
  const rows = await env.DB.prepare(
    `SELECT da.email AS email, a.status AS status, COALESCE(a.provider, da.provider) AS provider FROM device_accounts da
     LEFT JOIN accounts a ON a.email = da.email WHERE da.device_id = ? ORDER BY da.position`,
  )
    .bind(deviceId)
    .all<{ email: string; status: string | null; provider: string | null }>();
  return (rows.results ?? []).map((r) => ({
    email: r.email,
    connected: r.status === "ok",
    status: r.status === "ok" ? "ok" : r.status === "reconnect" ? "reconnect" : "not_connected",
    provider: asProvider(r.provider),
  }));
}

/** Unread across the device's connected accounts that have alerts on: Gmail Primary threads, Outlook Focused
 *  inbox messages, iCloud UNSEEN in INBOX. */
export async function badgeFor(env: Env, deviceId: string): Promise<number> {
  const row = await env.DB.prepare(
    `SELECT COALESCE(SUM(a.unread), 0) AS n FROM device_accounts da JOIN accounts a ON a.email = da.email
     WHERE da.device_id = ? AND da.alerts = 1 AND a.status = 'ok'`,
  )
    .bind(deviceId)
    .first<{ n: number }>();
  return Math.min(Number(row?.n ?? 0), 9999);
}

export async function removeDevice(env: Env, deviceId: string): Promise<void> {
  await env.DB.batch([
    env.DB.prepare("DELETE FROM device_accounts WHERE device_id = ?").bind(deviceId),
    env.DB.prepare("DELETE FROM devices WHERE id = ?").bind(deviceId),
  ]);
}
