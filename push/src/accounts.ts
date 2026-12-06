import { asProvider, type Env, type Provider } from "./env";
import { decryptToken, deriveKeys, encryptToken } from "./crypto";
import { accessToken, forgetAccessToken, ReconnectNeeded } from "./gmail";
import { forgetMsAccessToken } from "./microsoft";
import { push, targetsFor } from "./notify";

export interface AccountRow {
  email: string;
  provider: Provider;
  refresh_token: string;
  history_id: string | null;
  watch_expires: number | null;
  unread: number;
  status: string;
  ms_subscription_id: string | null;
  ms_subscription_expires: number | null;
  ms_client_state_hash: string | null;
  imap_uidnext: number | null;
  imap_uidvalidity: number | null;
  failures: number;
  imap_user: string | null;
}

export const ACCOUNT_COLUMNS =
  "email, provider, refresh_token, history_id, watch_expires, unread, status, ms_subscription_id, ms_subscription_expires, ms_client_state_hash, imap_uidnext, imap_uidvalidity, failures, imap_user";

export async function getAccount(env: Env, email: string): Promise<AccountRow | null> {
  const row = await env.DB.prepare(`SELECT ${ACCOUNT_COLUMNS} FROM accounts WHERE email = ?`).bind(email).first<AccountRow>();
  return row ? { ...row, provider: asProvider(row.provider) } : null;
}

/** The sealed secret is bound to the account and to what it is, so an iCloud password can't pass as a refresh token. */
export function secretAad(provider: Provider, email: string): string {
  return provider === "icloud" ? `icloud:${email}` : email;
}

export async function sealSecret(env: Env, provider: Provider, email: string, secret: string): Promise<string> {
  return encryptToken(await deriveKeys(env.TOKEN_KEY), secret, secretAad(provider, email));
}

export async function openSecret(env: Env, acct: Pick<AccountRow, "provider" | "email" | "refresh_token">): Promise<string> {
  return decryptToken(await deriveKeys(env.TOKEN_KEY), acct.refresh_token, secretAad(acct.provider, acct.email));
}

export async function saveConnectedAccount(
  env: Env,
  email: string,
  refreshToken: string,
  historyId: string,
  watchExpires: number,
  unread: number,
  now = Date.now(),
): Promise<void> {
  const sealed = await sealSecret(env, "google", email, refreshToken);
  await env.DB.prepare(
    `INSERT INTO accounts (email, provider, refresh_token, history_id, watch_expires, unread, status, updated_at)
     VALUES (?1, 'google', ?2, ?3, ?4, ?5, 'ok', ?6)
     ON CONFLICT(email) DO UPDATE SET provider = 'google', refresh_token = ?2, history_id = ?3, watch_expires = ?4, unread = ?5, status = 'ok',
       updated_at = ?6, ms_subscription_id = NULL, ms_subscription_expires = NULL, ms_client_state_hash = NULL,
       imap_uidnext = NULL, imap_uidvalidity = NULL, failures = 0, imap_user = NULL`,
  )
    .bind(email, sealed, historyId, watchExpires, unread, now)
    .run();
}

/** An access token for the account, or null after marking it for reconnect. */
export async function tokenFor(env: Env, acct: AccountRow, now = Date.now()): Promise<string | null> {
  try {
    const refresh = await openSecret(env, acct);
    return await accessToken(env, acct.email, refresh, now);
  } catch (e) {
    if (e instanceof ReconnectNeeded) {
      await markReconnect(env, acct.email, now);
      return null;
    }
    throw e;
  }
}

const PAUSED: Record<Provider, { title: string; body: string }> = {
  google: { title: "Alerts paused", body: "Open Settings in Mailroom and tap Connect alerts." },
  microsoft: { title: "Alerts paused", body: "Open Settings in Mailroom and tap Connect alerts." },
  icloud: { title: "iCloud alerts paused", body: "Enter a new app-specific password in Mailroom Settings." },
};

/** Access was revoked (password change, removed in account settings, token expired, or iCloud refusing the
 *  app-specific password). Tell the phone once. */
export async function markReconnect(env: Env, email: string, now = Date.now(), provider: Provider = "google"): Promise<void> {
  forgetAccessToken(email);
  forgetMsAccessToken(email);
  const r = await env.DB.prepare("UPDATE accounts SET status = 'reconnect', updated_at = ? WHERE email = ? AND status = 'ok'").bind(now, email).run();
  if (!r.meta.changes) return;
  console.warn("account needs reconnect", provider);
  const text = PAUSED[provider];
  for (const t of await targetsFor(env, email)) {
    await push(
      env,
      t,
      {
        payload: {
          aps: {
            alert: { title: text.title, subtitle: t.label || email, body: text.body },
            sound: "default",
            "thread-id": email,
          },
          account: email,
          provider,
          kind: "reconnect",
        },
        pushType: "alert",
        priority: 10,
      },
      now,
    );
  }
}

/** Moves the stored history id forward only (two notifications can race). */
export async function advanceHistory(env: Env, email: string, historyId: string | undefined): Promise<void> {
  if (!historyId || !/^\d{1,19}$/.test(historyId)) return;
  await env.DB.prepare(
    `UPDATE accounts SET history_id = ?1 WHERE email = ?2 AND (history_id IS NULL OR CAST(history_id AS INTEGER) < CAST(?1 AS INTEGER))`,
  )
    .bind(historyId, email)
    .run();
}

export async function setUnread(env: Env, email: string, unread: number): Promise<void> {
  await env.DB.prepare("UPDATE accounts SET unread = ? WHERE email = ?").bind(unread, email).run();
}
