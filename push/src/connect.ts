import type { Env } from "./env";
import { APP_CALLBACK, GMAIL_SCOPE } from "./env";
import { b64url, deriveKeys, pkceChallenge, pkceVerifier, randomBytes, signBlob, verifyBlob } from "./crypto";
import { HttpError, isEmail, normEmail, redirect } from "./http";
import { authUrl, exchangeCode, GoogleError, primaryUnread, profile, rememberAccessToken, watch } from "./gmail";
import { getAccount, saveConnectedAccount, sealSecret } from "./accounts";
import { refreshBadges } from "./notify";
import {
  deleteSubscription,
  focusedUnread,
  hasMailScope,
  isConsentError,
  me,
  MicrosoftError,
  msAuthUrl,
  msExchangeCode,
  rememberMsAccessToken,
} from "./microsoft";
import { newSubscription } from "./graph";

type OAuthProvider = "google" | "microsoft";

interface Ticket {
  e: string;
  d: string;
  x: number;
  /** Provider; missing = google (tickets and states made before Outlook support). */
  p?: OAuthProvider;
}
interface State extends Ticket {
  n: string;
}

/** Step 1 (authenticated): the app asks for a short-lived link it can open in ASWebAuthenticationSession,
 *  because that browser can't carry the device secret. */
export async function connectLink(
  env: Env,
  deviceId: string,
  body: { email?: unknown; label?: unknown; provider?: unknown },
  now = Date.now(),
): Promise<{ url: string }> {
  if (!isEmail(body.email)) throw new HttpError(400, "bad_email");
  if (body.provider !== undefined && body.provider !== null && body.provider !== "google" && body.provider !== "microsoft") {
    throw new HttpError(400, "bad_provider");
  }
  const provider: OAuthProvider = body.provider === "microsoft" ? "microsoft" : "google";
  const email = normEmail(body.email);
  const label = typeof body.label === "string" ? body.label.slice(0, 60) : "";
  await env.DB.prepare(
    `INSERT INTO device_accounts (device_id, email, label, alerts, position, provider) VALUES (?, ?, ?, 1, 99, ?)
     ON CONFLICT(device_id, email) DO UPDATE SET provider = excluded.provider`,
  )
    .bind(deviceId, email, label, provider)
    .run();
  const ticket: Ticket = { e: email, d: deviceId, x: now + 10 * 60 * 1000 };
  if (provider === "microsoft") ticket.p = provider;
  const q = new URLSearchParams({ email, device: deviceId, ticket: await signBlob(await deriveKeys(env.TOKEN_KEY), "ticket", ticket) });
  if (provider === "microsoft") q.set("provider", provider);
  return { url: `${env.PUBLIC_URL}/connect?${q}` };
}

/** Step 2: GET /connect?email=&device=&ticket=[&provider=microsoft] sends the browser to Google's or Microsoft's
 *  consent page. The provider is inside the signed ticket too, so the query can't switch it. */
export async function connectStart(env: Env, url: URL, now = Date.now()): Promise<Response> {
  const email = normEmail(url.searchParams.get("email") ?? "");
  const device = url.searchParams.get("device") ?? "";
  const provider: OAuthProvider = url.searchParams.get("provider") === "microsoft" ? "microsoft" : "google";
  const keys = await deriveKeys(env.TOKEN_KEY);
  const t = await verifyBlob<Ticket>(keys, "ticket", url.searchParams.get("ticket") ?? "", now);
  if (!t || t.e !== email || t.d !== device || (t.p ?? "google") !== provider) throw new HttpError(403, "link_expired");
  const nonce = b64url(randomBytes(16));
  const st: State = { e: email, d: device, n: nonce, x: now + 15 * 60 * 1000 };
  if (provider === "microsoft") st.p = provider;
  const state = await signBlob(keys, "state", st);
  const challenge = await pkceChallenge(await pkceVerifier(keys, nonce));
  return redirect(provider === "microsoft" ? msAuthUrl(env, { email, state, challenge }) : authUrl(env, { email, state, challenge }));
}

function back(email: string, error?: string): Response {
  const q = new URLSearchParams({ email });
  if (error) q.set("error", error);
  else q.set("ok", "1");
  return redirect(`${APP_CALLBACK}?${q}`);
}

