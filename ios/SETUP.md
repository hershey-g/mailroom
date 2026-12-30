# Mailroom for iPhone: one-time setup

Everything you do once to get the iPhone app on TestFlight with real-time Gmail alerts. About an hour.
Outlook and iCloud alerts need a little more on the server: [`../push/SETUP-MICROSOFT-ICLOUD.md`](../push/SETUP-MICROSOFT-ICLOUD.md).
Replace `PROJECT_ID` with your Google Cloud project id and `push.hersheyg.app` with the address you pick for the push server.

What you end up with:

```
Gmail  ->  Pub/Sub topic  ->  push.hersheyg.app/pubsub (Cloudflare Worker)  ->  APNs  ->  iPhone
```

## 1. Google Cloud project and the Gmail API

```sh
gcloud auth login
gcloud projects create PROJECT_ID --name="Mailroom Push"
gcloud config set project PROJECT_ID
# Pub/Sub needs a billing account on the project. Usage stays inside the free tier.
gcloud billing accounts list
gcloud billing projects link PROJECT_ID --billing-account=XXXXXX-XXXXXX-XXXXXX
gcloud services enable gmail.googleapis.com pubsub.googleapis.com
```

## 2. OAuth consent screen and web client

In the console: https://console.cloud.google.com/auth/overview?project=PROJECT_ID

1. **Get started.** App name `Mailroom Push`, your support email. Audience **External**. Contact email. Create.
2. **Data access > Add or remove scopes.** Add `https://www.googleapis.com/auth/gmail.metadata` (paste it into "Manually add scopes"). Save.
   This is the smallest Gmail scope that can watch the inbox, read history, labels and unread counts, and read the From and Subject headers. It can't read message bodies.
3. **Audience > Publish app**, so the status is **In production**. Leave it unverified. That's fine for personal use (up to 100 users) and avoids the 7-day refresh token expiry that "Testing" has.
   When you connect an account, Google shows "Google hasn't verified this app". Tap **Advanced**, then **Go to Mailroom Push (unsafe)**.
4. **Clients > Create client.** Type **Web application**, name `Mailroom Push`. Authorized redirect URI:
   ```
   https://push.hersheyg.app/oauth/callback
   ```
   Create, then copy the **Client ID** and **Client secret** for step 5.

Google Workspace accounts: if the Workspace admin limits third-party apps, allow this one in the Admin console under
**Security > Access and data control > API controls > Manage third-party app access > Configure new app**, search by the Client ID, and set it to **Trusted**. If you're the admin, doing this also removes the "unverified" screen for that domain.

## 3. Pub/Sub topic and push subscription

```sh
gcloud pubsub topics create mailroom-gmail

# Gmail publishes to the topic as this Google-owned account.
gcloud pubsub topics add-iam-policy-binding mailroom-gmail \
  --member=serviceAccount:gmail-api-push@system.gserviceaccount.com \
  --role=roles/pubsub.publisher

# The account Pub/Sub signs its push requests as. The Worker only accepts tokens for this account.
gcloud iam service-accounts create mailroom-push --display-name="Mailroom push sender"

# Let Pub/Sub mint tokens for it (needed on projects made before April 2021, harmless otherwise).
PROJECT_NUMBER=$(gcloud projects describe PROJECT_ID --format='value(projectNumber)')
gcloud iam service-accounts add-iam-policy-binding mailroom-push@PROJECT_ID.iam.gserviceaccount.com \
  --member=serviceAccount:service-$PROJECT_NUMBER@gcp-sa-pubsub.iam.gserviceaccount.com \
  --role=roles/iam.serviceAccountTokenCreator

# Push subscription with OIDC auth. It retries until the Worker is up, so order with step 5 doesn't matter.
gcloud pubsub subscriptions create mailroom-gmail-push \
  --topic=mailroom-gmail \
  --push-endpoint=https://push.hersheyg.app/pubsub \
  --push-auth-service-account=mailroom-push@PROJECT_ID.iam.gserviceaccount.com \
  --push-auth-token-audience=https://push.hersheyg.app/pubsub \
  --ack-deadline=60 \
  --message-retention-duration=1h \
  --min-retry-delay=10s --max-retry-delay=600s \
  --expiration-period=never
```

## 4. APNs key

