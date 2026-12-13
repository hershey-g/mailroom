<p align="center">
  <img src="Assets/mailroom-icon.png" width="128" alt="Mailroom icon">
  <img src="Assets/dayroom-icon.png" width="128" alt="Dayroom icon">
</p>

<h1 align="center">Mailroom</h1>

<p align="center">Gmail, Outlook and iCloud Mail, mail and calendar, in one native Mac app.<br>
Free, open source, and <a href="https://hersheyg.com/?ref=github">built by Hersheyg</a>.</p>

<p align="center"><a href="https://github.com/hershey-g/mailroom/releases/latest/download/Mailroom.pkg"><b>Download the installer</b></a> &nbsp;·&nbsp; macOS 14 or later, Apple silicon and Intel</p>

---

Mailroom runs the real Gmail, Google Calendar and Outlook web apps, each in its own fast Mac window, and adds what a browser tab can't: a Dock badge, alerts for the mail that matters, and meeting reminders with a Join button. Because it's the real web app, Gmail add-ons and Outlook add-ins keep working.

## What you get

- **Every account in one place.** Gmail and Google Workspace, Microsoft 365 (work or school), Outlook.com and iCloud Mail. Switch accounts with the toolbar or Cmd-1, Cmd-2... One sign-in per account covers both mail and calendar.
- **Mail and Calendar side by side.** Switch with the toolbar or Option-Cmd-1 / Option-Cmd-2. Want Calendar as its own app with its own Dock icon? Turn on **Dayroom** in Settings and Mailroom installs it for you.
- **Alerts that matter.** Per account: only mail Gmail marks Important (or Outlook puts in Focused), all new mail, or off. Click an alert to open that email.
- **iCloud Mail.** Mail and Calendar from icloud.com. For the unread count, alerts and sign-in codes, paste an Apple app-specific password (made at account.apple.com) into Settings; it's kept in your Keychain. Meeting reminders don't cover iCloud calendars yet.
- **Meeting reminders** before each meeting (5 minutes by default, adjustable) and again when it starts, with **Join Zoom**, **Join Teams** or **Join Meet**.
- **Extensions** on macOS 15.4 and later: load your Safari web extensions and unpacked Chrome extensions. Most work; Chrome-only ones may not.
- **Unread count** on the Dock icon.
- **Links go where they should.** Zoom and Teams links open in their apps, other links in your default browser, calendar links in Calendar.
- PDF and image attachments preview in a window. Pop-out compose and printing work.
- Updates itself from GitHub Releases. Open at login if you like.

## Privacy

Everything runs on your Mac. You sign in on Google's, Microsoft's or Apple's own page, inside the app. No servers, no analytics, no tracking, and nothing is added to macOS Internet Accounts. Alerts and reminders read your mail and calendar with your own signed-in session, the same way the web apps do. For iCloud, the app talks straight to Apple's mail server with your app-specific password.

## Install

1. [Download the installer](https://github.com/hershey-g/mailroom/releases/latest/download/Mailroom.pkg) and open it.
2. Mailroom lands in Applications.
3. Open it and add your Gmail, Outlook or iCloud account. Allow notifications when asked.

## Build it yourself

Needs Xcode command line tools (Swift 6). No dependencies.

```sh
./build.sh --run        # build Mailroom (with Dayroom inside), install to ~/Applications, launch
./build.sh --release    # universal, Developer ID signed and notarized installer in dist/
```

Plain AppKit + SwiftUI around `WKWebView`. `Sources/IconArt.swift` draws the icons in code.

## Credits

Built by [Hersheyg](https://hersheyg.com/?ref=github). I build AI agents for businesses and share the tools I make for myself. More at [hersheyg.com/tools](https://hersheyg.com/tools?ref=github).

Not affiliated with Google, Microsoft or Apple. Gmail, Google Calendar, Outlook and iCloud are trademarks of their owners.

MIT License.
