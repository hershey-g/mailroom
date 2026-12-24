---
name: verify
description: Prove a Mailroom change works. Push server end to end on Linux; Mac and iPhone apps need a Mac.
---

# Verify

| Changed | Can check on Linux? |
|---|---|
| `push/` | Yes: typecheck, tests, bundle, local server |
| `Sources/`, `Tools/`, `build.sh`, `Installer/`, `Resources/` | No. Needs a Mac |
| `ios/` | No. Needs a Mac with Xcode, and a phone for alerts |

## Push server

Needs Node and npm (ran on Node 24). No secrets or Cloudflare login. npm may warn about install scripts.

```sh
cd push
npm ci
npm run typecheck                                  # pass: no errors
npm test                                           # pass: all green (130 on 2026-12-24)
npx wrangler deploy --dry-run --outdir "$(mktemp -d)"   # pass: ends "--dry-run: exiting now."
```

Then drive the real Worker against a local database. Run this as one script, from `push/`:

```sh
export WRANGLER_SEND_METRICS=false
T=$(mktemp -d)
free() { node -e 'const s=require("net").createServer().listen(0,"localhost",()=>{console.log(s.address().port);s.close()})'; }
PORT=$(free); IPORT=$(free); B=http://localhost:$PORT
CI=true npx wrangler d1 migrations apply mailroom-push --local
setsid npx wrangler dev --local --ip localhost --port $PORT --inspector-port $IPORT \
  --var TOKEN_KEY:$(openssl rand -base64 32) --var GOOGLE_CLIENT_ID:fake --var GOOGLE_CLIENT_SECRET:fake \
  --var PUBLIC_URL:$B > $T/dev.log 2>&1 &
PID=$!
trap 'kill -- -$PID' EXIT
for i in $(seq 60); do curl -sf $B/ >/dev/null && break; sleep 0.5; done
c() { curl -s -m 10 -w ' [%{http_code}]\n' "$@"; }

c $B/                                              # Mailroom push server [200]
c -X POST "$B/graph?validationToken=hello"         # hello [200]
c -X POST $B/pubsub -d '{}'                        # unauthorized [401]
c -X POST $B/v1/devices -d '{}'                    # unauthorized [401]

CODE=$(npm run pair-code -- --local | sed -n 's/^Pairing code: //p')
R=$(curl -s -m 10 -X POST $B/v1/pair -d "{\"code\":\"$CODE\",\"name\":\"verify\"}")
ID=$(echo "$R" | node -pe 'JSON.parse(require("fs").readFileSync(0)).deviceId')
SEC=$(echo "$R" | node -pe 'JSON.parse(require("fs").readFileSync(0)).secret')
A="authorization: Bearer $ID.$SEC"
c -X POST $B/v1/pair -d "{\"code\":\"$CODE\"}"     # reused code: bad_code [403]
c -X POST $B/v1/devices -H "$A" -d '{"accounts":[{"email":"demo@example.com","label":"Demo","provider":"google"}]}'
# status "not_connected", badge 0 [200]
c -X POST $B/v1/connect -H "$A" -d '{"email":"demo@example.com"}'   # a url on $B [200]
c -X POST $B/v1/icloud -H "$A" -d '{"email":"bad"}'                 # bad_email [400]
c -X DELETE $B/v1/devices/$ID -H "$A"              # [204]
c -X POST $B/v1/devices -H "$A" -d '{}'            # unauthorized [401]
```

## Gotchas

- For a new route or behavior, add a call above and a test in `push/test/`.
- Never use `--remote`, `npm run db:migrate`, `npm run deploy` or `wrangler secret`. They touch the live service.
- `npm run pair-code` without `-- --local` writes to the remote database.
- Killing only the `npx` process leaves the server running. Hence `setsid` and the group kill.
- Local data stays in `push/.wrangler/` (ignored by git). Failed pair attempts are rate limited and persist there.
- Local dev does not fire cron jobs. Leave it that way: with connected accounts they call real providers.
- Do not send a real address and password to `/v1/icloud`. It signs in to Apple.

## Not provable this way

- Real Google, Microsoft or iCloud sign-in, real Pub/Sub or Graph pushes, APNs delivery. Tests use fakes. These need real credentials and a phone. See [`ios/SETUP.md`](../../../ios/SETUP.md).
- The Mac app. There are no Mac tests in the repo. Not run for this recipe:
  - On a Mac with Swift 6, `./build.sh` should build into `build/` with no errors or warnings. Then open the app and try the change.
  - `--install` and `--run` replace installed apps, and `--run` quits the running one. `--personal --install` also deletes old copies.
  - `--release` needs signing certificates and notarizes. Every run deletes `build/` first.
  - Alerts, reminders and sign-in need a real signed-in account.
- The iPhone app. Not run for this recipe. See [`ios/README.md`](../../../ios/README.md) for the build.

Report what you did not check.
