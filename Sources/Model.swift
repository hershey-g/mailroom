import AppKit
import WebKit
import Combine

private func info(_ key: String) -> String? { Bundle.main.object(forInfoDictionaryKey: key) as? String }

/// Mail or calendar.
enum Service: String, CaseIterable {
    case mail, calendar
    var title: String { self == .mail ? "Mail" : "Calendar" }
    var homeTitle: String { self == .mail ? "Go to Inbox" : "Go to Today" }
}

/// What this app is. Mailroom (role .mail) shows mail and, unless Calendar has its own app, calendar too.
/// Dayroom (role .calendar) shows calendar only.
enum AppRole: String {
    case mail, calendar
    static let current: AppRole = info("HGService").flatMap(AppRole.init(rawValue:)) ?? .mail

    var name: String { (Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String) ?? "Mailroom" }
    var scheme: String { info("HGScheme") ?? "mailroom" }

    /// The calendar app this build can hand off to (Dayroom).
    static var calendarAppName: String { info(current == .mail ? "HGSiblingName" : "CFBundleDisplayName") ?? "Dayroom" }
    static var calendarBundleID: String? { current == .mail ? info("HGSiblingBundleID") : Bundle.main.bundleIdentifier }
    static var mailAppName: String { info(current == .mail ? "CFBundleDisplayName" : "HGSiblingName") ?? "Mailroom" }
    static var mailBundleID: String? { current == .mail ? Bundle.main.bundleIdentifier : info("HGSiblingBundleID") }

    static func scheme(for role: AppRole) -> String {
        role == current ? (info("HGScheme") ?? role.rawValue) : (info("HGSiblingScheme") ?? role.rawValue)
    }
}

enum Provider: String, Codable, CaseIterable, Identifiable {
    case google, microsoftWork, microsoftPersonal, icloud
    var id: String { rawValue }
    var title: String {
        switch self {
        case .google: return "Gmail / Google Workspace"
        case .microsoftWork: return "Outlook / Microsoft 365 (work or school)"
        case .microsoftPersonal: return "Outlook.com / Hotmail (personal)"
        case .icloud: return "iCloud Mail"
        }
    }
    var short: String {
        switch self {
        case .google: return "Google"
        case .microsoftWork: return "Microsoft 365"
        case .microsoftPersonal: return "Outlook.com"
        case .icloud: return "iCloud"
        }
    }
    /// Whose account it is, for "Nothing changes in your X account."
    var company: String {
        switch self {
        case .google: return "Google"
        case .microsoftWork, .microsoftPersonal: return "Microsoft"
        case .icloud: return "Apple"
        }
    }
    var isMicrosoft: Bool { self == .microsoftWork || self == .microsoftPersonal }

    /// Best guess from the address. Company domains could be either; the person picks.
    static func guess(for email: String) -> Provider? {
        let d = email.split(separator: "@").last.map { $0.lowercased() } ?? ""
        if ["gmail.com", "googlemail.com"].contains(d) { return .google }
        if ["icloud.com", "me.com", "mac.com"].contains(d) { return .icloud }
        if ["outlook.com", "hotmail.com", "live.com", "msn.com", "passport.com"].contains(d)
            || d.hasPrefix("outlook.") || d.hasPrefix("hotmail.") || d.hasPrefix("live.") { return .microsoftPersonal }
        return nil
    }
}

