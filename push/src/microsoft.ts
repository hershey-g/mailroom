import type { Env } from "./env";
import { MS_SCOPES } from "./env";

// Microsoft identity platform (OAuth) and Microsoft Graph (mail metadata and change notifications).

const LOGIN = "https://login.microsoftonline.com/common/oauth2/v2.0";
export const GRAPH = "https://graph.microsoft.com/v1.0";

/** Graph's ceiling for message subscriptions is 4230 minutes; stay a little under it. */
export const SUBSCRIPTION_MINUTES = 4200;
export const INBOX_RESOURCE = "me/mailFolders('inbox')/messages";

export class MicrosoftError extends Error {
  constructor(
    public status: number,
    public code: string,
    /** The AADSTS code from error_description, if any (e.g. "AADSTS65001"). */
    public aadsts = "",
  ) {
    super(`microsoft ${status} ${code} ${aadsts}`.trim());
  }
}

/** The refresh token was revoked, expired, or needs the person again. The account needs Connect alerts again. */
export class MsReconnectNeeded extends Error {}

function aadstsOf(description: unknown): string {
  return typeof description === "string" ? (/AADSTS\d+/.exec(description)?.[0] ?? "") : "";
}

async function msJson<T>(res: Response): Promise<T> {
  if (res.ok) return (await res.json()) as T;
  let code = "";
  let aadsts = "";
  try {
    const body = (await res.json()) as { error?: string | { code?: string }; error_description?: string };
    code = typeof body.error === "string" ? body.error : String(body.error?.code ?? "");
    aadsts = aadstsOf(body.error_description);
  } catch {
    /* ignore */
  }
  throw new MicrosoftError(res.status, code, aadsts);
}

/** Work and school accounts whose tenant hasn't allowed the app (admin consent), or consent turned down. */
const CONSENT_AADSTS = new Set(["AADSTS65001", "AADSTS65004", "AADSTS90094", "AADSTS90095", "AADSTS90008", "AADSTS500113"]);

export function isConsentError(code: string, aadsts: string): boolean {
  return code === "consent_required" || code === "access_denied" || CONSENT_AADSTS.has(aadsts);
}

// MARK: OAuth

export function msRedirectUri(env: Env): string {
  return `${env.PUBLIC_URL}/oauth/microsoft/callback`;
}

export function msAuthUrl(env: Env, opts: { email: string; state: string; challenge: string }): string {
  const p = new URLSearchParams({
    client_id: env.MS_CLIENT_ID,
    response_type: "code",
    redirect_uri: msRedirectUri(env),
    response_mode: "query",
    scope: MS_SCOPES,
    prompt: "select_account",
    login_hint: opts.email,
    state: opts.state,
    code_challenge: opts.challenge,
    code_challenge_method: "S256",
  });
  return `${LOGIN}/authorize?${p}`;
}

export interface MsTokenResponse {
  access_token: string;
  expires_in: number;
  refresh_token?: string;
  scope?: string;
}

export async function msExchangeCode(env: Env, code: string, verifier: string): Promise<MsTokenResponse> {
  const res = await fetch(`${LOGIN}/token`, {
    method: "POST",
    headers: { "content-type": "application/x-www-form-urlencoded" },
    body: new URLSearchParams({
      client_id: env.MS_CLIENT_ID,
      client_secret: env.MS_CLIENT_SECRET,
      code,
      redirect_uri: msRedirectUri(env),
      grant_type: "authorization_code",
      code_verifier: verifier,
      scope: MS_SCOPES,
    }),
  });
  return msJson<MsTokenResponse>(res);
}

