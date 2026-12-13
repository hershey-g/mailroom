import type { Env } from "./env";
import { ACCOUNT_COLUMNS, markReconnect, openSecret, sealSecret, type AccountRow } from "./accounts";
import { bump, underLimit } from "./devices";
import { HttpError, isEmail, normEmail } from "./http";
import { ICLOUD_IMAP, ImapClient, ImapError, ImapLoginFailed, type MailboxStatus } from "./imap";
import { decodeWords, parseHeaders } from "./mime";
import { senderName } from "./filter";
import { claim, deliver, refreshBadges, type NewMail } from "./notify";

// iCloud Mail has no push API for third parties, so the cron polls IMAP every minute with an app-specific password.

const HOUR = 60 * 60 * 1000;
/** Failed sign-ins per device per hour before /v1/icloud says slow down. */
export const ICLOUD_FAIL_LIMIT = 5;
/** Consecutive LOGIN refusals before polling stops and the phone is told. */
export const PAUSE_AFTER = 3;
/** Most new messages read per poll (the newest). */
const MAX_FETCH = 50;

export interface IcloudDeps {
  address?: { hostname: string; port: number };
  timeoutMs?: number;
}

const APPLE_DOMAINS = new Set(["icloud.com", "me.com", "mac.com"]);

/** An iCloud sign-in name the person typed: for an iCloud address on their own domain, Apple's mail server wants the
 *  Apple Account address instead. Printable ASCII without spaces or quotes, so it can never break out of the
 *  quoted LOGIN argument, at most 254 characters, and a full address. */
