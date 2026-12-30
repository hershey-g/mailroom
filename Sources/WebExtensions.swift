import AppKit
import WebKit
import Combine

// Browser web extensions (WKWebExtension, macOS 15.4 and later).
//
// Three sources:
//   - Safari web extensions installed on this Mac (app extension bundles, found with pluginkit)
//   - Unpacked extensions: a folder with manifest.json, or a .zip of one
//   - Chrome .crx files (CRX2 / CRX3 header stripped, then unzipped)
// Folders, zips and crx files are copied into ~/Library/Application Support/<bundle id>/Extensions/<uuid>/.
//
// On macOS 14.0 to 15.3 everything here is a no-op and `isSupported` is false.

// MARK: - Stored records

struct WebExtensionRecord: Codable, Identifiable, Equatable {
    enum Kind: String, Codable { case safari, folder, zip, crx }

    /// Stable id. Also the extension context's unique identifier, so extension storage survives relaunches.
    var id: String
    var kind: Kind
    /// Safari: path to the .appex. Others: the copied folder that holds manifest.json.
    var path: String
    /// Safari only: the app extension's bundle identifier (paths can change when the host app updates).
    var bundleID: String?
    var name: String
    var version: String?
    var enabled: Bool
    /// Hosts and match patterns the user answered about ("Allow" / "Don't Allow"), as match pattern strings.
    var allowedPatterns: [String]
    var deniedPatterns: [String]

    init(id: String = UUID().uuidString, kind: Kind, path: String, bundleID: String? = nil,
         name: String, version: String?, enabled: Bool) {
        self.id = id; self.kind = kind; self.path = path; self.bundleID = bundleID
        self.name = name; self.version = version; self.enabled = enabled
        allowedPatterns = []; deniedPatterns = []
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        kind = try c.decode(Kind.self, forKey: .kind)
        path = try c.decode(String.self, forKey: .path)
        bundleID = try c.decodeIfPresent(String.self, forKey: .bundleID)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? "Extension"
        version = try c.decodeIfPresent(String.self, forKey: .version)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        allowedPatterns = try c.decodeIfPresent([String].self, forKey: .allowedPatterns) ?? []
        deniedPatterns = try c.decodeIfPresent([String].self, forKey: .deniedPatterns) ?? []
    }
}

/// A Safari web extension found on this Mac.
struct SafariWebExtensionInfo: Identifiable, Equatable, Sendable {
    var id: String { bundleID }
    let bundleID: String
    let path: String
    let name: String
    let version: String?
}

// MARK: - Host (public API the app calls)

@MainActor
final class WebExtensionsHost: NSObject, ObservableObject {
    static let shared = WebExtensionsHost()

    /// Everything the user added or turned on, in display order.
    @Published private(set) var records: [WebExtensionRecord] = []
    /// Safari web extensions installed on this Mac.
    @Published private(set) var safariFound: [SafariWebExtensionInfo] = []
    /// Load and parse errors by record id, shown under the extension's name in Settings.
    @Published private(set) var errors: [String: String] = [:]
    /// Error from the last "Add Extension…" attempt.
    @Published var addError: String?
    @Published private(set) var isAdding = false

    /// Called when the set of toolbar items changes (an extension with an action was loaded or unloaded).
    var onToolbarChange: (() -> Void)?

    private static let recordsKey = "webExtensions.records"
    private static let controllerKey = "webExtensions.controllerID"
    private var started = false
    private var engineBox: AnyObject?

    private override init() {
        super.init()
        records = Self.loadRecords()
    }

    var isSupported: Bool {
        if #available(macOS 15.4, *) { return true }
        return false
    }

    /// Added (non-Safari) extensions, for Settings.
    var added: [WebExtensionRecord] { records.filter { $0.kind != .safari } }

    func record(forSafari bundleID: String) -> WebExtensionRecord? {
        records.first { $0.kind == .safari && $0.bundleID == bundleID }
    }

    @available(macOS 15.4, *)
    private var engine: WebExtensionsEngine {
        if let e = engineBox as? WebExtensionsEngine { return e }
        let e = WebExtensionsEngine(host: self, identifier: Self.controllerIdentifier())
        engineBox = e
        return e
    }

    /// At launch: create the controller and load the enabled extensions.
    func start() {
        guard #available(macOS 15.4, *), !started else { return }
        started = true
        let engine = engine
        Task { @MainActor in
            await self.refreshSafari()
            for r in self.records where r.enabled { await engine.load(r) }
        }
    }

    /// Before creating any WKWebView: attach the extension controller to its configuration.
    func prepare(_ config: WKWebViewConfiguration) {
        guard #available(macOS 15.4, *) else { return }
        config.webExtensionController = engine.controller
    }

    func webViewCreated(_ webView: WKWebView) {
        guard #available(macOS 15.4, *) else { return }
        engine.tabCreated(webView)
    }

    func webViewActivated(_ webView: WKWebView, in window: NSWindow?) {
        guard #available(macOS 15.4, *) else { return }
        engine.tabActivated(webView, in: window)
    }

    func webViewClosed(_ webView: WKWebView) {
        guard #available(macOS 15.4, *) else { return }
        engine.tabClosed(webView)
    }

    func windowCreated(_ window: NSWindow) {
        guard #available(macOS 15.4, *) else { return }
        engine.windowOpened(window)
    }

    func windowClosed(_ window: NSWindow) {
        guard #available(macOS 15.4, *) else { return }
        engine.windowClosed(window)
    }

    var toolbarItemIdentifiers: [NSToolbarItem.Identifier] {
        guard #available(macOS 15.4, *), let e = engineBox as? WebExtensionsEngine else { return [] }
        return records.filter { e.hasAction($0.id) }.map { WebExtensionsEngine.toolbarID(for: $0.id) }
    }

    func toolbarItem(for id: NSToolbarItem.Identifier) -> NSToolbarItem? {
        guard #available(macOS 15.4, *), let e = engineBox as? WebExtensionsEngine else { return nil }
        return e.makeToolbarItem(id)
    }

    // MARK: Settings actions

    func setEnabled(_ on: Bool, recordID: String) {
        guard let i = records.firstIndex(where: { $0.id == recordID }), records[i].enabled != on else { return }
        records[i].enabled = on
        save()
        apply(records[i])
    }

    /// Toggle for a Safari extension; makes a record the first time it is turned on.
    func setSafari(_ info: SafariWebExtensionInfo, enabled on: Bool) {
        if let r = record(forSafari: info.bundleID) {
            if let i = records.firstIndex(where: { $0.id == r.id }), records[i].path != info.path {
                records[i].path = info.path   // follow the app if it moved
                save()
            }
            setEnabled(on, recordID: r.id)
            return
        }
        guard on else { return }
        let r = WebExtensionRecord(kind: .safari, path: info.path, bundleID: info.bundleID,
                                   name: info.name, version: info.version, enabled: true)
        records.append(r)
        save()
        apply(r)
    }

