import type { Env } from "./env";
import { ACCOUNT_COLUMNS, markReconnect, openSecret, sealSecret, setUnread, type AccountRow } from "./accounts";
import { b64url, randomBytes, sha256Hex, timingSafeEqual } from "./crypto";
import { HttpError, readJson } from "./http";
import {
  createSubscription,
  focusedUnread,
  getMessage,
  isGraphId,
  MicrosoftError,
  msAccessToken,
  MsReconnectNeeded,
  msSender,
  renewSubscription,
  type Subscription,
} from "./microsoft";
import { claim, deliver, unseen, type NewMail } from "./notify";

// Microsoft Graph change notifications: POST /graph (new mail) and POST /graph/lifecycle.

const DAY = 24 * 60 * 60 * 1000;
/** Most messages looked at per account per notification batch. */
const MAX_LOOK = 20;
/** Most subscriptions (database lookups) per POST. /graph is open to anyone, so a body of 1000 made-up
 *  subscription ids must not turn into 1000 lookups. Real batches name one subscription per account. */
export const MAX_SUBSCRIPTIONS_PER_POST = 25;

/** Graph checks both URLs with ?validationToken=... when a subscription is made. Echo it back as plain text. */
function validation(url: URL): Response | null {
  const token = url.searchParams.get("validationToken");
  if (token === null) return null;
  if (token.length > 2048) throw new HttpError(400, "bad_token");
  return new Response(token, { status: 200, headers: { "content-type": "text/plain; charset=utf-8", "cache-control": "no-store" } });
}

interface RawNotification {
  subscriptionId?: unknown;
  clientState?: unknown;
  changeType?: unknown;
  lifecycleEvent?: unknown;
  resourceData?: { id?: unknown } | null;
}

function items(body: unknown): RawNotification[] {
  const v = (body as { value?: unknown })?.value;
  if (!Array.isArray(v) || v.length > 1000) throw new HttpError(400, "bad_body");
  return v.filter((x): x is RawNotification => !!x && typeof x === "object");
}

/** POST /graph. Replies 202 right away; the work runs after the response. */
export async function graphNotify(request: Request, env: Env, ctx: ExecutionContext, url: URL): Promise<Response> {
  const v = validation(url);
  if (v) return v;
  const list = items(await readJson<unknown>(request, 256 * 1024));
  ctx.waitUntil(processGraphNotifications(env, list).catch((e) => console.error("graph", e instanceof Error ? e.message.slice(0, 160) : "")));
  return new Response(null, { status: 202 });
}

/** POST /graph/lifecycle. */
export async function graphLifecycle(request: Request, env: Env, ctx: ExecutionContext, url: URL): Promise<Response> {
  const v = validation(url);
  if (v) return v;
  const list = items(await readJson<unknown>(request, 64 * 1024));
  ctx.waitUntil(processLifecycle(env, list).catch((e) => console.error("graph lifecycle", e instanceof Error ? e.message.slice(0, 160) : "")));
  return new Response(null, { status: 202 });
}

async function accountForSubscription(env: Env, id: unknown): Promise<AccountRow | null> {
  if (typeof id !== "string" || id.length > 100) return null;
  const row = await env.DB.prepare(`SELECT ${ACCOUNT_COLUMNS} FROM accounts WHERE ms_subscription_id = ? AND provider = 'microsoft'`)
    .bind(id)
    .first<AccountRow>();
  return row ? { ...row, provider: "microsoft" } : null;
}

/** Constant-time check of the clientState Graph echoes back against the stored hash. */
export async function clientStateMatches(acct: Pick<AccountRow, "ms_client_state_hash">, given: unknown): Promise<boolean> {
  if (typeof given !== "string" || given.length > 256 || !acct.ms_client_state_hash) return false;
  return timingSafeEqual(await sha256Hex(given), acct.ms_client_state_hash);
}