/** Granted scopes come back as full URIs ("https://graph.microsoft.com/Mail.ReadBasic") or short names. */
export function hasMailScope(scope: string | undefined): boolean {
  return (scope ?? "")
    .split(/\s+/)
    .map((s) => s.replace(/^https:\/\/graph\.microsoft\.com\//i, "").toLowerCase())
    .some((s) => s === "mail.readbasic" || s === "mail.read" || s === "mail.readwrite");
}

const accessCache = new Map<string, { token: string; until: number }>();

export function forgetMsAccessToken(email: string): void {
  accessCache.delete(email);
}

export function rememberMsAccessToken(email: string, token: string, expiresIn: number, now = Date.now()): void {
  accessCache.set(email, { token, until: now + Math.max(0, expiresIn - 120) * 1000 });
}

/** A cached or fresh access token. Microsoft rotates refresh tokens: `refreshToken` is set when a new one came back
 *  and the caller must store it. */
export async function msAccessToken(env: Env, email: string, refreshToken: string, now = Date.now()): Promise<{ token: string; refreshToken?: string }> {
  const hit = accessCache.get(email);
  if (hit && hit.until > now) return { token: hit.token };
  const res = await fetch(`${LOGIN}/token`, {
    method: "POST",
    headers: { "content-type": "application/x-www-form-urlencoded" },
    body: new URLSearchParams({
      client_id: env.MS_CLIENT_ID,
      client_secret: env.MS_CLIENT_SECRET,
      refresh_token: refreshToken,
      grant_type: "refresh_token",
      scope: MS_SCOPES,
    }),
  });
  if (res.status === 400 || res.status === 401) {
    let code = "";
    let aadsts = "";
    try {
      const body = (await res.json()) as { error?: string; error_description?: string };
      code = String(body.error ?? "");
      aadsts = aadstsOf(body.error_description);
    } catch {
      /* ignore */
    }
    if (code === "invalid_grant" || code === "interaction_required" || code === "consent_required" || code === "unauthorized_client") {
      throw new MsReconnectNeeded(code);
    }
    throw new MicrosoftError(res.status, code, aadsts);
  }
  const t = await msJson<MsTokenResponse>(res);
  rememberMsAccessToken(email, t.access_token, t.expires_in, now);
  return { token: t.access_token, refreshToken: t.refresh_token && t.refresh_token !== refreshToken ? t.refresh_token : undefined };
}

// MARK: Graph

function auth(token: string, extra: Record<string, string> = {}): HeadersInit {
  return { authorization: `Bearer ${token}`, ...extra };
}

export async function me(token: string): Promise<{ mail: string | null; userPrincipalName: string | null }> {
  return msJson(await fetch(`${GRAPH}/me?$select=mail,userPrincipalName`, { headers: auth(token) }));
}

export interface Subscription {
  id: string;
  expirationDateTime: string;
}

function expiry(now: number): string {
  return new Date(now + SUBSCRIPTION_MINUTES * 60 * 1000).toISOString();
}

export async function createSubscription(env: Env, token: string, clientState: string, now = Date.now()): Promise<Subscription> {
  const res = await fetch(`${GRAPH}/subscriptions`, {
    method: "POST",
    headers: auth(token, { "content-type": "application/json" }),
    body: JSON.stringify({
      changeType: "created",
      notificationUrl: `${env.PUBLIC_URL}/graph`,
      lifecycleNotificationUrl: `${env.PUBLIC_URL}/graph/lifecycle`,
      resource: INBOX_RESOURCE,
      expirationDateTime: expiry(now),
      clientState,
    }),
  });
  return msJson<Subscription>(res);
}

/** Pushes the expiry out again. Also what Graph wants after a reauthorizationRequired lifecycle event. */
export async function renewSubscription(token: string, id: string, now = Date.now()): Promise<Subscription> {
  const res = await fetch(`${GRAPH}/subscriptions/${encodeURIComponent(id)}`, {
    method: "PATCH",
    headers: auth(token, { "content-type": "application/json" }),
    body: JSON.stringify({ expirationDateTime: expiry(now) }),
  });
  return msJson<Subscription>(res);
}

export async function deleteSubscription(token: string, id: string): Promise<void> {
  const res = await fetch(`${GRAPH}/subscriptions/${encodeURIComponent(id)}`, { method: "DELETE", headers: auth(token) });
  if (!res.ok && res.status !== 404) await msJson(res);
}

export interface MsMessage {
  id: string;
  conversationId?: string;
  subject?: string | null;
  from?: { emailAddress?: { name?: string; address?: string } } | null;
  inferenceClassification?: string;
  isRead?: boolean;
  receivedDateTime?: string;
}

/** Graph ids are base64 with a few extra characters. Anything else never reaches a URL or the database. */
export function isGraphId(s: unknown): s is string {
  return typeof s === "string" && /^[A-Za-z0-9+/=_-]{8,512}$/.test(s);
}

/** Sender, subject and flags only (Mail.ReadBasic never returns a body). Null when the message is gone. */
export async function getMessage(token: string, id: string): Promise<MsMessage | null> {
  const select = "id,conversationId,from,subject,inferenceClassification,isRead,receivedDateTime";
  const res = await fetch(`${GRAPH}/me/messages/${encodeURIComponent(id)}?$select=${select}`, { headers: auth(token) });
  if (res.status === 404) return null;
  return msJson<MsMessage>(res);
}

const FOCUSED_UNREAD = "isRead eq false and inferenceClassification eq 'focused'";

/** OData query string with %20 for spaces (URLSearchParams would write "+"). */
function odata(params: Record<string, string>): string {
  return Object.entries(params)
    .map(([k, v]) => `${k}=${encodeURIComponent(v)}`)
    .join("&");
}

/** Unread messages in the Focused inbox, capped at 999. */
export async function focusedUnread(token: string): Promise<number> {
  const res = await fetch(`${GRAPH}/me/mailFolders/inbox/messages/$count?${odata({ $filter: FOCUSED_UNREAD })}`, {
    headers: auth(token, { ConsistencyLevel: "eventual", accept: "text/plain" }),
  });
  if (res.ok) {
    const n = Number.parseInt((await res.text()).replace(/^﻿/, "").trim(), 10);
    if (Number.isFinite(n) && n >= 0) return Math.min(n, 999);
  } else if (res.status !== 400) {
    await msJson(res);
  }
  // Some mailboxes refuse the /$count segment with a filter; the collection with $count=true works everywhere.
  const p = odata({ $filter: FOCUSED_UNREAD, $count: "true", $top: "1", $select: "id" });
  const page = await msJson<{ "@odata.count"?: number }>(
    await fetch(`${GRAPH}/me/mailFolders/inbox/messages?${p}`, { headers: auth(token, { ConsistencyLevel: "eventual" }) }),
  );
  return Math.min(Math.max(0, Number(page["@odata.count"] ?? 0)), 999);
}

/** "Jane Doe" from Graph's from.emailAddress, or the address. */
export function msSender(m: MsMessage): string {
  const e = m.from?.emailAddress;
  return (e?.name || e?.address || "").trim() || "New mail";
}