enum AlertMode: String, Codable, CaseIterable, Identifiable {
    case primary, important, all, off
    var id: String { rawValue }
    func title(for provider: Provider) -> String {
        switch self {
        case .primary: return provider.isMicrosoft ? "Focused only" : "Primary only"
        case .important: return provider.isMicrosoft ? "Focused only" : "Important only"
        case .all: return "All new mail"
        case .off: return "Off"
        }
    }
    /// Outlook has one "Focused" filter, shown once. iCloud has no Primary or Important, so all or nothing.
    static func options(for provider: Provider) -> [AlertMode] {
        switch provider {
        case .google: return [.primary, .important, .all, .off]
        case .microsoftWork, .microsoftPersonal: return [.primary, .all, .off]
        case .icloud: return [.all, .off]
        }
    }
    /// The mode that actually applies: Outlook shows Important as Focused, iCloud treats any filter as all mail.
    func effective(for provider: Provider) -> AlertMode {
        switch provider {
        case .google: return self
        case .microsoftWork, .microsoftPersonal: return self == .important ? .primary : self
        case .icloud: return isFiltered ? .all : self
        }
    }
    /// Outlook treats Primary and Important the same: Focused inbox.
    var isFiltered: Bool { self == .primary || self == .important }
}

struct Account: Codable, Identifiable, Hashable {
    var id: String
    var label: String
    var email: String
    var storeID: UUID
    var alerts: AlertMode
    var provider: Provider
    /// iCloud only, optional: the Apple mail server sign-in name when the iCloud address is on the person's own
    /// domain (their Apple Account address). Not a secret; nil means try the address itself.
    var icloudUser: String?
    /// The account's own color (an AccountColor key) for the main window's top bar, so accounts are told apart
    /// at a glance. Given when the account is added; nil only on lists saved before colors existed.
    var color: String?

    init(id: String = UUID().uuidString, label: String, email: String, provider: Provider,
         storeID: UUID = UUID(), alerts: AlertMode? = nil) {
        self.id = id; self.label = label; self.email = email; self.provider = provider
        self.storeID = storeID; self.alerts = alerts ?? (provider == .icloud ? .all : .primary)
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        label = try c.decode(String.self, forKey: .label)
        email = try c.decode(String.self, forKey: .email)
        storeID = try c.decode(UUID.self, forKey: .storeID)
        // A provider this build doesn't know (added by a newer build) throws, so AccountStore keeps that entry
        // aside instead of losing the whole list. An unknown alert mode just falls back to the default.
        provider = try c.decodeIfPresent(Provider.self, forKey: .provider) ?? .google
        alerts = (try? c.decodeIfPresent(AlertMode.self, forKey: .alerts)) ?? .primary
        icloudUser = try? c.decodeIfPresent(String.self, forKey: .icloudUser)
        color = try? c.decodeIfPresent(String.self, forKey: .color)
    }

    func url(for service: Service) -> URL {
        let e = email.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? email
        switch (provider, service) {
        case (.google, .mail): return URL(string: "https://mail.google.com/mail/u/0/?authuser=\(e)")!
        case (.google, .calendar): return URL(string: "https://calendar.google.com/calendar/u/0/r?authuser=\(e)")!
        case (.microsoftWork, .mail): return URL(string: "https://outlook.office.com/mail/?login_hint=\(e)")!
        case (.microsoftWork, .calendar): return URL(string: "https://outlook.office.com/calendar/?login_hint=\(e)")!
        case (.microsoftPersonal, .mail): return URL(string: "https://outlook.live.com/mail/0/?login_hint=\(e)")!
        case (.microsoftPersonal, .calendar): return URL(string: "https://outlook.live.com/calendar/0/?login_hint=\(e)")!
        // iCloud takes no sign-in hint; signed out, these same pages show Apple's sign-in.
        case (.icloud, .mail): return URL(string: "https://www.icloud.com/mail/")!
        case (.icloud, .calendar): return URL(string: "https://www.icloud.com/calendar/")!
        }
    }

    /// Where to send a signed-out pane so the person lands on the right sign-in page.
    func signInURL(for service: Service) -> URL {
        let e = email.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? email
        switch provider {
        case .google:
            let cont = service == .mail ? "https://mail.google.com/mail/u/0/" : "https://calendar.google.com/calendar/u/0/r"
            let c = cont.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? cont
            return URL(string: "https://accounts.google.com/ServiceLogin?service=\(service == .mail ? "mail" : "cl")&continue=\(c)&Email=\(e)&login_hint=\(e)")!
        case .microsoftWork, .icloud:
            return url(for: service)
        case .microsoftPersonal:
            return URL(string: "https://outlook.live.com/owa/?nlp=1&login_hint=\(e)")!
        }
    }

