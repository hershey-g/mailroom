import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import worker from "../src/index";
import { imapUsers, isSignInName, pollAccount, pollIcloud, pool } from "../src/icloud";
import { getAccount, openSecret } from "../src/accounts";
import { ImapClient, ImapError, parseItem, quote } from "../src/imap";
import { decodeWords, parseHeaders } from "../src/mime";
import { codeHash } from "../src/devices";
import { resetApnsTokenCache } from "../src/apns";
import { runScheduled, CRON_ICLOUD } from "../src/cron";
import { setConnector, connectCalls } from "./fake-sockets";
import { FakeImapServer } from "./imap-server";
import { ctx, makeEnv } from "./helpers";

type Env = Awaited<ReturnType<typeof makeEnv>>;

const EMAIL = "me@icloud.com";
const PASSWORD = "abcd-efgh-ijkl-mnop";
const TOKEN = "ef".repeat(32);

let imap: FakeImapServer;

function apns() {
  const pushes: { body: Record<string, unknown>; headers: Record<string, string> }[] = [];
  vi.stubGlobal("fetch", async (input: string, init: RequestInit = {}) => {
    const u = new URL(input);
    if (u.host.endsWith("push.apple.com")) {
      pushes.push({ body: JSON.parse(String(init.body)), headers: init.headers as Record<string, string> });
      return new Response(null, { status: 200 });
    }
    throw new Error("unexpected fetch " + input);
  });
  return pushes;
}

async function paired(env: Env) {
  await env.DB.prepare("INSERT INTO pair_codes (code_hash, expires_at) VALUES (?, ?)").bind(await codeHash("ICLO-UDIC-LOUD"), Date.now() + 60_000).run();
  const r = await call(env, "POST", "/v1/pair", { code: "ICLO-UDIC-LOUD" });
  const { deviceId, secret } = (await r.json()) as { deviceId: string; secret: string };
  await call(env, "POST", "/v1/devices", { apnsToken: TOKEN, accounts: [{ email: EMAIL, label: "Home", alerts: true, provider: "icloud" }] }, `${deviceId}.${secret}`);
  return { deviceId, auth: `${deviceId}.${secret}` };
}

function call(env: Env, method: string, path: string, body?: unknown, auth?: string) {
  const headers: Record<string, string> = { "content-type": "application/json" };
  if (auth) headers.authorization = `Bearer ${auth}`;
  const c = ctx();
  return worker
    .fetch(new Request(`https://push.example.test${path}`, { method, headers, body: body === undefined ? undefined : JSON.stringify(body) }), env, c)
    .then(async (r) => {
      await Promise.all(c.waits);
      return r;
    });
}

async function connected(env: Env) {
  const p = await paired(env);
  const r = await call(env, "POST", "/v1/icloud", { email: EMAIL, password: PASSWORD }, p.auth);
  expect(r.status).toBe(204);
  return p;
}

const acct = async (env: Env) => (await getAccount(env, EMAIL))!;

beforeEach(() => {
  imap = new FakeImapServer();
  setConnector(imap.connect);
  resetApnsTokenCache();
});
afterEach(() => {
  vi.unstubAllGlobals();
  setConnector(null);
});

