import AppKit
import WebKit

/// Which links stay in the app, which go to another pane or app, and which open outside.
enum Links {
    /// True for the domain itself or a real subdomain of it (never "evil-google.com").
    static func host(_ url: URL, is domain: String) -> Bool {
        let h = url.host?.lowercased() ?? ""
        return h == domain || h.hasSuffix("." + domain)
    }

    static func isWeb(_ url: URL) -> Bool { ["http", "https"].contains(url.scheme?.lowercased() ?? "") }
    static func isInternal(_ url: URL) -> Bool { ["about", "blob", "data", "javascript"].contains(url.scheme?.lowercased() ?? "") }

    // MARK: Providers

    static let outlookHosts = ["outlook.office.com", "outlook.office365.com", "outlook.live.com"]

    static func isOutlookHost(_ url: URL) -> Bool {
        let h = url.host?.lowercased() ?? ""
        return outlookHosts.contains(h)
    }

    /// iCloud on the web. Mail and Calendar are paths on the same host.
    static let iCloudWebHosts: Set<String> = ["www.icloud.com", "icloud.com"]

    /// icloud.com or a real subdomain of it (whole labels, never "evil-icloud.com" or "icloud.com.evil.net").
    static func isICloudHost(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http" else { return false }
        return host(url, is: "icloud.com")
    }

    /// Which pane a provider URL belongs in, if any.
    static func service(for url: URL) -> Service? {
        let h = url.host?.lowercased() ?? ""
        if iCloudWebHosts.contains(h), url.scheme?.lowercased() == "https" {
            let p = url.path.lowercased()
            if p == "/mail" || p.hasPrefix("/mail/") { return .mail }
            if p == "/calendar" || p.hasPrefix("/calendar/") { return .calendar }
            return nil   // the iCloud home page, Drive, Photos...: not a pane of its own
        }
        if h == "mail.google.com" { return .mail }
        if h == "calendar.google.com" { return .calendar }
        if outlookHosts.contains(h) {
            let p = url.path.lowercased()
            if p.hasPrefix("/calendar") || p.contains("/calendar/") { return .calendar }
            if p.hasPrefix("/mail") || p.hasPrefix("/owa") || p == "/" || p.isEmpty { return .mail }
            return .mail
        }
        return nil
    }

    /// Sign-in pages for Google, Microsoft and Apple. These stay in the app.
    static func isAuth(_ url: URL) -> Bool {
        let h = url.host?.lowercased() ?? ""
        let exact: Set<String> = [
            "accounts.google.com", "accounts.youtube.com", "consent.google.com",
            "login.microsoftonline.com", "login.microsoft.com", "login.live.com", "account.live.com",
            "account.microsoft.com", "login.windows.net", "device.login.microsoftonline.com",
            "autologon.microsoftazuread-sso.com", "aadcdn.msauth.net", "aadcdn.msftauth.net",
        ]
        return exact.contains(h) || host(url, is: "msauth.net") || host(url, is: "msftauth.net") || isAppleAuth(url)
    }

    /// Apple ID sign-in (the idmsa.apple.com frame iCloud shows, two-factor, account pages) and the iCloud home
    /// page, which shows while signing in. Exact Apple hosts only, never the rest of apple.com. Other iCloud
    /// pages (Drive, Photos, Notes, shared links) are not sign-in: they open in the default browser.
    static func isAppleAuth(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https" else { return false }
        let h = url.host?.lowercased() ?? ""
        let apple: Set<String> = ["idmsa.apple.com", "appleid.apple.com", "account.apple.com", "iforgot.apple.com"]
        if apple.contains(h) { return true }
        return iCloudWebHosts.contains(h) && (url.path.isEmpty || url.path == "/")
    }

    /// Hosts that show public iCloud pages (iCloud Drive, Photos and Keynote links, the beta site) rather than
    /// serve the signed-in Mail app.
    static let iCloudPublicHosts: Set<String> = ["www.icloud.com", "icloud.com", "share.icloud.com", "beta.icloud.com"]

    /// What iCloud Mail itself loads for the signed-in session: its service hosts (p68-mailws.icloud.com and the
    /// like) and attachment and Mail Drop downloads (icloud-content.com). Not www.icloud.com or share links.
    static func isICloudContent(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https" else { return false }
        if host(url, is: "icloud-content.com") { return true }
        return isICloudHost(url) && !iCloudPublicHosts.contains(url.host?.lowercased() ?? "")
    }

    /// Hosts that serve attachments and previews for the signed-in session.
    static func isProviderContent(_ url: URL) -> Bool {
        host(url, is: "googleusercontent.com") || host(url, is: "attachments.office.net")
            || host(url, is: "outlook.office.com")
            || host(url, is: "outlook.live.com") || host(url, is: "outlook.office365.com")
            || isICloudContent(url)
    }

