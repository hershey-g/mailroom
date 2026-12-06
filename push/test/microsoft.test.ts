import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import worker from "../src/index";
import { getAccount, openSecret } from "../src/accounts";
import { codeHash } from "../src/devices";
import { deriveKeys, sha256Hex, signBlob } from "../src/crypto";
import { forgetMsAccessToken, hasMailScope } from "../src/microsoft";
import { MAX_SUBSCRIPTIONS_PER_POST, processGraphNotifications, processLifecycle, renewMicrosoft } from "../src/graph";
import { runScheduled, CRON_MICROSOFT, daily } from "../src/cron";
import { resetApnsTokenCache } from "../src/apns";
import { ctx, makeEnv } from "./helpers";

type Env = Awaited<ReturnType<typeof makeEnv>>;

const EMAIL = "me@outlook.com";
const TOKEN = "ab".repeat(32);
const CLIENT_STATE = "client-state-secret-value";
const SUB = "sub-1";

interface Msg {
  id: string;
  conversationId?: string;
  subject: string;
  from: string;
  name?: string;
  inferenceClassification: "focused" | "other";
  isRead: boolean;
}

/** Fake Microsoft identity platform, Graph and APNs. */
function fakeMicrosoft(opts: {
  messages?: Msg[];
  unread?: number;
  me?: { mail: string | null; userPrincipalName: string | null };
  exchange?: () => Response;
  refresh?: () => Response;
  renew?: (id: string) => Response;
  create?: () => Response;
  countStatus?: number;
} = {}) {
  const pushes: { body: Record<string, unknown>; headers: Record<string, string> }[] = [];
  const calls: { method: string; path: string; body?: unknown; headers: Record<string, string> }[] = [];
  let subN = 1;
  vi.stubGlobal("fetch", async (input: string, init: RequestInit = {}) => {
    const u = new URL(input);
    const method = init.method ?? "GET";
    const headers = (init.headers ?? {}) as Record<string, string>;
    const path = decodeURIComponent(u.pathname);
    let body: unknown;
    if (typeof init.body === "string") {
      try {
        body = JSON.parse(init.body);
      } catch {
        body = Object.fromEntries(new URLSearchParams(init.body));
      }
    } else if (init.body instanceof URLSearchParams) body = Object.fromEntries(init.body);
    if (u.host.endsWith("push.apple.com")) {
      pushes.push({ body: body as Record<string, unknown>, headers });
      return new Response(null, { status: 200 });
    }
    calls.push({ method, path: u.host + path + (u.search ? decodeURIComponent(u.search) : ""), body, headers });
    if (u.host === "login.microsoftonline.com" && path === "/common/oauth2/v2.0/token") {
      const grant = (body as Record<string, string>).grant_type;
      if (grant === "authorization_code") {
        return opts.exchange
          ? opts.exchange()
          : Response.json({
              access_token: "ms-at",
              refresh_token: "ms-rt",
              expires_in: 3600,
              scope: "https://graph.microsoft.com/Mail.ReadBasic https://graph.microsoft.com/User.Read",
            });
      }
      return opts.refresh ? opts.refresh() : Response.json({ access_token: "ms-at-2", refresh_token: "ms-rt-2", expires_in: 3600 });
    }
    if (u.host === "graph.microsoft.com") {
      const p = path.replace("/v1.0", "");
      if (p === "/me") return Response.json(opts.me ?? { mail: "Me@Outlook.com", userPrincipalName: "me@outlook.com" });
      if (p === "/subscriptions" && method === "POST") {
        if (opts.create) return opts.create();
        const b = body as Record<string, string>;
        return Response.json({ id: `sub-new-${subN++}`, expirationDateTime: b.expirationDateTime, resource: b.resource });
      }
      const s = /^\/subscriptions\/(.+)$/.exec(p);
      if (s && method === "PATCH") {
        if (opts.renew) return opts.renew(s[1]!);
        return Response.json({ id: s[1], expirationDateTime: (body as Record<string, string>).expirationDateTime });
      }
      if (s && method === "DELETE") return new Response(null, { status: 204 });
      const m = /^\/me\/messages\/(.+)$/.exec(p);
      if (m) {
        const msg = (opts.messages ?? []).find((x) => x.id === m[1]);
        if (!msg) return Response.json({ error: { code: "ErrorItemNotFound" } }, { status: 404 });
        return Response.json({
          id: msg.id,
          conversationId: msg.conversationId ?? "conv-" + msg.id,
          subject: msg.subject,
          from: { emailAddress: { name: msg.name ?? "", address: msg.from } },
          inferenceClassification: msg.inferenceClassification,
          isRead: msg.isRead,
          receivedDateTime: "2026-12-05T10:00:00Z",
        });
      }
      if (p === "/me/mailFolders/inbox/messages/$count") {
        if (opts.countStatus) return Response.json({ error: { code: "BadRequest" } }, { status: opts.countStatus });
        return new Response(String(opts.unread ?? 0), { headers: { "content-type": "text/plain" } });
      }
      if (p === "/me/mailFolders/inbox/messages") return Response.json({ "@odata.count": opts.unread ?? 0, value: [] });
    }
    throw new Error(`unexpected fetch ${method} ${input}`);
  });
  return { pushes, calls };
}

