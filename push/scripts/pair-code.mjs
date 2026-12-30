#!/usr/bin/env node
// Makes a one-time pairing code for the Mailroom iPhone app and stores its hash in D1.
//   npm run pair-code              -> remote D1 (the deployed Worker)
//   npm run pair-code -- --local   -> local D1 (wrangler dev)
// The code is shown once. Type it into Mailroom > Settings > Alerts > Pair. It works once, for 30 minutes.
import { createHash, randomBytes } from "node:crypto";
import { execFileSync } from "node:child_process";

const ALPHABET = "0123456789ABCDEFGHJKMNPQRSTVWXYZ";
const bytes = randomBytes(12);
let s = "";
for (const b of bytes) s += ALPHABET[b & 31];
const code = `${s.slice(0, 4)}-${s.slice(4, 8)}-${s.slice(8, 12)}`;
const normalized = code.replace(/-/g, "");
const hash = createHash("sha256").update("pair:" + normalized).digest("hex");
const expires = Date.now() + 30 * 60 * 1000;

const where = process.argv.includes("--local") ? "--local" : "--remote";
execFileSync(
  "npx",
  ["wrangler", "d1", "execute", "mailroom-push", where, "--command",
   `INSERT INTO pair_codes (code_hash, expires_at) VALUES ('${hash}', ${expires})`],
  { stdio: ["ignore", "ignore", "inherit"] },
);
console.log(`\nPairing code: ${code}\nValid for 30 minutes, one use.\n`);