/** An access token for a Microsoft account (storing a rotated refresh token), or null after marking it for reconnect. */
export async function msTokenFor(env: Env, acct: AccountRow, now = Date.now()): Promise<string | null> {
  try {
    const t = await msAccessToken(env, acct.email, await openSecret(env, acct), now);
    if (t.refreshToken) {
      await env.DB.prepare("UPDATE accounts SET refresh_token = ? WHERE email = ?")
        .bind(await sealSecret(env, "microsoft", acct.email, t.refreshToken), acct.email)
        .run();
    }
    return t.token;
  } catch (e) {
    if (e instanceof MsReconnectNeeded) {
      await markReconnect(env, acct.email, now, "microsoft");
      return null;
    }
    throw e;
  }
}

export interface GraphResult {
  accounts: number;
  alerted: number;
  rejected: number;
}

export async function processGraphNotifications(env: Env, list: RawNotification[], now = Date.now()): Promise<GraphResult> {
  const bySub = new Map<string, RawNotification[]>();
  let skipped = 0;
  for (const n of list) {
    if (typeof n.subscriptionId !== "string") continue;
    if (!bySub.has(n.subscriptionId) && bySub.size >= MAX_SUBSCRIPTIONS_PER_POST) {
      skipped++;
      continue;
    }
    const arr = bySub.get(n.subscriptionId) ?? [];
    arr.push(n);
    bySub.set(n.subscriptionId, arr);
  }
  const out: GraphResult = { accounts: 0, alerted: 0, rejected: skipped };
  for (const [sub, group] of bySub) {
    const acct = await accountForSubscription(env, sub);
    if (!acct) {
      out.rejected += group.length;
      continue;
    }
    const ids: string[] = [];
    let forged = 0;
    for (const n of group) {
      if (!(await clientStateMatches(acct, n.clientState))) {
        forged++;
        continue;
      }
      const id = n.resourceData?.id;
      if (n.changeType === "created" && isGraphId(id) && !ids.includes(id)) ids.push(id);
    }
    if (forged) console.warn("graph clientState mismatch", forged);
    out.rejected += forged;
    if (!ids.length || acct.status !== "ok") continue;
    out.accounts++;
    out.alerted += await processAccount(env, acct, ids, now);
  }
  return out;
}

async function processAccount(env: Env, acct: AccountRow, ids: string[], now: number): Promise<number> {
  const token = await msTokenFor(env, acct, now);
  if (!token) return 0;
  const candidates = await unseen(env, acct.email, ids.slice(-MAX_LOOK).map((id) => ({ key: id })));
  const fresh: NewMail[] = [];
  for (const c of candidates) {
    const m = await getMessage(token, c.key);
    // "Primary only" for Outlook: the Focused inbox, still unread.
    if (!m || m.inferenceClassification !== "focused" || m.isRead !== false) continue;
    fresh.push({
      key: c.key,
      sender: msSender(m),
      subject: m.subject ?? "",
      threadId: typeof m.conversationId === "string" ? m.conversationId : undefined,
      messageId: c.key,
    });
  }
  const claimed = await claim(env, acct.email, fresh, now);
  // A failed count keeps the last badge rather than losing the alert.
  const unread = await focusedUnread(token).catch(() => null);
  if (unread !== null) await setUnread(env, acct.email, unread);
  await deliver(env, acct.email, "microsoft", claimed, now);
  return claimed.length;
}

// MARK: Subscriptions

async function saveSubscription(env: Env, email: string, s: Subscription, clientStateHash: string | null, now: number): Promise<void> {
  const expires = Date.parse(s.expirationDateTime);
  await env.DB.prepare(
    `UPDATE accounts SET ms_subscription_id = ?1, ms_subscription_expires = ?2,
       ms_client_state_hash = COALESCE(?3, ms_client_state_hash), updated_at = ?4 WHERE email = ?5`,
  )
    .bind(s.id, Number.isFinite(expires) ? expires : null, clientStateHash, now, email)
    .run();
}