    private func apply(_ r: WebExtensionRecord) {
        guard #available(macOS 15.4, *) else { return }
        let engine = engine
        if r.enabled {
            Task { @MainActor in await engine.load(r) }
        } else {
            engine.unload(r.id)
            errors[r.id] = nil
        }
    }

    /// Removes an added extension: unloads it and deletes this app's copy. Website data is never touched.
    func remove(recordID: String) {
        guard let r = records.first(where: { $0.id == recordID }) else { return }
        if #available(macOS 15.4, *), let e = engineBox as? WebExtensionsEngine { e.unload(r.id) }
        records.removeAll { $0.id == recordID }
        errors[recordID] = nil
        save()
        if r.kind != .safari {
            let folder = Self.extensionsRoot.appendingPathComponent(r.id, isDirectory: true)
            if FileManager.default.fileExists(atPath: folder.path) {
                do { try FileManager.default.removeItem(at: folder) } catch {
                    NSLog("Web extensions: could not delete \(folder.path): \(error)")
                }
            }
        }
    }

    /// Imports a folder, .zip or .crx and turns it on.
    func add(from source: URL) {
        guard #available(macOS 15.4, *) else { return }
        addError = nil
        isAdding = true
        let root = Self.extensionsRoot
        Task { @MainActor in
            defer { self.isAdding = false }
            let result = await Task.detached(priority: .userInitiated) {
                Result { try WebExtensionImporter.importExtension(from: source, into: root) }
            }.value
            switch result {
            case .failure(let error):
                NSLog("Web extensions: import of \(source.path) failed: \(error)")
                self.addError = Self.describe(error)
            case .success(let imported):
                // Check that WebKit can read it before keeping it.
                do {
                    let ext = try await WKWebExtension(resourceBaseURL: imported.folder)
                    let r = WebExtensionRecord(id: imported.id, kind: imported.kind, path: imported.folder.path,
                                               name: ext.displayName ?? source.deletingPathExtension().lastPathComponent,
                                               version: ext.displayVersion ?? ext.version, enabled: true)
                    self.records.append(r)
                    self.save()
                    await self.engine.load(r)
                } catch {
                    NSLog("Web extensions: \(source.lastPathComponent) is not a valid extension: \(error)")
                    self.addError = "\(source.lastPathComponent): \(Self.describe(error))"
                    try? FileManager.default.removeItem(at: Self.extensionsRoot.appendingPathComponent(imported.id))
                }
            }
        }
    }

    /// Opens the folder that holds the added extensions.
    func showInFinder() {
        let root = Self.extensionsRoot
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        NSWorkspace.shared.activateFileViewerSelecting([root])
    }

    /// Looks for installed Safari web extensions again.
    func refreshSafari() async {
        let found = await Task.detached(priority: .utility) { SafariExtensionFinder.find() }.value
        safariFound = found
        // Keep paths current, so an updated or moved app still loads.
        var changed = false
        for f in found {
            if let i = records.firstIndex(where: { $0.kind == .safari && $0.bundleID == f.bundleID }),
               records[i].path != f.path {
                records[i].path = f.path
                changed = true
            }
        }
        if changed { save() }
    }

    // MARK: Engine callbacks

    func setError(_ message: String?, for id: String) {
        if errors[id] != message { errors[id] = message }
    }

    func updateRecord(_ id: String, _ change: (inout WebExtensionRecord) -> Void) {
        guard let i = records.firstIndex(where: { $0.id == id }) else { return }
        var r = records[i]
        change(&r)
        guard r != records[i] else { return }
        records[i] = r
        save()
    }

    func currentRecord(_ id: String) -> WebExtensionRecord? { records.first { $0.id == id } }

    func toolbarChanged() { onToolbarChange?() }

    // MARK: Storage

    static var extensionsRoot: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let bundle = Bundle.main.bundleIdentifier ?? "com.hersheyg.mailroom"
        return base.appendingPathComponent(bundle, isDirectory: true)
            .appendingPathComponent("Extensions", isDirectory: true)
    }

    private static func loadRecords() -> [WebExtensionRecord] {
        guard let data = UserDefaults.standard.data(forKey: recordsKey) else { return [] }
        do { return try JSONDecoder().decode([WebExtensionRecord].self, from: data) } catch {
            NSLog("Web extensions: stored list unreadable, starting empty: \(error)")
            return []
        }
    }

    private func save() {
        do { UserDefaults.standard.set(try JSONEncoder().encode(records), forKey: Self.recordsKey) } catch {
            NSLog("Web extensions: could not save list: \(error)")
        }
    }

    /// Stable id for the persistent controller configuration, so extension storage survives relaunches.
    private static func controllerIdentifier() -> UUID {
        if let s = UserDefaults.standard.string(forKey: controllerKey), let id = UUID(uuidString: s) { return id }
        let id = UUID()
        UserDefaults.standard.set(id.uuidString, forKey: controllerKey)
        return id
    }

    static func describe(_ error: Error) -> String {
        let ns = error as NSError
        if let reason = ns.localizedFailureReason, !reason.isEmpty { return reason }
        return ns.localizedDescription
    }
}

// MARK: - Engine (macOS 15.4+)

@available(macOS 15.4, *)
@MainActor
final class WebExtensionsEngine: NSObject, WKWebExtensionControllerDelegate {
    /// Hosts every extension may use without asking: the mail and calendar sites this app shows.
    /// Exactly these hosts, https only. Never sign-in pages, Drive, Docs or the rest of google.com / office.com.
    static let trustedPatterns = [
        "https://mail.google.com/*", "https://calendar.google.com/*",
        "https://outlook.office.com/*", "https://outlook.office365.com/*", "https://outlook.live.com/*",
    ]
    private static let trustedHosts: Set<String> = ["mail.google.com", "calendar.google.com",
                                                    "outlook.office.com", "outlook.office365.com", "outlook.live.com"]

    static func toolbarID(for recordID: String) -> NSToolbarItem.Identifier { .init("webext." + recordID) }
    static func recordID(for id: NSToolbarItem.Identifier) -> String? {
        id.rawValue.hasPrefix("webext.") ? String(id.rawValue.dropFirst("webext.".count)) : nil
    }

    unowned let host: WebExtensionsHost
    let controller: WKWebExtensionController

