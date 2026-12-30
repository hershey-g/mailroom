import AppKit
import SwiftUI
import WebKit
import Combine
import UserNotifications

final class ContainerViewController: NSViewController {
    private weak var current: NSView?

    override func loadView() { view = NSView(frame: NSRect(x: 0, y: 0, width: 1400, height: 880)) }

    func show(_ v: NSView) {
        guard v !== current else { return }
        current?.removeFromSuperview()
        v.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(v)
        NSLayoutConstraint.activate([
            v.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            v.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            v.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            v.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
        ])
        current = v
        view.window?.makeFirstResponder(v)
    }
}

private extension NSToolbarItem.Identifier {
    static let back = NSToolbarItem.Identifier("back")
    static let forward = NSToolbarItem.Identifier("forward")
    static let reload = NSToolbarItem.Identifier("reload")
    static let accounts = NSToolbarItem.Identifier("accounts")
    static let services = NSToolbarItem.Identifier("services")
    static let addAccount = NSToolbarItem.Identifier("addAccount")
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSToolbarDelegate, UNUserNotificationCenterDelegate {
    let model = AppModel.shared
    private var role: AppRole { model.role }
    private var window: NSWindow!
    private var settingsWindow: NSWindow?
    private let container = ContainerViewController()
    private lazy var onboarding = NSHostingView(rootView: AddAccountView())
    private let accountSwitch = NSSegmentedControl(labels: [], trackingMode: .selectOne, target: nil, action: nil)
    private let serviceSwitch = NSSegmentedControl(labels: ["Mail", "Calendar"], trackingMode: .selectOne, target: nil, action: nil)
    private let accountsMenu = NSMenu(title: "Accounts")
    private var tint: WindowTint.Wash?
    private var watchers: [String: MailWatcher] = [:]
    private var reminders: MeetingReminders?
    private var pendingURLs: [URL] = []
    private var viewMenu: NSMenu?
    private var serviceItemsAnchor = 0
    private var serviceItems: [NSMenuItem] = []
    /// Dayroom has checked, at launch, that Calendar really is meant to be its own app.
    private var calendarSettled = false

    /// Opened while Calendar lives inside Mailroom (Spotlight, an old login item): ask instead of running twice.
    private func confirmCalendarRole() {
        guard !model.store.separateCalendar else { calendarSettled = true; return }
        Task { @MainActor in
            await MeetingReminders.clearAll()
            let a = NSAlert()
            a.messageText = "Calendar is showing inside \(AppRole.mailAppName)"
            a.informativeText = "Use \(role.name) as your calendar app instead? \(AppRole.mailAppName) will hand Calendar over to it."
            a.addButton(withTitle: "Use \(role.name)")
            a.addButton(withTitle: "Quit")
            NSApp.activate()
            if a.runModal() == .alertFirstButtonReturn {
                model.store.setSeparateCalendar(true)
                calendarSettled = true
                reminders?.trigger()
            } else {
                NSApp.terminate(nil)
            }
        }
    }
    private var cancellables = Set<AnyCancellable>()

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.mainMenu = buildMenu()
        WebExtensionsHost.shared.start()
        model.bootstrap()
        buildWindow()

        model.$accountID.combineLatest(model.$service)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.showCurrent() }
            .store(in: &cancellables)
        model.$panes
            .receive(on: RunLoop.main)
            .sink { [weak self] panes in self?.panesChanged(panes) }
            .store(in: &cancellables)
        model.store.$separateCalendar
            .receive(on: RunLoop.main)
            .sink { [weak self] on in
                DispatchQueue.main.async {
                    self?.accountsChanged()
                    self?.reminders?.trigger()
                    // Dayroom steps aside when Calendar goes back into Mailroom: clear its alerts, then quit.
                    if self?.role == .calendar, !on, self?.calendarSettled == true {
                        Task { @MainActor in await MeetingReminders.clearAll(); NSApp.terminate(nil) }
                    }
                }
            }
            .store(in: &cancellables)
        model.store.$accounts
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.accountsChanged() }
            .store(in: &cancellables)
        model.$unread.map { _ in () }.merge(with: model.$pendingInvites.map { _ in () })
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.updateSwitch() }
            .store(in: &cancellables)
        showCurrent()
        showMain()

        let center = UNUserNotificationCenter.current()
        center.delegate = self
        center.requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { Task { @MainActor in await Notifs.warnIfOff() } }
        }

        // Meeting reminders run in whichever app shows calendar (they stand down when Dayroom takes over).
        let r = MeetingReminders()
        r.start()
        reminders = r
        if role == .calendar {
            refreshCalendarIcon()
            NotificationCenter.default.addObserver(self, selector: #selector(refreshCalendarIcon),
                                                   name: .NSCalendarDayChanged, object: nil)
        } else {
            CalendarApp.keepInSync()
        }
        // Outlook's own web notifications stand in when its message list can't be read directly.
        Outlook.onWebNotification = { [weak self] accountID, title, body, _ in
            self?.outlookWebNotification(accountID: accountID, title: title, body: body)
        }
        Updater.shared.start()
        if role == .calendar { confirmCalendarRole() }

        pendingURLs.forEach(model.handleIncoming)
        pendingURLs.removeAll()
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        if model.isReady { urls.forEach(model.handleIncoming) } else { pendingURLs += urls }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showMain()
        return true
    }

    /// Calendar's Dock icon shows today's date while it runs.
    @objc private func refreshCalendarIcon() {
        NSApp.applicationIconImage = IconArt.calendar(date: Date())
    }

    // MARK: Accounts

    private func panesChanged(_ panes: [PaneKey: WebPane]) {
        for (id, w) in watchers where panes[PaneKey(account: id, service: .mail)] == nil { w.stop(); watchers[id] = nil }
        for (key, pane) in panes where key.service == .mail && watchers[key.account] == nil {
            let w = MailWatcher(pane: pane)
            w.start()
            watchers[key.account] = w
        }
        showCurrent()
    }

    private func accountsChanged() {
        updateSwitch()
        rebuildAccountsMenu()
        rebuildServiceItems()
        showCurrent()
    }

    /// View menu: Mail ⌥⌘1 / Calendar ⌥⌘2 (or "Open Dayroom" when Calendar has its own app).
    private func rebuildServiceItems() {
        guard let v = viewMenu, role == .mail else { return }
        serviceItems.forEach { v.removeItem($0) }
        let m = NSMenuItem(title: "Mail", action: #selector(showMailService), keyEquivalent: "1")
        let calTitle = model.services.contains(.calendar) ? "Calendar" : "Open \(AppRole.calendarAppName)"
        let c = NSMenuItem(title: calTitle, action: #selector(showCalendarService), keyEquivalent: "2")
        for i in [m, c] { i.target = self; i.keyEquivalentModifierMask = [.command, .option] }
        let items = [m, c, NSMenuItem.separator()]
        for (i, it) in items.enumerated() { v.insertItem(it, at: min(serviceItemsAnchor + i, v.numberOfItems)) }
        serviceItems = items
    }

    /// Outlook's own notifications are a last resort: mail panes only, only in Mailroom, only when the
    /// account wants all mail (they can't tell Focused apart), and only while the direct route is down.
    private func outlookWebNotification(accountID: String, title: String, body: String) {
        guard role == .mail, !accountID.hasSuffix("#calendar"),
              let a = model.store.find(accountID), a.alerts == .all else { return }
        guard let w = watchers[accountID], !w.outlookListWorks else { return }
        let c = UNMutableNotificationContent()
        c.title = title + (model.accounts.count > 1 ? " · \(a.label)" : "")
        c.body = body
        c.sound = .default
        c.threadIdentifier = accountID
        c.userInfo = ["account": accountID, "message": ""]
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: c, trigger: nil))
    }

    private func updateSwitch() {
        let list = model.accounts
        accountSwitch.segmentCount = list.count
        for (i, a) in list.enumerated() {
            let n = model.service == .mail ? (model.unread[a.id] ?? 0) : 0
            accountSwitch.setLabel(n > 0 ? "\(a.label)  \(n)" : a.label, forSegment: i)
            accountSwitch.setToolTip(a.email.lowercased(), forSegment: i)
        }
        if let id = model.accountID, let i = list.firstIndex(where: { $0.id == id }) {
            accountSwitch.selectedSegment = i
            // The selected account in the switch wears its color, matching the bar.
            accountSwitch.selectedSegmentBezelColor = AccountColor.of(list[i]).main
        }
        accountSwitch.isHidden = list.count < 2
        accountSwitch.sizeToFit()

        let services = model.services
        serviceSwitch.isHidden = services.count < 2 || list.isEmpty
        serviceSwitch.selectedSegment = model.service == .mail ? 0 : 1
        let pending = model.pendingInvites
        serviceSwitch.setLabel(pending > 0 ? "Calendar  \(pending)" : "Calendar", forSegment: 1)
        serviceSwitch.setToolTip(pending > 0 ? "Calendar (⌥⌘2), \(pending) unanswered invite\(pending == 1 ? "" : "s")" : "Calendar (⌥⌘2)", forSegment: 1)
        syncToolbarItems()
    }

    /// Only show the switches when there's something to switch; a hidden view still leaves an empty pill.
    private func syncToolbarItems() {
        guard let tb = window?.toolbar else { return }
        func has(_ id: NSToolbarItem.Identifier) -> Int? { tb.items.firstIndex { $0.itemIdentifier == id } }
        let wantServices = !serviceSwitch.isHidden
        let wantAccounts = !accountSwitch.isHidden
        if !wantAccounts, let i = has(.accounts) { tb.removeItem(at: i) }
        if !wantServices, let i = has(.services) { tb.removeItem(at: i) }
        let anchor = (tb.items.firstIndex { $0.itemIdentifier == .flexibleSpace } ?? 1) + 1
        if wantServices, has(.services) == nil { tb.insertItem(withItemIdentifier: .services, at: anchor) }
        if wantAccounts, has(.accounts) == nil {
            tb.insertItem(withItemIdentifier: .accounts, at: (has(.services) ?? (anchor - 1)) + 1)
        }
    }

    private func rebuildAccountsMenu() {
        accountsMenu.removeAllItems()
        for (i, a) in model.accounts.enumerated() {
            let item = NSMenuItem(title: "\(a.label) (\(a.email.lowercased()))", action: #selector(selectAccount(_:)),
                                  keyEquivalent: i < 9 ? "\(i + 1)" : "")
            item.target = self
            item.tag = i
            accountsMenu.addItem(item)
        }
        if !model.accounts.isEmpty { accountsMenu.addItem(.separator()) }
        let add = NSMenuItem(title: "Add Account…", action: #selector(showAddAccount), keyEquivalent: "")
        add.target = self
        accountsMenu.addItem(add)
    }

    // MARK: Window

    private func buildWindow() {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1400, height: 900),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable],
                          backing: .buffered, defer: false)
        window.contentViewController = container
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.minSize = NSSize(width: 820, height: 560)
        window.title = role.name
        // No .moveToActiveSpace here: it stops you from moving the window to another desktop.

        accountSwitch.target = self
        accountSwitch.action = #selector(accountSwitched(_:))
        accountSwitch.segmentDistribution = .fit
        serviceSwitch.target = self
        serviceSwitch.action = #selector(serviceSwitched(_:))
        serviceSwitch.setImage(NSImage(systemSymbolName: "envelope", accessibilityDescription: "Mail"), forSegment: 0)
        serviceSwitch.setImage(NSImage(systemSymbolName: "calendar", accessibilityDescription: "Calendar"), forSegment: 1)
        serviceSwitch.setToolTip("Mail (⌥⌘1)", forSegment: 0)
        serviceSwitch.setToolTip("Calendar (⌥⌘2)", forSegment: 1)

        let toolbar = NSToolbar(identifier: "HGToolbar.\(role.rawValue)")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        window.toolbar = toolbar
        window.toolbarStyle = .unified
        // Mailroom's and Dayroom's top bars wear their Dock-icon colors, so the two are told apart at a glance.
        // With two or more accounts, the bar takes the showing account's color instead (showCurrent).
        tint = WindowTint.install(on: window, palette: IconArt.palette(calendar: role == .calendar), appName: role.name)

        let frameName = "Main.\(role.rawValue)"
        if !window.setFrameUsingName(frameName) {
            window.setContentSize(NSSize(width: 1400, height: 900))
            window.center()
        }
        window.setFrameAutosaveName(frameName)
        WebExtensionsHost.shared.windowCreated(window)
        WebExtensionsHost.shared.onToolbarChange = { [weak self] in self?.refreshExtensionItems() }
    }

    /// Extension buttons sit just before Reload; swap them in place when the set changes.
    private func refreshExtensionItems() {
        guard let tb = window?.toolbar else { return }
        let ext = Set(WebExtensionsHost.shared.toolbarItemIdentifiers)
        for i in stride(from: tb.items.count - 1, through: 0, by: -1) where tb.items[i].itemIdentifier.rawValue.hasPrefix("webext.")
            || (ext.contains(tb.items[i].itemIdentifier)) {
            tb.removeItem(at: i)
        }
        let at = tb.items.firstIndex { $0.itemIdentifier == .reload } ?? tb.items.count
        for (n, id) in WebExtensionsHost.shared.toolbarItemIdentifiers.enumerated() {
            tb.insertItem(withItemIdentifier: id, at: at + n)
        }
    }

    func showMain() {
        NSApp.activate()
        // A Dock click can arrive while the app is still starting, before the window exists.
        // Showing it then crashed Dayroom (Dec 22). The window shows itself once it's built.
        guard let window else { return }
        window.makeKeyAndOrderFront(nil)
    }

    private func showCurrent() {
        guard window != nil else { return }
        guard let pane = model.currentPane else {
            container.show(onboarding)
            window.subtitle = ""
            tint?.accent = nil
            updateSwitch()
            return
        }
        container.show(pane.webView)
        WebExtensionsHost.shared.webViewActivated(pane.webView, in: window)
        window.title = model.services.count > 1 ? "\(role.name) · \(model.service.title)" : role.name
        window.subtitle = pane.account.email.lowercased()
        // The pane keeps the account as it was when made; a color picked since is in the store.
        let shown = model.store.find(pane.account.id) ?? pane.account
        tint?.accent = model.accounts.count > 1 ? AccountColor.of(shown).palette : nil
        updateSwitch()
    }

    @objc private func serviceSwitched(_ sender: NSSegmentedControl) {
        model.show(sender.selectedSegment == 0 ? .mail : .calendar)
    }

    @objc func showMailService() { model.show(.mail); showMain() }
    @objc func showCalendarService() {
        if model.services.contains(.calendar) { model.show(.calendar); showMain() }
        else { Sibling.launch(.calendar, account: model.accountID) }
    }

    @objc private func accountSwitched(_ sender: NSSegmentedControl) {
        let list = model.accounts
        guard list.indices.contains(sender.selectedSegment) else { return }
        model.select(list[sender.selectedSegment].id)
    }

    /// Closing the window just hides it, so alerts keep working.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard sender === window else { return true }
        sender.orderOut(nil)
        return false
    }

    private var addSheet: NSWindow?

    /// The toolbar's + button and Add Account… in the menus. With no accounts yet, the window already shows the form.
    @objc func showAddAccount() {
        showMain()
        if let s = addSheet { s.makeKeyAndOrderFront(nil); return }
        guard let window, !model.accounts.isEmpty else { return }
        let sheet = NSWindow(contentViewController: NSHostingController(rootView: AddAccountSheet { [weak self] in
            guard let self, let s = self.addSheet, s.sheetParent != nil else { return }
            self.window?.endSheet(s)
        }))
        sheet.styleMask = [.titled]          // no close box, so ⌘W can't close it without ending the sheet
        sheet.isReleasedWhenClosed = false
        addSheet = sheet
        // However the sheet ends, forget it, so the + button works again.
        window.beginSheet(sheet) { [weak self] _ in self?.addSheet = nil }
    }

    @objc func openSettings() {
        if settingsWindow == nil {
            let w = NSWindow(contentViewController: NSHostingController(rootView: SettingsView()))
            w.title = "\(role.name) Settings"
            w.styleMask = [.titled, .closable]
            w.isReleasedWhenClosed = false
            w.center()
            settingsWindow = w
        }
        NSApp.activate()
        settingsWindow?.makeKeyAndOrderFront(nil)
    }

    // MARK: Toolbar

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.back, .forward, .flexibleSpace, .services, .accounts, .addAccount, .flexibleSpace, .reload]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar) + [.space] + WebExtensionsHost.shared.toolbarItemIdentifiers
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        if id == .services {
            let item = NSToolbarItem(itemIdentifier: id)
            item.label = "Mail or Calendar"
            item.view = serviceSwitch
            item.visibilityPriority = .high
            return item
        }
        if id == .accounts {
            let item = NSToolbarItem(itemIdentifier: id)
            item.label = "Account"
            item.view = accountSwitch
            item.visibilityPriority = .high
            return item
        }
        if let ext = WebExtensionsHost.shared.toolbarItem(for: id) { return ext }
        let spec: (String, String, Selector)
        switch id {
        case .back: spec = ("Back", "chevron.left", #selector(goBack))
        case .forward: spec = ("Forward", "chevron.right", #selector(goForward))
        case .reload: spec = ("Reload", "arrow.clockwise", #selector(reloadPage))
        case .addAccount: spec = ("Add Account", "plus", #selector(showAddAccount))
        default: return nil
        }
        let item = NSToolbarItem(itemIdentifier: id)
        item.label = spec.0
        item.toolTip = spec.0
        item.image = NSImage(systemSymbolName: spec.1, accessibilityDescription: spec.0)
        item.target = self
        item.action = spec.2
        item.isBordered = true
        return item
    }

    // MARK: Actions

    @objc func goBack() { model.currentPane?.webView.goBack() }
    @objc func goForward() { model.currentPane?.webView.goForward() }
    @objc func reloadPage() { model.currentPane?.webView.reload() }
    @objc func goHome() { model.currentPane?.reloadHome() }
    @objc func zoomIn() { if let w = model.currentPane?.webView { w.pageZoom = min(w.pageZoom + 0.1, 3) } }
    @objc func zoomOut() { if let w = model.currentPane?.webView { w.pageZoom = max(w.pageZoom - 0.1, 0.5) } }
    @objc func zoomReset() { model.currentPane?.webView.pageZoom = 1 }
    @objc func showMainWindow() { showMain() }
    @objc func openSibling() { Sibling.launch(role == .mail ? .calendar : .mail, account: model.accountID) }
    @objc func checkForUpdates() { Task { await Updater.shared.check(silent: false) } }
    @objc func openProjectPage() { NSWorkspace.shared.open(projectPage) }
    @objc func openAuthorPage() { NSWorkspace.shared.open(authorPage) }
    @objc func openSource() { NSWorkspace.shared.open(sourcePage) }
    @objc func reportIssue() { NSWorkspace.shared.open(sourcePage.appendingPathComponent("issues/new")) }

    @objc func showAbout() {
        let credits = NSMutableAttributedString(string: "Built by Hersheyg", attributes: [
            .font: NSFont.systemFont(ofSize: 11, weight: .semibold), .link: authorPage,
        ])
        credits.append(NSAttributedString(string: "\n"))
        credits.append(NSAttributedString(string: "hersheyg.com", attributes: [
            .font: NSFont.systemFont(ofSize: 11), .link: authorPage,
        ]))
        credits.append(NSAttributedString(string: "\n\nNot affiliated with Google, Microsoft or Apple.", attributes: [
            .font: NSFont.systemFont(ofSize: 10), .foregroundColor: NSColor.secondaryLabelColor,
        ]))
        let para = NSMutableParagraphStyle()
        para.alignment = .center
        credits.addAttribute(.paragraphStyle, value: para, range: NSRange(location: 0, length: credits.length))
        NSApp.activate()
        NSApp.orderFrontStandardAboutPanel(options: [.credits: credits, .applicationName: role.name])
    }

    @objc func selectAccount(_ sender: NSMenuItem) {
        let list = model.accounts
        guard list.indices.contains(sender.tag) else { return }
        model.select(list[sender.tag].id)
        showMain()
    }

    @objc func printPage() {
        // Print whatever window is in front: a pop-out or preview, or the main pane.
        if let wv = NSApp.keyWindow?.contentView as? WKWebView {
            UI.print(wv)
        } else if let wv = model.currentPane?.webView {
            UI.print(wv)
        }
    }

    // MARK: Notifications

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound, .list])
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        let info = response.notification.request.content.userInfo
        let account = info["account"] as? String ?? ""
        let message = info["message"] as? String ?? ""
        let join = (info["join"] as? String).flatMap { $0.isEmpty ? nil : URL(string: $0) }
        let link = (info["link"] as? String).flatMap { $0.isEmpty ? nil : URL(string: $0) }
        let kind = info["kind"] as? String
        let action = response.actionIdentifier
        if let code = info["code"] as? String {
            // Sign-in code alert: Copy (or tapping it) copies the code, nothing else.
            DispatchQueue.main.async { MainActor.assumeIsolated { VerificationCodes.copy(code) } }
            completionHandler()
            return
        }
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                let model = AppModel.shared
                // Meeting alerts: clicking the alert or Join goes straight into the call; Open in Calendar shows the event.
                if kind != nil {
                    if let join, action != MeetingReminders.openAction, action != UNNotificationDismissActionIdentifier {
                        Links.openExternally(join)
                    } else if let link, model.pane(account, .calendar) != nil {
                        model.route(link, account: account, service: .calendar)   // opens the event
                    } else {
                        model.select(account)
                        (NSApp.delegate as? AppDelegate)?.showMain()
                    }
                    return
                }
                (NSApp.delegate as? AppDelegate)?.showMain()
                if message.isEmpty && link == nil {
                    model.select(account)
                    model.show(.mail)
                } else {
                    model.openMessage(account: account, messageID: message, link: link)
                }
            }
        }
        completionHandler()
    }

    // MARK: Menu bar

    private func buildMenu() -> NSMenu {
        let main = NSMenu()
        let name = role.name

        func add(_ menu: NSMenu, _ title: String, _ sel: Selector?, _ key: String = "",
                 _ mods: NSEvent.ModifierFlags = .command, target: AnyObject? = nil) {
            let i = NSMenuItem(title: title, action: sel, keyEquivalent: key)
            i.keyEquivalentModifierMask = mods
            i.target = target
            menu.addItem(i)
        }
        func submenu(_ title: String) -> NSMenu {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            let m = NSMenu(title: title)
            item.submenu = m
            main.addItem(item)
            return m
        }

        let appMenu = submenu(name)
        add(appMenu, "About \(name)", #selector(showAbout), target: self)
        if Updater.enabled { add(appMenu, "Check for Updates…", #selector(checkForUpdates), target: self) }
        appMenu.addItem(.separator())
        add(appMenu, "Settings…", #selector(openSettings), ",", target: self)
        if role == .calendar {
            add(appMenu, "Open \(AppRole.mailAppName)", #selector(openSibling), "o", [.command, .shift], target: self)
        }
        appMenu.addItem(.separator())
        add(appMenu, "Hide \(name)", #selector(NSApplication.hide(_:)), "h")
        add(appMenu, "Hide Others", #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option])
        add(appMenu, "Show All", #selector(NSApplication.unhideAllApplications(_:)))
        appMenu.addItem(.separator())
        add(appMenu, "Quit \(name)", #selector(NSApplication.terminate(_:)), "q")

        let file = submenu("File")
        add(file, "Add Account…", #selector(showAddAccount), "n", [.command, .shift], target: self)
        file.addItem(.separator())
        add(file, "Print…", #selector(printPage), "p", target: self)
        file.addItem(.separator())
        add(file, "Close Window", #selector(NSWindow.performClose(_:)), "w")

        let edit = submenu("Edit")
        add(edit, "Undo", Selector(("undo:")), "z")
        add(edit, "Redo", Selector(("redo:")), "z", [.command, .shift])
        edit.addItem(.separator())
        add(edit, "Cut", #selector(NSText.cut(_:)), "x")
        add(edit, "Copy", #selector(NSText.copy(_:)), "c")
        add(edit, "Paste", #selector(NSText.paste(_:)), "v")
        add(edit, "Paste and Match Style", #selector(NSTextView.pasteAsPlainText(_:)), "v", [.command, .option, .shift])
        add(edit, "Delete", #selector(NSText.delete(_:)))
        add(edit, "Select All", #selector(NSText.selectAll(_:)), "a")

        let view = submenu("View")
        viewMenu = view
        let accountsItem = NSMenuItem(title: "Accounts", action: nil, keyEquivalent: "")
        accountsItem.submenu = accountsMenu
        view.addItem(accountsItem)
        rebuildAccountsMenu()
        view.addItem(.separator())
        serviceItemsAnchor = view.numberOfItems
        add(view, "Back", #selector(goBack), "[", target: self)
        add(view, "Forward", #selector(goForward), "]", target: self)
        add(view, "Reload", #selector(reloadPage), "r", target: self)
        add(view, "Go Home", #selector(goHome), "r", [.command, .shift], target: self)
        view.addItem(.separator())
        add(view, "Actual Size", #selector(zoomReset), "0", target: self)
        add(view, "Zoom In", #selector(zoomIn), "+", target: self)
        add(view, "Zoom Out", #selector(zoomOut), "-", target: self)
        view.addItem(.separator())
        add(view, "Enter Full Screen", #selector(NSWindow.toggleFullScreen(_:)), "f", [.command, .control])

        let windowMenu = submenu("Window")
        add(windowMenu, "Minimize", #selector(NSWindow.performMiniaturize(_:)), "m")
        add(windowMenu, "Zoom", #selector(NSWindow.performZoom(_:)))
        windowMenu.addItem(.separator())
        add(windowMenu, name, #selector(showMainWindow), "0", [.command, .option], target: self)
        add(windowMenu, "Bring All to Front", #selector(NSApplication.arrangeInFront(_:)))
        NSApp.windowsMenu = windowMenu

        let help = submenu("Help")
        add(help, "\(name) on hersheyg.com", #selector(openProjectPage), target: self)
        add(help, "Source Code on GitHub", #selector(openSource), target: self)
        add(help, "Report an Issue…", #selector(reportIssue), target: self)
        help.addItem(.separator())
        let credit = NSMenuItem(title: "Built by Hersheyg", action: #selector(openAuthorPage), keyEquivalent: "")
        credit.target = self
        help.addItem(credit)
        NSApp.helpMenu = help

        return main
    }
}
