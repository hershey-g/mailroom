import type { Env, Provider } from "./env";
import { sendApns, type ApnsConfig, type ApnsMessage } from "./apns";
import { badgeFor } from "./devices";
import { sha256Hex } from "./crypto";
import { alertPayload, summaryPayload } from "./filter";

export function apnsConfig(env: Env): ApnsConfig {
  return { keyP8: env.APNS_KEY_P8, keyId: env.APNS_KEY_ID, teamId: env.APNS_TEAM_ID, topic: env.APNS_TOPIC };
}

export interface Target {
  id: string;
  apns_token: string;
  apns_env: string | null;
  label: string;
  alerts: number;
  badge: number;
}

/** Live devices linked to this account (with or without alerts on). */
export async function targetsFor(env: Env, email: string): Promise<Target[]> {
  const rows = await env.DB.prepare(
    `SELECT d.id AS id, d.apns_token AS apns_token, d.apns_env AS apns_env, da.label AS label, da.alerts AS alerts, d.badge AS badge
     FROM device_accounts da JOIN devices d ON d.id = da.device_id
     WHERE da.email = ? AND d.apns_token IS NOT NULL AND d.dead_at IS NULL`,
  )
    .bind(email)
    .all<Target>();
  return rows.results ?? [];
}

/** Sends one push. A dead token is cleared right away (only if it hasn't been replaced meanwhile). */
export async function push(env: Env, t: Pick<Target, "id" | "apns_token" | "apns_env">, msg: ApnsMessage, now = Date.now()): Promise<boolean> {
  const r = await sendApns(apnsConfig(env), t.apns_env ?? env.APNS_ENV, t.apns_token, msg, now);
  if (r.ok) return true;
  console.warn("apns", r.status, r.reason);
  if (r.dead) {
    await env.DB.prepare("UPDATE devices SET apns_token = NULL, dead_at = ? WHERE id = ? AND apns_token = ?").bind(now, t.id, t.apns_token).run();
  }
  return false;
}

export async function setDeviceBadge(env: Env, deviceId: string, badge: number): Promise<void> {
  await env.DB.prepare("UPDATE devices SET badge = ? WHERE id = ?").bind(badge, deviceId).run();
}

/** Pushes a badge-only update to every device of this account whose total changed. */
export async function refreshBadges(env: Env, email: string, now = Date.now()): Promise<void> {
  for (const t of await targetsFor(env, email)) {
    const badge = await badgeFor(env, t.id);
    if (badge === t.badge) continue;
    if (await push(env, t, { payload: { aps: { badge } }, pushType: "alert", priority: 5 }, now)) await setDeviceBadge(env, t.id, badge);
  }
}

/** Most alerts sent one by one per batch of new mail; more than this becomes one summary. */
export const MAX_SINGLE = 3;

export interface NewMail {
  /** Unique per account; the key in the seen table. */
  key: string;
  sender: string;
  subject: string;
  threadId?: string;
  messageId?: string;
}

/** Keeps only mail not alerted before. INSERT OR IGNORE per key: only the caller that inserts the row alerts. */
export async function claim<T extends { key: string }>(env: Env, email: string, list: T[], now: number): Promise<T[]> {
  if (!list.length) return list;
  const results = await env.DB.batch(
    list.map((m) => env.DB.prepare("INSERT OR IGNORE INTO seen (email, message_id, at) VALUES (?, ?, ?)").bind(email, m.key, now)),
  );
  return list.filter((_, i) => (results[i]?.meta.changes ?? 0) > 0);
}

/** Keys already in the seen table, dropped before any lookups. */
export async function unseen<T extends { key: string }>(env: Env, email: string, list: T[]): Promise<T[]> {
  if (!list.length) return list;
  const rows = await env.DB.prepare("SELECT message_id FROM seen WHERE email = ? AND message_id IN (SELECT value FROM json_each(?))")
    .bind(email, JSON.stringify(list.map((c) => c.key)))
    .all<{ message_id: string }>();
  const done = new Set((rows.results ?? []).map((r) => r.message_id));
  return list.filter((c) => !done.has(c.key));
}

/** APNs collapse ids are 64 bytes at most and shared across accounts on a device. Gmail ids are short and unique;
 *  Graph ids share a long per-mailbox prefix and IMAP uids repeat across mailboxes, so those are hashed. */
async function collapseId(provider: Provider, email: string, key: string): Promise<string> {
  if (provider === "google") return key;
  return (await sha256Hex(`${email}\n${key}`)).slice(0, 40);
}

/** Sends already-claimed new mail to every device of the account. Up to MAX_SINGLE alerts one by one, otherwise
 *  one summary. Devices with alerts off for the account only get the badge. */
export async function deliver(env: Env, email: string, provider: Provider, mails: NewMail[], now = Date.now()): Promise<void> {
  if (!mails.length) {
    await refreshBadges(env, email, now);
    return;
  }
  for (const t of await targetsFor(env, email)) {
    const badge = await badgeFor(env, t.id);
    if (!t.alerts) {
      if (badge !== t.badge && (await push(env, t, { payload: { aps: { badge } }, pushType: "alert", priority: 5 }, now))) await setDeviceBadge(env, t.id, badge);
      continue;
    }
    let ok = false;
    if (mails.length > MAX_SINGLE) {
      ok = await push(env, t, { payload: summaryPayload(email, t.label, mails.length, badge, provider), pushType: "alert", priority: 10 }, now);
    } else {
      for (const m of mails) {
        const payload = alertPayload({
          email,
          label: t.label,
          sender: m.sender,
          subject: m.subject,
          threadId: m.threadId,
          messageId: m.messageId,
          badge,
          provider,
        });
        ok = (await push(env, t, { payload, pushType: "alert", priority: 10, collapseId: await collapseId(provider, email, m.key) }, now)) || ok;
      }
    }
    if (ok) await setDeviceBadge(env, t.id, badge);
  }
}