describe("RFC 2047 and headers", () => {
  it("decodes B and Q words in UTF-8 and ISO-8859-1", () => {
    expect(decodeWords("=?UTF-8?B?w4lsaXNlIETDvHJy?= <e@x.com>")).toBe("Élise Dürr <e@x.com>");
    expect(decodeWords("=?iso-8859-1?q?Caf=E9_cr=E8me?=")).toBe("Café crème");
    expect(decodeWords("=?utf-8?Q?=F0=9F=8E=89_Party?=")).toBe("🎉 Party");
    expect(decodeWords("Re: =?ISO-8859-1?B?SGVq?= there")).toBe("Re: Hej there");
  });

  it("joins adjacent words, even a UTF-8 character split across two", () => {
    // "日本" is e6 97 a5 e6 9c ac; split mid-character.
    expect(decodeWords("=?UTF-8?B?5pel5pw=?= =?UTF-8?B?rA==?=")).toBe("日本");
    expect(decodeWords("=?UTF-8?Q?a?=   =?UTF-8?Q?b?=")).toBe("ab");
    // Plain text between words keeps its spaces.
    expect(decodeWords("=?UTF-8?Q?a?= and =?UTF-8?Q?b?=")).toBe("a and b");
  });

  it("leaves junk and plain text alone", () => {
    expect(decodeWords("Hello =?bogus")).toBe("Hello =?bogus");
    expect(decodeWords("plain")).toBe("plain");
    expect(decodeWords("=?x-unknown-charset?Q?ok?=")).toBe("ok");
  });

  it("unfolds headers", () => {
    expect(parseHeaders("From: Jane\r\n <j@x.com>\r\nSubject: one\r\n\ttwo\r\n\r\n")).toEqual({ from: "Jane <j@x.com>", subject: "one two" });
  });
});

describe("IMAP client", () => {
  it("quotes safely and refuses CR, LF and non-ASCII", () => {
    expect(quote('a"b\\c')).toBe('"a\\"b\\\\c"');
    expect(() => quote("a\r\nb")).toThrow(ImapError);
    expect(() => quote("é")).toThrow(ImapError);
  });

  it("parses lists, quoted strings, NIL, bracketed atoms and literals", () => {
    const lit = [new TextEncoder().encode("Subject: x\r\n\r\n")];
    const [v] = parseItem('(UID 5 FLAGS (\\Seen $Junk) X NIL Y "q \\" s" BODY[HEADER.FIELDS (FROM SUBJECT)] \u00000\u0000)', 0, lit);
    expect(v).toEqual(["UID", "5", "FLAGS", ["\\Seen", "$Junk"], "X", null, "Y", 'q " s', "BODY[HEADER.FIELDS (FROM SUBJECT)]", lit[0]]);
  });

  it("reads literals split across many small chunks", async () => {
    imap.add(EMAIL);
    imap.chunk = 3;
    imap.deliver(EMAIL, { from: "Jane <j@x.com>", subject: "Hello {12}\r\nnot a literal" });
    imap.deliver(EMAIL, { from: "Bob <b@x.com>", subject: "Second", seen: true });
    const c = await ImapClient.open({ hostname: "imap.mail.me.com", port: 993 });
    await c.login(EMAIL, PASSWORD);
    await c.examine("INBOX");
    const msgs = await c.fetchHeaders(1);
    await c.logout();
    expect(msgs.map((m) => m.uid)).toEqual([101, 102]);
    expect(parseHeaders(msgs[0]!.header).subject).toBe("Hello {12}");
    expect(msgs[1]!.flags).toEqual(["\\Seen"]);
    expect(connectCalls[0]).toEqual({ address: { hostname: "imap.mail.me.com", port: 993 }, options: { secureTransport: "on", allowHalfOpen: false } });
  });

  it("times out a server that never answers", async () => {
    imap.hang = true;
    await expect(ImapClient.open({ hostname: "h", port: 993 }, { timeoutMs: 30 })).rejects.toThrow("timeout");
    expect(imap.open).toBe(0);
  });
});