async function device(env: Env, alerts = true) {
  await env.DB.prepare("INSERT INTO devices (id, secret_hash, apns_token, created_at, updated_at) VALUES ('dev1', 'x', ?, 0, 0)").bind(TOKEN).run();
  await env.DB.prepare("INSERT INTO device_accounts (device_id, email, label, alerts, provider) VALUES ('dev1', ?, 'Work', ?, 'microsoft')")
    .bind(EMAIL, alerts ? 1 : 0)
    .run();
}

/** A connected Outlook account with subscription SUB and clientState CLIENT_STATE. */
async function connectedAccount(env: Env, expires = Date.now() + 3 * 86400_000) {
  const { sealSecret } = await import("../src/accounts");
  await env.DB.prepare(
    `INSERT INTO accounts (email, provider, refresh_token, unread, status, updated_at, ms_subscription_id, ms_subscription_expires, ms_client_state_hash)
     VALUES (?, 'microsoft', ?, 0, 'ok', 0, ?, ?, ?)`,
  )
    .bind(EMAIL, await sealSecret(env, "microsoft", EMAIL, "ms-rt"), SUB, expires, await sha256Hex(CLIENT_STATE))
    .run();
}

const focused = (id: string, subject = "Quarterly numbers"): Msg => ({
  id,
  subject,
  from: "jane@contoso.com",
  name: "Jane Doe",
  inferenceClassification: "focused",
  isRead: false,
});

const note = (id: string, clientState = CLIENT_STATE, subscriptionId = SUB) => ({
  subscriptionId,
  clientState,
  changeType: "created",
  resource: `Users/abc/Messages/${id}`,
  resourceData: { "@odata.type": "#Microsoft.Graph.Message", id },
});

async function post(env: Env, path: string, body: unknown) {
  const c = ctx();
  const r = await worker.fetch(new Request(`https://push.example.test${path}`, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(body) }), env, c);
  await Promise.all(c.waits);
  return r;
}

beforeEach(() => {
  forgetMsAccessToken(EMAIL);
  resetApnsTokenCache();
});
afterEach(() => vi.unstubAllGlobals());