    private var contexts: [String: WKWebExtensionContext] = [:]
    private var loading: Set<String> = []
    private var tabs: [ObjectIdentifier: ExtensionTab] = [:]
    private var tabOrder: [ObjectIdentifier] = []
    private var windows: [ObjectIdentifier: ExtensionWindow] = [:]
    private var windowOrder: [ObjectIdentifier] = []
    private var items: [String: NSHashTable<NSToolbarItem>] = [:]
    private var lastAnchor: [String: WeakView] = [:]
    private var ownPopovers: [String: NSPopover] = [:]
    private var popoverClosers: [String: PopoverCloser] = [:]
    private var pageWindows: Set<ExtensionPageWindow> = []
    private var errorObservers: [String: NSObjectProtocol] = [:]
    private var promptTail: Task<Void, Never>?

    init(host: WebExtensionsHost, identifier: UUID) {
        self.host = host
        controller = WKWebExtensionController(configuration: WKWebExtensionController.Configuration(identifier: identifier))
        super.init()
        controller.delegate = self
        NotificationCenter.default.addObserver(self, selector: #selector(appResigned),
                                               name: NSApplication.didResignActiveNotification, object: nil)
    }

    // MARK: Loading

    func hasAction(_ id: String) -> Bool {
        guard let c = contexts[id] else { return false }
        let m = c.webExtension.manifest
        return m["action"] != nil || m["browser_action"] != nil || m["page_action"] != nil
    }