    /// Gmail wraps outbound links as https://www.google.com/url?q=<target>; Outlook uses safelinks. Unwrap both.
    static func unwrapRedirect(_ url: URL) -> URL {
        guard let comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        let h = url.host?.lowercased() ?? ""
        var raw: String?
        if (h == "www.google.com" || h == "google.com") && url.path == "/url" {
            raw = comps.queryItems?.first(where: { $0.name == "q" || $0.name == "url" })?.value
        } else if host(url, is: "safelinks.protection.outlook.com") {
            raw = comps.queryItems?.first(where: { $0.name == "url" })?.value
        }
        guard let raw, let target = URL(string: raw), isWeb(target) else { return url }
        return target
    }

    // MARK: Who may send people outside the app

    /// App links the app will hand to macOS. Nothing else (no file:, smb:, ssh:, custom schemes).
    static let externalSchemes: Set<String> = ["mailto", "tel", "sms", "facetime", "facetime-audio",
                                               "zoommtg", "zoomus", "msteams", "webcal"]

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
        return service(for: u) != nil || isAuth(u)
    }

    /// The person clicked or typed to cause this, or it came from the app's own frame.
    /// `_isUserInitiated` is WebKit's own user-gesture flag (what Safari's popup blocker uses).
    @MainActor static func isAllowedToLeave(_ action: WKNavigationAction) -> Bool {
        if action.navigationType == .linkActivated || isTrusted(action.sourceFrame) { return true }
        let sel = Selector(("_isUserInitiated"))
        if action.responds(to: sel), let gesture = action.value(forKey: "_isUserInitiated") as? Bool { return gesture }
        return false
    }

    // MARK: Meetings

    /// https://us02web.zoom.us/j/123?pwd=abc  ->  zoommtg://zoom.us/join?action=join&confno=123&pwd=abc
    static func zoomAppURL(_ url: URL) -> URL? {
        guard isZoom(url) else { return nil }
        let parts = url.path.split(separator: "/").map(String.init)
        guard parts.count >= 2, parts[0] == "j" || parts[0] == "w" else { return nil }
        let confno = parts[1].filter(\.isNumber)
        guard !confno.isEmpty else { return nil }
        var c = URLComponents()
        c.scheme = "zoommtg"; c.host = "zoom.us"; c.path = "/join"
        var items = [URLQueryItem(name: "action", value: "join"), URLQueryItem(name: "confno", value: confno)]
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

    static func isZoom(_ url: URL) -> Bool { host(url, is: "zoom.us") }
    static func isTeams(_ url: URL) -> Bool {
        host(url, is: "teams.microsoft.com") || host(url, is: "teams.live.com") || host(url, is: "teams.cloud.microsoft")
    }
    static func isMeet(_ url: URL) -> Bool { host(url, is: "meet.google.com") }
    /// Other video services whose links join a call when opened (Webex, GoTo, Whereby, Chime, Jitsi, Around).
    static func isOtherMeeting(_ url: URL) -> Bool {
        ["webex.com", "gotomeeting.com", "meet.goto.com", "whereby.com", "chime.aws", "meet.jit.si", "around.co"]
            .contains { host(url, is: $0) }
    }
    static func isMeeting(_ url: URL) -> Bool { isZoom(url) || isTeams(url) || isMeet(url) || isOtherMeeting(url) }

    static func firstZoomLink(in text: String?) -> URL? { firstLink(in: text, where: isZoom) }
    static func firstMeetingLink(in text: String?) -> URL? { firstLink(in: text, where: isMeeting) }

    private static func firstLink(in text: String?, where ok: (URL) -> Bool) -> URL? {
        guard let text, !text.isEmpty,
              let re = try? NSRegularExpression(pattern: #"https?://[A-Za-z0-9.-]+/[^\s"'<>)\]]+"#) else { return nil }
        let range = NSRange(text.startIndex..., in: text)
        for m in re.matches(in: text, range: range) {
            if let r = Range(m.range, in: text), let u = URL(string: String(text[r])), ok(u) { return u }
        }
        return nil
    }

    /// "Join Zoom" / "Join Teams" label for a meeting link.
    static func joinLabel(for url: URL) -> String { isTeams(url) ? "Join Teams" : "Join Zoom" }

    /// Opens a link outside the app. Zoom and Teams meeting links go straight into their apps.
    static func openExternally(_ raw: URL) {
        if !isWeb(raw) {
            guard isAllowedExternalScheme(raw) else { NSLog("Blocked link with scheme \(raw.scheme ?? "?")"); return }
            NSWorkspace.shared.open(raw)
            return
        }
        let url = unwrapRedirect(raw)
        for app in [zoomAppURL(url), teamsAppURL(url)].compactMap({ $0 }) {
            if NSWorkspace.shared.urlForApplication(toOpen: app) != nil {
                NSWorkspace.shared.open(app)
                return
            }
        }
        // Outlook Safe Links: open the wrapped link so Microsoft Defender still checks it at click time.
        NSWorkspace.shared.open(host(raw, is: "safelinks.protection.outlook.com") ? raw : url)
    }
}
