import UIKit
import WebKit

/// Which links stay in the app, which go to another pane or app, and which open outside.
/// Same rules as the Mac app's Links.swift: whole-label host matching, a fixed scheme allowlist,
/// and only trusted frames or a real tap may send someone outside the app.
enum Links {
    /// True for the domain itself or a real subdomain of it (never "evil-google.com").
    static func host(_ url: URL, is domain: String) -> Bool {
        var h = url.host?.lowercased() ?? ""
        if h.hasSuffix(".") { h.removeLast() }
        return h == domain || h.hasSuffix("." + domain)
    }

    static func isWeb(_ url: URL) -> Bool { ["http", "https"].contains(url.scheme?.lowercased() ?? "") }
    static func isInternal(_ url: URL) -> Bool { ["about", "blob", "data", "javascript"].contains(url.scheme?.lowercased() ?? "") }

    // MARK: Providers

    static let outlookHosts: Set<String> = ["outlook.office.com", "outlook.office365.com", "outlook.live.com"]

    static func isOutlookHost(_ url: URL) -> Bool {
        outlookHosts.contains(url.host?.lowercased() ?? "")
    }

    /// Any iCloud host (www.icloud.com, setup.icloud.com...), whole labels only.
    static func isICloud(_ url: URL) -> Bool { host(url, is: "icloud.com") }

    /// Which pane a provider URL belongs in, if any.
    static func service(for url: URL) -> Service? {
        guard isWeb(url) else { return nil }
        let h = url.host?.lowercased() ?? ""
        if h == "www.icloud.com" || h == "icloud.com" {
            // iCloud Mail and Calendar are paths on one host. Other iCloud apps (Photos, Drive) are not a pane.
            let p = url.path.lowercased()
            if p == "/mail" || p.hasPrefix("/mail/") { return .mail }
            if p == "/calendar" || p.hasPrefix("/calendar/") { return .calendar }
            return nil
        }
        if h == "mail.google.com" { return .mail }
        if h == "calendar.google.com" { return .calendar }
        if outlookHosts.contains(h) {
            let p = url.path.lowercased()
            if p.hasPrefix("/calendar") || p.contains("/calendar/") { return .calendar }
            return .mail
        }
        return nil
    }

    /// Same, for one account. iCloud pages only count in iCloud accounts and the other way round,
    /// so an iCloud share link in Gmail still opens in Safari, and a Gmail link in iCloud Mail does too.
    static func service(for url: URL, provider: Provider) -> Service? {
        guard let s = service(for: url) else { return nil }
        return (provider == .icloud) == isICloud(url) ? s : nil
    }

    /// Sign-in pages for Google and Microsoft. These stay in the app.
    static func isAuth(_ url: URL) -> Bool {
        let h = url.host?.lowercased() ?? ""
        let exact: Set<String> = [
            "accounts.google.com", "accounts.youtube.com", "consent.google.com",
            "login.microsoftonline.com", "login.microsoft.com", "login.live.com", "account.live.com",
            "account.microsoft.com", "login.windows.net", "device.login.microsoftonline.com",
            "autologon.microsoftazuread-sso.com", "aadcdn.msauth.net", "aadcdn.msftauth.net",
        ]
        return exact.contains(h) || host(url, is: "msauth.net") || host(url, is: "msftauth.net")
    }

    /// Apple's sign-in and the iCloud home page (shown while signing in). These stay in an iCloud pane.
    /// The sign-in form itself is an idmsa.apple.com iframe inside www.icloud.com; frames are never redirected,
    /// but a sign-in step that takes over the page (two-factor, password reset, account.apple.com) lands here.
    /// Other iCloud pages (Drive, Photos, Notes, shared links) are not sign-in: they open in Safari.
    static func isAppleAuth(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https" else { return false }
        let h = bareHost(url)
        let exact: Set<String> = ["idmsa.apple.com", "appleid.apple.com", "account.apple.com", "iforgot.apple.com"]
        if exact.contains(h) { return true }
        return (h == "www.icloud.com" || h == "icloud.com") && (url.path.isEmpty || url.path == "/")
    }

    /// Hosts that show public iCloud pages (iCloud Drive, Photos and Keynote links, the beta site) rather than
    /// serve the signed-in Mail app.
    static let iCloudPublicHosts: Set<String> = ["www.icloud.com", "icloud.com", "share.icloud.com", "beta.icloud.com"]

    /// What iCloud Mail itself loads for the signed-in session: its service hosts (p68-mailws.icloud.com and the
    /// like) and attachment and Mail Drop downloads (icloud-content.com). Not www.icloud.com or share links.
    static func isICloudContent(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https" else { return false }
        if host(url, is: "icloud-content.com") { return true }
        return isICloud(url) && !iCloudPublicHosts.contains(bareHost(url))
    }

    /// Lowercased host without a trailing dot.
    static func bareHost(_ url: URL) -> String {
        var h = url.host?.lowercased() ?? ""
        if h.hasSuffix(".") { h.removeLast() }
        return h
    }

    /// Sign-in pages for this account's provider.
    static func isAuth(_ url: URL, provider: Provider) -> Bool {
        provider == .icloud ? isAppleAuth(url) : isAuth(url)
    }

    /// Hosts that serve attachments and previews for the signed-in session.
    static func isProviderContent(_ url: URL) -> Bool {
        host(url, is: "googleusercontent.com") || host(url, is: "attachments.office.net")
            || host(url, is: "outlook.office.com")
            || host(url, is: "outlook.live.com") || host(url, is: "outlook.office365.com")
    }