describe("connect flow (Microsoft)", () => {
  async function paired(env: Env) {
    await env.DB.prepare("INSERT INTO pair_codes (code_hash, expires_at) VALUES (?, ?)").bind(await codeHash("MSMS-MSMS-MSMS"), Date.now() + 60_000).run();
    const r = await worker.fetch(new Request("https://push.example.test/v1/pair", { method: "POST", body: JSON.stringify({ code: "MSMS-MSMS-MSMS" }) }), env, ctx());
    const { deviceId, secret } = (await r.json()) as { deviceId: string; secret: string };
    return { deviceId, auth: `${deviceId}.${secret}` };
  }

  it("hands out a ticketed link that goes to Microsoft with PKCE, select_account and login_hint", async () => {
    const env = await makeEnv();
    const { auth, deviceId } = await paired(env);
    const r = await worker.fetch(
      new Request("https://push.example.test/v1/connect", {
        method: "POST",
        headers: { authorization: `Bearer ${auth}` },
        body: JSON.stringify({ email: "Me@Outlook.com", provider: "microsoft" }),
      }),
      env,
      ctx(),
    );
    expect(r.status).toBe(200);
    const { url } = (await r.json()) as { url: string };
    const u = new URL(url);
    expect(u.origin + u.pathname).toBe("https://push.example.test/connect");
    expect(u.searchParams.get("provider")).toBe("microsoft");
    expect(u.searchParams.get("email")).toBe(EMAIL);

    const go = await worker.fetch(new Request(url), env, ctx());
    expect(go.status).toBe(302);
    const m = new URL(go.headers.get("location")!);
    expect(m.origin + m.pathname).toBe("https://login.microsoftonline.com/common/oauth2/v2.0/authorize");
    expect(Object.fromEntries(m.searchParams)).toMatchObject({
      client_id: "ms-client-id",
      response_type: "code",
      redirect_uri: "https://push.example.test/oauth/microsoft/callback",
      scope: "offline_access User.Read Mail.ReadBasic",
      prompt: "select_account",
      login_hint: EMAIL,
      code_challenge_method: "S256",
    });

    // The provider is inside the signed ticket: dropping it from the query (or swapping) fails.
    const swapped = new URL(url);
    swapped.searchParams.delete("provider");
    expect((await worker.fetch(new Request(swapped.toString()), env, ctx())).status).toBe(403);
    expect(await env.DB.prepare("SELECT provider FROM device_accounts WHERE device_id = ?").bind(deviceId).first()).toEqual({ provider: "microsoft" });

    // Unknown providers are refused; missing still means Google.
    const bad = await worker.fetch(
      new Request("https://push.example.test/v1/connect", { method: "POST", headers: { authorization: `Bearer ${auth}` }, body: JSON.stringify({ email: EMAIL, provider: "yahoo" }) }),
      env,
      ctx(),
    );
    expect(bad.status).toBe(400);
  });

  async function state(env: Env, provider: "microsoft" | null = "microsoft") {
    const s: Record<string, unknown> = { e: EMAIL, d: "dev1", n: "nonce", x: Date.now() + 60_000 };
    if (provider) s.p = provider;
    return signBlob(await deriveKeys(env.TOKEN_KEY), "state", s);
  }

  const callback = async (env: Env, q: string) => {
    const c = ctx();
    const r = await worker.fetch(new Request(`https://push.example.test/oauth/microsoft/callback?${q}`), env, c);
    await Promise.all(c.waits);
    return r;
  };

  it("stores the refresh token encrypted, subscribes to the inbox, and returns to the app", async () => {
    const env = await makeEnv();
    await device(env);
    const s = fakeMicrosoft({ unread: 3 });
    const r = await callback(env, `code=abc&state=${await state(env)}`);
    expect(r.status).toBe(302);
    expect(r.headers.get("location")).toBe("mailroom://connected?email=me%40outlook.com&ok=1");

    const a = (await getAccount(env, EMAIL))!;
    expect(a).toMatchObject({ provider: "microsoft", status: "ok", unread: 3, ms_subscription_id: "sub-new-1" });
    expect(a.refresh_token).not.toContain("ms-rt");
    expect(await openSecret(env, a)).toBe("ms-rt");
    expect(a.ms_subscription_expires! - Date.now()).toBeGreaterThan(4100 * 60_000);
    expect(a.ms_subscription_expires! - Date.now()).toBeLessThan(4230 * 60_000);

    const tokenCall = s.calls.find((c) => c.path.endsWith("/token"))!;
    expect(tokenCall.body).toMatchObject({ grant_type: "authorization_code", client_secret: "ms-client-secret", redirect_uri: "https://push.example.test/oauth/microsoft/callback" });
    expect((tokenCall.body as Record<string, string>).code_verifier).toBeTruthy();

    const sub = s.calls.find((c) => c.path === "graph.microsoft.com/v1.0/subscriptions")!;
    const body = sub.body as Record<string, string>;
    expect(body).toMatchObject({
      changeType: "created",
      notificationUrl: "https://push.example.test/graph",
      lifecycleNotificationUrl: "https://push.example.test/graph/lifecycle",
      resource: "me/mailFolders('inbox')/messages",
    });
    // Only a hash of the clientState is kept.
    expect(body.clientState!.length).toBeGreaterThanOrEqual(40);
    expect(a.ms_client_state_hash).toBe(await sha256Hex(body.clientState!));
    // The badge came up to date.
    expect(s.pushes.map((p) => p.body)).toEqual([{ aps: { badge: 3 } }]);

    const count = s.calls.find((c) => c.path.includes("$count"))!;
    expect(count.path).toContain("$filter=isRead eq false and inferenceClassification eq 'focused'");
    expect(count.headers.ConsistencyLevel).toBe("eventual");
  });

  it("refuses a different signed-in mailbox (wrong_account), matching mail or userPrincipalName", async () => {
    const env = await makeEnv();
    await device(env);
    fakeMicrosoft({ me: { mail: "boss@contoso.com", userPrincipalName: "boss@contoso.com" } });
    const r = await callback(env, `code=abc&state=${await state(env)}`);
    expect(r.headers.get("location")).toBe("mailroom://connected?email=me%40outlook.com&error=wrong_account");
    expect(await getAccount(env, EMAIL)).toBeNull();

    // Personal accounts often have no `mail`; the UPN still matches.
    fakeMicrosoft({ me: { mail: null, userPrincipalName: "ME@outlook.com" } });
    const ok = await callback(env, `code=abc&state=${await state(env)}`);
    expect(ok.headers.get("location")).toContain("ok=1");
  });

  it("passes a denial or a tenant consent error back to the app as denied", async () => {
    const env = await makeEnv();
    await device(env);
    expect((await callback(env, `error=access_denied&error_description=AADSTS65004&state=${await state(env)}`)).headers.get("location")).toContain("error=denied");
    expect((await callback(env, `error=invalid_request&error_description=AADSTS90094%3A+admin+approval&state=${await state(env)}`)).headers.get("location")).toContain(
      "error=denied",
    );
    fakeMicrosoft({
      exchange: () => Response.json({ error: "invalid_grant", error_description: "AADSTS65001: The user or administrator has not consented" }, { status: 400 }),
    });
    expect((await callback(env, `code=abc&state=${await state(env)}`)).headers.get("location")).toContain("error=denied");
    fakeMicrosoft({ exchange: () => Response.json({ error: "invalid_grant", error_description: "AADSTS70008: expired code" }, { status: 400 }) });
    expect((await callback(env, `code=abc&state=${await state(env)}`)).headers.get("location")).toContain("error=failed");
    expect(await getAccount(env, EMAIL)).toBeNull();
  });

  it("needs Mail.ReadBasic granted (scope) and a refresh token", async () => {
    const env = await makeEnv();
    await device(env);
    fakeMicrosoft({ exchange: () => Response.json({ access_token: "a", refresh_token: "r", expires_in: 3600, scope: "User.Read" }) });
    expect((await callback(env, `code=abc&state=${await state(env)}`)).headers.get("location")).toContain("error=scope");
    fakeMicrosoft({ exchange: () => Response.json({ access_token: "a", expires_in: 3600, scope: "Mail.ReadBasic" }) });
    expect((await callback(env, `code=abc&state=${await state(env)}`)).headers.get("location")).toContain("error=no_refresh_token");
    expect(hasMailScope("https://graph.microsoft.com/Mail.ReadBasic openid")).toBe(true);
  });

  it("won't take a Google state on the Microsoft callback or the other way round", async () => {
    const env = await makeEnv();
    expect((await callback(env, `code=abc&state=${await state(env, null)}`)).status).toBe(403);
    const g = await worker.fetch(new Request(`https://push.example.test/oauth/callback?code=abc&state=${await state(env)}`), env, ctx());
    expect(g.status).toBe(403);
  });
});

