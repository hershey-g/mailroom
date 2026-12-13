import SwiftUI
import WebKit
import Combine

/// Mail or calendar.
enum Service: String, CaseIterable, Codable, Identifiable {
    case mail, calendar
    var id: String { rawValue }
    var title: String { self == .mail ? "Mail" : "Calendar" }
}

enum Provider: String, Codable, CaseIterable, Identifiable {
    case google, microsoftWork, microsoftPersonal, icloud
    var id: String { rawValue }
    var title: String {
        switch self {
        case .google: return "Gmail / Google Workspace"
        case .microsoftWork: return "Microsoft 365 (work or school)"
        case .microsoftPersonal: return "Outlook.com / Hotmail"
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
    /// Who runs the sign-in page, for messages ("Microsoft stopped access").
    var company: String {
        switch self {
        case .google: return "Google"
        case .microsoftWork, .microsoftPersonal: return "Microsoft"
        case .icloud: return "Apple"
        }
    }
    var isMicrosoft: Bool { self == .microsoftWork || self == .microsoftPersonal }

    /// The provider name the push server uses.
    var pushProvider: String {
        switch self {
        case .google: return "google"
        case .microsoftWork, .microsoftPersonal: return "microsoft"
        case .icloud: return "icloud"
        }
    }

    /// Best guess from the address. Company domains could be either; the person picks.
    static func guess(for email: String) -> Provider? {
        let d = email.split(separator: "@").last.map { $0.lowercased() } ?? ""
        if ["gmail.com", "googlemail.com"].contains(d) { return .google }
        if ["outlook.com", "hotmail.com", "live.com", "msn.com", "passport.com"].contains(d)
            || d.hasPrefix("outlook.") || d.hasPrefix("hotmail.") || d.hasPrefix("live.") { return .microsoftPersonal }
        if ["icloud.com", "me.com", "mac.com"].contains(d) { return .icloud }
        return nil
    }
}

struct Account: Codable, Identifiable, Hashable {
    var id: String
    var label: String
    var email: String
    var provider: Provider
    /// Each account signs in inside its own WKWebsiteDataStore, so sessions never mix.
    var storeID: UUID
    /// Push alerts for this account (the push server watches Gmail, Outlook and iCloud mailboxes).
    var alerts: Bool
    /// iCloud only, optional: the sign-in name sent with the app-specific password when the iCloud address is on
    /// the person's own domain (their Apple Account email). Not a secret; kept so the next try fills it in.
    var icloudUser: String?

    init(id: String = UUID().uuidString, label: String, email: String, provider: Provider,
         storeID: UUID = UUID(), alerts: Bool = true) {
        self.id = id; self.label = label; self.email = email; self.provider = provider
        self.storeID = storeID; self.alerts = alerts
    }

    /// Every provider can get alerts now. Google and Microsoft connect through a sign-in page,
    /// iCloud with an app-specific password.
    var supportsPush: Bool { true }

    /// Same URLs as the Mac app. On an iPhone user agent Gmail redirects these to its mobile web UI.
    func url(for service: Service) -> URL {
        let e = email.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? email
        switch (provider, service) {
        case (.google, .mail): return URL(string: "https://mail.google.com/mail/u/0/?authuser=\(e)")!
        case (.google, .calendar): return URL(string: "https://calendar.google.com/calendar/u/0/r?authuser=\(e)")!
        case (.microsoftWork, .mail): return URL(string: "https://outlook.office.com/mail/?login_hint=\(e)")!
        case (.microsoftWork, .calendar): return URL(string: "https://outlook.office.com/calendar/?login_hint=\(e)")!
        case (.microsoftPersonal, .mail): return URL(string: "https://outlook.live.com/mail/0/?login_hint=\(e)")!
        case (.microsoftPersonal, .calendar): return URL(string: "https://outlook.live.com/calendar/0/?login_hint=\(e)")!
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
        case .microsoftWork:
            return url(for: service)
        case .microsoftPersonal:
            return URL(string: "https://outlook.live.com/owa/?nlp=1&login_hint=\(e)")!
        case .icloud:
            // iCloud shows its own sign-in on the app page.
            return url(for: service)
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

    var initial: String { String(label.first ?? email.first ?? "?").uppercased() }
}

struct PaneKey: Hashable {
    let account: String
    let service: Service
}

/// The account list, kept in UserDefaults.
@MainActor
final class AccountStore: ObservableObject {
    static let shared = AccountStore()

    private let defaults = UserDefaults.standard
    @Published private(set) var accounts: [Account] = []
    /// Saved entries this build can't read (a provider added by a newer build), kept and written back on save.
    private var unreadable: [Any] = []

    private init() {
        if let data = defaults.data(forKey: "accounts"), let list = Self.decodeAccounts(data) {
            accounts = list.accounts
            unreadable = list.unreadable
        }
    }

    /// The saved list, one entry at a time: an entry this build can't decode is kept aside, never a reason to
    /// drop every account.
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

    func find(_ id: String) -> Account? { accounts.first { $0.id == id } }
    func find(email: String) -> Account? {
        accounts.first { $0.email.caseInsensitiveCompare(email) == .orderedSame }
    }

    private func save() {
        guard var data = try? JSONEncoder().encode(accounts) else { return }
        if !unreadable.isEmpty, var list = (try? JSONSerialization.jsonObject(with: data)) as? [Any] {
            list.append(contentsOf: unreadable)
            if JSONSerialization.isValidJSONObject(list), let merged = try? JSONSerialization.data(withJSONObject: list) {
                data = merged
            }
        }
        defaults.set(data, forKey: "accounts")
    }

    @discardableResult
    func add(email raw: String, label rawLabel: String, provider: Provider) -> Account? {
        let email = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard email.contains("@"), !email.contains(" ") else { return nil }
        if let existing = find(email: email) { return existing }
        let label = rawLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        let a = Account(label: label.isEmpty ? Account.defaultLabel(for: email) : label, email: email, provider: provider)
        accounts.append(a)
        save()
        return a
    }

    func update(_ a: Account) {
        guard let i = accounts.firstIndex(where: { $0.id == a.id }), accounts[i] != a else { return }
        accounts[i] = a
        save()
    }

    /// Sign-ins still to wipe. Kept so a wipe that couldn't finish is retried next launch.
    var removedStores: [UUID] {
        (defaults.stringArray(forKey: "removedStores") ?? []).compactMap(UUID.init(uuidString:))
    }

    func markWiped(_ id: UUID) {
        defaults.set(removedStores.filter { $0 != id }.map(\.uuidString), forKey: "removedStores")
    }

    func remove(_ id: String) {
        if let a = find(id) {
            let list = Set(removedStores.map(\.uuidString) + [a.storeID.uuidString])
            defaults.set(Array(list), forKey: "removedStores")
        }
        accounts.removeAll { $0.id == id }
        save()
    }

    func move(from source: IndexSet, to destination: Int) {
        accounts.move(fromOffsets: source, toOffset: destination)
        save()
    }
}

/// Which account and service are on screen, and the live web views. Web views are made on first use
/// and kept for the whole session, so switching is instant and nothing reloads.
@MainActor
final class AppModel: ObservableObject {
    static let shared = AppModel()

    let store = AccountStore.shared
    @Published var selectedID: String? {
        didSet { UserDefaults.standard.set(selectedID, forKey: "selectedAccount") }
    }
    @Published private var serviceByAccount: [String: Service] {
        didSet { UserDefaults.standard.set(serviceByAccount.mapValues(\.rawValue), forKey: "serviceByAccount") }
    }
    /// Not @Published: panes are made lazily while SwiftUI renders, which must not publish changes.
    private var panes: [PaneKey: WebPane] = [:]
    private var cancellables = Set<AnyCancellable>()

    private init() {
        let saved = UserDefaults.standard.dictionary(forKey: "serviceByAccount") as? [String: String] ?? [:]
        serviceByAccount = saved.compactMapValues(Service.init(rawValue:))
        selectedID = UserDefaults.standard.string(forKey: "selectedAccount")
        store.$accounts
            .receive(on: RunLoop.main)
            .sink { [weak self] list in self?.accountsChanged(list) }
            .store(in: &cancellables)
        purgeRemovedStores()
    }

    var accounts: [Account] { store.accounts }

    var current: Account? {
        selectedID.flatMap { store.find($0) } ?? store.accounts.first
    }

    func service(for account: Account) -> Service { serviceByAccount[account.id] ?? .mail }

    func pane(_ account: Account, _ service: Service) -> WebPane {
        let key = PaneKey(account: account.id, service: service)
        if let p = panes[key] { return p }
        let p = WebPane(service: service, account: account, store: WKWebsiteDataStore(forIdentifier: account.storeID))
        panes[key] = p
        return p
    }

    func existingPane(_ accountID: String, _ service: Service) -> WebPane? {
        panes[PaneKey(account: accountID, service: service)]
    }

    func select(_ id: String) {
        guard store.find(id) != nil, selectedID != id else { return }
        selectedID = id
    }

    func show(_ s: Service, for accountID: String) {
        guard serviceByAccount[accountID] != s else { return }
        serviceByAccount[accountID] = s
    }

    /// Pull a pane back to its start page (the inbox, or today).
    func goHome() {
        guard let a = current else { return }
        pane(a, service(for: a)).reloadHome()
    }

    private func accountsChanged(_ list: [Account]) {
        let ids = Set(list.map(\.id))
        var gone: [UUID: [WebPane]] = [:]
        for (key, pane) in panes where !ids.contains(key.account) {
            gone[pane.account.storeID, default: []].append(pane)
            panes[key] = nil
        }
        for (storeID, closing) in gone {
            closing.forEach { $0.close() }
            Popup.closeAll(storeID: storeID)
            Task { await Self.wipe(storeID) }
        }
        // Labels and alert switches change without a new pane; keep each pane's copy current.
        for a in list { for s in Service.allCases { panes[PaneKey(account: a.id, service: s)]?.account = a } }
        if let sel = selectedID, !ids.contains(sel) { selectedID = list.first?.id }
        if selectedID == nil { selectedID = list.first?.id }
        serviceByAccount = serviceByAccount.filter { ids.contains($0.key) }
    }

    /// Clears cookies and site data for a removed account, then deletes its store.
    /// remove(forIdentifier:) needs the store unused, so it is retried while web views wind down.
    static func wipe(_ id: UUID) async {
        await clearData(id)
        for attempt in 0..<5 {
            try? await Task.sleep(for: .seconds(2 + attempt * 3))
            if (try? await WKWebsiteDataStore.remove(forIdentifier: id)) != nil {
                AccountStore.shared.markWiped(id)
                return
            }
        }
    }

    private static func clearData(_ id: UUID) async {
        let store = WKWebsiteDataStore(forIdentifier: id)
        await store.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast)
    }

    private func purgeRemovedStores() {
        let live = Set(store.accounts.map(\.storeID))
        for id in store.removedStores where !live.contains(id) {
            Task {
                let existing = await WKWebsiteDataStore.allDataStoreIdentifiers
                guard existing.contains(id) else { AccountStore.shared.markWiped(id); return }
                await Self.wipe(id)
            }
        }
    }

    /// A link from one service to the other (an invite in Mail opening Calendar). Same account, other pane.
    func route(_ url: URL, account: String, service target: Service) {
        guard let a = store.find(account) else { return }
        select(account)
        show(target, for: account)
        pane(a, target).webView.load(URLRequest(url: url))
    }

    /// Tapped a push alert: open that account's Mail, on that message where the provider allows it.
    /// The account's own provider decides the route; the payload's `provider` is only a hint.
    func handleNotification(account email: String?, threadId: String?, messageId: String?, kind: String?) {
        guard let email, let a = store.find(email: email) else { return }
        select(a.id)
        if kind == "reconnect" {
            // Settings, scrolled to this account's alerts row.
            NotificationCenter.default.post(name: .openSettings, object: a.id)
            return
        }
        show(.mail, for: a.id)
        let p = pane(a, .mail)
        switch a.provider {
        case .google:
            if let threadId { p.openThread(threadId) } else { p.reloadHome() }
        case .microsoftWork, .microsoftPersonal:
            if let messageId { p.openOutlookMessage(messageId) } else { p.reloadHome() }
        case .icloud:
            p.showHome()
        }
    }
}

extension Notification.Name {
    static let openSettings = Notification.Name("com.hersheyg.mailroom.openSettings")
}
