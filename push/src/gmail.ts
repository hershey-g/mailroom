import type { Env } from "./env";
import { GMAIL_SCOPE } from "./env";
import type { HistoryRecord } from "./filter";

const API = "https://gmail.googleapis.com/gmail/v1/users/me";

export class GoogleError extends Error {
  constructor(
    public status: number,
    public code: string,
  ) {
    super(`google ${status} ${code}`);
  }
}

/** The refresh token was revoked or expired. The account needs Connect alerts again. */
export class ReconnectNeeded extends Error {}

async function googleJson<T>(res: Response): Promise<T> {
  if (res.ok) return (await res.json()) as T;
  let code = "";
  try {
    const body = (await res.json()) as { error?: string | { status?: string } };
    code = typeof body.error === "string" ? body.error : String(body.error?.status ?? "");
  } catch {
    /* ignore */
  }
  throw new GoogleError(res.status, code);
}

// MARK: OAuth

export function authUrl(env: Env, opts: { email: string; state: string; challenge: string }): string {
  const p = new URLSearchParams({
    client_id: env.GOOGLE_CLIENT_ID,
    redirect_uri: `${env.PUBLIC_URL}/oauth/callback`,
    response_type: "code",
    scope: GMAIL_SCOPE,
    access_type: "offline",
    prompt: "consent",
    include_granted_scopes: "false",
    login_hint: opts.email,
    state: opts.state,
    code_challenge: opts.challenge,
    code_challenge_method: "S256",
  });
  return "https://accounts.google.com/o/oauth2/v2/auth?" + p.toString();
}

export interface TokenResponse {
  access_token: string;
  expires_in: number;
  refresh_token?: string;
  scope?: string;
}

export async function exchangeCode(env: Env, code: string, verifier: string): Promise<TokenResponse> {
  const res = await fetch("https://oauth2.googleapis.com/token", {
    method: "POST",
    headers: { "content-type": "application/x-www-form-urlencoded" },
    body: new URLSearchParams({
      code,
      client_id: env.GOOGLE_CLIENT_ID,
      client_secret: env.GOOGLE_CLIENT_SECRET,
      redirect_uri: `${env.PUBLIC_URL}/oauth/callback`,
      grant_type: "authorization_code",
      code_verifier: verifier,
    }),
  });
  return googleJson<TokenResponse>(res);
}

const accessCache = new Map<string, { token: string; until: number }>();

export function forgetAccessToken(email: string): void {
  accessCache.delete(email);
}

export function rememberAccessToken(email: string, token: string, expiresIn: number, now = Date.now()): void {
  accessCache.set(email, { token, until: now + Math.max(0, expiresIn - 120) * 1000 });
}

export async function accessToken(env: Env, email: string, refreshToken: string, now = Date.now()): Promise<string> {
  const hit = accessCache.get(email);
  if (hit && hit.until > now) return hit.token;
  const res = await fetch("https://oauth2.googleapis.com/token", {
    method: "POST",
    headers: { "content-type": "application/x-www-form-urlencoded" },
    body: new URLSearchParams({
      client_id: env.GOOGLE_CLIENT_ID,
      client_secret: env.GOOGLE_CLIENT_SECRET,
      refresh_token: refreshToken,
      grant_type: "refresh_token",
    }),
  });
  if (res.status === 400 || res.status === 401) {
    let code = "";
    try {
      code = String(((await res.json()) as { error?: string }).error ?? "");
    } catch {
      /* ignore */
    }
    if (code === "invalid_grant" || code === "unauthorized_client") throw new ReconnectNeeded(code);
    throw new GoogleError(res.status, code);
  }
  const t = await googleJson<TokenResponse>(res);
  rememberAccessToken(email, t.access_token, t.expires_in, now);
  return t.access_token;
}

// MARK: Gmail API

function auth(token: string): HeadersInit {
  return { authorization: `Bearer ${token}` };
}

export async function profile(token: string): Promise<{ emailAddress: string; historyId: string }> {
  return googleJson(await fetch(`${API}/profile`, { headers: auth(token) }));
}

export async function watch(token: string, topic: string): Promise<{ historyId: string; expiration: string }> {
  const res = await fetch(`${API}/watch`, {
    method: "POST",
    headers: { ...auth(token), "content-type": "application/json" },
    body: JSON.stringify({ topicName: topic, labelIds: ["INBOX"], labelFilterBehavior: "INCLUDE" }),
  });
  return googleJson(res);
}

export async function stop(token: string): Promise<void> {
  const res = await fetch(`${API}/stop`, { method: "POST", headers: auth(token) });
  if (!res.ok && res.status !== 404) await googleJson(res);
}

export interface HistoryPage {
  history?: HistoryRecord[];
  historyId?: string;
  nextPageToken?: string;
}

/** messageAdded records in the inbox since `start`. A 404 means `start` is too old (caller resyncs). */
export async function historySince(token: string, start: string, maxPages = 5): Promise<{ history: HistoryRecord[]; historyId?: string }> {
  const all: HistoryRecord[] = [];
  let pageToken: string | undefined;
  let latest: string | undefined;
  for (let i = 0; i < maxPages; i++) {
    const p = new URLSearchParams({ startHistoryId: start, historyTypes: "messageAdded", labelId: "INBOX", maxResults: "100" });
    if (pageToken) p.set("pageToken", pageToken);
    const page = await googleJson<HistoryPage>(await fetch(`${API}/history?${p}`, { headers: auth(token) }));
    all.push(...(page.history ?? []));
    latest = page.historyId ?? latest;
    pageToken = page.nextPageToken;
    if (!pageToken) break;
  }
  return { history: all, historyId: latest };
}

export interface MessageMeta {
  id: string;
  threadId: string;
  labelIds?: string[];
  from: string;
  subject: string;
}

export async function messageMeta(token: string, id: string): Promise<MessageMeta | null> {
  const p = new URLSearchParams({ format: "metadata", fields: "id,threadId,labelIds,payload/headers" });
  p.append("metadataHeaders", "From");
  p.append("metadataHeaders", "Subject");
  const res = await fetch(`${API}/messages/${encodeURIComponent(id)}?${p}`, { headers: auth(token) });
  if (res.status === 404) return null; // deleted before we got to it
  const m = await googleJson<{ id: string; threadId: string; labelIds?: string[]; payload?: { headers?: { name: string; value: string }[] } }>(res);
  const h = (n: string) => m.payload?.headers?.find((x) => x.name.toLowerCase() === n)?.value ?? "";
  return { id: m.id, threadId: m.threadId, labelIds: m.labelIds, from: h("from"), subject: h("subject") };
}

/** Unread conversations in Primary that are in the inbox (what Gmail shows on the Primary tab), capped at 999. */
export async function primaryUnread(token: string): Promise<number> {
  let count = 0;
  let pageToken: string | undefined;
  for (let i = 0; i < 2; i++) {
    const p = new URLSearchParams({ maxResults: "500", fields: "threads/id,nextPageToken" });
    for (const l of ["INBOX", "CATEGORY_PERSONAL", "UNREAD"]) p.append("labelIds", l);
    if (pageToken) p.set("pageToken", pageToken);
    const page = await googleJson<{ threads?: { id: string }[]; nextPageToken?: string }>(
      await fetch(`${API}/threads?${p}`, { headers: auth(token) }),
    );
    count += page.threads?.length ?? 0;
    pageToken = page.nextPageToken;
    if (!pageToken) break;
  }
  return Math.min(count, 999);
}
