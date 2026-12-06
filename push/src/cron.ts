import { asProvider, type Env, type Provider } from "./env";
import { ACCOUNT_COLUMNS, openSecret, tokenFor, type AccountRow } from "./accounts";
import { accessToken, forgetAccessToken, stop, watch } from "./gmail";
import { deleteSubscription, forgetMsAccessToken, msAccessToken } from "./microsoft";
import { renewMicrosoft } from "./graph";
import { pollIcloud } from "./icloud";

/** wrangler.toml [triggers] crons. Each expression fires its own scheduled event. */
export const CRON_ICLOUD = "* * * * *";
export const CRON_MICROSOFT = "23 */6 * * *";
export const CRON_DAILY = "17 7 * * *";

/** Picks the job for a cron expression. Anything unknown runs the daily job. */
export async function runScheduled(env: Env, cron: string, now = Date.now()): Promise<unknown> {
  if (cron === CRON_ICLOUD) return { icloud: await pollIcloud(env, now) };
  if (cron === CRON_MICROSOFT) return { microsoft: await renewMicrosoft(env, now) };
  return { ...(await daily(env, now)), microsoft: await renewMicrosoft(env, now) };
}

const DAY = 24 * 60 * 60 * 1000;

/** Daily: renew every Gmail watch (Google drops them after 7 days), stop and forget accounts no device wants,
 *  delete devices APNs rejected a month ago, prune old rows. */
export async function daily(env: Env, now = Date.now()): Promise<{ renewed: number; dropped: number; failed: number }> {
  let renewed = 0;
  let dropped = 0;
  let failed = 0;

  dropped = await dropOrphans(env);

  const live = await env.DB.prepare(`SELECT ${ACCOUNT_COLUMNS} FROM accounts WHERE status = 'ok' AND provider = 'google'`).all<AccountRow>();
  for (const row of live.results ?? []) {
    const a = { ...row, provider: "google" as const };
    try {
      const token = await tokenFor(env, a, now);
      if (!token) continue;
      const w = await watch(token, env.GOOGLE_PUBSUB_TOPIC);
      await env.DB.prepare("UPDATE accounts SET watch_expires = ?, history_id = COALESCE(history_id, ?), updated_at = ? WHERE email = ?")
        .bind(Number(w.expiration), w.historyId, now, a.email)
        .run();
      renewed++;
    } catch (e) {
      failed++;
      console.error("watch renew failed", e instanceof Error ? e.message.slice(0, 120) : "");
    }
  }

  await env.DB.batch([
    env.DB.prepare("DELETE FROM device_accounts WHERE device_id IN (SELECT id FROM devices WHERE dead_at IS NOT NULL AND dead_at < ?)").bind(now - 30 * DAY),
    env.DB.prepare("DELETE FROM devices WHERE dead_at IS NOT NULL AND dead_at < ?").bind(now - 30 * DAY),
    env.DB.prepare("DELETE FROM seen WHERE at < ?").bind(now - 14 * DAY),
    env.DB.prepare("DELETE FROM pair_codes WHERE expires_at < ?").bind(now),
    env.DB.prepare("DELETE FROM throttle WHERE reset_at < ?").bind(now),
  ]);
  return { renewed, dropped, failed };
}

type Droppable = Pick<AccountRow, "email" | "refresh_token" | "provider" | "ms_subscription_id">;

/** Stops Gmail's watch or deletes the Graph subscription (best effort), then deletes the stored secret and
 *  state for an account. iCloud has nothing to stop. */
export async function dropAccount(env: Env, a: Droppable): Promise<void> {
  try {
    if (a.provider === "google") {
      await stop(await accessToken(env, a.email, await openSecret(env, a)));
    } else if (a.provider === "microsoft" && a.ms_subscription_id) {
      const t = await msAccessToken(env, a.email, await openSecret(env, a));
      await deleteSubscription(t.token, a.ms_subscription_id);
    }
  } catch {
    /* revoked already, or the service is down; a Gmail watch lapses within 7 days, a Graph subscription within 3 */
  }
  forgetAccessToken(a.email);
  forgetMsAccessToken(a.email);
  await env.DB.batch([
    env.DB.prepare("DELETE FROM accounts WHERE email = ?").bind(a.email),
    env.DB.prepare("DELETE FROM seen WHERE email = ?").bind(a.email),
  ]);
}

/** Accounts no device lists any more. Returns how many were dropped. */
export async function dropOrphans(env: Env): Promise<number> {
  const orphans = await env.DB.prepare(
    `SELECT email, refresh_token, provider, ms_subscription_id FROM accounts a WHERE NOT EXISTS (SELECT 1 FROM device_accounts da WHERE da.email = a.email)`,
  ).all<Omit<Droppable, "provider"> & { provider: string }>();
  for (const o of orphans.results ?? []) await dropAccount(env, { ...o, provider: asProvider(o.provider) as Provider });
  return orphans.results?.length ?? 0;
}
