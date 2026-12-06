import UIKit
import UserNotifications
import AuthenticationServices
import Combine

/// Talks to Hershey's push server (the Cloudflare Worker in push/).
///
/// 1. Pair: a one-time code from `npm run pair-code` is traded for a device id and secret (kept in the Keychain).
/// 2. Register: the APNs token and the accounts (label, alerts on/off) go to POST /v1/devices.
/// 3. Connect alerts: per Google or Microsoft account, the provider's consent page opens in
///    ASWebAuthenticationSession so the server can watch that mailbox. iCloud accounts send an Apple
///    app-specific password once to POST /v1/icloud instead; it is never kept on the phone.
@MainActor
final class PushClient: ObservableObject {
    static let shared = PushClient()
    static let defaultServer = "https://push.hersheyg.app"

    struct Credential: Codable, Equatable {
        let server: String
        let deviceId: String
        let secret: String
    }

    enum Status: Equatable {
        case notConnected, connected, reconnect
    }

    @Published var serverURL: String {
        didSet { UserDefaults.standard.set(serverURL, forKey: "pushServer") }
    }
    @Published private(set) var credential: Credential?
    @Published private(set) var statuses: [String: Status] = [:]   // lower-cased email -> status
    @Published private(set) var permission: UNAuthorizationStatus = .notDetermined
    @Published private(set) var busy = false
    @Published var message: String?

    private var apnsToken: String? {
        didSet { UserDefaults.standard.set(apnsToken, forKey: "apnsToken") }
    }
    private var authSession: ASWebAuthenticationSession?
    private let anchor = AuthAnchor()
    private var cancellables = Set<AnyCancellable>()
    private var syncTask: Task<Void, Never>?

    var isPaired: Bool { credential?.server == normalizedServer }

    private init() {
        serverURL = UserDefaults.standard.string(forKey: "pushServer") ?? Self.defaultServer
        apnsToken = UserDefaults.standard.string(forKey: "apnsToken")
        if let data = Keychain.load(account: "device"), let c = try? JSONDecoder().decode(Credential.self, from: data) {
            credential = c
        }
        // Labels, order, alert switches and removals reach the server a moment after they change.
        AccountStore.shared.$accounts
            .dropFirst()
            .map { $0.filter(\.supportsPush).map { "\($0.email)|\($0.label)|\($0.alerts)" } }
            .removeDuplicates()
            .debounce(for: .seconds(1), scheduler: RunLoop.main)
            .sink { [weak self] _ in self?.scheduleSync() }
            .store(in: &cancellables)
    }

    private var normalizedServer: String {
        var s = serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
        while s.hasSuffix("/") { s.removeLast() }
        return s
    }

    func status(for account: Account) -> Status {
        statuses[account.email.lowercased()] ?? .notConnected
    }

    // MARK: Launch and permission

    func appLaunched() {
        Task {
            await refreshPermission()
            if isPaired, permission == .authorized || permission == .provisional {
                UIApplication.shared.registerForRemoteNotifications()
            }
        }
    }

    func refreshPermission() async {
        permission = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
    }

