import AppKit
import WebKit
import Combine
import UserNotifications

/// Reminder settings (Calendar app). Lead 0 = no early alert.
enum ReminderSettings {
    static var leadMinutes: Int { UserDefaults.standard.object(forKey: "reminderLead") as? Int ?? 5 }
    static var atStart: Bool { UserDefaults.standard.object(forKey: "reminderAtStart") as? Bool ?? true }
}

struct CalEvent {
    let id: String
    let title: String
    let start: Date
    let link: URL?
    let join: URL?        // Zoom, Teams or Meet link
    let location: String?
    let account: String
    /// An invitation you haven't answered yet (counts toward the calendar badge).
    var needsResponse = false
}

/// How far ahead to look: reminders use the next 26 hours, the unanswered-invites badge the next 30 days.
private let lookahead: TimeInterval = 30 * 24 * 3600
private let reminderWindow: TimeInterval = 26 * 3600

/// Calendar app: alerts 5 minutes before each meeting and again when it starts.
/// Events come straight from each account's signed-in Calendar page (no macOS calendar accounts).
/// Alerts are scheduled with macOS ahead of time, so they fire even if the app isn't running.
@MainActor
final class MeetingReminders {
    static let plainCategory = "meeting"
    static let joinAction = "join"
    static let openAction = "open"
    /// One notification category per meeting service, so the button says what it joins.
    static func category(for join: URL?) -> String {
        guard let join else { return plainCategory }
        if Links.isZoom(join) { return "meeting.zoom" }
        if Links.isTeams(join) { return "meeting.teams" }
        if Links.isOtherMeeting(join) { return "meeting.other" }
        return "meeting.meet"
    }

    private var timer: Timer?
    private var running = false
    private var rerun = false
    private var cancellables = Set<AnyCancellable>()

    private var leads: [(seconds: TimeInterval, kind: String)] {
        var l: [(seconds: TimeInterval, kind: String)] = []
        if ReminderSettings.leadMinutes > 0 { l.append((seconds: TimeInterval(ReminderSettings.leadMinutes * 60), kind: "soon")) }
        if ReminderSettings.atStart { l.append((seconds: 0, kind: "now")) }
        return l
    }

    private lazy var timeFormatter: DateFormatter = {
        let f = DateFormatter(); f.dateStyle = .none; f.timeStyle = .short; return f
    }()

