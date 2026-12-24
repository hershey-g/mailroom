// Just enough MIME header handling for alerts: unfolding, picking From/Subject, and RFC 2047 encoded-words.

function latin1(bytes: Uint8Array): string {
  let s = "";
  for (let i = 0; i < bytes.length; i++) s += String.fromCharCode(bytes[i]!);
  return s;
}

/** Bytes in the named charset to text. UTF-8 and ISO-8859-1 always work; others if the runtime knows them,
 *  else read as Latin-1 so nothing throws. */
export function decodeCharset(bytes: Uint8Array, charset: string): string {
  const cs = charset.toLowerCase().split("*")[0]!.trim(); // RFC 2231 language suffix: utf-8*en
  if (cs === "utf-8" || cs === "utf8") return new TextDecoder("utf-8").decode(bytes);
  if (cs === "iso-8859-1" || cs === "latin1" || cs === "us-ascii" || cs === "ascii" || cs === "iso8859-1") return latin1(bytes);
  try {
    return new TextDecoder(cs).decode(bytes);
  } catch {
    return latin1(bytes);
  }
}

/** Raw header bytes: UTF-8 when valid (RFC 6532), otherwise Latin-1. */
export function decodeHeaderBytes(bytes: Uint8Array): string {
  try {
    return new TextDecoder("utf-8", { fatal: true, ignoreBOM: false }).decode(bytes);
  } catch {
    return latin1(bytes);
  }
}

function base64Bytes(s: string): Uint8Array {
  const clean = s.replace(/[^A-Za-z0-9+/]/g, "");
  const padded = clean + "=".repeat((4 - (clean.length % 4)) % 4);
  const bin = atob(padded);
  const out = new Uint8Array(bin.length);
  for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
  return out;
}

function qBytes(s: string): Uint8Array {
  const out: number[] = [];
  for (let i = 0; i < s.length; i++) {
    const c = s[i]!;
    if (c === "_") out.push(0x20);
    else if (c === "=" && /^[0-9A-Fa-f]{2}$/.test(s.slice(i + 1, i + 3))) {
      out.push(parseInt(s.slice(i + 1, i + 3), 16));
      i += 2;
    } else out.push(c.charCodeAt(0) & 0xff);
  }
  return new Uint8Array(out);
}

const WORD = /=\?([^?\s]+)\?([BbQq])\?([^?\s]*)\?=/g;

/** Decodes RFC 2047 encoded-words (B and Q). Whitespace between two encoded-words is dropped, and adjacent words
 *  in the same charset are joined as bytes first, so a UTF-8 character split across two words survives. */
export function decodeWords(input: string): string {
  let out = "";
  let last = 0;
  let pending: { charset: string; bytes: number[] } | null = null;
  const flush = () => {
    if (pending) out += decodeCharset(new Uint8Array(pending.bytes), pending.charset);
    pending = null;
  };
  for (const m of input.matchAll(WORD)) {
    const between = input.slice(last, m.index);
    const adjacent = pending !== null && /^\s*$/.test(between);
    if (!adjacent) {
      flush();
      out += between;
    }
    let bytes: Uint8Array;
    try {
      bytes = /b/i.test(m[2]!) ? base64Bytes(m[3]!) : qBytes(m[3]!);
    } catch {
      flush();
      out += m[0];
      last = m.index! + m[0].length;
      continue;
    }
    const charset = m[1]!.toLowerCase().split("*")[0]!;
    const p = pending as { charset: string; bytes: number[] } | null;
    if (p && p.charset === charset) p.bytes.push(...bytes);
    else {
      flush();
      pending = { charset, bytes: Array.from(bytes) };
    }
    last = m.index! + m[0].length;
  }
  flush();
  return out + input.slice(last);
}

/** Header fields by lower-case name, unfolded. Only the first of each name is kept. */
export function parseHeaders(text: string): Record<string, string> {
  const out: Record<string, string> = {};
  const unfolded = text.replace(/\r?\n[ \t]+/g, " ");
  for (const line of unfolded.split(/\r?\n/)) {
    const m = /^([!-9;-~]+):[ \t]*(.*)$/.exec(line);
    if (!m) continue;
    const name = m[1]!.toLowerCase();
    if (!(name in out)) out[name] = m[2]!.trim();
  }
  return out;
}