1. https://developer.apple.com/account/resources/identifiers/list : **+ > App IDs > App**. Description `Mailroom iOS`, explicit Bundle ID `com.hersheyg.mailroom.ios`, tick **Push Notifications**. Register.
   (Xcode's automatic signing can also make this, but making it here first avoids a failed first archive.)
2. https://developer.apple.com/account/resources/authkeys/add : name `Mailroom Push`, tick **Apple Push Notifications service (APNs)**, Configure: environment **Sandbox & Production**. Continue, Register.
3. **Download** `AuthKey_XXXXXXXXXX.p8` (Apple lets you download it once) and note the **Key ID**. Team ID is `3L9KVW55SQ`.

## 5. Deploy the Worker

```sh
cd push
npm install
npx wrangler login

npx wrangler d1 create mailroom-push
# Paste the printed database_id into wrangler.toml ([[d1_databases]] database_id).
```

Edit `push/wrangler.toml`:

- `PUBLIC_URL = "https://push.hersheyg.app"`
- `GOOGLE_PUBSUB_TOPIC = "projects/PROJECT_ID/topics/mailroom-gmail"`
- `PUBSUB_SERVICE_ACCOUNT = "mailroom-push@PROJECT_ID.iam.gserviceaccount.com"`
- uncomment `routes = [{ pattern = "push.hersheyg.app", custom_domain = true }]` (the zone must be on Cloudflare)

Then:

```sh
npx wrangler d1 migrations apply mailroom-push --remote

# 32 random bytes. Keep a copy in your password manager: without it, stored Google access can't be read
# and every account needs Connect alerts again.
openssl rand -base64 32 | tee /dev/tty | npx wrangler secret put TOKEN_KEY

npx wrangler secret put GOOGLE_CLIENT_ID          # from step 2
npx wrangler secret put GOOGLE_CLIENT_SECRET      # from step 2
npx wrangler secret put APNS_KEY_ID               # from step 4
npx wrangler secret put APNS_KEY_P8 < ~/Downloads/AuthKey_XXXXXXXXXX.p8

npx wrangler deploy
curl https://push.hersheyg.app/                    # prints: Mailroom push server
```

`APNS_ENV` in wrangler.toml stays `production`. TestFlight builds use production APNs. Debug builds run from Xcode
tell the server they're `development`, and the server uses the sandbox host for them.

Make a pairing code whenever you need one (one use, 30 minutes):

```sh
npm run pair-code
```

## 6. App Store Connect app record

https://appstoreconnect.apple.com/apps : **+ > New App**

- Platform **iOS**
- Name: must be unique on the App Store, so use something like `Mailroom by Hersheyg`. The name under the icon on your phone stays **Mailroom**.
- Primary language English (U.S.), Bundle ID `com.hersheyg.mailroom.ios`, SKU `mailroom-ios`, User Access **Full Access**.

Then **TestFlight > Internal Testing > +**, make a group (`Me`), and add yourself. Internal testers need no review.

## 7. Build and upload to TestFlight

On your Mac, with Xcode signed in to the team (Xcode > Settings > Accounts):

```sh
brew install xcodegen
cd ios
xcodegen                     # makes Mailroom.xcodeproj from project.yml

BUILD=$(date +%Y%m%d%H%M)    # every upload needs a higher build number
xcodebuild -project Mailroom.xcodeproj -scheme Mailroom -configuration Release \
  -destination 'generic/platform=iOS' \
  -archivePath build/Mailroom.xcarchive \
  -allowProvisioningUpdates \
  CURRENT_PROJECT_VERSION=$BUILD \
  archive

cat > build/ExportOptions.plist <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>method</key><string>app-store-connect</string>
  <key>teamID</key><string>3L9KVW55SQ</string>
  <key>signingStyle</key><string>automatic</string>
  <key>destination</key><string>upload</string>
</dict>
</plist>
PLIST

# Signs for distribution (aps-environment becomes production) and uploads to App Store Connect.
xcodebuild -exportArchive \
  -archivePath build/Mailroom.xcarchive \
  -exportOptionsPlist build/ExportOptions.plist \
  -exportPath build/export \
  -allowProvisioningUpdates
```

Prefer a file to upload by hand? Set `destination` to `export`, run the same command, and drag
`build/export/Mailroom.ipa` into **Transporter** (Mac App Store), or:

```sh
xcrun altool --upload-app -t ios -f build/export/Mailroom.ipa \
  --apiKey YOUR_ASC_KEY_ID --apiIssuer YOUR_ASC_ISSUER_ID   # App Store Connect API key in ~/.appstoreconnect/private_keys/
```

The build shows in TestFlight after processing (5 to 15 minutes). Encryption export compliance is already answered in Info.plist.

## 8. On the iPhone

1. Install **TestFlight**, accept the invite, install Mailroom.
2. Add your accounts and sign in to each one (each has its own sign-in, so work and personal never mix).
3. **Settings > Alerts**: check the server address, type the code from `npm run pair-code`, tap **Pair**, allow notifications.
4. Tap **Connect alerts** under each Google or Microsoft account and sign in to that account on Google's or Microsoft's page.
   For an iCloud account, tap **Turn on alerts**, make an app-specific password at account.apple.com (Sign-In and Security), paste it and tap **Turn on**.
5. Send yourself a test email to that account. The alert shows the sender, the account label and the subject. Tap it to open the conversation.

## When something's off

- `npx wrangler tail` shows the Worker's log (no tokens or message content is ever logged).
- "Alerts paused" on the phone: Google or Microsoft revoked access (password change, or removed in account settings). Tap **Reconnect alerts**. For iCloud, the app-specific password was revoked: make a new one and tap **Enter new password**.
- No alerts at all: check the subscription in the Cloud console (Pub/Sub > Subscriptions > mailroom-gmail-push > Metrics). 401s there mean the audience or service account in wrangler.toml doesn't match step 3.