describe("Graph validation handshake", () => {
  it("echoes validationToken as plain text on both URLs", async () => {
    const env = await makeEnv();
    for (const path of ["/graph", "/graph/lifecycle"]) {
      const r = await worker.fetch(new Request(`https://push.example.test${path}?validationToken=Validation%3A+Testing+client+application+reachability`, { method: "POST" }), env, ctx());
      expect(r.status).toBe(200);
      expect(r.headers.get("content-type")).toMatch(/^text\/plain/);
      expect(await r.text()).toBe("Validation: Testing client application reachability");
    }
  });
});

describe("Graph notifications", () => {
  it("alerts for a new Focused message with sender, label, subject, messageId and badge", async () => {
    const env = await makeEnv();
    await device(env);
    await connectedAccount(env);
    const s = fakeMicrosoft({ messages: [focused("AAMkAGI2THVSAAA=")], unread: 2 });
    const r = await post(env, "/graph", { value: [note("AAMkAGI2THVSAAA=")] });
    expect(r.status).toBe(202);
    expect(s.pushes).toHaveLength(1);
    expect(s.pushes[0]!.body).toEqual({
      aps: { alert: { title: "Jane Doe", subtitle: "Work", body: "Quarterly numbers" }, badge: 2, sound: "default", "thread-id": EMAIL, "mutable-content": 1 },
      account: EMAIL,
      provider: "microsoft",
      threadId: "conv-AAMkAGI2THVSAAA=",
      messageId: "AAMkAGI2THVSAAA=",
    });
    expect(s.pushes[0]!.headers["apns-collapse-id"]).toMatch(/^[0-9a-f]{40}$/);
    // Metadata only, no body.
    const get = s.calls.find((c) => c.path.includes("/me/messages/"))!;
    expect(get.path).toContain("$select=id,conversationId,from,subject,inferenceClassification,isRead,receivedDateTime");
    expect(get.path).not.toMatch(/body/i);
    expect((await getAccount(env, EMAIL))!.unread).toBe(2);
    // Microsoft rotated the refresh token; the new one is stored (encrypted).
    expect(await openSecret(env, (await getAccount(env, EMAIL))!)).toBe("ms-rt-2");

    // Graph redelivers: no second alert.
    await post(env, "/graph", { value: [note("AAMkAGI2THVSAAA=")] });
    expect(s.pushes.filter((p) => (p.body.aps as { alert?: unknown }).alert)).toHaveLength(1);
  });

  it("only alerts for Focused and unread (Other and read mail only move the badge)", async () => {
    const env = await makeEnv();
    await device(env);
    await connectedAccount(env);
    await env.DB.prepare("UPDATE devices SET badge = 5").run();
    const s = fakeMicrosoft({
      messages: [
        { ...focused("OtherMsg0001"), inferenceClassification: "other" },
        { ...focused("ReadMsg00001"), isRead: true },
      ],
      unread: 1,
    });
    await post(env, "/graph", { value: [note("OtherMsg0001"), note("ReadMsg00001"), note("GoneMsg00001")] });
    expect(s.pushes.map((p) => p.body)).toEqual([{ aps: { badge: 1 } }]);
  });

  it("drops notifications whose clientState doesn't match, or whose subscription is unknown", async () => {
    const env = await makeEnv();
    await device(env);
    await connectedAccount(env);
    const s = fakeMicrosoft({ messages: [focused("AAMkForged01")], unread: 1 });
    const r = await post(env, "/graph", { value: [note("AAMkForged01", "guessed-state"), note("AAMkForged01", CLIENT_STATE, "sub-unknown")] });
    expect(r.status).toBe(202);
    expect(s.calls).toHaveLength(0);
    expect(s.pushes).toHaveLength(0);
    expect(await processGraphNotifications(env, [note("AAMkForged01", "nope")])).toMatchObject({ rejected: 1, alerted: 0 });
  });

  it("looks up at most a few subscriptions per POST, so made-up ids can't flood the database", async () => {
    const env = await makeEnv();
    await device(env);
    await connectedAccount(env);
    const s = fakeMicrosoft({ messages: [focused("AAMkFlood001")], unread: 1 });
    const prepare = env.DB.prepare.bind(env.DB);
    let lookups = 0;
    env.DB.prepare = ((sql: string) => {
      if (sql.includes("WHERE ms_subscription_id = ?")) lookups++;
      return prepare(sql);
    }) as typeof env.DB.prepare;
    const junk = Array.from({ length: 1000 }, (_, i) => note("AAMkFlood001", "guess", `made-up-${i}`));
    expect(await processGraphNotifications(env, junk)).toMatchObject({ rejected: 1000, alerted: 0 });
    expect(lookups).toBe(MAX_SUBSCRIPTIONS_PER_POST);
    lookups = 0;
    expect(await processLifecycle(env, junk.map((n) => ({ ...n, lifecycleEvent: "subscriptionRemoved" })))).toHaveLength(MAX_SUBSCRIPTIONS_PER_POST);
    expect(lookups).toBe(MAX_SUBSCRIPTIONS_PER_POST);
    expect(s.calls).toHaveLength(0);
  });

  it("sends one summary for more than 3 in one batch", async () => {
    const env = await makeEnv();
    await device(env);
    await connectedAccount(env);
    const ids = ["AAMkBurst001", "AAMkBurst002", "AAMkBurst003", "AAMkBurst004"];
    const s = fakeMicrosoft({ messages: ids.map((i) => focused(i)), unread: 4 });
    await post(env, "/graph", { value: ids.map((i) => note(i)) });
    expect(s.pushes.map((p) => p.body)).toEqual([
      { aps: { alert: { title: "Work", body: "4 new emails in Focused" }, badge: 4, sound: "default", "thread-id": EMAIL }, account: EMAIL, provider: "microsoft" },
    ]);
  });

  it("badge sums Gmail, Outlook and iCloud accounts with alerts on", async () => {
    const env = await makeEnv();
    await device(env);
    await connectedAccount(env);
    const { saveConnectedAccount, sealSecret } = await import("../src/accounts");
    await saveConnectedAccount(env, "g@gmail.com", "1//r", "1", Date.now() + 86400_000, 4);
    await env.DB.prepare("INSERT INTO accounts (email, provider, refresh_token, unread, status, updated_at) VALUES ('i@icloud.com', 'icloud', ?, 2, 'ok', 0)")
      .bind(await sealSecret(env, "icloud", "i@icloud.com", "pw"))
      .run();
    await env.DB.prepare("INSERT INTO device_accounts (device_id, email, alerts) VALUES ('dev1', 'g@gmail.com', 1), ('dev1', 'i@icloud.com', 1)").run();
    const s = fakeMicrosoft({ messages: [focused("AAMkBadge001")], unread: 3 });
    await post(env, "/graph", { value: [note("AAMkBadge001")] });
    expect(s.pushes[0]!.body).toMatchObject({ aps: { badge: 3 + 4 + 2 } });

    // Turning alerts off for Outlook takes it out of the sum.
    await env.DB.prepare("UPDATE device_accounts SET alerts = 0 WHERE email = ?").bind(EMAIL).run();
    const { badgeFor } = await import("../src/devices");
    expect(await badgeFor(env, "dev1")).toBe(6);
  });

  it("falls back to $count=true when the /$count segment is refused", async () => {
    const env = await makeEnv();
    await device(env);
    await connectedAccount(env);
    const s = fakeMicrosoft({ messages: [focused("AAMkCount001")], unread: 7, countStatus: 400 });
    await post(env, "/graph", { value: [note("AAMkCount001")] });
    expect(s.pushes[0]!.body).toMatchObject({ aps: { badge: 7 } });
  });

  it("marks the account for reconnect when the refresh token is revoked, and says so once", async () => {
    const env = await makeEnv();
    await device(env);
    await connectedAccount(env);
    const s = fakeMicrosoft({
      messages: [focused("AAMkRevoke01")],
      refresh: () => Response.json({ error: "invalid_grant", error_description: "AADSTS50173: grant revoked" }, { status: 400 }),
    });
    await post(env, "/graph", { value: [note("AAMkRevoke01")] });
    await post(env, "/graph", { value: [note("AAMkRevoke01")] });
    expect((await getAccount(env, EMAIL))!.status).toBe("reconnect");
    expect(s.pushes.map((p) => p.body)).toEqual([
      {
        aps: { alert: { title: "Alerts paused", subtitle: "Work", body: "Open Settings in Mailroom and tap Connect alerts." }, sound: "default", "thread-id": EMAIL },
        account: EMAIL,
        provider: "microsoft",
        kind: "reconnect",
      },
    ]);
    const { statuses } = await import("../src/devices");
    expect(await statuses(env, "dev1")).toEqual([{ email: EMAIL, connected: false, status: "reconnect", provider: "microsoft" }]);
  });

  it("Gmail's Pub/Sub path never touches an Outlook account", async () => {
    const env = await makeEnv();
    await device(env);
    await connectedAccount(env);
    const s = fakeMicrosoft();
    const { processNotification } = await import("../src/pubsub");
    expect(await processNotification(env, { emailAddress: EMAIL, historyId: "5" })).toMatchObject({ alerted: 0 });
    expect(s.calls).toHaveLength(0);
  });
});