    /// Asks for permission (first time) and registers with APNs. The token arrives in the app delegate.
    func enableNotifications() async {
        do {
            _ = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])
        } catch {
            message = "Couldn't turn on notifications."
        }
        await refreshPermission()
        if permission == .authorized || permission == .provisional {
            UIApplication.shared.registerForRemoteNotifications()
        }
    }

    func didRegister(token: String) {
        let changed = token != apnsToken
        apnsToken = token
        if changed || isPaired { scheduleSync() }
    }

    func didFailToRegister(_ error: Error) {
        message = "This iPhone couldn't register for push alerts. Check that it's online."
    }

    // MARK: Pairing

    func pair(code: String) async {
        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        guard URL(string: normalizedServer)?.scheme == "https" else {
            message = "The server address must start with https://"
            return
        }
        busy = true
        defer { busy = false }
        do {
            struct Body: Encodable { let code: String; let name: String }
            struct Reply: Decodable { let deviceId: String; let secret: String }
            let reply: Reply = try await call("POST", "/v1/pair", body: Body(code: trimmed, name: UIDevice.current.name), auth: false)
            let c = Credential(server: normalizedServer, deviceId: reply.deviceId, secret: reply.secret)
            guard let data = try? JSONEncoder().encode(c), Keychain.save(data, account: "device") else {
                message = "Couldn't save the pairing on this iPhone."
                return
            }
            credential = c
            message = nil
            await enableNotifications()
            await sync()
        } catch {
            message = Self.describe(error)
        }
    }

    /// Forgets this iPhone on the server and here. Alerts stop.
    func unpair() async {
        if let c = credential, isPaired {
            _ = try? await callNoContent("DELETE", "/v1/devices/\(c.deviceId)")
        }
        Keychain.delete(account: "device")
        credential = nil
        statuses = [:]
        try? await UNUserNotificationCenter.current().setBadgeCount(0)
    }

    // MARK: Register

    func scheduleSync() {
        syncTask?.cancel()
        syncTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            await self?.sync()
        }
    }

    /// Sends the APNs token and the accounts. Also brings the badge up to date.
    func sync() async {
        guard isPaired else { return }
        struct Acct: Encodable { let email: String; let label: String; let alerts: Bool; let provider: String }
        struct Body: Encodable { let apnsToken: String?; let environment: String; let name: String; let accounts: [Acct] }
        struct Reply: Decodable {
            struct S: Decodable { let email: String; let status: String; let provider: String? }
            let accounts: [S]
            let badge: Int
        }
        #if DEBUG
        let environment = "development"
        #else
        let environment = "production"
        #endif
        let accounts = AccountStore.shared.accounts.filter(\.supportsPush)
            .map { Acct(email: $0.email, label: $0.label, alerts: $0.alerts, provider: $0.provider.pushProvider) }
        do {
            let reply: Reply = try await call("POST", "/v1/devices",
                                              body: Body(apnsToken: apnsToken, environment: environment,
                                                         name: UIDevice.current.name, accounts: accounts))
            var map: [String: Status] = [:]
            for s in reply.accounts {
                map[s.email.lowercased()] = s.status == "ok" ? .connected : s.status == "reconnect" ? .reconnect : .notConnected
            }
            statuses = map
            try? await UNUserNotificationCenter.current().setBadgeCount(reply.badge)
        } catch PushError.server(401, _) {
            // The server forgot this iPhone (unpaired elsewhere, or a new database).
            Keychain.delete(account: "device")
            credential = nil
            message = "This iPhone isn't paired any more. Pair it again."
        } catch {
            message = Self.describe(error)
        }
    }

    // MARK: Connect alerts (Google or Microsoft consent in a system browser sheet)

    func connect(_ account: Account) async {
        guard isPaired, account.provider != .icloud else { return }
        busy = true
        defer { busy = false }
        do {
            struct Body: Encodable { let email: String; let label: String; let provider: String }
            struct Reply: Decodable { let url: String }
            let reply: Reply = try await call("POST", "/v1/connect",
                                              body: Body(email: account.email, label: account.label,
                                                         provider: account.provider.pushProvider))
            guard let url = URL(string: reply.url), url.scheme == "https" else { throw PushError.badReply }
            let callback = try await authenticate(url)
            let items = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems ?? []
            if let err = items.first(where: { $0.name == "error" })?.value {
                message = Self.describeConnectError(err, email: account.email, provider: account.provider)
            } else {
                message = nil
            }
            await sync()
        } catch let e as ASWebAuthenticationSessionError where e.code == .canceledLogin {
            // Closed the sheet. Nothing to say.
        } catch {
            message = Self.describe(error)
        }
    }

    // MARK: iCloud alerts (app-specific password)

    enum ICloudResult: Equatable {
        case on, wrongPassword, badSignInName, failed(String)
    }

    /// A sign-in name the push server will take: a full address of printable ASCII, no spaces or quotes,
    /// at most 254 characters (same check as push/src/icloud.ts isSignInName).
    static func isValidSignInName(_ s: String) -> Bool {
        let bad: Set<UInt8> = [0x22, 0x27, 0x5C]   // " ' and backslash
        return s.utf8.count <= 254 && s.contains("@")
            && s.utf8.allSatisfy { $0 >= 0x21 && $0 <= 0x7E && !bad.contains($0) }
    }

    /// Sends the app-specific password to the push server, which signs in to iCloud Mail with it.
    /// The password only lives in this request: it is never stored, logged or put in `message`.
    /// `signInName` is the optional Apple Account email for an iCloud address on a custom domain, sent as
    /// "username" and left out when nil.
    func turnOnICloud(_ account: Account, password: String, signInName: String? = nil) async -> ICloudResult {
        guard account.provider == .icloud else { return .failed("This isn't an iCloud account.") }
        guard isPaired else { return .failed(Self.describe(PushError.notPaired)) }
        if let signInName, !Self.isValidSignInName(signInName) { return .badSignInName }
        busy = true
        defer { busy = false }
        do {
            // A nil username is left out of the JSON (synthesized Encodable skips nil optionals).
            struct Body: Encodable { let email: String; let password: String; let label: String; let username: String? }
            let body = try JSONEncoder().encode(Body(email: account.email, password: password, label: account.label,
                                                     username: signInName))
            try await callNoContent("POST", "/v1/icloud", body: body)
            await sync()
            return .on
        } catch PushError.server(400, "login_failed") {
            return .wrongPassword
        } catch PushError.server(400, "bad_password") {
            return .failed("Check the password and try again.")
        } catch PushError.server(400, "bad_username") {
            return .badSignInName
        } catch PushError.server(400, "bad_email") {
            return .failed("The push server didn't accept \(account.email).")
        } catch PushError.server(429, _) {
            return .failed("Too many tries. Wait a bit and try again.")
        } catch PushError.server(_, "icloud_unreachable") {
            return .failed("Couldn't reach iCloud. Try again.")
        } catch {
            return .failed(Self.describe(error))
        }
    }

    private func authenticate(_ url: URL) async throws -> URL {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<URL, Error>) in
            let done: ASWebAuthenticationSession.CompletionHandler = { callback, error in
                if let callback { cont.resume(returning: callback) } else { cont.resume(throwing: error ?? PushError.badReply) }
            }
            let session: ASWebAuthenticationSession
            if #available(iOS 17.4, *) {
                session = ASWebAuthenticationSession(url: url, callback: .customScheme("mailroom"), completionHandler: done)
            } else {
                session = ASWebAuthenticationSession(url: url, callbackURLScheme: "mailroom", completionHandler: done)
            }
            session.presentationContextProvider = anchor
            // A clean browser each time, so the right Google account signs in (login_hint fills the address).
            session.prefersEphemeralWebBrowserSession = true
            authSession = session
            if !session.start() { cont.resume(throwing: PushError.couldNotOpen) }
        }
    }

    // MARK: HTTP

    enum PushError: Error {
        case notPaired, badServer, badReply, couldNotOpen
        case server(Int, String)
    }

    private func request(_ method: String, _ path: String, body: Data?, auth: Bool) throws -> URLRequest {
        guard let base = URL(string: normalizedServer), base.scheme == "https", let url = URL(string: normalizedServer + path) else {
            throw PushError.badServer
        }
        var req = URLRequest(url: url, timeoutInterval: 20)
        req.httpMethod = method
        req.setValue("application/json", forHTTPHeaderField: "content-type")
        if auth {
            guard let c = credential, isPaired else { throw PushError.notPaired }
            req.setValue("Bearer \(c.deviceId).\(c.secret)", forHTTPHeaderField: "authorization")
        }
        req.httpBody = body
        return req
    }

    private func call<B: Encodable, R: Decodable>(_ method: String, _ path: String, body: B, auth: Bool = true) async throws -> R {
        let req = try request(method, path, body: try JSONEncoder().encode(body), auth: auth)
        let (data, response) = try await URLSession.shared.data(for: req)
        try Self.check(data, response)
        guard let r = try? JSONDecoder().decode(R.self, from: data) else { throw PushError.badReply }
        return r
    }

    private func callNoContent(_ method: String, _ path: String, body: Data? = nil) async throws {
        let req = try request(method, path, body: body, auth: true)
        let (data, response) = try await URLSession.shared.data(for: req)
        try Self.check(data, response)
    }

    private static func check(_ data: Data, _ response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse else { throw PushError.badReply }
        guard (200..<300).contains(http.statusCode) else {
            let code = (try? JSONDecoder().decode([String: String].self, from: data))?["error"] ?? ""
            throw PushError.server(http.statusCode, code)
        }
    }

    static func describe(_ error: Error) -> String {
        switch error {
        case PushError.server(_, "bad_code"): return "That code didn't work. Make a new one and try again."
        case PushError.server(429, _): return "Too many tries. Wait an hour, then try a new code."
        case PushError.server(401, _): return "This iPhone isn't paired. Pair it again."
        case PushError.server(let status, _): return "The push server answered \(status). Try again in a minute."
        case PushError.badServer: return "Check the server address in Settings."
        case PushError.notPaired: return "Pair this iPhone first."
        case PushError.couldNotOpen: return "Couldn't open the sign-in page."
        case let e as URLError where e.code == .notConnectedToInternet: return "You're offline."
        case is URLError: return "Couldn't reach the push server."
        default: return "Something went wrong. Try again."
        }
    }

    static func describeConnectError(_ code: String, email: String, provider: Provider) -> String {
        let co = provider.company
        switch code {
        case "wrong_account": return "You signed in as a different \(co) account. Sign in as \(email)."
        case "denied": return "\(co) access wasn't allowed, so alerts are off for \(email)."
        case "scope": return "Allow mail access on \(co)'s page, or alerts can't work."
        case "no_refresh_token": return "\(co) didn't give lasting access. Try Connect alerts again."
        case "no_code": return "Sign-in didn't finish. Try Connect alerts again."
        case "unknown_device": return "This iPhone isn't paired any more. Pair it again, then connect alerts."
        default: return "Connecting \(email) didn't finish. Try again."
        }
    }
}

/// The window ASWebAuthenticationSession presents over.
final class AuthAnchor: NSObject, ASWebAuthenticationPresentationContextProviding {
    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        MainActor.assumeIsolated { Presenter.keyWindow ?? ASPresentationAnchor() }
    }
}