    static func defaultLabel(for email: String) -> String {
        let domain = email.split(separator: "@").last.map(String.init)?.lowercased() ?? ""
        switch domain {
        case "", "gmail.com", "googlemail.com": return "Gmail"
        case "outlook.com", "hotmail.com", "live.com", "msn.com": return "Outlook"
        case "icloud.com", "me.com", "mac.com": return "iCloud"
        default:
            let name = domain.split(separator: ".").first.map(String.init) ?? domain
            return name.prefix(1).uppercased() + name.dropFirst()
        }
    }
}

struct PaneKey: Hashable {
    let account: String
    let service: Service
}

/// Accounts live in a preferences suite both apps share, so adding one in either app adds it to both.
@MainActor
final class AccountStore: ObservableObject {
    static let shared = AccountStore()
    static let changed = Notification.Name("com.hersheyg.mailroom.accountsChanged")

    let defaults: UserDefaults
    @Published private(set) var accounts: [Account] = []
    /// Saved entries this build can't read (a newer build's provider), kept as they are and written back on save.
    private var unreadable: [Any] = []
    /// Calendar lives in its own app (Dayroom) instead of a Mailroom tab.
    @Published private(set) var separateCalendar = false

    private init() {
        defaults = UserDefaults(suiteName: info("HGSharedSuite") ?? "com.hersheyg.mailroom.shared") ?? .standard
        load()
        DistributedNotificationCenter.default().addObserver(forName: Self.changed, object: nil, queue: .main) { [weak self] n in
            guard (n.object as? String) != Bundle.main.bundleIdentifier else { return }
            MainActor.assumeIsolated { self?.load() }
        }
    }

    func find(_ id: String) -> Account? { accounts.first { $0.id == id } }

    func load() {
        defaults.synchronize()
        let sep = defaults.object(forKey: "separateCalendar") as? Bool
            ?? (Bundle.main.object(forInfoDictionaryKey: "HGSeparateCalendarDefault") as? Bool ?? false)
        if sep != separateCalendar { separateCalendar = sep }
        guard let data = defaults.data(forKey: "accounts"), let list = Self.decodeAccounts(data) else {
            unreadable = []
            if !accounts.isEmpty { accounts = [] }
            return
        }
        unreadable = list.unreadable
        let colored = AccountColor.fillMissing(list.accounts)
        if colored != accounts { accounts = colored }
        // A list saved before colors existed gets them once. Both apps work them out the same way, so
        // whichever saves first, the other finds the same colors.
        if colored != list.accounts { save() }
    }

    /// The saved list, one entry at a time: an entry this build can't decode (a provider added later) is skipped
    /// and kept aside, never a reason to drop every account.
    static func decodeAccounts(_ data: Data) -> (accounts: [Account], unreadable: [Any])? {
        guard let raw = (try? JSONSerialization.jsonObject(with: data)) as? [Any] else { return nil }
        var accounts: [Account] = []
        var unreadable: [Any] = []
        for item in raw {
            if JSONSerialization.isValidJSONObject(item),
               let d = try? JSONSerialization.data(withJSONObject: item),
               let a = try? JSONDecoder().decode(Account.self, from: d) {
                accounts.append(a)
            } else {
                unreadable.append(item)
            }
        }
        return (accounts, unreadable)
    }

    /// Writes only the account list, so an edit in one app never overwrites the other's calendar setting.
    /// Entries this build couldn't read go back at the end, so a newer build still finds them.
    private func save() {
        if var data = try? JSONEncoder().encode(accounts) {
            if !unreadable.isEmpty, var list = (try? JSONSerialization.jsonObject(with: data)) as? [Any] {
                list.append(contentsOf: unreadable)
                if JSONSerialization.isValidJSONObject(list), let merged = try? JSONSerialization.data(withJSONObject: list) {
                    data = merged
                }
            }
            defaults.set(data, forKey: "accounts")
        }
        broadcast()
    }