describe("POST /v1/icloud", () => {
  it("checks the app-specific password, stores it encrypted, records the baseline", async () => {
    const env = await makeEnv();
    imap.add(EMAIL, { uidnext: 500, uidvalidity: 9 });
    imap.deliver(EMAIL, { from: "Old <o@x.com>", subject: "old unread" });
    imap.deliver(EMAIL, { from: "Old <o@x.com>", subject: "old read", seen: true });
    const pushes = apns();
    const logs: string[] = [];
    for (const k of ["log", "warn", "error"] as const) vi.spyOn(console, k).mockImplementation((...a: unknown[]) => void logs.push(a.join(" ")));

    const { auth, deviceId } = await connected(env);
    const a = await acct(env);
    expect(a).toMatchObject({ provider: "icloud", status: "ok", imap_uidnext: 502, imap_uidvalidity: 9, unread: 1, failures: 0 });
    expect(a.refresh_token).not.toContain(PASSWORD);
    expect(await openSecret(env, a)).toBe(PASSWORD);
    expect(logs.join("\n")).not.toContain(PASSWORD);
    // Existing mail never alerts; the badge comes up to date.
    expect(pushes.map((p) => p.body)).toEqual([{ aps: { badge: 1 } }]);

    const r = await call(env, "POST", "/v1/devices", { accounts: [{ email: EMAIL, label: "Home", alerts: true }] }, auth);
    expect(((await r.json()) as { accounts: unknown[] }).accounts).toEqual([{ email: EMAIL, connected: true, status: "ok", provider: "icloud" }]);
    expect(await env.DB.prepare("SELECT provider FROM device_accounts WHERE device_id = ?").bind(deviceId).first()).toEqual({ provider: "icloud" });
    vi.restoreAllMocks();
  });

  it("says login_failed for a refused password, and slows down after 5 per device", async () => {
    const env = await makeEnv();
    imap.add(EMAIL);
    apns();
    const { auth } = await paired(env);
    for (let i = 0; i < 5; i++) {
      const r = await call(env, "POST", "/v1/icloud", { email: EMAIL, password: "wrong-pass-word-xxxx" }, auth);
      expect(r.status).toBe(400);
      expect(await r.json()).toEqual({ error: "login_failed" });
    }
    const r = await call(env, "POST", "/v1/icloud", { email: EMAIL, password: PASSWORD }, auth);
    expect(r.status).toBe(429);
    expect(await getAccount(env, EMAIL)).toBeNull();
    // Nothing reached the server for the throttled try.
    expect(imap.connections).toBe(5);
  });

  it("validates input and needs a paired device", async () => {
    const env = await makeEnv();
    apns();
    const { auth } = await paired(env);
    expect((await call(env, "POST", "/v1/icloud", { email: "nope", password: PASSWORD }, auth)).status).toBe(400);
    expect((await call(env, "POST", "/v1/icloud", { email: EMAIL, password: "" }, auth)).status).toBe(400);
    expect((await call(env, "POST", "/v1/icloud", { email: EMAIL, password: "x\r\nA2 LOGOUT" }, auth)).status).toBe(400);
    expect((await call(env, "POST", "/v1/icloud", { email: EMAIL, password: PASSWORD })).status).toBe(401);
    expect(imap.connections).toBe(0);
  });

  it("reports an unreachable server as 502, not a bad password", async () => {
    const env = await makeEnv();
    apns();
    const { auth } = await paired(env);
    setConnector(() => {
      throw new Error("network down");
    });
    const r = await call(env, "POST", "/v1/icloud", { email: EMAIL, password: PASSWORD }, auth);
    expect(r.status).toBe(502);
    expect(await r.json()).toEqual({ error: "icloud_unreachable" });
  });
});