    func start() {
        // Clicking a meeting alert joins the call; the buttons are Join and Open in Calendar.
        let open = UNNotificationAction(identifier: Self.openAction, title: "Open in Calendar", options: [.foreground])
        func meeting(_ id: String, _ title: String) -> UNNotificationCategory {
            UNNotificationCategory(identifier: id,
                                   actions: [UNNotificationAction(identifier: Self.joinAction, title: title, options: [.foreground]), open],
                                   intentIdentifiers: [])
        }
        UNUserNotificationCenter.current().setNotificationCategories([
            meeting("meeting.zoom", "Join Zoom"),
            meeting("meeting.teams", "Join Teams"),
            meeting("meeting.meet", "Join Meet"),
            meeting("meeting.other", "Join"),
            UNNotificationCategory(identifier: Self.plainCategory, actions: [], intentIdentifiers: []),
            VerificationCodes.notificationCategory,
        ])
        timer = Timer.scheduledTimer(withTimeInterval: 180, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.trigger() }
        }
        // New accounts (once their page loads) and settings changes reschedule.
        AppModel.shared.$panes
            .debounce(for: .seconds(12), scheduler: RunLoop.main)
            .sink { [weak self] _ in self?.trigger() }
            .store(in: &cancellables)
        NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
            .map { _ in "\(ReminderSettings.leadMinutes)|\(ReminderSettings.atStart)" }
            .prepend("\(ReminderSettings.leadMinutes)|\(ReminderSettings.atStart)")
            .removeDuplicates()
            .dropFirst()
            .debounce(for: .seconds(1), scheduler: RunLoop.main)
            .sink { [weak self] _ in self?.trigger() }
            .store(in: &cancellables)
    }

    private var lastRun = Date.distantPast

    /// Drops every meeting alert this app scheduled.
    static func clearAll() async {
        let center = UNUserNotificationCenter.current()
        let ids = await center.pendingNotificationRequests().map(\.identifier).filter { $0.hasPrefix("mtg-") }
        center.removePendingNotificationRequests(withIdentifiers: ids)
    }
    func trigger() { Task { await refresh() } }

    // MARK: Fetch

    /// Runs inside the signed-in Calendar page: same Google session, same first-party API the page uses.
    private static let fetchJS = """
    const m = document.cookie.match(/(?:^|;\\s*)SAPISID=([^;]+)/) || document.cookie.match(/(?:^|;\\s*)__Secure-3PAPISID=([^;]+)/);
    if (!m) return JSON.stringify({error: 'signed-out'});
    const origin = location.origin;
    const ts = Math.floor(Date.now() / 1000);
    const digest = await crypto.subtle.digest('SHA-1', new TextEncoder().encode(ts + ' ' + m[1] + ' ' + origin));
    const hex = Array.from(new Uint8Array(digest)).map(b => b.toString(16).padStart(2, '0')).join('');
    const headers = {'Authorization': 'SAPISIDHASH ' + ts + '_' + hex, 'X-Origin': origin, 'X-Goog-AuthUser': '0'};
    const html = document.documentElement.innerHTML;
    const keys = Array.from(new Set(html.match(/AIza[0-9A-Za-z_\\-]{35}/g) || []));
    if (cachedKey) keys.unshift(cachedKey);
    const q = new URLSearchParams({timeMin, timeMax, singleEvents: 'true', orderBy: 'startTime', maxResults: '250'});
    let errs = []; let last = 'no-keys';
    const plain = {'Authorization': headers['Authorization'], 'X-Goog-AuthUser': '0'};
    for (const host of ['https://clients6.google.com', 'https://www.googleapis.com']) {
      for (const key of (keys.length ? keys : [''])) {
       for (const h of [headers, plain]) {
        const p = new URLSearchParams(q); if (key) p.set('key', key);
        try {
          const r = await fetch(host + '/calendar/v3/calendars/primary/events?' + p, {credentials: 'include', headers: h});
          const t = await r.text();
          if (r.ok) return JSON.stringify({key, body: t});
          last = host + ' ' + r.status + ' ' + t.slice(0, 160); errs.push((key||'nokey').slice(0,8) + ' ' + host.slice(8,16) + ' ' + r.status + ' ' + t.replace(/\\s+/g,' ').slice(0, 140));
        } catch (e) { last = host + ' ' + e; errs.push(host.slice(8,16) + ' ' + e); }
       }
      }
    }
    return JSON.stringify({error: errs.slice(0, 6).join(' || ') + ' | keys=' + keys.length});
    """

    struct FetchError: Error { let message: String }

    private func fetch(_ pane: WebPane) async -> Result<[CalEvent], FetchError> {
        let iso = ISO8601DateFormatter()
        let now = Date()
        let keyDefault = "calendarAPIKey.\(pane.account.id)"
        let args: [String: Any] = [
            "timeMin": iso.string(from: now.addingTimeInterval(-60)),
            "timeMax": iso.string(from: now.addingTimeInterval(lookahead)),
            "cachedKey": UserDefaults.standard.string(forKey: keyDefault) ?? "",
        ]
        let raw: Any?
        do {
            raw = try await pane.webView.callAsyncJavaScript(Self.fetchJS, arguments: args, in: nil, contentWorld: .page)
        } catch {
            return .failure(FetchError(message: "js: \(error.localizedDescription)"))
        }
        guard let s = raw as? String, let outer = try? JSONSerialization.jsonObject(with: Data(s.utf8)) as? [String: Any] else {
            return .failure(FetchError(message: "bad result"))
        }
        if let err = outer["error"] as? String { return .failure(FetchError(message: err)) }
        if let key = outer["key"] as? String, !key.isEmpty { UserDefaults.standard.set(key, forKey: keyDefault) }
        guard let body = outer["body"] as? String,
              let json = try? JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any],
              let items = json["items"] as? [[String: Any]] else { return .failure(FetchError(message: "no items")) }
        return .success(items.compactMap { Self.event(from: $0, account: pane.account.id) })
    }

    private static func date(_ s: String?) -> Date? {
        guard let s else { return nil }
        let f = ISO8601DateFormatter()
        if let d = f.date(from: s) { return d }
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.date(from: s)
    }

    private static func event(from item: [String: Any], account: String) -> CalEvent? {
        guard (item["status"] as? String) != "cancelled",
              let start = item["start"] as? [String: Any],
              let when = date(start["dateTime"] as? String) else { return nil }          // all-day has only "date"
        let type = item["eventType"] as? String ?? "default"
        guard type == "default" || type == "fromGmail" else { return nil }            // skip focus time, OOO, working location
        let attendees = item["attendees"] as? [[String: Any]] ?? []
        let mine = attendees.first(where: { $0["self"] as? Bool == true })
        if mine?["responseStatus"] as? String == "declined" { return nil }
        let needsResponse = mine?["responseStatus"] as? String == "needsAction" && mine?["organizer"] as? Bool != true

        var join: URL?
        if let conf = item["conferenceData"] as? [String: Any],
           let points = conf["entryPoints"] as? [[String: Any]] {
            let uris = points.compactMap { ($0["uri"] as? String).flatMap(URL.init(string:)) }
            join = uris.first(where: Links.isMeeting)
        }
        let location = item["location"] as? String
        join = join ?? Links.firstMeetingLink(in: location) ?? Links.firstMeetingLink(in: item["description"] as? String)
        if join == nil, let meet = (item["hangoutLink"] as? String).flatMap(URL.init(string:)), meet.scheme == "https" {
            join = meet   // Google Meet
        }

        var link = (item["htmlLink"] as? String).flatMap(URL.init(string:))
        if let l = link?.absoluteString, l.contains("www.google.com/calendar") {
            link = URL(string: l.replacingOccurrences(of: "www.google.com/calendar", with: "calendar.google.com/calendar"))
        }
        let title = (item["summary"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "Meeting"
        return CalEvent(id: item["id"] as? String ?? UUID().uuidString, title: title, start: when,
                        link: link, join: join, location: location, account: account, needsResponse: needsResponse)
    }

    // MARK: Schedule

    func refresh() async {
        guard !running else { rerun = true; return }
        running = true
        lastRun = Date()
        defer {
            running = false
            if rerun { rerun = false; trigger() }
        }

        var events: [CalEvent] = []
        var okAccounts = Set<String>()
        var status: [String: String] = [:]
        guard AppModel.shared.ownsCalendar else {
            // The other app owns reminders now, so drop ours to avoid doubles.
            await Self.clearAll()
            return
        }
        let accounts = AppModel.shared.accounts
        for a in accounts {
            // iCloud calendars aren't covered yet: icloud.com has no calendar API the page exposes that we read,
            // and CalDAV would need its own client. The iCloud calendar pane itself works; it just gets no
            // reminders from this app. Skipped here so nothing else changes for the other accounts.
            guard a.provider != .icloud else { status[a.id] = "iCloud: reminders not supported"; continue }
            guard let pane = AppModel.shared.pane(a.id, .calendar) else { status[a.id] = "no calendar"; continue }
            let onCalendar = a.provider == .google ? pane.webView.url?.host == "calendar.google.com"
                                                   : pane.webView.url.map(Links.isOutlookHost) == true
            guard onCalendar else { status[a.id] = "not signed in"; continue }
            let result: Result<[CalEvent], FetchError>
            if a.provider == .google {
                result = await fetch(pane)
            } else {
                let now = Date()
                switch await Outlook.events(in: pane.webView, from: now.addingTimeInterval(-60),
                                            to: now.addingTimeInterval(lookahead), accountID: a.id) {
                case .success(let l): result = .success(l)
                case .failure(let e): result = .failure(FetchError(message: e.localizedDescription))
                }
            }
            switch result {
            case .success(let list):
                events += list
                okAccounts.insert(a.id)
                status[a.id] = "ok: \(list.count) events"
            case .failure(let err):
                status[a.id] = "error: \(err.message)"
            }
        }
        UserDefaults.standard.set(status, forKey: "reminderStatus")   // defaults read com.hersheyg.calendar reminderStatus

        // Same invite on both accounts: one set of alerts.
        var seen = Set<String>()
        let now = Date()
        let upcoming = events.sorted { ($0.join != nil ? 0 : 1) < ($1.join != nil ? 0 : 1) }
            .filter { $0.start > now && seen.insert("\($0.title)|\($0.start.timeIntervalSince1970)").inserted }
        // Unanswered invitations badge (only from accounts we heard from this round).
        if !okAccounts.isEmpty { AppModel.shared.setPendingInvites(upcoming.filter(\.needsResponse).count) }
        let unique = upcoming.filter { $0.start.timeIntervalSince(now) <= reminderWindow }

        var requests: [UNNotificationRequest] = []
        for e in unique {
            let at = timeFormatter.string(from: e.start)
            for lead in leads {
                let fire = e.start.addingTimeInterval(-lead.seconds)
                guard fire > now else { continue }
                let c = UNMutableNotificationContent()
                c.title = e.title
                let mins = Int(lead.seconds / 60)
                c.subtitle = lead.kind == "now" ? "Starting now" : "In \(mins) minute\(mins == 1 ? "" : "s"), at \(at)"
                if let j = e.join {
                    let service = Links.isZoom(j) ? "Zoom" : Links.isTeams(j) ? "Teams" : Links.isMeet(j) ? "Google Meet"
                        : (j.host ?? "Video call")
                    c.body = "\(service) · Click to join"
                } else if let loc = e.location, !loc.isEmpty { c.body = loc }
                c.sound = .default
                c.categoryIdentifier = Self.category(for: e.join)
                c.threadIdentifier = "meetings"
                c.userInfo = ["kind": lead.kind, "join": e.join?.absoluteString ?? "",
                              "link": e.link?.absoluteString ?? "", "account": e.account]
                let comps = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute, .second], from: fire)
                let id = "mtg-\(e.account)-\(e.id)-\(Int(e.start.timeIntervalSince1970))-\(lead.kind)"
                requests.append(UNNotificationRequest(identifier: id, content: c,
                                                      trigger: UNCalendarNotificationTrigger(dateMatching: comps, repeats: false)))
            }
        }
        UserDefaults.standard.set(requests.count, forKey: "remindersScheduled")

        // Replace alerts only for accounts we actually heard from, so a hiccup never wipes good reminders.
        let center = UNUserNotificationCenter.current()
        let wanted = Set(requests.map(\.identifier))
        let pending = await center.pendingNotificationRequests().map(\.identifier)
        // An id is mtg-<account>-<event>-<start>-<kind>. The same meeting can sit under two accounts;
        // whichever one we keep now, drop the other account's copy so it never fires twice.
        func split(_ id: String) -> (account: String, rest: String)? {
            guard let a = accounts.first(where: { id.hasPrefix("mtg-\($0.id)-") }) else { return nil }
            return (a.id, String(id.dropFirst("mtg-\(a.id)-".count)))
        }
        let wantedRest = Set(requests.compactMap { split($0.identifier)?.rest })
        let stale = pending.filter { id in
            guard id.hasPrefix("mtg-"), !wanted.contains(id) else { return false }
            guard let parts = split(id) else { return true }                  // account no longer exists
            return okAccounts.contains(parts.account) || wantedRest.contains(parts.rest)
        }
        center.removePendingNotificationRequests(withIdentifiers: stale)
        for r in requests { try? await center.add(r) }
    }
}