    private func broadcast() {
        defaults.synchronize()
        DistributedNotificationCenter.default().postNotificationName(Self.changed, object: Bundle.main.bundleIdentifier,
                                                                     userInfo: nil, deliverImmediately: true)
    }

    func setSeparateCalendar(_ on: Bool) {
        guard on != separateCalendar else { return }
        separateCalendar = on
        defaults.set(on, forKey: "separateCalendar")
        broadcast()
    }

    @discardableResult
    func add(email raw: String, label rawLabel: String, provider: Provider) -> Account? {
        let email = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard email.contains("@") else { return nil }
        if let existing = accounts.first(where: { $0.email.caseInsensitiveCompare(email) == .orderedSame }) { return existing }
        let label = rawLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        var a = Account(label: label.isEmpty ? Account.defaultLabel(for: email) : label, email: email, provider: provider)
        a.color = AccountColor.next(after: accounts)
        accounts.append(a)
        save()
        return a
    }

    func update(_ a: Account) {
        guard let i = accounts.firstIndex(where: { $0.id == a.id }), accounts[i] != a else { return }
        accounts[i] = a
        save()
    }

    /// Sign-ins to wipe. Kept in the shared suite so the other app wipes its own copy too,
    /// even if it wasn't running when the account was removed.
    var removedStores: [UUID] {
        (defaults.stringArray(forKey: "removedStores") ?? []).compactMap(UUID.init(uuidString:))
    }

    func remove(_ id: String) {
        if let a = find(id) {
            let list = Set((defaults.stringArray(forKey: "removedStores") ?? []) + [a.storeID.uuidString])
            defaults.set(Array(list), forKey: "removedStores")
            if a.provider == .icloud {
                // The password belongs to the mail app's Keychain item. Delete it here when this is the mail app,
                // otherwise leave a note so the mail app deletes it next time it runs.
                if AppRole.current == .mail {
                    ICloudKeychain.delete(a.id)
                } else {
                    let pending = Set((defaults.stringArray(forKey: "removedICloudPasswords") ?? []) + [a.id])
                    defaults.set(Array(pending), forKey: "removedICloudPasswords")
                }
            }
        }
        accounts.removeAll { $0.id == id }
        save()
    }

    func move(from source: IndexSet, to destination: Int) {
        accounts.move(fromOffsets: source, toOffset: destination)
        save()
    }
}

@MainActor
final class AppModel: ObservableObject {
    static let shared = AppModel()

    let role = AppRole.current
    let store = AccountStore.shared
    @Published var accountID: String? {
        didSet { UserDefaults.standard.set(accountID, forKey: "account") }
    }
    @Published var service: Service {
        didSet { UserDefaults.standard.set(service.rawValue, forKey: "service") }
    }
    /// Unread inbox count per account id.
    @Published private(set) var unread: [String: Int] = [:]
    /// Calendar invitations not answered yet, across accounts.
    @Published private(set) var pendingInvites = 0
    @Published private(set) var panes: [PaneKey: WebPane] = [:]
    private var cancellables = Set<AnyCancellable>()

    private init() {
        accountID = UserDefaults.standard.string(forKey: "account")
        service = AppRole.current == .calendar ? .calendar
            : (UserDefaults.standard.string(forKey: "service").flatMap(Service.init(rawValue:)) ?? .mail)
    }

    var isReady = false
    var accounts: [Account] { store.accounts }

    /// Services this app shows right now.
    var services: [Service] {
        switch role {
        case .calendar: return [.calendar]
        case .mail: return store.separateCalendar ? [.mail] : [.mail, .calendar]
        }
    }
    /// This app owns meeting reminders: Dayroom while Calendar has its own app, Mailroom otherwise.
    var ownsCalendar: Bool { role == .calendar ? store.separateCalendar : !store.separateCalendar }