export function isSignInName(s: unknown): s is string {
  return typeof s === "string" && s.length <= 254 && /^[\x21-\x7e]+$/.test(s) && !/["'\\]/.test(s) && s.includes("@");
}

/** IMAP user names to try, in order. Same as the Mac app (ICloudMail.userNames). With a sign-in name the person
 *  gave: that name, then the full address, nothing else. Otherwise the full address, then for an @icloud.com,
 *  @me.com or @mac.com address the name part, which some accounts need. Names are never made up from a custom
 *  domain. The one that worked last goes first, so a working account never spends a refused LOGIN every minute;
 *  it is used even when not in the list only if it is a full address (a sign-in name that worked before). */
export function imapUsers(email: string, last?: string | null, signInName?: string | null): string[] {
  const at = email.indexOf("@");
  let users: string[];
  if (signInName && signInName.toLowerCase() !== email.toLowerCase()) {
    users = [signInName, email];
  } else {
    users = [email];
    if (at > 0 && APPLE_DOMAINS.has(email.slice(at + 1).toLowerCase())) users.push(email.slice(0, at));
  }
  if (!last || (!users.includes(last) && !isSignInName(last))) return users;
  return [last, ...users.filter((u) => u !== last)];
}

/** Tries each user name with the password and returns the one that worked. A refusal only counts as a login
 *  failure (ImapLoginFailed) when every name was refused, so the first refused try never adds to the 3-strike
 *  pause or the per-device throttle. */
export async function signIn(c: ImapClient, users: string[], password: string): Promise<string> {
  for (const user of users) {
    try {
      await c.login(user, password);
      return user;
    } catch (e) {
      if (!(e instanceof ImapLoginFailed)) throw e;
    }
  }
  throw new ImapLoginFailed("login refused");
}

/** Signs in, reads the inbox counters, signs out. */
async function check(email: string, signInName: string | null, password: string, deps: IcloudDeps): Promise<{ st: MailboxStatus; user: string }> {
  const c = await ImapClient.open(deps.address ?? ICLOUD_IMAP, { timeoutMs: deps.timeoutMs });
  try {
    const user = await signIn(c, imapUsers(email, null, signInName), password);
    return { st: await c.status("INBOX"), user };
  } finally {
    await c.logout();
  }
}

/** POST /v1/icloud { email, password, username? }: checks the app-specific password and records today's inbox as the
 *  baseline. `username` is the optional sign-in name for an iCloud address on a custom domain; it is tried first and
 *  the name that worked is kept in imap_user for the cron. Neither it nor the password is ever logged. */
export async function icloudConnect(
  env: Env,
  deviceId: string,
  body: { email?: unknown; password?: unknown; label?: unknown; username?: unknown },
  now = Date.now(),
  deps: IcloudDeps = {},
): Promise<void> {
  if (!isEmail(body.email) || !/^[\x21-\x7e]+$/.test(body.email)) throw new HttpError(400, "bad_email");
  // App-specific passwords look like abcd-efgh-ijkl-mnop. Spaces are dropped in case it was typed in groups; control characters are refused.
  const password = typeof body.password === "string" ? body.password.replace(/ +/g, "") : "";
  if (!/^[\x21-\x7e]{1,64}$/.test(password)) throw new HttpError(400, "bad_password");
  // Optional. Missing, null or "" means none; anything else must be a clean full address.
  const username = body.username === undefined || body.username === null || body.username === "" ? null : body.username;
  if (username !== null && !isSignInName(username)) throw new HttpError(400, "bad_username");
  const email = normEmail(body.email);

  const bucket = `icloud-fail:${deviceId}`;
  if (!(await underLimit(env, bucket, ICLOUD_FAIL_LIMIT, now))) throw new HttpError(429, "slow_down");

  let st: MailboxStatus;
  let user: string;
  try {
    ({ st, user } = await check(email, username, password, deps));
  } catch (e) {
    if (e instanceof ImapLoginFailed) {
      await bump(env, bucket, HOUR, now);
      throw new HttpError(400, "login_failed");
    }
    if (e instanceof ImapError) {
      console.warn("icloud connect: imap", e.message);
      throw new HttpError(502, "icloud_unreachable");
    }
    throw e;
  }

  const sealed = await sealSecret(env, "icloud", email, password);
  const label = typeof body.label === "string" ? body.label.slice(0, 60) : "";
  await env.DB.batch([
    env.DB.prepare(
      `INSERT INTO accounts (email, provider, refresh_token, unread, status, updated_at, imap_uidnext, imap_uidvalidity, failures, imap_user)
       VALUES (?1, 'icloud', ?2, ?3, 'ok', ?4, ?5, ?6, 0, ?7)
       ON CONFLICT(email) DO UPDATE SET provider = 'icloud', refresh_token = ?2, unread = ?3, status = 'ok', updated_at = ?4,
         imap_uidnext = ?5, imap_uidvalidity = ?6, failures = 0, imap_user = ?7,
         history_id = NULL, watch_expires = NULL, ms_subscription_id = NULL, ms_subscription_expires = NULL, ms_client_state_hash = NULL`,
    ).bind(email, sealed, Math.min(st.unseen, 999), now, st.uidnext, st.uidvalidity, user),
    env.DB.prepare(
      `INSERT INTO device_accounts (device_id, email, label, alerts, position, provider) VALUES (?, ?, ?, 1, 99, 'icloud')
       ON CONFLICT(device_id, email) DO UPDATE SET provider = 'icloud'`,
    ).bind(deviceId, email, label),
  ]);
}

/** iCloud accounts worth polling: connected, and at least one live device wants alerts for them. Oldest poll first. */
async function pollable(env: Env, limit: number): Promise<AccountRow[]> {
  const rows = await env.DB.prepare(
    `SELECT ${ACCOUNT_COLUMNS} FROM accounts a WHERE a.provider = 'icloud' AND a.status = 'ok'
     AND EXISTS (SELECT 1 FROM device_accounts da JOIN devices d ON d.id = da.device_id
                 WHERE da.email = a.email AND da.alerts = 1 AND d.apns_token IS NOT NULL AND d.dead_at IS NULL)
     ORDER BY a.updated_at LIMIT ?`,
  )
    .bind(limit)
    .all<AccountRow>();
  return (rows.results ?? []).map((r) => ({ ...r, provider: "icloud" as const }));
}

export type PollOutcome = "unchanged" | "alerted" | "reset" | "login_failed" | "paused" | "error";

/** One poll of one account. Never throws. */
export async function pollAccount(env: Env, acct: AccountRow, now = Date.now(), deps: IcloudDeps = {}): Promise<PollOutcome> {
  let client: ImapClient | null = null;
  try {
    const password = await openSecret(env, acct);
    client = await ImapClient.open(deps.address ?? ICLOUD_IMAP, { timeoutMs: deps.timeoutMs });
    let user: string;
    try {
      user = await signIn(client, imapUsers(acct.email, acct.imap_user), password);
    } catch (e) {
      if (!(e instanceof ImapLoginFailed)) throw e;
      const failures = acct.failures + 1;
      await env.DB.prepare("UPDATE accounts SET failures = ?, updated_at = ? WHERE email = ?").bind(failures, now, acct.email).run();
      if (failures >= PAUSE_AFTER) {
        await markReconnect(env, acct.email, now, "icloud");
        return "paused";
      }
      return "login_failed";
    }
    if (user !== acct.imap_user) {
      await env.DB.prepare("UPDATE accounts SET imap_user = ? WHERE email = ?").bind(user, acct.email).run();
    }

    const st = await client.status("INBOX");
    if (acct.imap_uidvalidity === null || acct.imap_uidnext === null || st.uidvalidity !== acct.imap_uidvalidity) {
      // The mailbox was rebuilt (or never had a baseline): UIDs mean something new. Start over, no alerts.
      await env.DB.prepare("UPDATE accounts SET imap_uidnext = ?, imap_uidvalidity = ?, unread = ?, failures = 0, updated_at = ? WHERE email = ?")
        .bind(st.uidnext, st.uidvalidity, Math.min(st.unseen, 999), now, acct.email)
        .run();
      await client.logout();
      client = null;
      await refreshBadges(env, acct.email, now);
      return "reset";
    }

    let claimed: NewMail[] = [];
    let next = acct.imap_uidnext;
    if (st.uidnext > acct.imap_uidnext) {
      await client.examine("INBOX");
      const from = Math.max(acct.imap_uidnext, st.uidnext - MAX_FETCH, 1);
      const msgs = (await client.fetchHeaders(from)).filter((m) => m.uid >= from);
      next = Math.max(st.uidnext, ...msgs.map((m) => m.uid + 1));
      const fresh: NewMail[] = [];
      for (const m of msgs.sort((a, b) => a.uid - b.uid)) {
        if (m.flags.some((f) => /^\\(seen|deleted)$/i.test(f))) continue;
        const h = parseHeaders(m.header);
        fresh.push({ key: `${st.uidvalidity}:${m.uid}`, sender: senderName(decodeWords(h.from ?? "")), subject: decodeWords(h.subject ?? "") });
      }
      claimed = await claim(env, acct.email, fresh, now);
    }
    await client.logout();
    client = null;

    // Only move forward, and only if nobody reset the baseline meanwhile.
    await env.DB.prepare(
      `UPDATE accounts SET imap_uidnext = MAX(COALESCE(imap_uidnext, 0), ?), unread = ?, failures = 0, updated_at = ?
       WHERE email = ? AND imap_uidvalidity = ?`,
    )
      .bind(next, Math.min(st.unseen, 999), now, acct.email, st.uidvalidity)
      .run();
    await deliver(env, acct.email, "icloud", claimed, now);
    return claimed.length ? "alerted" : "unchanged";
  } catch (e) {
    console.warn("icloud poll failed", e instanceof ImapError ? e.message : e instanceof Error ? e.name : "");
    // Still rotate it to the back of the queue so one bad account doesn't hog every run.
    await env.DB.prepare("UPDATE accounts SET updated_at = ? WHERE email = ?").bind(now, acct.email).run().catch(() => {});
    return "error";
  } finally {
    if (client) await client.close();
  }
}

/** Runs `fn` over `items` with at most `limit` at a time. */
export async function pool<T, R>(items: T[], limit: number, fn: (t: T) => Promise<R>): Promise<R[]> {
  const out: R[] = new Array(items.length);
  let next = 0;
  const workers = Array.from({ length: Math.min(limit, items.length) }, async () => {
    while (next < items.length) {
      const i = next++;
      out[i] = await fn(items[i]!);
    }
  });
  await Promise.all(workers);
  return out;
}

export interface PollOptions extends IcloudDeps {
  concurrency?: number;
  /** Most accounts per run. */
  limit?: number;
  /** Hard ceiling for one account (connect, login, fetch, logout). */
  accountMs?: number;
}

/** Every minute: poll each iCloud account with bounded concurrency. Worker sockets are limited to 6 open at once,
 *  so 4 leaves room for the APNs and D1 calls. */
export async function pollIcloud(env: Env, now = Date.now(), opts: PollOptions = {}): Promise<Record<PollOutcome, number>> {
  const counts: Record<PollOutcome, number> = { unchanged: 0, alerted: 0, reset: 0, login_failed: 0, paused: 0, error: 0 };
  const accounts = await pollable(env, opts.limit ?? 200);
  const accountMs = opts.accountMs ?? 40_000;
  await pool(accounts, opts.concurrency ?? 4, async (a) => {
    let timer: ReturnType<typeof setTimeout> | null = null;
    const limit = new Promise<PollOutcome>((resolve) => {
      timer = setTimeout(() => resolve("error"), accountMs);
    });
    const r = await Promise.race([pollAccount(env, a, now, { timeoutMs: opts.timeoutMs ?? 10_000, address: opts.address }), limit]);
    if (timer !== null) clearTimeout(timer);
    counts[r]++;
  });
  return counts;
}