describe("Graph lifecycle events", () => {
  const life = (lifecycleEvent: string, clientState = CLIENT_STATE) => ({ subscriptionId: SUB, clientState, lifecycleEvent });

  it("renews on reauthorizationRequired", async () => {
    const env = await makeEnv();
    await device(env);
    await connectedAccount(env, Date.now() + 3600_000);
    const s = fakeMicrosoft();
    expect((await post(env, "/graph/lifecycle", { value: [life("reauthorizationRequired")] })).status).toBe(202);
    expect(s.calls.filter((c) => c.method === "PATCH").map((c) => c.path)).toEqual([`graph.microsoft.com/v1.0/subscriptions/${SUB}`]);
    expect((await getAccount(env, EMAIL))!.ms_subscription_expires!).toBeGreaterThan(Date.now() + 4000 * 60_000);
  });

  it("recreates on subscriptionRemoved with a new clientState", async () => {
    const env = await makeEnv();
    await device(env);
    await connectedAccount(env);
    const s = fakeMicrosoft();
    expect(await processLifecycle(env, [life("subscriptionRemoved")])).toEqual(["recreated"]);
    const a = (await getAccount(env, EMAIL))!;
    expect(a.ms_subscription_id).toBe("sub-new-1");
    const cs = (s.calls.find((c) => c.method === "POST" && c.path.endsWith("/subscriptions"))!.body as Record<string, string>).clientState;
    expect(a.ms_client_state_hash).toBe(await sha256Hex(cs!));
    expect(a.ms_client_state_hash).not.toBe(await sha256Hex(CLIENT_STATE));
  });

  it("logs missed and does nothing else; ignores forged events", async () => {
    const env = await makeEnv();
    await device(env);
    await connectedAccount(env);
    const s = fakeMicrosoft();
    expect(await processLifecycle(env, [life("missed"), life("subscriptionRemoved", "forged")])).toEqual(["missed", "rejected"]);
    expect(s.calls).toHaveLength(0);
  });
});

