import type { Env } from "./env";
import { fromB64, fromUtf8 } from "./crypto";
import { advanceHistory, getAccount, setUnread, tokenFor } from "./accounts";
import { candidatesFromHistory, isPrimaryUnreadInbox, senderName } from "./filter";
import { GoogleError, historySince, messageMeta, primaryUnread } from "./gmail";
import { HttpError, isEmail, normEmail } from "./http";
import { claim, deliver, refreshBadges, unseen, type NewMail } from "./notify";

export interface GmailNotification {
  emailAddress: string;
  historyId: string;
}

/** Pub/Sub push body: { message: { data: base64(JSON{emailAddress, historyId}), messageId }, subscription }. */
export function decodePushBody(body: unknown): GmailNotification {
  const data = (body as { message?: { data?: unknown } })?.message?.data;
  if (typeof data !== "string" || data.length > 4096) throw new HttpError(400, "bad_message");
  let parsed: { emailAddress?: unknown; historyId?: unknown };
  try {
    parsed = JSON.parse(fromUtf8(fromB64(data)));
  } catch {
    throw new HttpError(400, "bad_message");
  }
  const historyId = typeof parsed.historyId === "number" ? String(parsed.historyId) : parsed.historyId;
  if (!isEmail(parsed.emailAddress) || typeof historyId !== "string" || !/^\d{1,19}$/.test(historyId)) throw new HttpError(400, "bad_message");
  return { emailAddress: normEmail(parsed.emailAddress), historyId };
}

/** Most messages looked at per notification (newest first). */
const MAX_LOOK = 20;

export interface ProcessResult {
  alerted: number;
  checked: number;
  unread: number | null;
  resynced?: boolean;
}

export async function processNotification(env: Env, n: GmailNotification, now = Date.now()): Promise<ProcessResult> {
  const acct = await getAccount(env, n.emailAddress);
  if (!acct || acct.status !== "ok" || acct.provider !== "google") return { alerted: 0, checked: 0, unread: null };
  const token = await tokenFor(env, acct, now);
  if (!token) return { alerted: 0, checked: 0, unread: null };

  if (!acct.history_id) {
    await advanceHistory(env, acct.email, n.historyId);
    return { alerted: 0, checked: 0, unread: null };
  }

  let history;
  try {
    history = await historySince(token, acct.history_id);
  } catch (e) {
    if (e instanceof GoogleError && e.status === 404) {
      // Our start point is too old. Start over from now; nothing to alert for the gap.
      await env.DB.prepare("UPDATE accounts SET history_id = ? WHERE email = ?").bind(n.historyId, acct.email).run();
      const unread = await primaryUnread(token);
      await setUnread(env, acct.email, unread);
      await refreshBadges(env, acct.email, now);
      return { alerted: 0, checked: 0, unread, resynced: true };
    }
    throw e;
  }

  let candidates = candidatesFromHistory(history.history).slice(-MAX_LOOK);
  candidates = await unseen(env, acct.email, candidates.map((c) => ({ ...c, key: c.id })));

  const fresh: NewMail[] = [];
  for (const c of candidates) {
    const m = await messageMeta(token, c.id);
    if (m && isPrimaryUnreadInbox(m.labelIds)) fresh.push({ key: m.id, sender: senderName(m.from), subject: m.subject, threadId: m.threadId, messageId: m.id });
  }
  const claimed = await claim(env, acct.email, fresh, now);

  await advanceHistory(env, acct.email, history.historyId ?? n.historyId);
  const unread = await primaryUnread(token);
  await setUnread(env, acct.email, unread);

  await deliver(env, acct.email, "google", claimed, now);
  return { alerted: claimed.length, checked: candidates.length, unread };
}