    func load(_ record: WebExtensionRecord) async {
        let id = record.id
        guard contexts[id] == nil, !loading.contains(id) else { return }
        loading.insert(id)
        defer { loading.remove(id) }
        host.setError(nil, for: id)
        do {
            let ext: WKWebExtension
            switch record.kind {
            case .safari:
                guard let bundle = Bundle(path: record.path) else {
                    throw LoadError("Can't find this extension. Its app may have been moved or deleted.")
                }
                ext = try await WKWebExtension(appExtensionBundle: bundle)
            case .folder, .zip, .crx:
                guard FileManager.default.fileExists(atPath: record.path) else {
                    throw LoadError("This extension's files are missing. Remove it and add it again.")
                }
                ext = try await WKWebExtension(resourceBaseURL: URL(fileURLWithPath: record.path, isDirectory: true))
            }
            // Turned off (or removed) while it was loading.
            guard let current = host.currentRecord(id), current.enabled else { return }

            let context = WKWebExtensionContext(for: ext)
            let key = id.lowercased()
            context.uniqueIdentifier = key
            if let base = URL(string: "webkit-extension://\(key)/") { context.baseURL = base }
            context.isInspectable = !Updater.enabled
            grantPermissions(context, record: current)
            try controller.load(context)
            contexts[id] = context

            host.updateRecord(id) { r in
                if let n = ext.displayName, !n.isEmpty { r.name = n }
                r.version = ext.displayVersion ?? ext.version ?? r.version
            }
            showErrors(of: context, id: id)
            errorObservers[id] = NotificationCenter.default.addObserver(
                forName: WKWebExtensionContext.errorsDidUpdateNotification, object: context, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.refreshErrors(id) }
            }
            NSLog("Web extensions: loaded \(current.name) (\(id))")
            if hasAction(id) { host.toolbarChanged() }
            askForOtherHosts(context, id: id)
        } catch {
            NSLog("Web extensions: could not load \(record.name) (\(record.path)): \(error)")
            host.setError(WebExtensionsHost.describe(error), for: id)
        }
    }

    func unload(_ id: String) {
        if let o = errorObservers.removeValue(forKey: id) { NotificationCenter.default.removeObserver(o) }
        ownPopovers.removeValue(forKey: id)?.close()
        guard let context = contexts.removeValue(forKey: id) else { return }
        let hadAction = context.webExtension.manifest["action"] != nil
            || context.webExtension.manifest["browser_action"] != nil
            || context.webExtension.manifest["page_action"] != nil
        context.action(for: nil)?.closePopup()
        for w in pageWindows where w.context === context { w.close() }
        do { try controller.unload(context) } catch {
            NSLog("Web extensions: unload of \(id) failed: \(error)")
        }
        items[id] = nil
        if hadAction { host.toolbarChanged() }
    }

    private func refreshErrors(_ id: String) {
        guard let c = contexts[id] else { return }
        showErrors(of: c, id: id)
    }

    private func showErrors(of context: WKWebExtensionContext, id: String) {
        let all = context.errors
        guard let first = all.first else { host.setError(nil, for: id); return }
        let more = all.count > 1 ? " (+\(all.count - 1) more)" : ""
        host.setError(WebExtensionsHost.describe(first) + more, for: id)
    }

    // MARK: Permissions

    /// Exact host match only. A wildcard like "*.google.com" is not trusted and gets a prompt.
    private static func isTrusted(host h: String?) -> Bool {
        guard let h = h?.lowercased(), !h.isEmpty else { return false }
        return trustedHosts.contains(h)
    }

    /// True when the pattern only covers mail and calendar hosts.
    private static func isTrusted(_ p: WKWebExtension.MatchPattern) -> Bool {
        !p.matchesAllHosts && !p.matchesAllURLs && isTrusted(host: p.host)
    }

    /// True when the pattern also covers the mail and calendar hosts (like <all_urls>).
    private static func overlapsTrusted(_ p: WKWebExtension.MatchPattern) -> Bool {
        p.matchesAllHosts || p.matchesAllURLs || isTrusted(host: p.host)
    }

    private func grantPermissions(_ context: WKWebExtensionContext, record: WebExtensionRecord) {
        let ext = context.webExtension
        for p in ext.requestedPermissions { context.setPermissionStatus(.grantedExplicitly, for: p) }
        for s in Self.trustedPatterns {
            if let p = try? WKWebExtension.MatchPattern(string: s) { context.setPermissionStatus(.grantedExplicitly, for: p) }
        }
        for p in ext.allRequestedMatchPatterns where Self.isTrusted(p) {
            context.setPermissionStatus(.grantedExplicitly, for: p)
        }
        for s in record.allowedPatterns {
            if let p = try? WKWebExtension.MatchPattern(string: s) { context.setPermissionStatus(.grantedExplicitly, for: p) }
        }
        // Never deny a pattern that would also cover the mail sites (like <all_urls>), only the outside ones.
        for s in record.deniedPatterns {
            if let p = try? WKWebExtension.MatchPattern(string: s), !Self.overlapsTrusted(p) {
                context.setPermissionStatus(.deniedExplicitly, for: p)
            }
        }
    }

    /// After loading: ask once about hosts outside the mail and calendar sites that the manifest wants.
    private func askForOtherHosts(_ context: WKWebExtensionContext, id: String) {
        guard let r = host.currentRecord(id) else { return }
        let answered = Set(r.allowedPatterns + r.deniedPatterns)
        let pending = context.webExtension.requestedPermissionMatchPatterns
            .filter { !Self.isTrusted($0) && !answered.contains($0.string) }
        guard !pending.isEmpty else { return }
        enqueuePrompt { [weak self] in
            guard let self, self.contexts[id] === context else { return }
            let allowed = await self.ask(name: r.name, patterns: pending.map(\.string))
            self.remember(pending.map(\.string), allowed: allowed, id: id)
            for p in pending {
                if allowed {
                    context.setPermissionStatus(.grantedExplicitly, for: p)
                } else if !Self.overlapsTrusted(p) {
                    context.setPermissionStatus(.deniedExplicitly, for: p)
                }
            }
        }
    }

    private func remember(_ patterns: [String], allowed: Bool, id: String) {
        host.updateRecord(id) { r in
            for s in patterns {
                r.allowedPatterns.removeAll { $0 == s }
                r.deniedPatterns.removeAll { $0 == s }
                if allowed { r.allowedPatterns.append(s) } else { r.deniedPatterns.append(s) }
            }
        }
    }

    private func enqueuePrompt(_ body: @escaping @MainActor () async -> Void) {
        let previous = promptTail
        promptTail = Task { @MainActor in
            await previous?.value
            await body()
        }
    }

    /// One clear question per request. Waits until the app is in front so it never steals focus.
    private func ask(name: String, patterns: [String]) async -> Bool {
        await UI.whenActive()
        let shown = patterns.prefix(8).map(Self.readable)
        var list = shown.joined(separator: "\n")
        if patterns.count > shown.count { list += "\nand \(patterns.count - shown.count) more" }
        let a = NSAlert()
        a.messageText = "Allow \u{201C}\(name)\u{201D} to access other sites?"
        a.informativeText = "It wants access to:\n\(list)\n\nYour mail and calendar sites are already allowed. You can change this later by removing the extension."
        a.addButton(withTitle: "Allow")
        a.addButton(withTitle: "Don\u{2019}t Allow")
        return a.runModal() == .alertFirstButtonReturn
    }

    private static func readable(_ pattern: String) -> String {
        if pattern == "<all_urls>" || pattern == "*://*/*" { return "All websites" }
        guard let p = try? WKWebExtension.MatchPattern(string: pattern) else { return pattern }
        if p.matchesAllURLs || p.matchesAllHosts { return "All websites" }
        return p.host ?? pattern
    }

    private func recordID(for context: WKWebExtensionContext) -> String? {
        contexts.first { $0.value === context }?.key
    }

    // MARK: Permission delegate prompts

    func webExtensionController(_ controller: WKWebExtensionController,
                                promptForPermissions permissions: Set<WKWebExtension.Permission>,
                                in tab: (any WKWebExtensionTab)?, for extensionContext: WKWebExtensionContext,
                                completionHandler: @escaping (Set<WKWebExtension.Permission>, Date?) -> Void) {
        // API permissions (storage, tabs, alarms...) are allowed. Site access is what gets asked about.
        completionHandler(permissions, nil)
    }

    func webExtensionController(_ controller: WKWebExtensionController,
                                promptForPermissionToAccess urls: Set<URL>,
                                in tab: (any WKWebExtensionTab)?, for extensionContext: WKWebExtensionContext,
                                completionHandler: @escaping (Set<URL>, Date?) -> Void) {
        guard let id = recordID(for: extensionContext), let r = host.currentRecord(id) else {
            completionHandler([], nil); return
        }
        var allowed = Set<URL>()
        var unknown: [String: [URL]] = [:]
        for u in urls {
            let key = "*://\(u.host?.lowercased() ?? "")/*"
            if Self.isTrusted(host: u.host) || r.allowedPatterns.contains(key) { allowed.insert(u) }
            else if !r.deniedPatterns.contains(key), u.host != nil { unknown[key, default: []].append(u) }
        }
        guard !unknown.isEmpty else { completionHandler(allowed, nil); return }
        enqueuePrompt { [weak self] in
            guard let self else { completionHandler(allowed, nil); return }
            let keys = unknown.keys.sorted()
            let yes = await self.ask(name: r.name, patterns: keys)
            self.remember(keys, allowed: yes, id: id)
            if yes { unknown.values.forEach { allowed.formUnion($0) } }
            completionHandler(allowed, nil)
        }
    }

    func webExtensionController(_ controller: WKWebExtensionController,
                                promptForPermissionMatchPatterns matchPatterns: Set<WKWebExtension.MatchPattern>,
                                in tab: (any WKWebExtensionTab)?, for extensionContext: WKWebExtensionContext,
                                completionHandler: @escaping (Set<WKWebExtension.MatchPattern>, Date?) -> Void) {
        guard let id = recordID(for: extensionContext), let r = host.currentRecord(id) else {
            completionHandler([], nil); return
        }
        var allowed = Set<WKWebExtension.MatchPattern>()
        var unknown: [WKWebExtension.MatchPattern] = []
        for p in matchPatterns {
            if Self.isTrusted(p) || r.allowedPatterns.contains(p.string) { allowed.insert(p) }
            else if !r.deniedPatterns.contains(p.string) { unknown.append(p) }
        }
        guard !unknown.isEmpty else { completionHandler(allowed, nil); return }
        enqueuePrompt { [weak self] in
            guard let self else { completionHandler(allowed, nil); return }
            let yes = await self.ask(name: r.name, patterns: unknown.map(\.string))
            self.remember(unknown.map(\.string), allowed: yes, id: id)
            if yes { allowed.formUnion(unknown) }
            completionHandler(allowed, nil)
        }
    }

    // MARK: Tabs and windows

    private func tab(for webView: WKWebView) -> ExtensionTab? { tabs[ObjectIdentifier(webView)] }

    private func windowRef(for window: NSWindow) -> ExtensionWindow {
        let key = ObjectIdentifier(window)
        if let w = windows[key] { return w }
        let w = ExtensionWindow(window: window, engine: self)
        windows[key] = w
        windowOrder.append(key)
        observe(window)
        controller.didOpenWindow(w)
        return w
    }

    func tabCreated(_ webView: WKWebView) {
        let key = ObjectIdentifier(webView)
        guard tabs[key] == nil else { return }
        let t = ExtensionTab(webView: webView, engine: self)
        tabs[key] = t
        tabOrder.append(key)
        // Announced once it has a window (webViewActivated), so extensions never see a tab without one.
        if let w = webView.window { attach(t, to: windowRef(for: w)) }
    }

    private func attach(_ t: ExtensionTab, to w: ExtensionWindow) {
        if t.windowRef === w { return }
        let old = t.windowRef
        let oldIndex = old.map { t.index(in: $0) } ?? 0
        if old?.activeTab === t { old?.activeTab = nil }
        t.windowRef = w
        if t.announced {
            controller.didMoveTab(t, from: oldIndex, in: old)
        } else {
            t.announced = true
            controller.didOpenTab(t)
        }
    }

    func tabActivated(_ webView: WKWebView, in window: NSWindow?) {
        if tab(for: webView) == nil { tabCreated(webView) }
        guard let t = tab(for: webView), let nsWindow = window ?? webView.window else { return }
        let w = windowRef(for: nsWindow)
        attach(t, to: w)
        let previous = w.activeTab
        guard previous !== t else { return }
        w.activeTab = t
        if let previous { controller.didDeselectTabs([previous]) }
        controller.didActivateTab(t, previousActiveTab: previous)
        controller.didSelectTabs([t])
        refreshAllItems()
    }

    func tabClosed(_ webView: WKWebView) {
        let key = ObjectIdentifier(webView)
        guard let t = tabs.removeValue(forKey: key) else { return }
        tabOrder.removeAll { $0 == key }
        t.stopObserving()
        if t.windowRef?.activeTab === t { t.windowRef?.activeTab = nil }
        if t.announced { controller.didCloseTab(t, windowIsClosing: false) }
        t.windowRef = nil
    }

    func windowOpened(_ window: NSWindow) {
        _ = windowRef(for: window)
        if window.isKeyWindow { windowFocused(window) }
    }

    func windowClosed(_ window: NSWindow) {
        let key = ObjectIdentifier(window)
        guard let w = windows.removeValue(forKey: key) else { return }
        windowOrder.removeAll { $0 == key }
        w.stopObserving()
        for t in orderedTabs(in: w) {
            if t.announced { controller.didCloseTab(t, windowIsClosing: true) }
            t.announced = false
            t.windowRef = nil
        }
        w.activeTab = nil
        controller.didCloseWindow(w)
    }

    private func observe(_ window: NSWindow) {
        guard let w = windows[ObjectIdentifier(window)] else { return }
        let nc = NotificationCenter.default
        w.observers = [
            nc.addObserver(forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main) { [weak self, weak window] _ in
                MainActor.assumeIsolated { if let window { self?.windowFocused(window) } }
            },
        ]
    }

    private func windowFocused(_ window: NSWindow) {
        guard let w = windows[ObjectIdentifier(window)] else { return }
        let key = ObjectIdentifier(window)
        windowOrder.removeAll { $0 == key }
        windowOrder.insert(key, at: 0)
        controller.didFocusWindow(w)
        refreshAllItems()
    }

    @objc private func appResigned() { controller.didFocusWindow(nil) }

    func orderedTabs(in w: ExtensionWindow) -> [ExtensionTab] {
        tabOrder.compactMap { tabs[$0] }.filter { $0.windowRef === w }
    }

    private var focusedWindow: ExtensionWindow? {
        if let key = NSApp.keyWindow, let w = windows[ObjectIdentifier(key)] { return w }
        return windowOrder.first.flatMap { windows[$0] }
    }

    private var activeTab: ExtensionTab? { focusedWindow?.activeTab }

    func tabChanged(_ t: ExtensionTab, _ properties: WKWebExtension.TabChangedProperties) {
        guard t.announced else { return }
        controller.didChangeTabProperties(properties, for: t)
    }

    // MARK: Window delegate methods

    func webExtensionController(_ controller: WKWebExtensionController,
                                openWindowsFor extensionContext: WKWebExtensionContext) -> [any WKWebExtensionWindow] {
        windowOrder.compactMap { windows[$0] }.filter { $0.window != nil }
    }

    func webExtensionController(_ controller: WKWebExtensionController,
                                focusedWindowFor extensionContext: WKWebExtensionContext) -> (any WKWebExtensionWindow)? {
        guard let key = NSApp.keyWindow else { return nil }
        return windows[ObjectIdentifier(key)]
    }

    func webExtensionController(_ controller: WKWebExtensionController,
                                openNewTabUsing configuration: WKWebExtension.TabConfiguration,
                                for extensionContext: WKWebExtensionContext,
                                completionHandler: @escaping ((any WKWebExtensionTab)?, (any Error)?) -> Void) {
        guard let url = configuration.url else { completionHandler(nil, nil); return }
        completionHandler(open(url, for: extensionContext), nil)
    }

    func webExtensionController(_ controller: WKWebExtensionController,
                                openNewWindowUsing configuration: WKWebExtension.WindowConfiguration,
                                for extensionContext: WKWebExtensionContext,
                                completionHandler: @escaping ((any WKWebExtensionWindow)?, (any Error)?) -> Void) {
        guard let url = configuration.tabURLs.first else { completionHandler(nil, nil); return }
        guard let t = open(url, for: extensionContext), let w = t.windowRef else { completionHandler(nil, nil); return }
        completionHandler(w, nil)
    }

    func webExtensionController(_ controller: WKWebExtensionController,
                                openOptionsPageFor extensionContext: WKWebExtensionContext,
                                completionHandler: @escaping ((any Error)?) -> Void) {
        guard let url = extensionContext.optionsPageURL else {
            completionHandler(LoadError("This extension has no settings page.")); return
        }
        _ = open(url, for: extensionContext)
        completionHandler(nil)
    }

    /// Pages from the extension itself open in a small window here. Web pages open in the default browser.
    private func open(_ url: URL, for context: WKWebExtensionContext) -> ExtensionTab? {
        guard url.scheme == context.baseURL.scheme, url.host == context.baseURL.host,
              let config = context.webViewConfiguration else {
            if ["http", "https"].contains(url.scheme?.lowercased() ?? "") { Links.openExternally(url) }
            return nil
        }
        let page = ExtensionPageWindow(url: url, configuration: config, context: context, engine: self)
        pageWindows.insert(page)
        tabCreated(page.webView)
        windowOpened(page.window)
        tabActivated(page.webView, in: page.window)
        return tab(for: page.webView)
    }

    func pageWindowClosed(_ page: ExtensionPageWindow) {
        tabClosed(page.webView)
        windowClosed(page.window)
        pageWindows.remove(page)
    }

    // MARK: Toolbar

    func makeToolbarItem(_ identifier: NSToolbarItem.Identifier) -> NSToolbarItem? {
        guard let id = Self.recordID(for: identifier), contexts[id] != nil, hasAction(id) else { return nil }
        let item = NSToolbarItem(itemIdentifier: identifier)
        let button = ActionButton(frame: NSRect(x: 0, y: 0, width: 32, height: 24))
        button.recordID = id
        button.target = self
        button.action = #selector(actionClicked(_:))
        item.view = button
        item.isBordered = false
        let menu = NSMenuItem(title: "", action: #selector(actionMenuClicked(_:)), keyEquivalent: "")
        menu.target = self
        menu.representedObject = id
        item.menuFormRepresentation = menu
        items[id, default: .weakObjects()].add(item)
        refresh(item, id: id)
        return item
    }

    private func refresh(_ item: NSToolbarItem, id: String) {
        guard let context = contexts[id] else { return }
        let action = context.action(for: activeTab)
        let label = action?.label.isEmpty == false ? action!.label
            : (context.webExtension.displayActionLabel ?? context.webExtension.displayName ?? "Extension")
        let size = CGSize(width: 18, height: 18)
        let source = action?.icon(for: size) ?? context.webExtension.actionIcon(for: size)
            ?? context.webExtension.icon(for: size)
            ?? NSImage(systemSymbolName: "puzzlepiece.extension", accessibilityDescription: label)
        let icon = source?.copy() as? NSImage   // WebKit may cache the original; resize a copy
        icon?.size = size
        item.label = label
        item.paletteLabel = label
        item.toolTip = label
        item.isEnabled = action?.isEnabled ?? true
        item.menuFormRepresentation?.title = label
        item.menuFormRepresentation?.image = icon
        if let button = item.view as? ActionButton {
            button.image = icon
            button.toolTip = label
            button.isEnabled = item.isEnabled
            button.badge = action?.badgeText ?? ""
            button.setAccessibilityLabel(label)
        }
    }

    private func refreshItems(_ id: String) {
        items[id]?.allObjects.forEach { refresh($0, id: id) }
    }

    private func refreshAllItems() {
        for id in items.keys { refreshItems(id) }
    }

    @objc private func actionClicked(_ sender: ActionButton) {
        guard let id = sender.recordID else { return }
        lastAnchor[id] = WeakView(sender)
        perform(id)
    }

    @objc private func actionMenuClicked(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        lastAnchor[id] = nil
        perform(id)
    }

    private func perform(_ id: String) {
        guard let context = contexts[id] else { return }
        if let pop = ownPopovers[id], pop.isShown { pop.close(); return }
        if let pop = context.action(for: activeTab)?.popupPopover, pop.isShown { pop.close(); return }
        context.performAction(for: activeTab)
    }

    func webExtensionController(_ controller: WKWebExtensionController, didUpdate action: WKWebExtension.Action,
                                forExtensionContext context: WKWebExtensionContext) {
        guard let id = recordID(for: context) else { return }
        refreshItems(id)
    }

    func webExtensionController(_ controller: WKWebExtensionController,
                                presentActionPopup action: WKWebExtension.Action,
                                for context: WKWebExtensionContext,
                                completionHandler: @escaping ((any Error)?) -> Void) {
        guard let id = recordID(for: context) else { completionHandler(LoadError("Extension not loaded.")); return }
        let (view, rect) = anchor(for: id)
        guard let view else { completionHandler(LoadError("No window to show the popup in.")); return }
        if let pop = action.popupPopover {
            pop.show(relativeTo: rect, of: view, preferredEdge: .minY)
            completionHandler(nil)
            return
        }
        guard let wv = action.popupWebView else { completionHandler(LoadError("This extension has no popup.")); return }
        let pop = NSPopover()
        pop.behavior = .transient
        let vc = NSViewController()
        vc.view = wv
        pop.contentViewController = vc
        pop.contentSize = NSSize(width: 360, height: 480)
        let closer = PopoverCloser { [weak self, weak action] in
            action?.closePopup()
            self?.ownPopovers[id] = nil
            self?.popoverClosers[id] = nil
        }
        pop.delegate = closer
        popoverClosers[id] = closer
        ownPopovers[id] = pop
        pop.show(relativeTo: rect, of: view, preferredEdge: .minY)
        completionHandler(nil)
    }

    /// The clicked button, or a visible button for this extension in the front window, or the window's top right corner.
    private func anchor(for id: String) -> (NSView?, NSRect) {
        if let v = lastAnchor[id]?.view, v.window?.isVisible == true { return (v, v.bounds) }
        let buttons = (items[id]?.allObjects ?? []).compactMap { $0.view }.filter { $0.window?.isVisible == true }
        if let v = buttons.first(where: { $0.window === NSApp.keyWindow }) ?? buttons.first { return (v, v.bounds) }
        if let content = (NSApp.keyWindow ?? NSApp.mainWindow)?.contentView {
            let b = content.bounds, top = content.safeAreaInsets.top   // below the toolbar, if content runs under it
            return (content, NSRect(x: b.maxX - 60, y: content.isFlipped ? top : b.maxY - top - 1, width: 1, height: 1))
        }
        return (nil, .zero)
    }
}

