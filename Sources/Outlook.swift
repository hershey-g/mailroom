import AppKit
import WebKit

/// Outlook on the web (Microsoft 365 work/school at outlook.office.com, personal at outlook.live.com).
///
/// Same idea as the Google side: everything runs inside the signed-in page with the page's own session.
/// Nothing here stores a token, and every request goes to a fixed list of Microsoft endpoints.
///
/// Routes, in order:
///  1. Token route: an access token the page already has, either from the MSAL cache in local/session
///     storage (plain or MSAL v4 encrypted) or seen on the page's own requests to Microsoft hosts
///     (kept in page memory only). Used against Microsoft Graph, then the Outlook REST endpoints.
///  2. Unread count only: OWA's own service.svc GetFolder call, then the folder pane, then the title.
///  3. Web notifications: Outlook's own `new Notification(...)` calls are forwarded natively
///     (`onWebNotification`), independent of the routes above.
///
/// Diagnostics: `defaults read <bundle id> outlookStatus` shows the last result per account
/// (`<id>`) and per operation (`<id>.unread`, `<id>.messages`, `<id>.events`, `<id>.web`).
@MainActor
enum Outlook {
    struct Message {
        let id: String
        let sender: String
        let subject: String
        let preview: String
        let important: Bool
        let link: URL?
    }

    struct Failure: Error, LocalizedError, CustomStringConvertible {
        let message: String
        var description: String { message }
        var errorDescription: String? { message }
    }

    static let hosts: Set<String> = ["outlook.office.com", "outlook.office365.com", "outlook.live.com"]
    private static let handlerName = "mailroomOutlook"
    private static let statusKey = "outlookStatus"

    /// True for outlook.office.com, outlook.office365.com, outlook.live.com (whole-label host match, never look-alikes).
    static func isOutlookHost(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
              var h = url.host?.lowercased() else { return false }
        if h.hasSuffix(".") { h.removeLast() }
        return hosts.contains(h)
    }

    // MARK: - Configuration and the web-notification bridge

    private final class Registration {
        weak var controller: WKUserContentController?
        var accountID: String
        init(controller: WKUserContentController, accountID: String) {
            self.controller = controller
            self.accountID = accountID
        }
    }

