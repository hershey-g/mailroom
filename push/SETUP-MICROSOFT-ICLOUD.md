# Outlook and iCloud alerts

Adds real-time iPhone alerts for Outlook (Microsoft) and iCloud Mail accounts next to Gmail.
Do `ios/SETUP.md` steps 1 to 5 first. Replace `push.hersheyg.app` with your push server address.

```
Outlook:  new inbox mail  ->  Microsoft Graph  ->  push.hersheyg.app/graph  ->  APNs  ->  iPhone
iCloud:   push server checks imap.mail.me.com every minute  ->  APNs  ->  iPhone
```

## 1. Microsoft app registration

1. Open https://entra.microsoft.com and sign in with any Microsoft account you control.
2. **Applications > App registrations > New registration.**
   - Name: `Mailroom Push`
   - Supported account types: **Accounts in any organizational directory and personal Microsoft accounts**
   - Redirect URI: platform **Web**, address:
     ```
     https://push.hersheyg.app/oauth/microsoft/callback
     ```
   - Register.
3. On **Overview**, copy the **Application (client) ID**.
4. **Certificates & secrets > Client secrets > New client secret.** Description `mailroom-push`, expiry 24 months. Add.
   Copy the **Value** right away (not the Secret ID). It is shown once.
   Put a reminder in your calendar to make a new one before it expires.
5. **API permissions > Add a permission > Microsoft Graph > Delegated permissions.** Tick:
   - `Mail.ReadBasic`
   - `User.Read`
   - `offline_access`

   Add permissions. `User.Read` may already be there.

`Mail.ReadBasic` reads sender, subject and read/Focused flags. It can't read message bodies or attachments.

### Work and school accounts

Some companies only let their IT admin approve apps. Then Microsoft shows "Need admin approval" and Mailroom says access wasn't allowed.
The admin can approve it once for the whole company by opening this link (their tenant id and your client id):

```
https://login.microsoftonline.com/TENANT_ID/adminconsent?client_id=CLIENT_ID
```

Personal accounts (outlook.com, hotmail.com, live.com) never need this.

## 2. Secrets, database and deploy

```bash
cd push
npx wrangler secret put MS_CLIENT_ID          # Application (client) ID from step 1.3
npx wrangler secret put MS_CLIENT_SECRET      # secret Value from step 1.4

# Adds the provider, Outlook subscription and iCloud columns (migrations/0002_providers.sql, 0003_imap_user.sql).
npx wrangler d1 migrations apply mailroom-push --remote

npx wrangler deploy
```

Check that Microsoft can reach the server. This should print `hello`:

```bash
curl -X POST 'https://push.hersheyg.app/graph?validationToken=hello'
```

The deploy also sets three cron triggers (see `wrangler.toml`):

- every minute: check iCloud inboxes
- every 6 hours: renew Outlook subscriptions (Microsoft drops them after about 3 days)
- daily: renew Gmail watches and clean up

## 3. iCloud app-specific password (each person, on their own)

iCloud Mail has no push for other apps, so the server signs in over IMAP with an app-specific password.
Two-factor authentication must be on for the Apple Account.

1. Go to https://account.apple.com and sign in.
2. **Sign-In and Security > App-Specific Passwords.**
3. Tap **+**, name it `Mailroom`, then **Create**. Enter your Apple Account password if asked.
4. Copy the password. It looks like `abcd-efgh-ijkl-mnop`.
5. In Mailroom, open **Settings**, tap the iCloud account and paste it.

The server keeps it encrypted and only reads From and Subject. Mail stays unread.
Changing your Apple Account password cancels every app-specific password. Mailroom then shows "iCloud alerts paused". Make a new one and paste it in.

## What to expect

- **Outlook:** alerts only for unread mail in the **Focused** inbox. The badge counts unread Focused mail.
- **iCloud:** alerts can be up to a minute late. The badge counts unread mail in the inbox.
- More than 3 new emails at once arrive as one summary, same as Gmail.
- "Alerts paused" for Outlook: Microsoft access ended (password change, or removed in account settings). Tap **Connect alerts** again.
- "iCloud alerts paused": iCloud refused the password 3 times in a row. Enter a new app-specific password.

## Troubleshooting

- `npx wrangler tail` shows the Worker's log. No tokens, passwords or message content are logged.
- Outlook connect says it didn't finish: check the redirect URI in step 1.2 matches exactly, and that `MS_CLIENT_SECRET` is the secret **Value**.
- No Outlook alerts: run the `curl` check above. Microsoft has to reach `/graph` from the internet.
