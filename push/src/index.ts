import type { Env } from "./env";
import { HttpError, errorResponse, json, normEmail, readJson } from "./http";
import { refreshBadges } from "./notify";
import { authenticate, pair, register, removeDevice, type RegisterBody } from "./devices";
import { connectLink, connectStart, msOauthCallback, oauthCallback } from "./connect";
import { verifyPubsubJwt, googleKey, OidcError } from "./oidc";
import { decodePushBody, processNotification } from "./pubsub";
import { GoogleError } from "./gmail";
import { dropOrphans, runScheduled } from "./cron";
import { graphLifecycle, graphNotify } from "./graph";
import { icloudConnect } from "./icloud";

const SECURITY_HEADERS: Record<string, string> = {
  "x-content-type-options": "nosniff",
  "referrer-policy": "no-referrer",
  "x-frame-options": "DENY",
};

function withHeaders(res: Response): Response {
  const r = new Response(res.body, res);
  for (const [k, v] of Object.entries(SECURITY_HEADERS)) r.headers.set(k, v);
  return r;
}

async function route(request: Request, env: Env, ctx: ExecutionContext): Promise<Response> {
  const url = new URL(request.url);
  const { pathname } = url;
  const method = request.method;

  if (method === "GET" && pathname === "/") return new Response("Mailroom push server\n", { headers: { "content-type": "text/plain" } });

  if (method === "GET" && pathname === "/connect") return connectStart(env, url);
  if (method === "GET" && pathname === "/oauth/callback") return oauthCallback(env, url, ctx);
  if (method === "GET" && pathname === "/oauth/microsoft/callback") return msOauthCallback(env, url, ctx);

  // Microsoft Graph change notifications (new Outlook mail) and subscription lifecycle events.
  if (method === "POST" && pathname === "/graph") return graphNotify(request, env, ctx, url);
  if (method === "POST" && pathname === "/graph/lifecycle") return graphLifecycle(request, env, ctx, url);

  if (method === "POST" && pathname === "/pubsub") return pubsub(request, env);

  if (method === "POST" && pathname === "/v1/pair") {
    const body = await readJson<{ code?: unknown; name?: unknown }>(request, 1024);
    return json(await pair(env, body), 201);
  }

  if (method === "POST" && pathname === "/v1/devices") {
    const id = await authenticate(env, request);
    const body = await readJson<RegisterBody>(request, 16 * 1024);
    const result = await register(env, id, body);
    ctx.waitUntil(dropOrphans(env).catch(() => {}));
    return json(result);
  }

  const del = /^\/v1\/devices\/([0-9a-f-]{36})$/.exec(pathname);
  if (method === "DELETE" && del) {
    const id = await authenticate(env, request);
    if (id !== del[1]) throw new HttpError(403, "forbidden");
    await removeDevice(env, id);
    ctx.waitUntil(dropOrphans(env).catch(() => {}));
    return new Response(null, { status: 204 });
  }

  if (method === "POST" && pathname === "/v1/connect") {
    const id = await authenticate(env, request);
    const body = await readJson<{ email?: unknown; label?: unknown; provider?: unknown }>(request, 1024);
    return json(await connectLink(env, id, body));
  }

  if (method === "POST" && pathname === "/v1/icloud") {
    const id = await authenticate(env, request);
    const body = await readJson<{ email?: unknown; password?: unknown; label?: unknown; username?: unknown }>(request, 2048);
    await icloudConnect(env, id, body);
    ctx.waitUntil(refreshBadgesFor(env, body.email));
    return new Response(null, { status: 204 });
  }

  throw new HttpError(404, "not_found");
}

function refreshBadgesFor(env: Env, email: unknown): Promise<void> {
  return typeof email === "string" ? refreshBadges(env, normEmail(email)).catch(() => {}) : Promise.resolve();
}

/** Gmail -> Pub/Sub -> here. Rejects anything without a valid Google-signed token for our service account. */
async function pubsub(request: Request, env: Env): Promise<Response> {
  const auth = request.headers.get("authorization") ?? "";
  const m = /^Bearer (\S+)$/.exec(auth);
  if (!m) throw new HttpError(401, "unauthorized");
  try {
    await verifyPubsubJwt(m[1]!, {
      audience: env.PUBSUB_AUDIENCE || `${env.PUBLIC_URL}/pubsub`,
      email: env.PUBSUB_SERVICE_ACCOUNT,
      keys: (kid) => googleKey(kid),
    });
  } catch (e) {
    if (e instanceof OidcError) {
      console.warn("pubsub auth rejected:", e.message);
      throw new HttpError(401, "unauthorized");
    }
    throw e;
  }
  const body = await readJson<unknown>(request, 64 * 1024);
  let n;
  try {
    n = decodePushBody(body);
  } catch {
    // Malformed messages never get better; ack so Pub/Sub stops redelivering.
    return new Response(null, { status: 204 });
  }
  try {
    await processNotification(env, n);
  } catch (e) {
    if (e instanceof GoogleError && e.status >= 400 && e.status < 500 && e.status !== 429) {
      console.warn("gmail", e.status, e.code);
      return new Response(null, { status: 204 });
    }
    throw e; // 5xx: Pub/Sub retries; the seen table keeps retries from alerting twice
  }
  return new Response(null, { status: 204 });
}

export default {
  async fetch(request: Request, env: Env, ctx: ExecutionContext): Promise<Response> {
    try {
      return withHeaders(await route(request, env, ctx));
    } catch (e) {
      return withHeaders(errorResponse(e));
    }
  },
  async scheduled(event: ScheduledController, env: Env, ctx: ExecutionContext): Promise<void> {
    ctx.waitUntil(runScheduled(env, event.cron).then((r) => console.log("cron", event.cron, JSON.stringify(r))));
  },
} satisfies ExportedHandler<Env>;