/** Step 3: Google sends the browser back here. Store the refresh token, start watching, return to the app. */
export async function oauthCallback(env: Env, url: URL, ctx: ExecutionContext, now = Date.now()): Promise<Response> {
  const keys = await deriveKeys(env.TOKEN_KEY);
  const state = await verifyBlob<State>(keys, "state", url.searchParams.get("state") ?? "", now);
  if (!state || (state.p ?? "google") !== "google") throw new HttpError(403, "state");
  if (url.searchParams.get("error")) return back(state.e, "denied");
  const code = url.searchParams.get("code");
  if (!code || code.length > 2048) return back(state.e, "no_code");

  const device = await env.DB.prepare("SELECT id FROM devices WHERE id = ?").bind(state.d).first();
  if (!device) return back(state.e, "unknown_device");

  try {
    const tokens = await exchangeCode(env, code, await pkceVerifier(keys, state.n));
    if (!tokens.refresh_token) return back(state.e, "no_refresh_token");
    if (!(tokens.scope ?? "").split(" ").includes(GMAIL_SCOPE)) return back(state.e, "scope");

    const me = await profile(tokens.access_token);
    if (normEmail(me.emailAddress) !== state.e) return back(state.e, "wrong_account");

    const w = await watch(tokens.access_token, env.GOOGLE_PUBSUB_TOPIC);
    const unread = await primaryUnread(tokens.access_token);
    rememberAccessToken(state.e, tokens.access_token, tokens.expires_in, now);
    await saveConnectedAccount(env, state.e, tokens.refresh_token, w.historyId, Number(w.expiration), unread, now);
  } catch (e) {
    // Google said no (bad code, topic permission missing...). Say so in the app, not as a JSON page in the sheet.
    if (e instanceof GoogleError) {
      console.warn("connect failed", e.status, e.code);
      return back(state.e, "failed");
    }
    throw e;
  }
  await env.DB.prepare(
    `INSERT INTO device_accounts (device_id, email, label, alerts, position, provider) VALUES (?, ?, '', 1, 99, 'google')
     ON CONFLICT(device_id, email) DO UPDATE SET provider = 'google'`,
  )
    .bind(state.d, state.e)
    .run();
  ctx.waitUntil(refreshBadges(env, state.e, now).catch(() => {}));
  return back(state.e);
}

/** Microsoft sends the browser back here. Same steps and the same error codes as Google's callback:
 *  store the refresh token, subscribe to new inbox mail, return to the app. */
export async function msOauthCallback(env: Env, url: URL, ctx: ExecutionContext, now = Date.now()): Promise<Response> {
  const keys = await deriveKeys(env.TOKEN_KEY);
  const state = await verifyBlob<State>(keys, "state", url.searchParams.get("state") ?? "", now);
  if (!state || state.p !== "microsoft") throw new HttpError(403, "state");
  // access_denied (said no), consent_required, or a tenant that needs admin consent (AADSTS65001 / 90094).
  if (url.searchParams.get("error")) return back(state.e, "denied");
  const code = url.searchParams.get("code");
  if (!code || code.length > 4096) return back(state.e, "no_code");

  const device = await env.DB.prepare("SELECT id FROM devices WHERE id = ?").bind(state.d).first();
  if (!device) return back(state.e, "unknown_device");

  const previous = await getAccount(env, state.e);
  let token: string;
  try {
    const tokens = await msExchangeCode(env, code, await pkceVerifier(keys, state.n));
    if (!tokens.refresh_token) return back(state.e, "no_refresh_token");
    if (!hasMailScope(tokens.scope)) return back(state.e, "scope");
    token = tokens.access_token;

    const who = await me(token);
    const matches = [who.mail, who.userPrincipalName].some((x) => typeof x === "string" && normEmail(x) === state.e);
    if (!matches) return back(state.e, "wrong_account");

    const { sub, clientStateHash } = await newSubscription(env, token, now);
    // The badge count is a nicety; a mailbox that refuses the query still gets alerts.
    const unread = await focusedUnread(token).catch(() => 0);
    rememberMsAccessToken(state.e, token, tokens.expires_in, now);
    const sealed = await sealSecret(env, "microsoft", state.e, tokens.refresh_token);
    const expires = Date.parse(sub.expirationDateTime);
    await env.DB.prepare(
      `INSERT INTO accounts (email, provider, refresh_token, unread, status, updated_at, ms_subscription_id, ms_subscription_expires, ms_client_state_hash)
       VALUES (?1, 'microsoft', ?2, ?3, 'ok', ?4, ?5, ?6, ?7)
       ON CONFLICT(email) DO UPDATE SET provider = 'microsoft', refresh_token = ?2, unread = ?3, status = 'ok', updated_at = ?4,
         ms_subscription_id = ?5, ms_subscription_expires = ?6, ms_client_state_hash = ?7,
         history_id = NULL, watch_expires = NULL, imap_uidnext = NULL, imap_uidvalidity = NULL, failures = 0, imap_user = NULL`,
    )
      .bind(state.e, sealed, unread, now, sub.id, Number.isFinite(expires) ? expires : null, clientStateHash)
      .run();
  } catch (e) {
    if (e instanceof MicrosoftError) {
      console.warn("microsoft connect failed", e.status, e.code, e.aadsts);
      return back(state.e, isConsentError(e.code, e.aadsts) ? "denied" : "failed");
    }
    throw e;
  }
  await env.DB.prepare(
    `INSERT INTO device_accounts (device_id, email, label, alerts, position, provider) VALUES (?, ?, '', 1, 99, 'microsoft')
     ON CONFLICT(device_id, email) DO UPDATE SET provider = 'microsoft'`,
  )
    .bind(state.d, state.e)
    .run();
  // A reconnect leaves the old subscription behind; Graph would keep posting to it until it lapses.
  const old = previous?.provider === "microsoft" ? previous.ms_subscription_id : null;
  if (old) ctx.waitUntil(deleteSubscription(token, old).catch(() => {}));
  ctx.waitUntil(refreshBadges(env, state.e, now).catch(() => {}));
  return back(state.e);
}