/** A new subscription with a new random clientState. Returns it and the hash to store. */
export async function newSubscription(env: Env, token: string, now = Date.now()): Promise<{ sub: Subscription; clientStateHash: string }> {
  const clientState = b64url(randomBytes(32));
  const sub = await createSubscription(env, token, clientState, now);
  return { sub, clientStateHash: await sha256Hex(clientState) };
}

/** Renews the subscription, or makes a new one when Graph no longer has it (or `fresh` is set). */
export async function renewOrRecreate(env: Env, acct: AccountRow, token: string, now = Date.now(), fresh = false): Promise<"renewed" | "recreated"> {
  if (!fresh && acct.ms_subscription_id) {
    try {
      await saveSubscription(env, acct.email, await renewSubscription(token, acct.ms_subscription_id, now), null, now);
      return "renewed";
    } catch (e) {
      if (!(e instanceof MicrosoftError && e.status === 404)) throw e;
    }
  }
  const { sub, clientStateHash } = await newSubscription(env, token, now);
  await saveSubscription(env, acct.email, sub, clientStateHash, now);
  return "recreated";
}

/** A Graph refusal that won't fix itself (consent revoked, mailbox gone): ask for Connect alerts again. */
function permanent(e: unknown): boolean {
  return e instanceof MicrosoftError && e.status >= 400 && e.status < 500 && e.status !== 404 && e.status !== 408 && e.status !== 429;
}

async function keepAlive(env: Env, acct: AccountRow, now: number, fresh: boolean): Promise<"renewed" | "recreated" | "reconnect" | "failed"> {
  try {
    const token = await msTokenFor(env, acct, now);
    if (!token) return "reconnect";
    return await renewOrRecreate(env, acct, token, now, fresh);
  } catch (e) {
    if (permanent(e)) {
      console.warn("graph subscription refused", (e as MicrosoftError).status, (e as MicrosoftError).code);
      await markReconnect(env, acct.email, now, "microsoft");
      return "reconnect";
    }
    console.error("graph subscription renew failed", e instanceof Error ? e.message.slice(0, 120) : "");
    return "failed";
  }
}

export async function processLifecycle(env: Env, list: RawNotification[], now = Date.now()): Promise<string[]> {
  const done: string[] = [];
  for (const n of list.slice(0, MAX_SUBSCRIPTIONS_PER_POST)) {
    const acct = await accountForSubscription(env, n.subscriptionId);
    if (!acct || !(await clientStateMatches(acct, n.clientState))) {
      done.push("rejected");
      continue;
    }
    if (acct.status !== "ok") continue;
    switch (n.lifecycleEvent) {
      case "reauthorizationRequired":
        done.push(await keepAlive(env, acct, now, false));
        break;
      case "subscriptionRemoved":
        done.push(await keepAlive(env, acct, now, true));
        break;
      case "missed":
        // Created-only subscription: nothing to resync. New mail from here on still alerts.
        console.log("graph missed notifications");
        done.push("missed");
        break;
      default:
        done.push("ignored");
    }
  }
  return done;
}

/** Cron: renew every Microsoft subscription that ends within 24 hours (or never got one). */
export async function renewMicrosoft(env: Env, now = Date.now()): Promise<{ renewed: number; reconnect: number; failed: number }> {
  const rows = await env.DB.prepare(
    `SELECT ${ACCOUNT_COLUMNS} FROM accounts WHERE provider = 'microsoft' AND status = 'ok'
     AND (ms_subscription_expires IS NULL OR ms_subscription_expires < ?)`,
  )
    .bind(now + DAY)
    .all<AccountRow>();
  const r = { renewed: 0, reconnect: 0, failed: 0 };
  for (const a of rows.results ?? []) {
    const acct = { ...a, provider: "microsoft" as const };
    // Past its end Graph has dropped it already; make a new one instead of a doomed PATCH.
    const res = await keepAlive(env, acct, now, acct.ms_subscription_expires !== null && acct.ms_subscription_expires <= now);
    if (res === "renewed" || res === "recreated") r.renewed++;
    else if (res === "reconnect") r.reconnect++;
    else r.failed++;
  }
  return r;
}