describe("iCloud LOGIN user name", () => {
  const logins = () => imap.lines.filter((l) => / LOGIN /i.test(l)).map((l) => l.split(" ")[2]);

  it("tries the full address, then the name part for Apple domains only, last good one first", () => {
    expect(imapUsers("me@icloud.com")).toEqual(["me@icloud.com", "me"]);
    expect(imapUsers("me@Me.com")).toEqual(["me@Me.com", "me"]);
    expect(imapUsers("me@mac.com", "me")).toEqual(["me", "me@mac.com"]);
    expect(imapUsers("me@example.com")).toEqual(["me@example.com"]);
    expect(imapUsers("me@example.com", "me")).toEqual(["me@example.com"]);
  });

  it("connects with the name part when the full address is refused, without counting the first try", async () => {
    const env = await makeEnv();
    imap.add("me", { uidnext: 40 });
    apns();
    const { auth } = await paired(env);
    // More than the per-device limit of refused tries: none of them count, since the name part worked each time.
    for (let i = 0; i < 6; i++) {
      expect((await call(env, "POST", "/v1/icloud", { email: EMAIL, password: PASSWORD }, auth)).status).toBe(204);
    }
    expect(logins().slice(0, 2)).toEqual(['"me@icloud.com"', '"me"']);
    expect(await acct(env)).toMatchObject({ status: "ok", failures: 0, imap_user: "me", imap_uidnext: 40 });
    expect(await env.DB.prepare("SELECT count FROM throttle WHERE bucket LIKE 'icloud-fail:%'").first()).toBeNull();

    // Polls go straight to the name that worked: one LOGIN each, no refused try every minute.
    imap.lines.length = 0;
    imap.deliver("me", { from: "A <a@x.com>", subject: "hi" });
    expect(await pollAccount(env, await acct(env))).toBe("alerted");
    expect(await pollAccount(env, await acct(env))).toBe("unchanged");
    expect(logins()).toEqual(['"me"', '"me"']);
    expect((await acct(env)).failures).toBe(0);
  });

  it("counts one failure per poll when every name is refused", async () => {
    const env = await makeEnv();
    const box = imap.add(EMAIL);
    apns();
    await connected(env);
    box.password = "revoked";
    imap.lines.length = 0;
    expect(await pollAccount(env, await acct(env))).toBe("login_failed");
    expect(logins()).toEqual(['"me@icloud.com"', '"me"']);
    expect((await acct(env)).failures).toBe(1);
  });

  it("never tries the name part of a custom-domain address", async () => {
    const env = await makeEnv();
    imap.add("me");
    apns();
    const { auth } = await paired(env);
    const r = await call(env, "POST", "/v1/icloud", { email: "me@example.com", password: PASSWORD }, auth);
    expect(r.status).toBe(400);
    expect(logins()).toEqual(['"me@example.com"']);
  });

  it("a busy server (NO [UNAVAILABLE]) is not a refused password", async () => {
    const env = await makeEnv();
    imap.add(EMAIL);
    apns();
    const { auth } = await connected(env);
    imap.loginReply = "NO [UNAVAILABLE] Try again later";
    expect(await pollAccount(env, await acct(env))).toBe("error");
    expect((await acct(env)).failures).toBe(0);
    const r = await call(env, "POST", "/v1/icloud", { email: EMAIL, password: PASSWORD }, auth);
    expect(r.status).toBe(502);
    expect(await env.DB.prepare("SELECT count FROM throttle WHERE bucket LIKE 'icloud-fail:%'").first()).toBeNull();
  });
});