// MARK: - Tab and window wrappers

@available(macOS 15.4, *)
@MainActor
final class ExtensionTab: NSObject, WKWebExtensionTab {
    weak var webView: WKWebView?
    weak var windowRef: ExtensionWindow?
    var announced = false
    private unowned let engine: WebExtensionsEngine
    private var observations: [NSKeyValueObservation] = []

    init(webView: WKWebView, engine: WebExtensionsEngine) {
        self.webView = webView
        self.engine = engine
        super.init()
        observations = [
            webView.observe(\.title, options: [.new]) { [weak self] _, _ in
                MainActor.assumeIsolated { self?.changed(.title) }
            },
            webView.observe(\.url, options: [.new]) { [weak self] _, _ in
                MainActor.assumeIsolated { self?.changed(.URL) }
            },
            webView.observe(\.isLoading, options: [.new]) { [weak self] _, _ in
                MainActor.assumeIsolated { self?.changed(.loading) }
            },
        ]
    }

    func stopObserving() { observations.forEach { $0.invalidate() }; observations = [] }

    private func changed(_ p: WKWebExtension.TabChangedProperties) { engine.tabChanged(self, p) }

    func index(in w: ExtensionWindow) -> Int { engine.orderedTabs(in: w).firstIndex { $0 === self } ?? 0 }

