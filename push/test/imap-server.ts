// An in-memory IMAP server behind a fake TLS socket, enough for the iCloud poller:
// LOGIN, STATUS, EXAMINE/SELECT, UID FETCH (UID FLAGS BODY.PEEK[HEADER.FIELDS (FROM SUBJECT)]), LOGOUT.
// Replies go out in small chunks so the client's buffering and literal handling get exercised.

export interface FakeMessage {
  uid: number;
  seen?: boolean;
  from: string;
  subject: string;
  /** Overrides the header bytes (for raw 8-bit headers). */
  raw?: Uint8Array;
}

export interface FakeMailbox {
  password: string;
  uidvalidity: number;
  uidnext: number;
  messages: FakeMessage[];
}

const te = new TextEncoder();
const td = new TextDecoder();

function unquote(s: string): string {
  return s.replace(/^"(.*)"$/, "$1").replace(/\\(["\\])/g, "$1");
}

export class FakeImapServer {
  users = new Map<string, FakeMailbox>();
  /** Every command line received, passwords included (tests check they never leak elsewhere). */
  lines: string[] = [];
  connections = 0;
  open = 0;
  maxOpen = 0;
  /** Bytes per enqueued chunk. */
  chunk = 7;
  /** Never send the greeting (simulates a stalled server). */
  hang = false;
  /** Milliseconds to wait before greeting. */
  delayMs = 0;
  /** When set, every LOGIN gets this tagged reply (after the tag), e.g. "NO [UNAVAILABLE] Try later". */
  loginReply: string | null = null;

  add(email: string, box: Partial<FakeMailbox> = {}): FakeMailbox {
    const b: FakeMailbox = { password: "abcd-efgh-ijkl-mnop", uidvalidity: 7, uidnext: 101, messages: [], ...box };
    this.users.set(email, b);
    return b;
  }

  /** Delivers a message to the mailbox, taking the next UID. */
  deliver(email: string, m: Omit<FakeMessage, "uid">): FakeMessage {
    const b = this.users.get(email)!;
    const msg = { ...m, uid: b.uidnext++ };
    b.messages.push(msg);
    return msg;
  }

  connect = (address: unknown, options: unknown) => {
    void address;
    void options;
    this.connections++;
    this.open++;
    this.maxOpen = Math.max(this.maxOpen, this.open);
    let controller!: ReadableStreamDefaultController<Uint8Array>;
    let closed = false;
    let user: FakeMailbox | null = null;
    const server = this;
    const close = () => {
      if (closed) return;
      closed = true;
      server.open--;
      try {
        controller.close();
      } catch {
        /* already closed */
      }
    };
    const out = (data: string | Uint8Array) => {
      if (closed) return;
      const bytes = typeof data === "string" ? te.encode(data) : data;
      for (let i = 0; i < bytes.length; i += server.chunk) controller.enqueue(bytes.slice(i, i + server.chunk));
    };
    const readable = new ReadableStream<Uint8Array>({
      start(c) {
        controller = c;
        if (server.hang) return;
        setTimeout(() => out("* OK [CAPABILITY IMAP4rev1 AUTH=PLAIN] iCloud IMAP ready\r\n"), server.delayMs);
      },
    });
    let buf = "";
    const handle = (line: string) => {
      server.lines.push(line);
      const m = /^(\S+) (UID FETCH|\S+)\s*(.*)$/i.exec(line);
      if (!m) return out("* BAD what\r\n");
      const [, tag, cmd, rest] = m as unknown as [string, string, string, string];
      switch (cmd.toUpperCase()) {
        case "LOGIN": {
          if (server.loginReply) return out(`${tag} ${server.loginReply}\r\n`);
          const args = /^("(?:[^"\\]|\\.)*"|\S+) ("(?:[^"\\]|\\.)*"|\S+)$/.exec(rest);
          const box = args ? server.users.get(unquote(args[1]!)) : undefined;
          if (box && args && unquote(args[2]!) === box.password) {
            user = box;
            return out(`${tag} OK [CAPABILITY IMAP4rev1] LOGIN completed\r\n`);
          }
          return out(`${tag} NO [AUTHENTICATIONFAILED] Authentication failed.\r\n`);
        }
        case "STATUS": {
          if (!user) return out(`${tag} NO not authenticated\r\n`);
          const unseen = user.messages.filter((x) => !x.seen).length;
          return out(`* STATUS "INBOX" (UIDNEXT ${user.uidnext} UNSEEN ${unseen} UIDVALIDITY ${user.uidvalidity})\r\n${tag} OK STATUS completed\r\n`);
        }
        case "EXAMINE":
        case "SELECT": {
          if (!user) return out(`${tag} NO not authenticated\r\n`);
          return out(
            `* ${user.messages.length} EXISTS\r\n* 0 RECENT\r\n* FLAGS (\\Answered \\Flagged \\Deleted \\Seen \\Draft)\r\n` +
              `* OK [UIDVALIDITY ${user.uidvalidity}] UIDs valid\r\n* OK [UIDNEXT ${user.uidnext}] Predicted next UID\r\n${tag} OK [READ-ONLY] EXAMINE completed\r\n`,
          );
        }
        case "UID FETCH": {
          if (!user) return out(`${tag} NO not authenticated\r\n`);
          const r = /^(\d+):\*/.exec(rest);
          const from = Number(r?.[1] ?? "1");
          let list = user.messages.filter((x) => x.uid >= from);
          // RFC 3501: n:* always includes the highest UID, even when n is past it.
          if (!list.length && user.messages.length) list = [user.messages[user.messages.length - 1]!];
          for (const msg of list) {
            const seq = user.messages.indexOf(msg) + 1;
            const header = msg.raw ?? te.encode(`From: ${msg.from}\r\nSubject: ${msg.subject}\r\n\r\n`);
            const flags = msg.seen ? "(\\Seen)" : "()";
            // Alternate item order like real servers do.
            if (msg.uid % 2) out(`* ${seq} FETCH (UID ${msg.uid} FLAGS ${flags} BODY[HEADER.FIELDS (FROM SUBJECT)] {${header.length}}\r\n`);
            else out(`* ${seq} FETCH (FLAGS ${flags} UID ${msg.uid} BODY[HEADER.FIELDS ("FROM" "SUBJECT")] {${header.length}}\r\n`);
            out(header);
            out(")\r\n");
          }
          return out(`${tag} OK UID FETCH completed\r\n`);
        }
        case "LOGOUT":
          out(`* BYE logging out\r\n${tag} OK LOGOUT completed\r\n`);
          return close();
        default:
          return out(`${tag} BAD unknown command\r\n`);
      }
    };
    const writable = new WritableStream<Uint8Array>({
      write(chunk) {
        buf += td.decode(chunk);
        for (let i = buf.indexOf("\r\n"); i >= 0; i = buf.indexOf("\r\n")) {
          const line = buf.slice(0, i);
          buf = buf.slice(i + 2);
          handle(line);
        }
      },
    });
    return {
      readable,
      writable,
      opened: Promise.resolve({}),
      closed: Promise.resolve(),
      close: async () => close(),
    };
  };
}