describe("iCloud sign-in name (address on a custom domain)", () => {
  const CUSTOM = "me@example.com";
  const APPLE_ID = "apple.id@icloud.com";
  const logins = () => imap.lines.filter((l) => / LOGIN /i.test(l)).map((l) => l.split(" ")[2]);

  it("tries the sign-in name first, then the full address, and nothing made up", () => {
    expect(imapUsers(CUSTOM, null, APPLE_ID)).toEqual([APPLE_ID, CUSTOM]);
    // Even for an Apple domain, a given name replaces the name-part guess.
    expect(imapUsers("me@icloud.com", null, APPLE_ID)).toEqual([APPLE_ID, "me@icloud.com"]);
    // The same as the address (any case) is just the address.
    expect(imapUsers(CUSTOM, null, "Me@Example.com")).toEqual([CUSTOM]);
    // A sign-in name that worked before goes first on the next poll, even without being given again.
    expect(imapUsers(CUSTOM, APPLE_ID)).toEqual([APPLE_ID, CUSTOM]);
    // A bare name is only used when it comes from an Apple address.
    expect(imapUsers(CUSTOM, "me")).toEqual([CUSTOM]);
  });

  it("accepts only a clean full address", () => {
    expect(isSignInName(APPLE_ID)).toBe(true);
    expect(isSignInName("a@b")).toBe(true);
    for (const bad of ["", "apple", "a b@icloud.com", 'a"@icloud.com', "a'@icloud.com", "a\\@icloud.com", "a@icloud.com\r\nA2 LOGOUT",
      "a@icloud.com\n", "\u00e9@icloud.com", "a".repeat(250) + "@x.co", 42, null, ["a@b"]]) {
      expect(isSignInName(bad)).toBe(false);
    }
  });

  it("connects with the sign-in name, keeps it, and the cron polls with it", async () => {
    const env = await makeEnv();
    imap.add(APPLE_ID, { uidnext: 70 });
    apns();
    const { auth } = await paired(env);
    const r = await call(env, "POST", "/v1/icloud", { email: CUSTOM, password: PASSWORD, username: APPLE_ID }, auth);
    expect(r.status).toBe(204);
    expect(logins()).toEqual([`"${APPLE_ID}"`]);
    const a = (await getAccount(env, CUSTOM))!;
    expect(a).toMatchObject({ provider: "icloud", status: "ok", imap_user: APPLE_ID, imap_uidnext: 70, failures: 0 });

    imap.lines.length = 0;
    imap.deliver(APPLE_ID, { from: "A <a@x.com>", subject: "hi" });
    expect(await pollAccount(env, (await getAccount(env, CUSTOM))!)).toBe("alerted");
    expect(logins()).toEqual([`"${APPLE_ID}"`]);
  });

  it("falls back to the full address when the sign-in name is refused, and keeps the one that worked", async () => {
    const env = await makeEnv();
    imap.add(CUSTOM, { uidnext: 12 });
    apns();
    const { auth } = await paired(env);
    const r = await call(env, "POST", "/v1/icloud", { email: CUSTOM, password: PASSWORD, username: APPLE_ID }, auth);
    expect(r.status).toBe(204);
    expect(logins()).toEqual([`"${APPLE_ID}"`, `"${CUSTOM}"`]);
    expect(await getAccount(env, CUSTOM)).toMatchObject({ imap_user: CUSTOM });
    expect(await env.DB.prepare("SELECT count FROM throttle WHERE bucket LIKE 'icloud-fail:%'").first()).toBeNull();
  });

  it("treats a missing, null or empty username as none", async () => {
    const env = await makeEnv();
    imap.add(CUSTOM);
    apns();
    const { auth } = await paired(env);
    for (const username of [undefined, null, ""]) {
      const r = await call(env, "POST", "/v1/icloud", { email: CUSTOM, password: PASSWORD, username }, auth);
      expect(r.status).toBe(204);
    }
    expect(logins()).toEqual([`"${CUSTOM}"`, `"${CUSTOM}"`, `"${CUSTOM}"`]);
  });

  it("refuses a bad username before reaching iCloud", async () => {
    const env = await makeEnv();
    apns();
    const { auth } = await paired(env);
    for (const username of ["apple", "a b@icloud.com", 'x" "y@icloud.com', "x@icloud.com\r\na2 LOGOUT", "a".repeat(255) + "@x", 7, { a: 1 }]) {
      const r = await call(env, "POST", "/v1/icloud", { email: CUSTOM, password: PASSWORD, username }, auth);
      expect(r.status).toBe(400);
      expect(await r.json()).toEqual({ error: "bad_username" });
    }
    expect(imap.connections).toBe(0);
  });

  it("never logs the sign-in name or the password", async () => {
    const env = await makeEnv();
    imap.add(CUSTOM, { password: "other-pass-word-xxxx" });
    apns();
    const logs: string[] = [];
    for (const k of ["log", "warn", "error", "info", "debug"] as const) vi.spyOn(console, k).mockImplementation((...a: unknown[]) => void logs.push(a.map(String).join(" ")));
    const { auth } = await paired(env);
    expect((await call(env, "POST", "/v1/icloud", { email: CUSTOM, password: PASSWORD, username: APPLE_ID }, auth)).status).toBe(400);
    imap.loginReply = "NO [UNAVAILABLE] Try again later";
    expect((await call(env, "POST", "/v1/icloud", { email: CUSTOM, password: PASSWORD, username: APPLE_ID }, auth)).status).toBe(502);
    setConnector(() => {
      throw new Error("network down");
    });
    expect((await call(env, "POST", "/v1/icloud", { email: CUSTOM, password: PASSWORD, username: APPLE_ID }, auth)).status).toBe(502);
    const all = logs.join("\n");
    expect(all).not.toContain(APPLE_ID);
    expect(all).not.toContain(PASSWORD);
    vi.restoreAllMocks();
  });
});