    func window(for context: WKWebExtensionContext) -> (any WKWebExtensionWindow)? { windowRef }
    func indexInWindow(for context: WKWebExtensionContext) -> Int { windowRef.map(index(in:)) ?? 0 }
    func webView(for context: WKWebExtensionContext) -> WKWebView? { webView }
    func title(for context: WKWebExtensionContext) -> String? { webView?.title }
    func url(for context: WKWebExtensionContext) -> URL? { webView?.url }
    func isLoadingComplete(for context: WKWebExtensionContext) -> Bool { !(webView?.isLoading ?? false) }
    func isSelected(for context: WKWebExtensionContext) -> Bool { windowRef?.activeTab === self }
    func size(for context: WKWebExtensionContext) -> CGSize { webView?.bounds.size ?? .zero }
    func zoomFactor(for context: WKWebExtensionContext) -> Double { Double(webView?.pageZoom ?? 1) }

    func setZoomFactor(_ zoomFactor: Double, for context: WKWebExtensionContext,
                       completionHandler: @escaping ((any Error)?) -> Void) {
        webView?.pageZoom = CGFloat(min(max(zoomFactor, 0.3), 3))
        completionHandler(nil)
    }

    func loadURL(_ url: URL, for context: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
        guard let webView else { completionHandler(LoadError("Tab is gone.")); return }
        webView.load(URLRequest(url: url))
        completionHandler(nil)
    }