    @MainActor
    private final class Bridge: NSObject, WKScriptMessageHandler {
        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            Outlook.receive(message, controller: userContentController)
        }
    }

    private static let bridge = Bridge()
    private static var registrations: [Registration] = []

    /// Outlook web's own browser notifications (new mail, reminders), forwarded natively.
    /// The lead decides whether to show them, based on the account's alert setting.
    static var onWebNotification: ((_ accountID: String, _ title: String, _ body: String, _ tag: String?) -> Void)?

    /// Call while building the WKWebViewConfiguration for every Outlook pane (mail or calendar),
    /// before the WKWebView is created. Installs user scripts + a WKScriptMessageHandler.
    static func configure(_ config: WKWebViewConfiguration, accountID: String) {
        let ucc = config.userContentController
        registrations.removeAll { $0.controller == nil }
        if let existing = registrations.first(where: { $0.controller === ucc }) {
            existing.accountID = accountID          // already installed on this controller
            return
        }
        registrations.append(Registration(controller: ucc, accountID: accountID))
        ucc.addUserScript(WKUserScript(source: shimJS, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page))
        ucc.add(bridge, contentWorld: .page, name: handlerName)
    }

    private static func accountID(for controller: WKUserContentController) -> String? {
        registrations.first(where: { $0.controller === controller })?.accountID
    }

    private static func accountID(for webView: WKWebView) -> String? {
        accountID(for: webView.configuration.userContentController)
    }

    private static var recentNotes: [String: Date] = [:]
    private static var noteTimes: [String: [Date]] = [:]

    private static func receive(_ message: WKScriptMessage, controller: WKUserContentController) {
        guard message.name == handlerName else { return }
        // Only Outlook's own frames, over https. Anything else (an iframe in a message body) is dropped.
        let origin = message.frameInfo.securityOrigin
        guard origin.protocol.lowercased() == "https", hosts.contains(origin.host.lowercased()) else { return }
        guard let body = message.body as? [String: Any], body["kind"] as? String == "notify" else { return }
        guard let account = accountID(for: controller) ?? message.webView.flatMap({ accountID(for: $0) }) else { return }

        let title = clean(body["title"] as? String, max: 200)
        let text = clean(body["body"] as? String, max: 600)
        let tagText = clean(body["tag"] as? String, max: 200)
        guard !title.isEmpty || !text.isEmpty else { return }
        let tag: String? = tagText.isEmpty ? nil : tagText

        // Same alert from two frames (or a re-render) within 30 s: once. And never more than 15 a minute.
        let now = Date()
        recentNotes = recentNotes.filter { now.timeIntervalSince($0.value) < 30 }
        let key = "\(account)|\(tag ?? "")|\(title)|\(text)"
        guard recentNotes[key] == nil else { return }
        recentNotes[key] = now
        var times = (noteTimes[account] ?? []).filter { now.timeIntervalSince($0) < 60 }
        guard times.count < 15 else { return }
        times.append(now)
        noteTimes[account] = times

        record(account, "web", "ok: web notification at \(ISO8601DateFormatter().string(from: now))", primary: false)
        onWebNotification?(account, title, text, tag)
    }

    // MARK: - Public data calls

    /// Unread count in the Inbox (Focused + Other), or nil if unknown.
    static func unreadCount(in webView: WKWebView) async -> Int? {
        let account = accountID(for: webView) ?? "unknown"
        var notes: [String] = []

        switch await tokenQuery(webView, account: account, op: "unread") {
        case .success(let r):
            if let n = intValue(r.data["unreadItemCount"]) {
                record(account, "unread", "ok: \(n) unread via \(r.via)")
                return n
            }
            notes.append("token: no count")
        case .failure(let e):
            notes.append("token: \(e.message)")
        }

        switch await run(webView, op: "owa") {
        case .success(let o):
            if o["ok"] as? Bool == true, let n = intValue(o["count"]) {
                record(account, "unread", "ok: \(n) unread via owa service (\(notes.joined(separator: "; ")))")
                return n
            }
            notes.append(safe(o["error"] as? String) ?? "owa: no count")
        case .failure(let e):
            notes.append(e.message)
        }

        switch await run(webView, op: "dom") {
        case .success(let o):
            if let n = intValue(o["count"]) {
                record(account, "unread", "ok: \(n) unread via folder pane (\(notes.joined(separator: "; ")))")
                return n
            }
            notes.append("dom: no inbox")
        case .failure(let e):
            notes.append(e.message)
        }

        if let n = inboxCount(fromTitle: webView.title) {
            record(account, "unread", "ok: \(n) unread via title (\(notes.joined(separator: "; ")))")
            return n
        }
        record(account, "unread", "error: " + notes.joined(separator: " | "))
        return nil
    }

    /// Most recent unread inbox messages, newest first.
    /// `important` = Focused (inferenceClassification == focused) or importance == high.
    static func recentUnread(in webView: WKWebView, max: Int) async -> [Message]? {
        let account = accountID(for: webView) ?? "unknown"
        let top = Swift.max(1, Swift.min(50, max))
        switch await tokenQuery(webView, account: account, op: "messages", top: top) {
        case .failure(let e):
            record(account, "messages", "error: \(e.message)")
            return nil
        case .success(let r):
            guard let items = r.data["value"] as? [[String: Any]] else {
                record(account, "messages", "error: no value via \(r.via)")
                return nil
            }
            var out: [Message] = []
            var seen = Set<String>()
            for item in items.prefix(top) {
                guard let m = message(from: item), seen.insert(m.id).inserted else { continue }
                out.append(m)
            }
            record(account, "messages", "ok: \(out.count) unread messages via \(r.via)")
            return out
        }
    }

    /// Calendar events in [from, to), for meeting reminders.
    /// Skips all-day, cancelled, declined, and "free" placeholders without a join link.
    /// The join link (Zoom or Teams) goes in `CalEvent.zoom` until that field is renamed.
    static func events(in webView: WKWebView, from: Date, to: Date, accountID: String) async -> Result<[CalEvent], Error> {
        guard to > from else { return .success([]) }
        let iso = ISO8601DateFormatter()
        switch await tokenQuery(webView, account: accountID, op: "events",
                                start: iso.string(from: from), end: iso.string(from: to)) {
        case .failure(let e):
            record(accountID, "events", "error: \(e.message)")
            return .failure(e)
        case .success(let r):
            guard let items = r.data["value"] as? [[String: Any]] else {
                let e = Failure(message: "no value via \(r.via)")
                record(accountID, "events", "error: \(e.message)")
                return .failure(e)
            }
            var out: [CalEvent] = []
            var seen = Set<String>()
            for item in items.prefix(2000) {
                guard let e = event(from: item, from: from, to: to, account: accountID),
                      seen.insert("\(e.id)|\(e.start.timeIntervalSince1970)").inserted else { continue }
                out.append(e)
            }
            out.sort { $0.start < $1.start }
            let skipped = Swift.min(items.count, 2000) - out.count
            record(accountID, "events", "ok: \(out.count) events via \(r.via)" + (skipped > 0 ? ", \(skipped) skipped" : ""))
            return .success(out)
        }
    }

    /// Last diagnostic per account ("ok: 12 unread via graph", "error: no token").
    static func status(_ accountID: String) -> String? {
        if let s = statuses[accountID] { return s }
        return (UserDefaults.standard.dictionary(forKey: statusKey) as? [String: String])?[accountID]
    }

    // MARK: - Running the page script

    private static var routes: [String: String] = [:]      // account -> API base that worked (no secrets)
    private static let knownBases: [String: String] = [
        "https://graph.microsoft.com/v1.0/me": "graph",
        "https://outlook.office.com/api/v2.0/me": "outlook rest v2",
        "https://outlook.office.com/api/beta/me": "outlook rest beta",
        "https://substrate.office.com/api/v2.0/me": "substrate v2",
        "https://substrate.office.com/api/beta/me": "substrate beta",
        "https://outlook.live.com/api/v2.0/me": "outlook.live rest v2",
    ]

    private static func run(_ webView: WKWebView, op: String, top: Int = 10, start: String = "", end: String = "",
                            prefer: String = "") async -> Result<[String: Any], Failure> {
        guard let url = webView.url, url.scheme?.lowercased() == "https", isOutlookHost(url) else {
            return .failure(Failure(message: "not on Outlook"))
        }
        let args: [String: Any] = ["op": op, "top": top, "start": start, "end": end, "prefer": prefer]
        let raw: Any?
        do {
            raw = try await webView.callAsyncJavaScript(queryJS, arguments: args, in: nil, contentWorld: .page)
        } catch {
            let ns = error as NSError
            return .failure(Failure(message: "js error \(ns.code)"))
        }
        guard let s = raw as? String, s.utf8.count < 16_000_000,
              let obj = (try? JSONSerialization.jsonObject(with: Data(s.utf8))) as? [String: Any] else {
            return .failure(Failure(message: "bad result"))
        }
        return .success(obj)
    }

    private static func tokenQuery(_ webView: WKWebView, account: String, op: String, top: Int = 10,
                                   start: String = "", end: String = "") async -> Result<(data: [String: Any], via: String), Failure> {
        switch await run(webView, op: op, top: top, start: start, end: end, prefer: routes[account] ?? "") {
        case .failure(let e):
            return .failure(e)
        case .success(let obj):
            if obj["ok"] as? Bool == true, let data = obj["data"] as? [String: Any],
               let route = obj["route"] as? String, let name = knownBases[route] {
                routes[account] = route
                let src = (obj["src"] as? String) == "net" ? "seen token" : "cached token"
                return .success((data, "\(name), \(src)"))
            }
            var msg = safe(obj["error"] as? String) ?? "token route failed"
            if let d = obj["diag"] as? [String: Any] {
                let n = { (k: String) in intValue(d[k]) ?? 0 }
                msg += " [cache \(n("msal")), encrypted \(n("enc")) (\(n("encFail")) unreadable), seen \(n("captured")), expired \(n("stale")), shim \(bool(d["shim"]) ? "on" : "off")]"
            }
            return .failure(Failure(message: msg))
        }
    }

    // MARK: - Parsing (every value from the page is checked here)

    private static func message(from item: [String: Any]) -> Message? {
        guard let rawID = item["id"] as? String, let id = safeID(rawID) else { return nil }
        let from = (item["from"] as? [String: Any])?["emailAddress"] as? [String: Any]
        var sender = clean(from?["name"] as? String, max: 200)
        if sender.isEmpty { sender = clean(from?["address"] as? String, max: 200) }
        let importance = (item["importance"] as? String)?.lowercased()
        let focus = (item["inferenceClassification"] as? String)?.lowercased()
        return Message(id: id,
                       sender: sender,
                       subject: clean(item["subject"] as? String, max: 300),
                       preview: clean(item["bodyPreview"] as? String, max: 400),
                       important: focus == "focused" || importance == "high",
                       link: outlookLink(item["webLink"]))
    }

    private static func event(from item: [String: Any], from: Date, to: Date, account: String) -> CalEvent? {
        if bool(item["isCancelled"]) || bool(item["isAllDay"]) { return nil }
        let response = ((item["responseStatus"] as? [String: Any])?["response"] as? String)?.lowercased()
        if response == "declined" { return nil }
        guard let s = item["start"] as? [String: Any], let ds = s["dateTime"] as? String,
              let start = parseDate(ds, zone: s["timeZone"] as? String),
              start >= from, start < to else { return nil }

        let locationText = clean((item["location"] as? [String: Any])?["displayName"] as? String, max: 300)
        let preview = (item["bodyPreview"] as? String).map { String($0.prefix(4000)) }
        let join = joinLink(item, location: locationText, preview: preview)
        if (item["showAs"] as? String)?.lowercased() == "free", join == nil { return nil }

        let title = clean(item["subject"] as? String, max: 300)
        let id = (item["id"] as? String).flatMap(safeID)
            ?? "ol-\(Int(start.timeIntervalSince1970))-\(stableHash(title))"
        return CalEvent(id: id, title: title.isEmpty ? "Meeting" : title, start: start,
                        link: outlookLink(item["webLink"]), join: join,
                        location: locationText.isEmpty ? nil : locationText, account: account,
                        needsResponse: response == "notresponded")
    }

    /// Zoom from the meeting itself, then Zoom in the location, then Teams, then links in the body preview.
    private static func joinLink(_ item: [String: Any], location: String, preview: String?) -> URL? {
        var direct: [URL] = []
        if let om = item["onlineMeeting"] as? [String: Any], let j = om["joinUrl"] as? String, let u = webURL(j) {
            direct.append(unwrapSafeLink(u))
        }
        if let j = item["onlineMeetingUrl"] as? String, let u = webURL(j) { direct.append(unwrapSafeLink(u)) }
        if let z = direct.first(where: Links.isZoom) { return z }
        if let z = Links.firstZoomLink(in: location) ?? links(in: location).first(where: Links.isZoom) { return z }
        if let t = direct.first(where: isTeams) { return t }
        if let z = Links.firstZoomLink(in: preview) ?? links(in: preview).first(where: Links.isZoom) { return z }
        return links(in: location).first(where: isTeams) ?? links(in: preview).first(where: isTeams)
            ?? direct.first                                                     // any other online-meeting link
            ?? links(in: location).first(where: Links.isMeeting) ?? links(in: preview).first(where: Links.isMeeting)
    }

    private static func isTeams(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https" else { return false }
        return Links.host(url, is: "teams.microsoft.com") || Links.host(url, is: "teams.live.com")
            || Links.host(url, is: "teams.cloud.microsoft")
    }

    /// https://nam12.safelinks.protection.outlook.com/?url=<target>&... -> <target>
    private static func unwrapSafeLink(_ url: URL) -> URL {
        guard Links.host(url, is: "safelinks.protection.outlook.com"),
              let q = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "url" })?.value,
              let target = webURL(q) else { return url }
        return target
    }

    private static func links(in text: String?) -> [URL] {
        guard let text, !text.isEmpty,
              let re = try? NSRegularExpression(pattern: #"https?://[^\s"'<>)\]]+"#) else { return [] }
        let range = NSRange(text.startIndex..., in: text)
        return re.matches(in: text, range: range).prefix(40).compactMap { m in
            Range(m.range, in: text).flatMap { webURL(String(text[$0])) }.map(unwrapSafeLink)
        }
    }

    private static func webURL(_ s: String) -> URL? {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard t.count <= 2048, let u = URL(string: t), let scheme = u.scheme?.lowercased(),
              scheme == "https" || scheme == "http", let h = u.host, !h.isEmpty else { return nil }
        return u
    }

    private static func outlookLink(_ v: Any?) -> URL? {
        guard let s = v as? String, let u = webURL(s), u.scheme?.lowercased() == "https", isOutlookHost(u) else { return nil }
        return u
    }

    /// FNV-1a, so a synthesized id stays the same across launches (hashValue doesn't).
    private static func stableHash(_ s: String) -> String {
        var h: UInt64 = 0xcbf2_9ce4_8422_2325
        for b in s.utf8 { h = (h ^ UInt64(b)) &* 0x0000_0100_0000_01b3 }
        return String(h, radix: 36)
    }

    /// Graph/REST ids are base64-ish. Anything odd is rejected instead of being passed on.
    private static func safeID(_ s: String) -> String? {
        guard !s.isEmpty, s.count <= 1024,
              s.unicodeScalars.allSatisfy({ $0.isASCII && $0.value > 32 && $0.value < 127 }) else { return nil }
        return s
    }

    /// Graph returns "2026-12-01T15:00:00.0000000" plus a timeZone (UTC, since we ask for it).
    private static func parseDate(_ raw: String, zone: String?) -> Date? {
        let s = raw.trimmingCharacters(in: .whitespaces)
        guard s.count >= 19, s.count <= 40 else { return nil }
        let head = String(s.prefix(19))
        var rest = s.dropFirst(19)
        if rest.hasPrefix(".") { rest = rest.dropFirst().drop(while: { $0.isASCII && $0.isNumber }) }
        let tz: TimeZone?
        if rest.isEmpty {
            tz = timeZone(named: zone)
        } else if rest == "Z" || rest == "z" {
            tz = TimeZone(secondsFromGMT: 0)
        } else if let off = offsetSeconds(String(rest)) {
            tz = TimeZone(secondsFromGMT: off)
        } else {
            return nil
        }
        guard let tz else { return nil }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.calendar = Calendar(identifier: .gregorian)
        f.timeZone = tz
        f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        return f.date(from: head)
    }

    private static func timeZone(named name: String?) -> TimeZone? {
        let n = (name ?? "").trimmingCharacters(in: .whitespaces)
        let utc: Set<String> = ["", "utc", "etc/utc", "gmt", "etc/gmt", "z", "coordinated universal time", "tzone://microsoft/utc"]
        if utc.contains(n.lowercased()) { return TimeZone(secondsFromGMT: 0) }
        return TimeZone(identifier: n)          // Windows zone names (if Prefer was ignored) come back nil: skipped
    }

    private static func offsetSeconds(_ s: String) -> Int? {
        guard let re = try? NSRegularExpression(pattern: #"^([+-])(\d{2}):?(\d{2})$"#),
              let m = re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)), m.numberOfRanges == 4,
              let r1 = Range(m.range(at: 1), in: s), let r2 = Range(m.range(at: 2), in: s), let r3 = Range(m.range(at: 3), in: s),
              let h = Int(s[r2]), let mm = Int(s[r3]), h <= 14, mm < 60 else { return nil }
        return (s[r1] == "-" ? -1 : 1) * (h * 3600 + mm * 60)
    }

    /// "Inbox (12) - ..." or "(12) Mail - ... - Outlook" -> 12. Anything else -> nil.
    private static func inboxCount(fromTitle title: String?) -> Int? {
        guard let t = title, t.count < 300 else { return nil }
        let patterns = [#"^Inbox \((\d[\d,]{0,8})\)"#, #"^\((\d[\d,]{0,8})\) .*Outlook"#]
        for p in patterns {
            guard let re = try? NSRegularExpression(pattern: p),
                  let m = re.firstMatch(in: t, range: NSRange(t.startIndex..., in: t)),
                  let r = Range(m.range(at: 1), in: t) else { continue }
            return Int(t[r].filter(\.isNumber))
        }
        return nil
    }

    private static func intValue(_ v: Any?) -> Int? {
        guard let n = v as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
        let d = n.doubleValue
        guard d.isFinite, d >= 0, d <= 10_000_000, d == d.rounded() else { return nil }
        return Int(d)
    }

    private static func bool(_ v: Any?) -> Bool {
        guard let n = v as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() else { return false }
        return n.boolValue
    }

    /// Plain single-line text: no control or bidi-override characters, whitespace collapsed, capped.
    private static func clean(_ s: String?, max: Int) -> String {
        guard let s, !s.isEmpty else { return "" }
        let bidi: ClosedRange<UInt32> = 0x202A...0x202E
        let isolates: ClosedRange<UInt32> = 0x2066...0x2069
        var scalars = String.UnicodeScalarView()
        for u in s.unicodeScalars.prefix(max * 4) {
            if u.properties.generalCategory == .control || bidi.contains(u.value) || isolates.contains(u.value) {
                scalars.append(" ")
            } else {
                scalars.append(u)
            }
        }
        let collapsed = String(scalars).split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        return String(collapsed.prefix(max))
    }

    /// Diagnostic text from the page: route names, HTTP codes, error codes. Nothing else gets through.
    private static func safe(_ s: String?) -> String? {
        guard let s, !s.isEmpty else { return nil }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789 ._;:/()-")
        let kept = String(String.UnicodeScalarView(s.unicodeScalars.filter { allowed.contains($0) }))
        return kept.isEmpty ? nil : String(kept.prefix(400))
    }

    // MARK: - Status

    private static var statuses: [String: String] = [:]
    private static var lastLogged: [String: String] = [:]

    private static func record(_ account: String, _ op: String, _ text: String, primary: Bool = true) {
        let t = String(text.prefix(500))
        if primary { statuses[account] = t }
        var d = (UserDefaults.standard.dictionary(forKey: statusKey) as? [String: String]) ?? [:]
        if primary { d[account] = t }
        d["\(account).\(op)"] = t
        UserDefaults.standard.set(d, forKey: statusKey)
        let logKey = "\(account).\(op)"
        // Log changes only, and drop the counts so a busy inbox doesn't flood the log.
        let shape = t.replacingOccurrences(of: #"\d+"#, with: "#", options: .regularExpression)
        if lastLogged[logKey] != shape {
            lastLogged[logKey] = shape
            NSLog("Outlook %@ %@: %@", String(account.prefix(8)), op, t)
        }
    }

    // MARK: - JavaScript

    /// Document start, page world, every frame. Does nothing outside the three Outlook hosts.
    /// - Replaces window.Notification (and ServiceWorkerRegistration.showNotification) with a shim that
    ///   reports permission "granted" and forwards {title, body, tag} to the app.
    /// - Notes the Authorization header of the page's own requests to Microsoft API hosts, in memory only,
    ///   so the token route can reuse it. Never sent to the app.
    private static let shimJS = #"""
    (function () {
      'use strict';
      try {
        var host = String(location.hostname || '').toLowerCase();
        if (host !== 'outlook.office.com' && host !== 'outlook.office365.com' && host !== 'outlook.live.com') return;
        if (window.__mailroomOL) return;
        var HANDLER = 'mailroomOutlook';
        var handler = null;
        try { handler = window.webkit.messageHandlers[HANDLER]; } catch (e) {}
        function str(v, n) { return v == null ? '' : String(v).slice(0, n); }
        function post(title, opts) {
          try {
            var o = (opts && typeof opts === 'object') ? opts : {};
            var h = handler || (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers[HANDLER]);
            if (h) h.postMessage({ kind: 'notify', title: str(title, 300), body: str(o.body, 1000), tag: str(o.tag, 200) });
          } catch (e) {}
        }

        // Web notifications
        var Shim = function Notification(title, options) {
          if (!(this instanceof Shim)) throw new TypeError("Failed to construct 'Notification': Please use the 'new' operator.");
          var o = (options && typeof options === 'object') ? options : {};
          this.title = str(title, 300); this.body = str(o.body, 1000); this.tag = str(o.tag, 200);
          this.icon = str(o.icon, 2000); this.badge = ''; this.image = ''; this.dir = 'auto'; this.lang = '';
          this.data = o.data === undefined ? null : o.data;
          this.silent = !!o.silent; this.requireInteraction = !!o.requireInteraction; this.renotify = !!o.renotify;
          this.actions = []; this.timestamp = Date.now();
          this.onclick = null; this.onshow = null; this.onclose = null; this.onerror = null;
          post(title, o);
          var self = this;
          setTimeout(function () { try { if (typeof self.onshow === 'function') self.onshow({ type: 'show', target: self }); } catch (e) {} }, 0);
        };
        Shim.prototype.close = function () {};
        Shim.prototype.addEventListener = function () {};
        Shim.prototype.removeEventListener = function () {};
        Shim.prototype.dispatchEvent = function () { return true; };
        try { Object.defineProperty(Shim, 'permission', { get: function () { return 'granted'; }, enumerable: true, configurable: false }); } catch (e) {}
        try {
          Object.defineProperty(Shim, 'requestPermission', {
            value: function (cb) { try { if (typeof cb === 'function') cb('granted'); } catch (e) {} return Promise.resolve('granted'); },
            writable: false, configurable: false
          });
        } catch (e) {}
        try { Object.defineProperty(Shim, 'maxActions', { get: function () { return 0; }, configurable: false }); } catch (e) {}
        try { Object.defineProperty(window, 'Notification', { value: Shim, writable: false, configurable: false, enumerable: false }); }
        catch (e) { try { window.Notification = Shim; } catch (e2) {} }

        try {
          var P = navigator.permissions;
          if (P && typeof P.query === 'function') {
            var q = P.query.bind(P);
            P.query = function (d) {
              try {
                if (d && d.name === 'notifications') {
                  return Promise.resolve({ name: 'notifications', state: 'granted', onchange: null,
                    addEventListener: function () {}, removeEventListener: function () {}, dispatchEvent: function () { return true; } });
                }
              } catch (e) {}
              return q(d);
            };
          }
        } catch (e) {}

        try {
          var SWR = window.ServiceWorkerRegistration;
          if (SWR && SWR.prototype) {
            SWR.prototype.showNotification = function (title, options) { post(title, options); return Promise.resolve(); };
            SWR.prototype.getNotifications = function () { return Promise.resolve([]); };
          }
        } catch (e) {}

        // Authorization headers the page itself sends to Microsoft API hosts (memory only)
        var WATCH = { 'graph.microsoft.com': 1, 'outlook.office.com': 1, 'outlook.office365.com': 1, 'substrate.office.com': 1, 'outlook.live.com': 1 };
        var caps = Object.create(null);
        function note(url, auth) {
          try {
            if (typeof auth !== 'string' || auth.length < 20 || auth.length > 20000) return;
            if (!/^(Bearer|MSAuth1\.0)\s/i.test(auth)) return;
            var u = new URL(String(url), location.href);
            if (u.protocol !== 'https:') return;
            var h = u.hostname.toLowerCase();
            if (!WATCH[h]) return;
            caps[h] = { auth: auth, at: Date.now() };
          } catch (e) {}
        }
        function headerFrom(h) {
          try {
            if (!h) return null;
            if (typeof h.get === 'function') return h.get('authorization');
            if (Array.isArray(h)) {
              for (var i = 0; i < h.length; i++) if (h[i] && String(h[i][0]).toLowerCase() === 'authorization') return h[i][1];
              return null;
            }
            if (typeof h === 'object') { for (var k in h) if (String(k).toLowerCase() === 'authorization') return h[k]; }
          } catch (e) {}
          return null;
        }
        var nativeFetch = typeof window.fetch === 'function' ? window.fetch : null;
        if (nativeFetch) {
          var wrapped = function fetch(input, init) {
            try {
              var url = typeof input === 'string' ? input : (input && input.url) ? input.url : String(input);
              var a = headerFrom(init && init.headers);
              if (!a && input && typeof input === 'object' && input.headers) a = headerFrom(input.headers);
              note(url, a);
            } catch (e) {}
            return nativeFetch.apply(window, arguments);
          };
          try { window.fetch = wrapped; } catch (e) {}
        }
        try {
          var XP = XMLHttpRequest.prototype, urls = new WeakMap(), oOpen = XP.open, oSet = XP.setRequestHeader;
          XP.open = function (method, url) { try { urls.set(this, String(url)); } catch (e) {} return oOpen.apply(this, arguments); };
          XP.setRequestHeader = function (name, value) {
            try { if (String(name).toLowerCase() === 'authorization') note(urls.get(this) || '', value); } catch (e) {}
            return oSet.apply(this, arguments);
          };
        } catch (e) {}

        var api = Object.freeze({
          version: 1,
          fetch: nativeFetch ? function (u, o) { return nativeFetch.call(window, u, o); } : null,
          captured: function () {
            var out = [];
            for (var k in caps) out.push({ host: k, auth: caps[k].auth, at: caps[k].at });
            return out;
          }
        });
        Object.defineProperty(window, '__mailroomOL', { value: api, writable: false, configurable: false, enumerable: false });
      } catch (e) {}
    })();
    """#

    /// Body of an async function, run with callAsyncJavaScript in the page world.
    /// Arguments: op ("unread" | "messages" | "events" | "owa" | "dom"), top, start, end (ISO, UTC), prefer (API base).
    /// Returns a JSON string. Tokens never leave this function, and requests only go to ALLOWED.
    private static let queryJS = #"""
    const ALLOWED = ['https://graph.microsoft.com/', 'https://outlook.office.com/', 'https://outlook.office365.com/',
                     'https://substrate.office.com/', 'https://outlook.live.com/'];
    const isAllowed = u => typeof u === 'string' && ALLOWED.some(p => u.startsWith(p));
    const R = window.__mailroomOL || null;
    const F = (R && R.fetch) ? R.fetch : ((u, o) => window.fetch(u, o));
    const nowS = Date.now() / 1000;
    const diag = { msal: 0, enc: 0, encFail: 0, stale: 0, captured: 0, shim: !!R };
    const safeCode = c => (typeof c === 'string' && /^[A-Za-z0-9_.]{1,60}$/.test(c)) ? c : '';
    const errName = e => safeCode(e && e.name) || 'error';

    function b64(s) {
      s = String(s).replace(/-/g, '+').replace(/_/g, '/');
      while (s.length % 4) s += '=';
      const bin = atob(s);
      const a = new Uint8Array(bin.length);
      for (let i = 0; i < bin.length; i++) a[i] = bin.charCodeAt(i);
      return a;
    }
    function jwtPayload(t) {
      try {
        const p = String(t).split('.');
        if (p.length !== 3) return null;
        return JSON.parse(new TextDecoder().decode(b64(p[1])));
      } catch (e) { return null; }
    }
    function classify(s) {
      s = String(s || '').toLowerCase();
      if (!s) return null;
      if (s.includes('graph.microsoft.com') || s.includes('00000003-0000-0000-c000-000000000000')) return 'graph';
      if (s.includes('substrate.office.com')) return 'substrate';
      if (s.includes('outlook.live.com')) return 'live';
      if (s.includes('outlook.office.com') || s.includes('outlook.office365.com') || s.includes('00000002-0000-0ff1-ce00-000000000000')) return 'outlook';
      return null;
    }
    function camel(x, d) {
      if (d > 10) return null;
      if (Array.isArray(x)) return x.map(v => camel(v, d + 1));
      if (x && typeof x === 'object') {
        const o = {};
        for (const k of Object.keys(x)) o[k.startsWith('@') ? k : k.charAt(0).toLowerCase() + k.slice(1)] = camel(x[k], d + 1);
        return o;
      }
      return x;
    }

    // MSAL cache: plain entries, or MSAL v4 encrypted ones (AES-GCM, HKDF key from the msal.cache.encryption cookie).
    async function msalCandidates() {
      const out = [];
      let baseKey = null, encId = null;
      try {
        const m = document.cookie.match(/(?:^|;\s*)msal\.cache\.encryption=([^;]*)/);
        if (m) {
          const c = JSON.parse(decodeURIComponent(m[1]));
          if (c && typeof c.key === 'string' && typeof c.id === 'string') {
            baseKey = await crypto.subtle.importKey('raw', b64(c.key), 'HKDF', false, ['deriveKey']);
            encId = c.id;
          }
        }
      } catch (e) {}
      async function decrypt(key, obj) {
        if (!baseKey || obj.id !== encId) return null;
        const ctxs = [''];
        for (const g of (key.match(/[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}/g) || [])) {
          if (!ctxs.includes(g)) ctxs.push(g);
          if (!ctxs.includes(g.toLowerCase())) ctxs.push(g.toLowerCase());
        }
        for (const ctx of ctxs.slice(0, 8)) {
          try {
            const k = await crypto.subtle.deriveKey(
              { name: 'HKDF', salt: b64(obj.nonce), hash: 'SHA-256', info: new TextEncoder().encode(ctx) },
              baseKey, { name: 'AES-GCM', length: 256 }, false, ['decrypt']);
            const pt = await crypto.subtle.decrypt({ name: 'AES-GCM', iv: new Uint8Array(12) }, k, b64(obj.data));
            return JSON.parse(new TextDecoder().decode(pt));
          } catch (e) {}
        }
        return null;
      }
      for (const store of [window.localStorage, window.sessionStorage]) {
        let keys = [];
        try { for (let i = 0; i < store.length && i < 5000; i++) { const k = store.key(i); if (k) keys.push(k); } } catch (e) { continue; }
        const named = keys.filter(k => /accesstoken/i.test(k));
        for (const k of (named.length ? named : keys)) {
          if (/authscheme/i.test(k)) continue;                 // PoP tokens: not usable as Bearer
          let v;
          try { const raw = store.getItem(k); if (!raw || raw.length > 200000 || raw.charAt(0) !== '{') continue; v = JSON.parse(raw); } catch (e) { continue; }
          if (!v || typeof v !== 'object') continue;
          if (typeof v.nonce === 'string' && typeof v.data === 'string' && typeof v.id === 'string') {
            if (!named.length) continue;                      // only decrypt entries that are named as tokens
            diag.enc++;
            v = await decrypt(k, v);
            if (!v || typeof v !== 'object') { diag.encFail++; continue; }
          }
          if (String(v.credentialType || '').toLowerCase() !== 'accesstoken') continue;
          if (v.tokenType && String(v.tokenType).toLowerCase() !== 'bearer') continue;
          if (typeof v.secret !== 'string' || v.secret.length < 20) continue;
          const p = jwtPayload(v.secret);
          const exp = Number(v.expiresOn || v.expires_on || (p && p.exp) || 0);
          if (exp && exp < nowS + 60) { diag.stale++; continue; }
          const kind = classify(p && p.aud) || classify(v.target);
          if (!kind) continue;
          diag.msal++;
          out.push({ kind, auth: 'Bearer ' + v.secret, exp, src: 'cache' });
        }
      }
      return out;
    }

    // Tokens seen on the page's own requests (document-start shim).
    function capturedCandidates() {
      const out = [];
      let list = [];
      try { list = (R && typeof R.captured === 'function') ? R.captured() : []; } catch (e) {}
      for (const c of list) {
        if (!c || typeof c.auth !== 'string') continue;
        let kind = classify(c.host);
        if (!kind) continue;
        let exp = 0;
        const m = /^Bearer\s+(.+)$/i.exec(c.auth);
        if (m) { const p = jwtPayload(m[1]); if (p && p.exp) exp = Number(p.exp); if (p && p.aud) kind = classify(p.aud) || kind; }
        if (exp && exp < nowS + 60) { diag.stale++; continue; }
        if (!exp && Date.now() - Number(c.at || 0) > 45 * 60 * 1000) { diag.stale++; continue; }
        diag.captured++;
        out.push({ kind, auth: c.auth, exp, src: 'net' });
      }
      return out;
    }

    const BASES = {
      graph: ['https://graph.microsoft.com/v1.0/me'],
      outlook: ['https://outlook.office.com/api/v2.0/me', 'https://outlook.office.com/api/beta/me'],
      substrate: ['https://substrate.office.com/api/v2.0/me', 'https://substrate.office.com/api/beta/me'],
      live: ['https://outlook.live.com/api/v2.0/me', 'https://outlook.office.com/api/v2.0/me']
    };
    const ORDER = { graph: 0, outlook: 1, substrate: 2, live: 3 };
    const qs = o => Object.keys(o).map(k => k + '=' + encodeURIComponent(o[k])).join('&');
    const isoOK = s => typeof s === 'string' && /^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(\.\d+)?Z$/.test(s);

    function pathFor(base) {
      const g = base.startsWith('https://graph.microsoft.com/');
      if (op === 'unread') {
        return base + (g ? '/mailFolders/inbox?' + qs({ '$select': 'unreadItemCount,totalItemCount' })
                         : '/MailFolders/Inbox?' + qs({ '$select': 'UnreadItemCount,TotalItemCount' }));
      }
      if (op === 'messages') {
        const n = String(Math.max(1, Math.min(50, Number(top) | 0)));
        // Graph needs the $orderby property in $filter, first, or it rejects the query as too complex.
        return base + (g
          ? '/mailFolders/inbox/messages?' + qs({ '$filter': 'receivedDateTime ge 1900-01-01T00:00:00Z and isRead eq false',
              '$orderby': 'receivedDateTime desc', '$top': n,
              '$select': 'id,subject,from,bodyPreview,importance,inferenceClassification,webLink,receivedDateTime' })
          : '/MailFolders/Inbox/Messages?' + qs({ '$filter': 'ReceivedDateTime ge 1900-01-01T00:00:00Z and IsRead eq false',
              '$orderby': 'ReceivedDateTime desc', '$top': n,
              '$select': 'Id,Subject,From,BodyPreview,Importance,InferenceClassification,WebLink,ReceivedDateTime' }));
      }
      if (op === 'events') {
        return base + (g
          ? '/calendarView?' + qs({ startDateTime: start, endDateTime: end, '$top': '250', '$orderby': 'start/dateTime',
              '$select': 'id,subject,start,end,isAllDay,isCancelled,responseStatus,showAs,onlineMeeting,onlineMeetingUrl,location,bodyPreview,webLink' })
          : '/CalendarView?' + qs({ startDateTime: start, endDateTime: end, '$top': '250', '$orderby': 'Start/DateTime',
              '$select': 'Id,Subject,Start,End,IsAllDay,IsCancelled,ResponseStatus,ShowAs,OnlineMeetingUrl,Location,BodyPreview,WebLink' }));
      }
      return null;
    }

    async function attempt(c, base) {
      const label = base.replace(/^https:\/\//, '').replace(/\/me$/, '') + '(' + c.src + ')';
      let url = pathFor(base);
      const origin = new URL(base).origin + '/';
      const values = [];
      let first = null;
      for (let page = 0; url && page < 6; page++) {
        if (!isAllowed(url) || !url.startsWith(origin)) break;
        let r;
        try {
          r = await F(url, { method: 'GET', credentials: 'omit', cache: 'no-store',
            headers: { 'Authorization': c.auth, 'Accept': 'application/json', 'Prefer': 'outlook.timezone="UTC"' } });
        } catch (e) { return { fail: label + ' ' + errName(e) }; }
        if (!r.ok) {
          let code = '';
          try { const j = await r.json(); code = safeCode(j && j.error && (typeof j.error === 'string' ? j.error : j.error.code)); } catch (e) {}
          return { fail: label + ' ' + r.status + (code ? ' ' + code : ''), status: r.status };
        }
        let j;
        try { j = await r.json(); } catch (e) { return { fail: label + ' bad-json' }; }
        if (!j || typeof j !== 'object') return { fail: label + ' bad-json' };
        if (!first) first = j;
        const v = j.value || j.Value;
        if (Array.isArray(v)) for (const x of v) { if (values.length < 2000) values.push(x); }
        const next = j['@odata.nextLink'];
        url = (op === 'events' && typeof next === 'string') ? next : null;
      }
      if (!first) return { fail: label + ' no-data' };
      const data = op === 'unread' ? camel(first, 0) : { value: camel(values, 0) };
      return { ok: true, data };
    }

    // OWA's own JSON service: unread count for the Inbox (cookie session, plus a seen token if any).
    async function owa() {
      const h = location.hostname.toLowerCase();
      const path = h === 'outlook.live.com' ? '/owa/0/service.svc' : '/owa/service.svc';
      const headers = { 'Action': 'GetFolder', 'Content-Type': 'application/json; charset=utf-8', 'X-Req-Source': 'Mail' };
      try { const m = document.cookie.match(/(?:^|;\s*)X-OWA-CANARY=([^;]+)/i); if (m) headers['X-OWA-CANARY'] = decodeURIComponent(m[1]); } catch (e) {}
      try { const c = (R && R.captured ? R.captured() : []).find(x => x && x.host === h); if (c) headers['Authorization'] = c.auth; } catch (e) {}
      const body = {
        __type: 'GetFolderJsonRequest:#Exchange',
        Header: { __type: 'JsonRequestHeaders:#Exchange', RequestServerVersion: 'V2018_01_08' },
        Body: {
          __type: 'GetFolderRequest:#Exchange',
          FolderShape: { __type: 'FolderResponseShape:#Exchange', BaseShape: 'Default' },
          FolderIds: [{ __type: 'DistinguishedFolderId:#Exchange', Id: 'inbox' }]
        }
      };
      const url = location.origin + path + '?action=GetFolder&app=Mail';
      if (!isAllowed(url)) return { ok: false, error: 'owa: host' };
      let r;
      try { r = await F(url, { method: 'POST', headers, body: JSON.stringify(body), credentials: 'include', cache: 'no-store' }); }
      catch (e) { return { ok: false, error: 'owa: ' + errName(e) }; }
      if (!r.ok) return { ok: false, error: 'owa: ' + r.status };
      let j;
      try { j = await r.json(); } catch (e) { return { ok: false, error: 'owa: bad-json' }; }
      try {
        const it = j.Body.ResponseMessages.Items[0];
        if (it.ResponseClass && it.ResponseClass !== 'Success') return { ok: false, error: 'owa: ' + (safeCode(it.ResponseCode) || 'failed') };
        const f = it.Folders[0];
        if (typeof f.UnreadCount === 'number') return { ok: true, count: f.UnreadCount };
      } catch (e) {}
      return { ok: false, error: 'owa: no count' };
    }

    // Folder pane: the Inbox tree item and the number next to it. No hashed class names.
    function dom() {
      const nodes = document.querySelectorAll('[role="treeitem"], [data-folder-name]');
      const re = /^inbox\b/i;
      for (const n of nodes) {
        const tree = n.getAttribute('role') === 'treeitem';
        const fname = (n.getAttribute('data-folder-name') || '').toLowerCase();
        const title = (n.getAttribute('title') || '').trim();
        const aria = (n.getAttribute('aria-label') || '').trim();
        let inner = '';
        if (!n.querySelector('[role="treeitem"]')) { const l = n.querySelector('[title]'); if (l) inner = (l.getAttribute('title') || '').trim(); }
        if (!(fname === 'inbox' || re.test(title) || re.test(aria) || re.test(inner))) continue;
        for (const s of [aria, title]) {
          const m = s.match(/(\d[\d,.\s]{0,9})\s*unread/i);
          if (m) return parseInt(m[1].replace(/\D/g, ''), 10);
        }
        for (const sp of n.querySelectorAll('span')) {
          if (tree && sp.closest('[role="treeitem"]') !== n) continue;
          const t = (sp.textContent || '').trim();
          if (/^\d{1,6}$/.test(t)) return parseInt(t, 10);
        }
        if (tree) return 0;
      }
      return null;
    }

    if (op === 'owa') return JSON.stringify(await owa());
    if (op === 'dom') return JSON.stringify({ ok: true, count: dom() });
    if (op === 'events' && !(isoOK(start) && isoOK(end))) return JSON.stringify({ ok: false, error: 'bad range' });
    if (!pathFor(BASES.graph[0])) return JSON.stringify({ ok: false, error: 'bad op' });

    const seen = new Set();
    const cands = (await msalCandidates()).concat(capturedCandidates()).filter(c => !seen.has(c.auth) && seen.add(c.auth));
    if (!cands.length) return JSON.stringify({ ok: false, error: 'no token', diag });

    const plan = [];
    for (const c of cands) for (const b of (BASES[c.kind] || [])) plan.push({ c, b });
    plan.sort((x, y) => ((y.b === prefer) - (x.b === prefer)) || (ORDER[x.c.kind] - ORDER[y.c.kind]) || ((y.c.exp || 0) - (x.c.exp || 0)));

    const errs = [];
    const dead = new Set();
    let tries = 0;
    for (const p of plan) {
      if (dead.has(p.b)) continue;
      if (tries++ >= 10) break;
      const res = await attempt(p.c, p.b);
      if (res.ok) return JSON.stringify({ ok: true, route: p.b, src: p.c.src, data: res.data, diag });
      errs.push(res.fail);
      if (res.status === 404 || res.status === 410) dead.add(p.b);   // endpoint gone: skip it for other tokens
      if (res.status === 429) break;
    }
    return JSON.stringify({ ok: false, error: errs.slice(0, 6).join('; ') || 'no route', diag });
    """#
}