describe("iCloud poll", () => {
  it("alerts for new unread mail with decoded sender and subject, then nothing the next minute", async () => {
    const env = await makeEnv();
    imap.add(EMAIL);
    const pushes = apns();
    await connected(env);
    pushes.length = 0;

    imap.deliver(EMAIL, { from: "=?UTF-8?B?w4lsaXNl?= <e@x.com>", subject: "=?iso-8859-1?q?Caf=E9?=" });
    imap.deliver(EMAIL, { from: "Read <r@x.com>", subject: "already read", seen: true });
    expect(await pollAccount(env, await acct(env))).toBe("alerted");
    expect(pushes).toHaveLength(1);
    expect(pushes[0]!.body).toEqual({
      aps: { alert: { title: "Élise", subtitle: "Home", body: "Café" }, badge: 1, sound: "default", "thread-id": EMAIL, "mutable-content": 1 },
      account: EMAIL,
      provider: "icloud",
    });
    expect(pushes[0]!.headers["apns-collapse-id"]).toMatch(/^[0-9a-f]{40}$/);
    expect(await acct(env)).toMatchObject({ imap_uidnext: 103, unread: 1 });
    // Mail was only peeked at: still unread on the server.
    expect(imap.lines.some((l) => /UID FETCH 101:\* \(UID FLAGS BODY\.PEEK\[HEADER\.FIELDS \(FROM SUBJECT\)\]\)/.test(l))).toBe(true);
    expect(imap.lines.some((l) => /EXAMINE/.test(l))).toBe(true);

    expect(await pollAccount(env, await acct(env))).toBe("unchanged");
    expect(pushes).toHaveLength(1);
    expect(imap.open).toBe(0);
  });

  it("decodes raw Latin-1 header bytes", async () => {
    const env = await makeEnv();
    imap.add(EMAIL);
    const pushes = apns();
    await connected(env);
    pushes.length = 0;
    imap.deliver(EMAIL, { from: "", subject: "", raw: new Uint8Array([...new TextEncoder().encode("From: Ren"), 0xe9, ...new TextEncoder().encode(" <r@x.com>\r\nSubject: Hi\r\n\r\n")]) });
    await pollAccount(env, await acct(env));
    expect(pushes[0]!.body).toMatchObject({ aps: { alert: { title: "René", body: "Hi" } } });
  });

  it("sends one summary for more than 3 at once", async () => {
    const env = await makeEnv();
    imap.add(EMAIL);
    const pushes = apns();
    await connected(env);
    pushes.length = 0;
    for (let i = 0; i < 5; i++) imap.deliver(EMAIL, { from: "A <a@x.com>", subject: `m${i}` });
    await pollAccount(env, await acct(env));
    expect(pushes.map((p) => p.body)).toEqual([
      { aps: { alert: { title: "Home", body: "5 new emails in Inbox" }, badge: 5, sound: "default", "thread-id": EMAIL }, account: EMAIL, provider: "icloud" },
    ]);
  });

  it("resets the baseline without alerting when UIDVALIDITY changes", async () => {
    const env = await makeEnv();
    const box = imap.add(EMAIL);
    const pushes = apns();
    await connected(env);
    pushes.length = 0;
    box.uidvalidity = 99;
    box.uidnext = 5000;
    imap.deliver(EMAIL, { from: "A <a@x.com>", subject: "rebuilt" });
    expect(await pollAccount(env, await acct(env))).toBe("reset");
    expect(pushes.every((p) => !(p.body.aps as { alert?: unknown }).alert)).toBe(true);
    expect(await acct(env)).toMatchObject({ imap_uidvalidity: 99, imap_uidnext: 5001, unread: 1 });
  });

  it("pauses after 3 refused logins in a row, tells the phone once, and stops polling", async () => {
    const env = await makeEnv();
    const box = imap.add(EMAIL);
    const pushes = apns();
    const { auth } = await connected(env);
    pushes.length = 0;
    box.password = "revoked";

    expect(await pollAccount(env, await acct(env))).toBe("login_failed");
    expect(await pollAccount(env, await acct(env))).toBe("login_failed");
    expect(pushes).toHaveLength(0);
    expect(await pollAccount(env, await acct(env))).toBe("paused");
    expect(await acct(env)).toMatchObject({ status: "reconnect", failures: 3 });
    expect(pushes).toHaveLength(1);
    expect(pushes[0]!.body).toMatchObject({
      aps: { alert: { title: "iCloud alerts paused", subtitle: "Home", body: "Enter a new app-specific password in Mailroom Settings." } },
      account: EMAIL,
      provider: "icloud",
      kind: "reconnect",
    });

    const before = imap.connections;
    expect(await pollIcloud(env)).toMatchObject({ unchanged: 0, error: 0 });
    expect(imap.connections).toBe(before);

    // A new password brings it back.
    box.password = "wxyz-wxyz-wxyz-wxyz";
    expect((await call(env, "POST", "/v1/icloud", { email: EMAIL, password: "wxyz-wxyz-wxyz-wxyz" }, auth)).status).toBe(204);
    expect(await acct(env)).toMatchObject({ status: "ok", failures: 0 });
  });

  it("one good login clears the failure count", async () => {
    const env = await makeEnv();
    const box = imap.add(EMAIL);
    apns();
    await connected(env);
    box.password = "revoked";
    await pollAccount(env, await acct(env));
    await pollAccount(env, await acct(env));
    box.password = PASSWORD;
    expect(await pollAccount(env, await acct(env))).toBe("unchanged");
    expect((await acct(env)).failures).toBe(0);
  });

  it("network trouble is not a login failure", async () => {
    const env = await makeEnv();
    imap.add(EMAIL);
    apns();
    await connected(env);
    imap.hang = true;
    expect(await pollAccount(env, await acct(env), Date.now(), { timeoutMs: 20 })).toBe("error");
    expect((await acct(env)).failures).toBe(0);
  });

  it("only polls accounts some live device wants alerts for, a few at a time", async () => {
    const env = await makeEnv();
    apns();
    const { auth, deviceId } = await paired(env);
    const emails = Array.from({ length: 9 }, (_, i) => `u${i}@icloud.com`);
    for (const e of emails) {
      imap.add(e);
      expect((await call(env, "POST", "/v1/icloud", { email: e, password: PASSWORD }, auth)).status).toBe(204);
    }
    imap.add(EMAIL);
    await call(env, "POST", "/v1/icloud", { email: EMAIL, password: PASSWORD }, auth);
    await env.DB.prepare("UPDATE device_accounts SET alerts = 0 WHERE device_id = ? AND email = ?").bind(deviceId, EMAIL).run();
    imap.maxOpen = 0;
    imap.delayMs = 5;
    const before = imap.connections;
    const r = (await runScheduled(env, CRON_ICLOUD)) as { icloud: Record<string, number> };
    expect(r.icloud.unchanged).toBe(9);
    expect(imap.connections - before).toBe(9);
    expect(imap.maxOpen).toBeLessThanOrEqual(4);
    expect(imap.maxOpen).toBeGreaterThan(1);
  });

  it("bounded pool keeps order and limit", async () => {
    let live = 0;
    let peak = 0;
    const out = await pool([5, 1, 4, 2, 3], 2, async (n) => {
      live++;
      peak = Math.max(peak, live);
      await new Promise((r) => setTimeout(r, n));
      live--;
      return n * 10;
    });
    expect(out).toEqual([50, 10, 40, 20, 30]);
    expect(peak).toBe(2);
  });
});