    /// Same, for one account. iCloud serves attachments and Mail Drop files from its service hosts and icloud-content.com.
    static func isProviderContent(_ url: URL, provider: Provider) -> Bool {
        provider == .icloud ? isICloudContent(url) : isProviderContent(url)
    }

    /// A redirect hop during sign-in that isn't a page of its own (Google's and Microsoft's bounce hosts, Apple's
    /// sign-in hosts and iCloud's service hosts, never the rest of apple.com or iCloud's public pages).
    static func isSignInHop(_ url: URL, provider: Provider) -> Bool {
        if provider == .icloud { return isAppleAuth(url) || isICloudContent(url) }
        return host(url, is: "google.com") || host(url, is: "microsoftonline.com")
    }

    static func isSafeLink(_ url: URL) -> Bool { host(url, is: "safelinks.protection.outlook.com") }

    /// Gmail wraps outbound links as https://www.google.com/url?q=<target>. Unwrap those.
    /// Outlook Safe Links are never unwrapped: they open as they are so Microsoft Defender still checks them at tap time.
    static func unwrapGoogleRedirect(_ url: URL) -> URL {
        guard let comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        let h = url.host?.lowercased() ?? ""
        guard (h == "www.google.com" || h == "google.com"), url.path == "/url",
              let raw = comps.queryItems?.first(where: { $0.name == "q" || $0.name == "url" })?.value,
              let target = URL(string: raw), isWeb(target) else { return url }
        return target
    }

    // MARK: Who may send people outside the app

    /// App links the app will hand to iOS. Nothing else (no file:, custom schemes, App Store pushes).
    static let externalSchemes: Set<String> = ["mailto", "tel", "sms", "facetime", "facetime-audio",
                                               "zoomus", "zoommtg", "msteams", "webcal"]

    static func isAllowedExternalScheme(_ url: URL) -> Bool {
        externalSchemes.contains(url.scheme?.lowercased() ?? "")
    }

    /// A frame belonging to the mail/calendar app itself or a sign-in page, not an ad or third-party iframe.
    @MainActor static func isTrusted(_ frame: WKFrameInfo?) -> Bool {
        guard let frame else { return false }
        let origin = frame.securityOrigin
        guard origin.protocol == "https" else { return false }
        var c = URLComponents(); c.scheme = "https"; c.host = origin.host
        guard let u = c.url else { return false }
        return service(for: u) != nil || isAuth(u) || isAppleAuth(u)
    }

    /// The person tapped to cause this, or it came from the app's own frame.
    /// `_isUserInitiated` is WebKit's own user-gesture flag (what Safari's popup blocker uses).
    @MainActor static func isAllowedToLeave(_ action: WKNavigationAction) -> Bool {
        if action.navigationType == .linkActivated || isTrusted(action.sourceFrame) { return true }
        let sel = Selector(("_isUserInitiated"))
        if action.responds(to: sel), let gesture = action.value(forKey: "_isUserInitiated") as? Bool { return gesture }
        return false
    }

    // MARK: Meetings

    static func isZoom(_ url: URL) -> Bool { host(url, is: "zoom.us") }
    static func isTeams(_ url: URL) -> Bool {
        host(url, is: "teams.microsoft.com") || host(url, is: "teams.live.com") || host(url, is: "teams.cloud.microsoft")
    }
    static func isMeeting(_ url: URL) -> Bool { isZoom(url) || isTeams(url) }

    /// https://us02web.zoom.us/j/123?pwd=abc  ->  zoomus://zoom.us/join?confno=123&pwd=abc
    static func zoomAppURL(_ url: URL) -> URL? {
        guard isZoom(url) else { return nil }
        let parts = url.path.split(separator: "/").map(String.init)
        guard parts.count >= 2, parts[0] == "j" || parts[0] == "w" else { return nil }
        let confno = parts[1].filter(\.isNumber)
        guard !confno.isEmpty else { return nil }
        var c = URLComponents()
        c.scheme = "zoomus"; c.host = "zoom.us"; c.path = "/join"
        var items = [URLQueryItem(name: "confno", value: confno)]
        if let pwd = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "pwd" })?.value {
            items.append(URLQueryItem(name: "pwd", value: pwd))
        }
        c.queryItems = items
        return c.url
    }

    /// https://teams.microsoft.com/l/meetup-join/...  ->  msteams:/l/meetup-join/...
    static func teamsAppURL(_ url: URL) -> URL? {
        guard isTeams(url), url.path.hasPrefix("/l/") else { return nil }
        var s = "msteams:" + url.path
        if let q = url.query { s += "?" + q }
        return URL(string: s)
    }

    // MARK: Opening

    /// Opens a link outside the app. Zoom and Teams go to their apps; other web links open in an in-app Safari sheet.
    @MainActor static func openExternally(_ raw: URL) {
        if !isWeb(raw) {
            guard isAllowedExternalScheme(raw) else { return }
            UIApplication.shared.open(raw)
            return
        }
        let url = isSafeLink(raw) ? raw : unwrapGoogleRedirect(raw)
        if isMeeting(url) {
            Task { @MainActor in
                // Universal link first (opens the app if installed), then the app's own scheme, then Safari.
                if await UIApplication.shared.open(url, options: [.universalLinksOnly: true]) { return }
                if let app = zoomAppURL(url) ?? teamsAppURL(url), await UIApplication.shared.open(app) { return }
                Presenter.safari(url)
            }
            return
        }
        Presenter.safari(url)
    }
}
