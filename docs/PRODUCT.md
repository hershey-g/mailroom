# Product

Features and install steps are in the [README](../README.md). The iPhone app is in [`ios/README.md`](../ios/README.md).

## Who it is for

- Mac users with one or more Gmail, Google Workspace, Microsoft 365, Outlook.com or iCloud Mail accounts who want them out of a browser tab.
- The Mac app is free, open source (MIT) and public.
- The iPhone app is a personal build on TestFlight, with a push server you set up yourself.
- It also showcases Hersheyg's work: "Built by Hersheyg" credits link to the site (inferred, please confirm).

## What it does

- Runs the real Gmail, Google Calendar, Outlook and iCloud web apps in native windows, each account signed in on its own.
- Adds what a tab can't: unread badge, alerts, meeting reminders with a Join button, sign-in code copy, attachment preview, web extensions.
- Optionally splits Calendar into its own app, Dayroom.
- On iPhone, sends new-mail alerts through your own push server.

## What it does not do

- It is not a mail client of its own. It does not replace the web apps' reading or writing screens.
- No analytics, no tracking, and no shared hosted service for users (inferred, please confirm). Nothing is added to macOS Internet Accounts.
- The Mac app needs no server. The iPhone alerts do (see [DESIGN](DESIGN.md)).
- No meeting reminders for iCloud calendars yet.
- Not affiliated with Google, Microsoft or Apple. Icons avoid their marks.

## Principles that decide trade-offs

1. **The real web app wins.** Add-ons and add-ins keep working. Add around the page, don't rebuild it.
2. **Stay on the device.** Read mail and calendar with the user's own signed-in session. A server is used only where a phone can't do the job (inferred, please confirm).
3. **Ask for the least.** `gmail.metadata` and `Mail.ReadBasic` on the server, so it can't read Gmail or Outlook message bodies. iCloud checks never mark mail read.
4. **Alerts that matter.** Gmail and Outlook default to Primary or Focused only. Each account can change or turn off its alerts.
5. **Don't get in the way.** Closing the window keeps alerts running. Background prompts wait until you are using the app.
6. **Never lose a sign-in or account.** Accounts stay apart, and entries from a newer build are kept, not dropped.
7. **No third-party libraries in the apps.** Plain AppKit, SwiftUI and WKWebView.
8. **Best effort is fine for page tricks, if it fails quietly.** If a provider changes its page, the user can still click through by hand (inferred, please confirm).