    func reload(fromOrigin: Bool, for context: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
        if fromOrigin { webView?.reloadFromOrigin() } else { webView?.reload() }
        completionHandler(nil)
    }

    func goBack(for context: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
        webView?.goBack()
        completionHandler(nil)
    }

    func goForward(for context: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
        webView?.goForward()
        completionHandler(nil)
    }

    func activate(for context: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
        webView?.window?.makeKeyAndOrderFront(nil)
        completionHandler(nil)
    }
}

@available(macOS 15.4, *)
@MainActor
final class ExtensionWindow: NSObject, WKWebExtensionWindow {
    weak var window: NSWindow?
    weak var activeTab: ExtensionTab?
    var observers: [NSObjectProtocol] = []
    private unowned let engine: WebExtensionsEngine

    init(window: NSWindow, engine: WebExtensionsEngine) {
        self.window = window
        self.engine = engine
    }

    func stopObserving() {
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers = []
    }

    func tabs(for context: WKWebExtensionContext) -> [any WKWebExtensionTab] { engine.orderedTabs(in: self) }
    func activeTab(for context: WKWebExtensionContext) -> (any WKWebExtensionTab)? { activeTab }
    func windowType(for context: WKWebExtensionContext) -> WKWebExtension.WindowType { .normal }
    func isPrivate(for context: WKWebExtensionContext) -> Bool { false }

    func windowState(for context: WKWebExtensionContext) -> WKWebExtension.WindowState {
        guard let w = window else { return .normal }
        if w.isMiniaturized { return .minimized }
        if w.styleMask.contains(.fullScreen) { return .fullscreen }
        if w.isZoomed { return .maximized }
        return .normal
    }

    func setWindowState(_ state: WKWebExtension.WindowState, for context: WKWebExtensionContext,
                        completionHandler: @escaping ((any Error)?) -> Void) {
        guard let w = window else { completionHandler(LoadError("Window is gone.")); return }
        switch state {
        case .minimized: w.miniaturize(nil)
        case .fullscreen: if !w.styleMask.contains(.fullScreen) { w.toggleFullScreen(nil) }
        case .maximized: if !w.isZoomed { w.zoom(nil) }
        case .normal:
            if w.isMiniaturized { w.deminiaturize(nil) }
            if w.styleMask.contains(.fullScreen) { w.toggleFullScreen(nil) }
        @unknown default: break
        }
        completionHandler(nil)
    }

    func screenFrame(for context: WKWebExtensionContext) -> CGRect {
        (window?.screen ?? NSScreen.main)?.frame ?? .null
    }

    func frame(for context: WKWebExtensionContext) -> CGRect { window?.frame ?? .null }

    func setFrame(_ frame: CGRect, for context: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
        window?.setFrame(frame, display: true)
        completionHandler(nil)
    }

    func focus(for context: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
        completionHandler(nil)
    }

    func close(for context: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
        window?.performClose(nil)
        completionHandler(nil)
    }
}

/// A small window for pages that belong to an extension (its settings page, or a page it opens).
@available(macOS 15.4, *)
@MainActor
final class ExtensionPageWindow: NSObject, NSWindowDelegate {
    let webView: WKWebView
    let window: NSWindow
    weak var context: WKWebExtensionContext?
    private unowned let engine: WebExtensionsEngine
    private var titleObservation: NSKeyValueObservation?

    init(url: URL, configuration: WKWebViewConfiguration, context: WKWebExtensionContext, engine: WebExtensionsEngine) {
        webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 760, height: 620), configuration: configuration)
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 620),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        self.context = context
        self.engine = engine
        super.init()
        webView.isInspectable = !Updater.enabled
        window.isReleasedWhenClosed = false
        window.collectionBehavior.insert(.moveToActiveSpace)
        window.contentView = webView
        window.delegate = self
        window.title = context.webExtension.displayName ?? "Extension"
        titleObservation = webView.observe(\.title, options: [.new]) { [weak self] wv, _ in
            MainActor.assumeIsolated {
                guard let self, let t = wv.title, !t.isEmpty else { return }
                self.window.title = t
            }
        }
        webView.load(URLRequest(url: url))
        window.center()
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }

    func close() { window.performClose(nil) }

    func windowWillClose(_ notification: Notification) {
        titleObservation = nil
        webView.stopLoading()
        engine.pageWindowClosed(self)
    }
}

// MARK: - Toolbar button with a badge

final class ActionButton: NSButton {
    var recordID: String?
    var badge = "" { didSet { if badge != oldValue { needsDisplay = true } } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        bezelStyle = .toolbar
        imagePosition = .imageOnly
        imageScaling = .scaleProportionallyDown
        title = ""
        setButtonType(.momentaryPushIn)
    }

    required init?(coder: NSCoder) { super.init(coder: coder) }

    override var intrinsicContentSize: NSSize { NSSize(width: 32, height: 24) }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let text = badge.count > 4 ? String(badge.prefix(3)) + "\u{2026}" : badge
        guard !text.isEmpty else { return }
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 8, weight: .bold), .foregroundColor: NSColor.white,
        ]
        let size = (text as NSString).size(withAttributes: attrs)
        let w = max(size.width + 6, 12), h: CGFloat = 11
        let y = isFlipped ? 1 : bounds.maxY - h - 1
        let rect = NSRect(x: bounds.maxX - w - 1, y: y, width: w, height: h)
        NSColor.systemRed.setFill()
        NSBezierPath(roundedRect: rect, xRadius: h / 2, yRadius: h / 2).fill()
        (text as NSString).draw(at: NSPoint(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2),
                                withAttributes: attrs)
    }
}

@MainActor
final class PopoverCloser: NSObject, NSPopoverDelegate {
    let onClose: () -> Void
    init(_ onClose: @escaping () -> Void) { self.onClose = onClose }
    func popoverDidClose(_ notification: Notification) { onClose() }
}

private struct WeakView {
    weak var view: NSView?
    init(_ v: NSView) { view = v }
}

struct LoadError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

// MARK: - Importing folders, zips and crx files

enum WebExtensionImporter {
    struct Imported: Sendable {
        let id: String
        let folder: URL
        let kind: WebExtensionRecord.Kind
    }

