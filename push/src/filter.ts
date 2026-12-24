// Which new messages get an alert. "Primary only": unread, in the inbox, in the Primary category.
import type { Provider } from "./env";

export interface HistoryMessage {
  id: string;
  threadId: string;
  labelIds?: string[];
}

export interface HistoryRecord {
  id: string;
  messagesAdded?: { message: HistoryMessage }[];
}

export interface Candidate {
  id: string;
  threadId: string;
}

const OTHER_CATEGORIES = new Set(["CATEGORY_SOCIAL", "CATEGORY_PROMOTIONS", "CATEGORY_UPDATES", "CATEGORY_FORUMS"]);
const NEVER = new Set(["SPAM", "TRASH", "DRAFT", "SENT", "CHAT"]);

/** Ids Gmail hands out are hex. Anything else is dropped before it reaches a URL or a database. */
export function isGmailId(s: unknown): s is string {
  return typeof s === "string" && /^[0-9a-f]{6,32}$/i.test(s);
}

/** Messages added by these history records that might be Primary-unread-inbox.
 *  History labels are a snapshot at insert time, so this only drops the clear misses (another category, spam,
 *  sent, not in the inbox). `isPrimaryUnreadInbox` on fresh metadata makes the final call. */
export function candidatesFromHistory(history: HistoryRecord[] | undefined): Candidate[] {
  const out: Candidate[] = [];
  const seen = new Set<string>();
  for (const rec of history ?? []) {
    for (const added of rec.messagesAdded ?? []) {
      const m = added?.message;
      if (!m || !isGmailId(m.id) || !isGmailId(m.threadId) || seen.has(m.id)) continue;
      const labels = m.labelIds ?? [];
      if (labels.length) {
        if (!labels.includes("INBOX")) continue;
        if (labels.some((l) => NEVER.has(l) || OTHER_CATEGORIES.has(l))) continue;
        if (!labels.includes("UNREAD")) continue;
      }
      seen.add(m.id);
      out.push({ id: m.id, threadId: m.threadId });
    }
  }
  return out;
}

/** The final rule, on the message's current labels. */
export function isPrimaryUnreadInbox(labelIds: string[] | undefined): boolean {
  const l = new Set(labelIds ?? []);
  if (!l.has("INBOX") || !l.has("UNREAD") || !l.has("CATEGORY_PERSONAL")) return false;
  for (const n of NEVER) if (l.has(n)) return false;
  return true;
}

/** "Jane Doe <jane@x.com>" -> "Jane Doe"; "\"Doe, Jane\" <j@x>" -> "Doe, Jane"; "<j@x>" or "j@x" -> "j@x". */
export function senderName(from: string | undefined): string {
  const raw = (from ?? "").trim();
  if (!raw) return "New mail";
  const m = /^(.*?)\s*<([^>]+)>\s*$/.exec(raw);
  if (m) {
    const name = m[1]!.trim().replace(/^"(.*)"$/, "$1").replace(/\\"/g, '"').trim();
    return clip(name || m[2]!.trim(), 80);
  }
  return clip(raw.replace(/^"(.*)"$/, "$1"), 80);
}

export function clip(s: string, max: number): string {
  const clean = s.replace(/[\u0000-\u001f\u007f]+/g, " ").replace(/\s+/g, " ").trim();
  if (clean.length <= max) return clean;
  return clean.slice(0, max - 1).trimEnd() + "…";
}

export interface AlertInput {
  email: string;
  label: string;
  sender: string;
  subject: string;
  /** Gmail thread id, or the Outlook conversation id. */
  threadId?: string;
  /** Gmail message id, or the Graph message id (the app opens it in Outlook on the web). */
  messageId?: string;
  badge: number;
  provider: Provider;
}

/** title = sender, subtitle = account label, body = subject, grouped per account. */
export function alertPayload(a: AlertInput): Record<string, unknown> {
  const out: Record<string, unknown> = {
    aps: {
      alert: {
        title: clip(a.sender, 80),
        subtitle: clip(a.label || a.email, 60),
        body: clip(a.subject || "(no subject)", 180),
      },
      badge: a.badge,
      sound: "default",
      "thread-id": a.email,
      "mutable-content": 1,
    },
    account: a.email,
    provider: a.provider,
  };
  if (a.threadId) out.threadId = a.threadId;
  if (a.messageId) out.messageId = a.messageId;
  return out;
}

/** What each provider's "important mail only" view is called, for the burst summary. */
export const IMPORTANT_VIEW: Record<Provider, string> = { google: "Primary", microsoft: "Focused", icloud: "Inbox" };

/** Several at once: one summary instead of a burst. */
export function summaryPayload(email: string, label: string, count: number, badge: number, provider: Provider = "google"): Record<string, unknown> {
  return {
    aps: {
      alert: { title: clip(label || email, 60), body: `${count} new emails in ${IMPORTANT_VIEW[provider]}` },
      badge,
      sound: "default",
      "thread-id": email,
    },
    account: email,
    provider,
  };
}

export function badgePayload(badge: number): Record<string, unknown> {
  return { aps: { badge } };
}