describe("subscription renewal cron", () => {
  it("renews subscriptions ending within 24 hours and leaves the rest", async () => {
    const env = await makeEnv();
    await device(env);
    await connectedAccount(env, Date.now() + 10 * 3600_000);
    const { sealSecret } = await import("../src/accounts");
    await env.DB.prepare(
      `INSERT INTO accounts (email, provider, refresh_token, status, updated_at, ms_subscription_id, ms_subscription_expires, ms_client_state_hash)
       VALUES ('later@outlook.com', 'microsoft', ?, 'ok', 0, 'sub-later', ?, 'h')`,
    )
      .bind(await sealSecret(env, "microsoft", "later@outlook.com", "rt"), Date.now() + 60 * 3600_000)
      .run();
    const s = fakeMicrosoft();
    const r = (await runScheduled(env, CRON_MICROSOFT)) as { microsoft: unknown };
    expect(r.microsoft).toEqual({ renewed: 1, reconnect: 0, failed: 0 });
    expect(s.calls.filter((c) => c.method === "PATCH").map((c) => c.path)).toEqual([`graph.microsoft.com/v1.0/subscriptions/${SUB}`]);
  });

  it("recreates when Graph no longer has the subscription, and asks to reconnect when it is refused", async () => {
    const env = await makeEnv();
    await device(env);
    await connectedAccount(env, Date.now() + 3600_000);
    const s = fakeMicrosoft({ renew: () => Response.json({ error: { code: "ResourceNotFound" } }, { status: 404 }) });
    expect(await renewMicrosoft(env)).toEqual({ renewed: 1, reconnect: 0, failed: 0 });
    expect((await getAccount(env, EMAIL))!.ms_subscription_id).toBe("sub-new-1");

    await env.DB.prepare("UPDATE accounts SET ms_subscription_expires = ?").bind(Date.now() + 3600_000).run();
    fakeMicrosoft({ renew: () => Response.json({ error: { code: "ExtensionError" } }, { status: 403 }) });
    expect(await renewMicrosoft(env)).toEqual({ renewed: 0, reconnect: 1, failed: 0 });
    expect((await getAccount(env, EMAIL))!.status).toBe("reconnect");
    void s;
  });

  it("a Graph outage is retried next run, not a reconnect", async () => {
    const env = await makeEnv();
    await device(env);
    await connectedAccount(env, Date.now() + 3600_000);
    fakeMicrosoft({ renew: () => new Response("busy", { status: 503 }) });
    expect(await renewMicrosoft(env)).toEqual({ renewed: 0, reconnect: 0, failed: 1 });
    expect((await getAccount(env, EMAIL))!.status).toBe("ok");
  });

  it("the daily job leaves Outlook out of Gmail renewals and deletes the subscription of an account no device wants", async () => {
    const env = await makeEnv();
    await connectedAccount(env);
    const s = fakeMicrosoft();
    const r = await daily(env);
    expect(r).toEqual({ renewed: 0, dropped: 1, failed: 0 });
    expect(s.calls.filter((c) => c.method === "DELETE").map((c) => c.path)).toEqual([`graph.microsoft.com/v1.0/subscriptions/${SUB}`]);
    expect(await getAccount(env, EMAIL)).toBeNull();
  });
});