    var currentPane: WebPane? { accountID.flatMap { panes[PaneKey(account: $0, service: service)] } }
    func pane(_ account: String, _ service: Service) -> WebPane? { panes[PaneKey(account: account, service: service)] }

    func bootstrap() {
        isReady = true
        syncPanes()
        purgeRemovedStores()
        store.$accounts.dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.syncPanes(); self?.purgeRemovedStores() }
            .store(in: &cancellables)
        store.$separateCalendar.dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.syncPanes() }
            .store(in: &cancellables)
    }

    /// One live web view per account and service; mail and calendar of an account share one sign-in.
    private func syncPanes() {
        let list = store.accounts
        let want = Set(list.flatMap { a in services.map { PaneKey(account: a.id, service: $0) } })
        let ids = Set(list.map(\.id))
        for (key, pane) in panes where !want.contains(key) {
            if !ids.contains(key.account) { Popup.closeAll(account: key.account) }
            pane.webView.stopLoading()
            pane.webView.removeFromSuperview()
            WebExtensionsHost.shared.webViewClosed(pane.webView)
            panes[key] = nil
            if !ids.contains(key.account) {
                unread[key.account] = nil
                let dataStore = pane.webView.configuration.websiteDataStore
                let storeID = pane.account.storeID
                // Only wipe once every pane of the removed account is gone.
                if !panes.keys.contains(where: { $0.account == key.account }) {
                    Task { await Self.wipe(dataStore, id: storeID) }
                }
            }
        }
        for a in list {
            for s in services where panes[PaneKey(account: a.id, service: s)] == nil {
                panes[PaneKey(account: a.id, service: s)] =
                    WebPane(service: s, account: a, store: WKWebsiteDataStore(forIdentifier: a.storeID))
            }
        }
        if accountID.map({ ids.contains($0) }) != true { accountID = list.first?.id }
        if !services.contains(service) { service = services[0] }
        refreshBadge()
    }

    /// Clears cookies and site data for removed accounts, then deletes the store.
    /// removeData works while a store is still referenced; remove(forIdentifier:) needs it unused, so retry it.
    static func wipe(_ store: WKWebsiteDataStore, id: UUID) async {
        await store.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast)
        for attempt in 0..<5 {
            try? await Task.sleep(for: .seconds(2 + attempt * 3))
            if (try? await WKWebsiteDataStore.remove(forIdentifier: id)) != nil { return }
        }
    }

    private func purgeRemovedStores() {
        if role == .mail, let pending = store.defaults.stringArray(forKey: "removedICloudPasswords"), !pending.isEmpty {
            let liveIDs = Set(store.accounts.map(\.id))
            for id in pending where !liveIDs.contains(id) { ICloudKeychain.delete(id); ICloudStatus.shared.clear(id) }
            store.defaults.removeObject(forKey: "removedICloudPasswords")
        }
        let live = Set(store.accounts.map(\.storeID))
        for id in store.removedStores where !live.contains(id) {
            Task {
                let existing = await WKWebsiteDataStore.allDataStoreIdentifiers
                guard existing.contains(id) else { return }
                await Self.wipe(WKWebsiteDataStore(forIdentifier: id), id: id)
            }
        }
    }

    func select(_ id: String) {
        if accountID != id, store.find(id) != nil { accountID = id }
    }

    func show(_ s: Service) {
        if services.contains(s), service != s { service = s }
    }

    func setUnread(_ n: Int, for account: String) {
        guard unread[account] != n else { return }
        unread[account] = n
        refreshBadge()
    }

    func setPendingInvites(_ n: Int) {
        guard pendingInvites != n else { return }
        pendingInvites = n
        // The calendar app's Dock icon shows it, even when closed (read by the Dock tile plug-in).
        store.defaults.set(n, forKey: "pendingInvites")
        if role == .calendar { NSApp.dockTile.badgeLabel = n > 0 ? "\(n)" : nil }
    }

    private func refreshBadge() {
        guard role == .mail else { return }
        let ids = Set(store.accounts.map(\.id))
        let total = unread.filter { ids.contains($0.key) }.values.reduce(0, +)
        NSApp.dockTile.badgeLabel = total > 0 ? "\(total)" : nil
    }

    /// After signing in somewhere for an account, bring its other panes back home if they're stranded.
    func sessionChanged(account: String) {
        for s in services {
            guard let p = pane(account, s) else { continue }
            if p.webView.url.flatMap(Links.service(for:)) != s && !p.webView.isLoading { p.reloadHome() }
        }
    }

    /// Opens a provider URL in the right pane here, or hands it to the calendar/mail app that owns it.
    func route(_ url: URL, account: String, service target: Service) {
        guard services.contains(target) else {
            Sibling.open(url, account: account, role: target == .calendar ? .calendar : .mail)
            return
        }
        select(account)
        show(target)
        pane(account, target)?.webView.load(URLRequest(url: url))
        (NSApp.delegate as? AppDelegate)?.showMain()
    }

    /// <scheme>://open?account=<id>&url=<encoded provider url>
    func handleIncoming(_ url: URL) {
        guard url.scheme == role.scheme else { return }
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let acct = items.first { $0.name == "account" }?.value.flatMap { store.find($0)?.id } ?? accountID
        guard let acct else { (NSApp.delegate as? AppDelegate)?.showMain(); return }
        if let raw = items.first(where: { $0.name == "url" })?.value, let target = URL(string: raw),
           target.scheme?.lowercased() == "https", let s = Links.service(for: target), services.contains(s),
           ["/mail", "/calendar", "/owa"].contains(where: { target.path.lowercased().hasPrefix($0) }) {
            route(target, account: acct, service: s)
        } else {
            select(acct)
            (NSApp.delegate as? AppDelegate)?.showMain()
        }
    }

    func openMessage(account: String, messageID: String, link: URL?) {
        select(account)
        show(.mail)
        guard let p = pane(account, .mail) else { return }
        if p.account.provider == .google {
            let safe = messageID.filter { $0.isHexDigit }
            guard !safe.isEmpty else { return }
            if p.webView.url?.host == "mail.google.com" {
                p.webView.evaluateJavaScript("location.hash = '#all/\(safe)'")
            } else {
                p.webView.load(URLRequest(url: URL(string: "https://mail.google.com/mail/u/0/#all/\(safe)")!))
            }
        } else if let link, link.scheme == "https", Links.isOutlookHost(link) {
            p.webView.load(URLRequest(url: link))
        }
    }
}

/// Hand-off between Mailroom and its separate calendar app.
@MainActor
enum Sibling {
    static func appURL(_ role: AppRole) -> URL? {
        if role == .calendar, AppRole.current == .mail { return CalendarApp.installed }   // never the copy inside Mailroom
        let id = role == .calendar ? AppRole.calendarBundleID : AppRole.mailBundleID
        return id.flatMap { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }
    }

    static func open(_ url: URL, account: String, role: AppRole) {
        let enc = url.absoluteString.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""
        let acct = account.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? account
        guard let app = appURL(role),
              let link = URL(string: "\(AppRole.scheme(for: role))://open?account=\(acct)&url=\(enc)") else {
            NSWorkspace.shared.open(url)
            return
        }
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = true
        NSWorkspace.shared.open([link], withApplicationAt: app, configuration: cfg)
    }

    static func launch(_ role: AppRole, account: String?) {
        guard let app = appURL(role) else { return }
        let acct = (account ?? "").addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = true
        NSWorkspace.shared.open([URL(string: "\(AppRole.scheme(for: role))://open?account=\(acct)")!],
                                withApplicationAt: app, configuration: cfg)
    }
}
