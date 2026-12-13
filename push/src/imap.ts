import { connect } from "cloudflare:sockets";
import { decodeHeaderBytes } from "./mime";

// A small IMAP4rev1 client: TLS, LOGIN, STATUS, EXAMINE, UID FETCH of two header fields, LOGOUT.
// Every read has a timeout. Credentials never appear in an error message or a log line.

export const ICLOUD_IMAP = { hostname: "imap.mail.me.com", port: 993 } as const;

/** Network trouble, a timeout, or a reply this client can't read. Says nothing about the password. */
export class ImapError extends Error {}
/** The server refused LOGIN (NO or BAD). For iCloud: wrong or revoked app-specific password. */
export class ImapLoginFailed extends Error {}

export interface MailboxStatus {
  uidnext: number;
  unseen: number;
  uidvalidity: number;
}

export interface FetchedMessage {
  uid: number;
  flags: string[];
  /** The raw header block (From and Subject only), decoded to text. */
  header: string;
}

type Item = string | Uint8Array | null | Item[];

interface Reply {
  /** The response line with each literal replaced by \u0000<index>\u0000. */
  text: string;
  literals: Uint8Array[];
}

/** RFC 5530 response codes on a refused LOGIN that mean "not now", not "wrong password". */
const LOGIN_TRANSIENT = /^\[(UNAVAILABLE|SERVERBUG|LIMIT|INUSE|CONTACTADMIN)\b/i;

const CRLF = new Uint8Array([13, 10]);
const MAX_LINE = 64 * 1024;
const MAX_LITERAL = 256 * 1024;
const enc = new TextEncoder();

function latin1(bytes: Uint8Array): string {
  let s = "";
  for (let i = 0; i < bytes.length; i++) s += String.fromCharCode(bytes[i]!);
  return s;
}

/** IMAP quoted string. Only printable ASCII is allowed in; anything else is refused before it reaches the wire. */
export function quote(s: string): string {
  if (!/^[\x20-\x7e]*$/.test(s)) throw new ImapError("unsupported characters");
  return `"${s.replace(/["\\]/g, "\\$&")}"`;
}

export interface ImapOptions {
  /** Per read. */
  timeoutMs?: number;
}

export class ImapClient {
  private buf = new Uint8Array(0);
  private tagN = 0;
  private closed = false;

  private constructor(
    private socket: Socket,
    private reader: ReadableStreamDefaultReader<Uint8Array>,
    private writer: WritableStreamDefaultWriter<Uint8Array>,
    private timeoutMs: number,
  ) {}

  static async open(address: { hostname: string; port: number }, opts: ImapOptions = {}): Promise<ImapClient> {
    let socket: Socket;
    try {
      socket = connect(address, { secureTransport: "on", allowHalfOpen: false });
    } catch {
      throw new ImapError("connect failed");
    }
    const c = new ImapClient(socket, socket.readable.getReader() as ReadableStreamDefaultReader<Uint8Array>, socket.writable.getWriter(), opts.timeoutMs ?? 10_000);
    try {
      const greet = await c.readReply();
      if (/^\* BYE/i.test(greet.text)) throw new ImapError("server said bye");
      if (!/^\* (OK|PREAUTH)/i.test(greet.text)) throw new ImapError("bad greeting");
    } catch (e) {
      await c.close();
      throw e instanceof ImapError ? e : new ImapError("greeting failed");
    }
    return c;
  }

  // MARK: Reading

  private async fill(): Promise<void> {
    let timer: ReturnType<typeof setTimeout> | null = null;
    const timeout = new Promise<never>((_, reject) => {
      timer = setTimeout(() => reject(new ImapError("timeout")), this.timeoutMs);
    });
    let r: ReadableStreamReadResult<Uint8Array>;
    try {
      r = await Promise.race([this.reader.read(), timeout]);
    } catch (e) {
      throw e instanceof ImapError ? e : new ImapError("read failed");
    } finally {
      if (timer !== null) clearTimeout(timer);
    }
    if (r.done || !r.value) throw new ImapError("connection closed");
    const chunk = r.value instanceof Uint8Array ? r.value : new Uint8Array(r.value as ArrayBuffer);
    const next = new Uint8Array(this.buf.length + chunk.length);
    next.set(this.buf, 0);
    next.set(chunk, this.buf.length);
    this.buf = next;
  }

  private async readLine(): Promise<string> {
    for (;;) {
      for (let i = 0; i + 1 < this.buf.length; i++) {
        if (this.buf[i] === 13 && this.buf[i + 1] === 10) {
          const line = this.buf.slice(0, i);
          this.buf = this.buf.slice(i + 2);
          return latin1(line).replace(/\u0000/g, "");
        }
      }
      if (this.buf.length > MAX_LINE) throw new ImapError("line too long");
      await this.fill();
    }
  }

  private async readBytes(n: number): Promise<Uint8Array> {
    while (this.buf.length < n) await this.fill();
    const out = this.buf.slice(0, n);
    this.buf = this.buf.slice(n);
    return out;
  }

  /** One logical response: a line, plus any {n} literals and the line text that follows each. */
  async readReply(): Promise<Reply> {
    let text = "";
    const literals: Uint8Array[] = [];
    for (;;) {
      const line = await this.readLine();
      const m = /\{(\d{1,9})\+?\}$/.exec(line);
      if (!m) return { text: text + line, literals };
      const n = Number(m[1]);
      if (n > MAX_LITERAL) throw new ImapError("literal too large");
      literals.push(await this.readBytes(n));
      text += line.slice(0, m.index) + `\u0000${literals.length - 1}\u0000`;
    }
  }

  // MARK: Commands

  private async send(line: string): Promise<void> {
    try {
      await this.writer.write(enc.encode(line));
      await this.writer.write(CRLF);
    } catch {
      throw new ImapError("write failed");
    }
  }

  /** Sends one command and collects untagged replies until the tagged one. `text` is the tagged line after the status. */
  private async command(cmd: string): Promise<{ ok: boolean; status: string; text: string; untagged: Reply[] }> {
    const tag = `a${++this.tagN}`;
    await this.send(`${tag} ${cmd}`);
    const untagged: Reply[] = [];
    for (;;) {
      const r = await this.readReply();
      if (r.text.startsWith(`${tag} `)) {
        const rest = r.text.slice(tag.length + 1);
        const status = rest.split(" ")[0]!.toUpperCase();
        return { ok: status === "OK", status, text: rest.slice(status.length).trim(), untagged };
      }
      if (r.text.startsWith("* ")) {
        if (/^\* BYE/i.test(r.text) && !/^LOGOUT/i.test(cmd)) throw new ImapError("server said bye");
        untagged.push(r);
      } else if (!r.text.startsWith("+")) {
        throw new ImapError("unexpected reply");
      }
      if (untagged.length > 5000) throw new ImapError("too many replies");
    }
  }

  async login(user: string, password: string): Promise<void> {
    const r = await this.command(`LOGIN ${quote(user)} ${quote(password)}`);
    if (r.ok) return;
    // A busy or broken server also answers NO; that says nothing about the password (same list as the Mac app).
    if (LOGIN_TRANSIENT.test(r.text)) throw new ImapError("login unavailable");
    if (r.status === "NO" || r.status === "BAD") throw new ImapLoginFailed("login refused");
    throw new ImapError("login reply");
  }

  async status(mailbox = "INBOX"): Promise<MailboxStatus> {
    const r = await this.command(`STATUS ${quote(mailbox)} (UIDNEXT UNSEEN UIDVALIDITY)`);
    if (!r.ok) throw new ImapError("status failed");
    for (const u of r.untagged) {
      const m = /^\* STATUS .*\(([^()]*)\)\s*$/i.exec(u.text);
      if (!m) continue;
      const vals: Record<string, number> = {};
      const parts = m[1]!.trim().split(/\s+/);
      for (let i = 0; i + 1 < parts.length; i += 2) vals[parts[i]!.toUpperCase()] = Number(parts[i + 1]);
      const { UIDNEXT: uidnext, UNSEEN: unseen, UIDVALIDITY: uidvalidity } = vals;
      if ([uidnext, unseen, uidvalidity].every((n) => Number.isSafeInteger(n) && n! >= 0)) {
        return { uidnext: uidnext!, unseen: unseen!, uidvalidity: uidvalidity! };
      }
    }
    throw new ImapError("no status");
  }

  /** Read-only select, so nothing here marks mail as read. */
  async examine(mailbox = "INBOX"): Promise<void> {
    const r = await this.command(`EXAMINE ${quote(mailbox)}`);
    if (!r.ok) throw new ImapError("examine failed");
  }

  /** UID, flags and the From and Subject headers (BODY.PEEK, so \Seen is left alone) for UIDs from `fromUid` up. */
  async fetchHeaders(fromUid: number): Promise<FetchedMessage[]> {
    if (!Number.isSafeInteger(fromUid) || fromUid < 1) throw new ImapError("bad uid");
    const r = await this.command(`UID FETCH ${fromUid}:* (UID FLAGS BODY.PEEK[HEADER.FIELDS (FROM SUBJECT)])`);
    if (!r.ok) throw new ImapError("fetch failed");
    const out: FetchedMessage[] = [];
    for (const u of r.untagged) {
      const m = /^\* \d+ FETCH /i.exec(u.text);
      if (!m) continue;
      const [list] = parseItem(u.text, m[0].length, u.literals);
      if (!Array.isArray(list)) continue;
      let uid = 0;
      let flags: string[] = [];
      let header = "";
      for (let i = 0; i + 1 < list.length; i += 2) {
        const key = typeof list[i] === "string" ? (list[i] as string).toUpperCase() : "";
        const val = list[i + 1];
        if (key === "UID" && typeof val === "string") uid = Number(val);
        else if (key === "FLAGS" && Array.isArray(val)) flags = val.filter((f): f is string => typeof f === "string");
        else if (key.startsWith("BODY[")) {
          if (val instanceof Uint8Array) header = decodeHeaderBytes(val);
          else if (typeof val === "string") header = val;
        }
      }
      if (Number.isSafeInteger(uid) && uid > 0) out.push({ uid, flags, header });
    }
    return out;
  }

  async logout(): Promise<void> {
    try {
      await this.command("LOGOUT");
    } catch {
      /* the server may just hang up */
    }
    await this.close();
  }

  async close(): Promise<void> {
    if (this.closed) return;
    this.closed = true;
    try {
      this.reader.releaseLock();
    } catch {
      /* ignore */
    }
    try {
      this.writer.releaseLock();
    } catch {
      /* ignore */
    }
    try {
      await this.socket.close();
    } catch {
      /* ignore */
    }
  }
}

/** Parses one IMAP value starting at `i`: an atom (NIL is null), a "quoted" string, a literal placeholder,
 *  or a (list). Atoms keep bracketed sections whole, so BODY[HEADER.FIELDS (FROM SUBJECT)] is one atom. */
export function parseItem(s: string, i: number, literals: Uint8Array[]): [Item, number] {
  while (s[i] === " ") i++;
  const c = s[i];
  if (c === undefined) return [null, i];
  if (c === "(") {
    const list: Item[] = [];
    i++;
    for (;;) {
      while (s[i] === " ") i++;
      if (s[i] === ")") return [list, i + 1];
      if (s[i] === undefined) return [list, i];
      const [v, j] = parseItem(s, i, literals);
      list.push(v);
      i = j;
    }
  }
  if (c === '"') {
    let out = "";
    i++;
    while (i < s.length && s[i] !== '"') {
      if (s[i] === "\\" && i + 1 < s.length) i++;
      out += s[i];
      i++;
    }
    return [out, i + 1];
  }
  if (c === "\u0000") {
    const end = s.indexOf("\u0000", i + 1);
    const n = Number(s.slice(i + 1, end));
    return [literals[n] ?? new Uint8Array(0), end + 1];
  }
  let out = "";
  let depth = 0;
  while (i < s.length) {
    const ch = s[i]!;
    if (depth === 0 && (ch === " " || ch === "(" || ch === ")" || ch === "\u0000")) break;
    if (ch === "[") depth++;
    else if (ch === "]") depth = Math.max(0, depth - 1);
    out += ch;
    i++;
  }
  return [out.toUpperCase() === "NIL" ? null : out, i];
}
