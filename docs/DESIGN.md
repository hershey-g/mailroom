# Design

Product principles are in [PRODUCT](PRODUCT.md). The iPhone layout and file map are in [`ios/README.md`](../ios/README.md).

## Mac UI

- One window. The web app fills it. A unified toolbar has Back, Forward, the Mail | Calendar switch, the account switch, Add Account and Reload.
- Show a switch only when there is something to switch.
- Every action has a menu item. Cmd-1... picks accounts, Option-Cmd-1 and 2 pick Mail or Calendar.
- Closing hides the window. Windows stay movable between desktops.
- Settings tabs: Accounts, Reminders, Extensions, General. Tabs and rows show only where they apply.
- Native controls and SF Symbols. Icons are drawn in code with no provider marks.

## Copy

- Plain and short. Name the provider the user is signing in to.
- Say what happens next, such as "This signs it out on this Mac. Nothing changes in your Google account."
- "Built by Hersheyg" links to the home page.

## Architecture

- One Swift codebase builds both Mac apps. `HGService` in Info.plist decides Mailroom or Dayroom. `build.sh` makes the bundles. There is no Xcode project for the Mac.
- `AccountStore` keeps accounts in a preferences suite both apps share, and tells the other app when it changes.
- Each account has its own `WKWebsiteDataStore`, and one long-lived `WebPane` per account and service.
- Background data comes from the signed-in session: Gmail's Atom feed, the calendar page's API, and Outlook routes with fallbacks (`Outlook.swift`). iCloud mail uses read-only IMAP with an app-specific password in the Keychain.
- `Links.swift` is the one place for what stays in the app and what opens outside. Hosts match on whole labels. iOS has its own `Links.swift`, so change both when a rule applies to both.
- `Updater.swift` checks GitHub Releases and opens only signed, notarized installers. Personal builds never update.

## iPhone and push server

```
iPhone app <-> push Worker (Cloudflare, D1)
Gmail -> Pub/Sub -> Worker -> APNs
Outlook -> Microsoft Graph -> Worker -> APNs
iCloud  <- Worker polls IMAP every minute -> APNs
```

- The app pairs with a one-time code and then uses a per-device secret.
- Errors are short JSON codes, `{"error":"code"}`. The app turns them into messages, so change both sides together.
- Schema changes are new files in `push/migrations/`. Don't edit old ones (inferred, please confirm).
- iCloud sign-in name rules match on the Mac, iPhone and server. Change them together.
- Alert filters differ on purpose. The Mac has per-account modes. iPhone alerts are on or off, with Primary, Focused or Inbox fixed by the server.
- No tokens, passwords or message content in logs.

## Habits

- Comments say why, often with the failure that led there.
- When an outside page or route fails, fall back quietly and keep the last good state.