    /// Copies the source into root/<uuid>/ and returns the folder that holds manifest.json.
    static func importExtension(from source: URL, into root: URL) throws -> Imported {
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let id = UUID().uuidString
        let dest = root.appendingPathComponent(id, isDirectory: true)
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: source.path, isDirectory: &isDir) else { throw LoadError("File not found.") }

        let kind: WebExtensionRecord.Kind
        do {
            if isDir.boolValue {
                kind = .folder
                try fm.copyItem(at: source, to: dest)
            } else {
                let data = try Data(contentsOf: source, options: .mappedIfSafe)
                try fm.createDirectory(at: dest, withIntermediateDirectories: true)
                let zip = root.appendingPathComponent(id + ".zip")
                defer { try? fm.removeItem(at: zip) }
                if source.pathExtension.lowercased() == "crx" || data.starts(with: Array("Cr24".utf8)) {
                    kind = .crx
                    try zipPayload(ofCRX: data).write(to: zip)
                } else if data.starts(with: [0x50, 0x4B]) {
                    kind = .zip
                    try data.write(to: zip)
                } else {
                    throw LoadError("Choose a folder with a manifest.json file, a .zip, or a .crx file.")
                }
                try unzip(zip, to: dest)
            }
            try rejectLinks(in: dest)
            guard let folder = manifestFolder(in: dest) else {
                throw LoadError("No manifest.json found in this extension.")
            }
            return Imported(id: id, folder: folder, kind: kind)
        } catch {
            try? fm.removeItem(at: dest)
            throw error
        }
    }

    /// Strips a Chrome CRX2 or CRX3 header. CRX3: "Cr24", version 3, header length, header, then the zip.
    static func zipPayload(ofCRX data: Data) throws -> Data {
        let bytes = [UInt8](data)
        if bytes.starts(with: [0x50, 0x4B]) { return data }   // already a plain zip
        func u32(_ o: Int) -> Int? {
            guard o + 4 <= bytes.count else { return nil }
            return Int(bytes[o]) | Int(bytes[o + 1]) << 8 | Int(bytes[o + 2]) << 16 | Int(bytes[o + 3]) << 24
        }
        guard bytes.count > 16, bytes.starts(with: Array("Cr24".utf8)), let version = u32(4) else {
            throw LoadError("This .crx file is damaged.")
        }
        let start: Int
        switch version {
        case 3:
            guard let header = u32(8) else { throw LoadError("This .crx file is damaged.") }
            start = 12 + header
        case 2:
            guard let key = u32(8), let sig = u32(12) else { throw LoadError("This .crx file is damaged.") }
            start = 16 + key + sig
        default:
            throw LoadError("This .crx version (\(version)) isn't supported.")
        }
        guard start > 0, start + 4 <= bytes.count, bytes[start] == 0x50, bytes[start + 1] == 0x4B else {
            throw LoadError("This .crx file is damaged.")
        }
        return Data(bytes[start...])
    }

    /// An extension must be plain files inside its own folder: no symlinks, nothing resolving outside it.
    private static func rejectLinks(in dir: URL) throws {
        let root = dir.resolvingSymlinksInPath().standardizedFileURL.path + "/"
        guard let e = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: [.isSymbolicLinkKey]) else { return }
        for case let u as URL in e {
            if (try? u.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
                throw LoadError("This extension contains links to files outside it, so it wasn't added.")
            }
            if !u.resolvingSymlinksInPath().standardizedFileURL.path.hasPrefix(root) {
                throw LoadError("This extension points outside its folder, so it wasn't added.")
            }
        }
    }

    /// bsdtar refuses ".." and absolute paths and won't write through symlinks.
    private static func unzip(_ zip: URL, to dest: URL) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/bsdtar")
        p.arguments = ["-x", "-f", zip.path, "-C", dest.path]
        let err = Pipe()
        p.standardError = err
        p.standardOutput = FileHandle.nullDevice
        try p.run()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else {
            let msg = String(data: err.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            NSLog("Web extensions: unzip failed: \(msg)")
            throw LoadError("Couldn't unzip this file.")
        }
    }

    /// manifest.json at the top, or inside a single top-level folder (common in zips).
    private static func manifestFolder(in dir: URL) -> URL? {
        let fm = FileManager.default
        if fm.fileExists(atPath: dir.appendingPathComponent("manifest.json").path) { return dir }
        let subs = ((try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isDirectoryKey])) ?? [])
            .filter { $0.lastPathComponent != "__MACOSX" && !$0.lastPathComponent.hasPrefix(".") }
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
        return subs.first { fm.fileExists(atPath: $0.appendingPathComponent("manifest.json").path) }
    }
}

// MARK: - Finding Safari web extensions

enum SafariExtensionFinder {
    static let point = "com.apple.Safari.web-extension"

    static func find() -> [SafariWebExtensionInfo] {
        var paths: [String] = pluginkitPaths()
        // Also look inside apps directly, in case pluginkit hasn't registered them.
        let fm = FileManager.default
        let appDirs = ["/Applications", (NSHomeDirectory() as NSString).appendingPathComponent("Applications")]
        for dir in appDirs {
            for app in (try? fm.contentsOfDirectory(atPath: dir)) ?? [] where app.hasSuffix(".app") {
                let plugins = "\(dir)/\(app)/Contents/PlugIns"
                for ext in (try? fm.contentsOfDirectory(atPath: plugins)) ?? [] where ext.hasSuffix(".appex") {
                    paths.append("\(plugins)/\(ext)")
                }
            }
        }
        var seen = Set<String>()
        var out: [SafariWebExtensionInfo] = []
        for path in paths {
            guard let b = Bundle(path: path), let id = b.bundleIdentifier, !seen.contains(id),
                  let ns = b.object(forInfoDictionaryKey: "NSExtension") as? [String: Any],
                  ns["NSExtensionPointIdentifier"] as? String == point else { continue }
            seen.insert(id)
            let name = (b.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
                ?? (b.object(forInfoDictionaryKey: "CFBundleName") as? String)
                ?? (path as NSString).lastPathComponent.replacingOccurrences(of: ".appex", with: "")
            let version = b.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
            out.append(SafariWebExtensionInfo(bundleID: id, path: path, name: name, version: version))
        }
        return out.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// `pluginkit -m -A -v -p com.apple.Safari.web-extension` lines end with a tab and the .appex path.
    private static func pluginkitPaths() -> [String] {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/pluginkit")
        p.arguments = ["-m", "-A", "-v", "-p", point]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch {
            NSLog("Web extensions: pluginkit failed: \(error)")
            return []
        }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        let text = String(data: data, encoding: .utf8) ?? ""
        return text.split(separator: "\n").compactMap { line in
            let last = line.split(separator: "\t").last.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
            return last.hasSuffix(".appex") ? last : nil
        }
    }
}
