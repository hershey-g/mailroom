import AppKit
import WebKit

/// Shared config: Safari-style user agent so Google and Microsoft sign-in treat this like Safari.
@MainActor
func makeConfiguration(store: WKWebsiteDataStore, account: Account, service: Service) -> WKWebViewConfiguration {
    let cfg = WKWebViewConfiguration()
    cfg.websiteDataStore = store
    cfg.applicationNameForUserAgent = "Version/26.1 Safari/605.1.15"
    cfg.preferences.isElementFullscreenEnabled = true
    cfg.preferences.javaScriptCanOpenWindowsAutomatically = true
    if account.provider.isMicrosoft {
        // Outlook's own web notifications are forwarded natively. Calendar panes are tagged so their
        // reminders never double up with ours.
        Outlook.configure(cfg, accountID: service == .calendar ? account.id + "#calendar" : account.id)
    } else {
        // The app sends its own alerts, so tell Gmail, Google Calendar and iCloud web notifications are off (no nag banner).
        let quiet = WKUserScript(source: """
            try { if (window.Notification) {
              Object.defineProperty(window.Notification, 'permission', { get: () => 'denied' });
              window.Notification.requestPermission = () => Promise.resolve('denied');
            } } catch (e) {}
            """, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page)
        cfg.userContentController.addUserScript(quiet)
        // Gmail's in-page calling (Meet and Chat calls) can't ring here, so Gmail shows "A system problem might
        // not let you make or get calls here". Calls go through Zoom, so dismiss that one banner and nothing else.
        let noCallsBanner = WKUserScript(source: """
            (() => {
              if (location.hostname !== 'mail.google.com') return;
              const phrase = /not let you make or get calls/i;
              const hide = (el) => {
                const box = el.closest('[role="alert"], [aria-live]') || el;
                const close = box.querySelector('[aria-label="Close"], [aria-label="Dismiss"], [data-tooltip="Close"]');
                if (close) close.click();
                box.style.setProperty('display', 'none', 'important');
              };
              const scan = (node) => {
                if (node.nodeType === 3) node = node.parentElement;   // text dropped into an existing banner
                if (!node || node.nodeType !== 1) return;
                const t = node.textContent || '';
                if (t.length > 400 || !phrase.test(t)) return;
                const hit = [...node.querySelectorAll('*')].reverse().find(e => phrase.test(e.textContent || '')) || node;
                hide(hit);
              };
              new MutationObserver(ms => { for (const m of ms) m.addedNodes.forEach(scan); })
                .observe(document.documentElement, { childList: true, subtree: true });
            })();
            """, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .page)
        cfg.userContentController.addUserScript(noCallsBanner)
    }
    WebExtensionsHost.shared.prepare(cfg)
    return cfg
}

/// One Gmail or Calendar web view for one account. Kept alive for the whole app session.
@MainActor
final class WebPane: NSObject, WKNavigationDelegate, WKUIDelegate {
    let service: Service
    let account: Account
    let webView: WKWebView
    var onTitleChange: (() -> Void)?
    private var titleObservation: NSKeyValueObservation?

    init(service: Service, account: Account, store: WKWebsiteDataStore) {
        self.service = service
        self.account = account
        webView = WKWebView(frame: .zero, configuration: makeConfiguration(store: store, account: account, service: service))
        super.init()
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = true
        webView.allowsMagnification = true
        webView.isInspectable = !Updater.enabled   // dev/personal builds only
        WebExtensionsHost.shared.webViewCreated(webView)
        titleObservation = webView.observe(\.title, options: [.new]) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.onTitleChange?() }
        }
        webView.load(URLRequest(url: account.url(for: service)))
    }

    func reloadHome() { webView.load(URLRequest(url: account.url(for: service))) }

    private var wasOnService = false
    private var sentToSignIn = false

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        let onService = webView.url.flatMap(Links.service(for:)) == service
        if onService && !wasOnService { AppModel.shared.sessionChanged(account: account.id) }
        if onService { sentToSignIn = false }
        wasOnService = onService

        // Signed out: Google and Microsoft bounce to product pages. Skip those and go straight to sign-in (once).
        let host = webView.url?.host?.lowercased() ?? ""
        let marketing: Set<String> = ["www.google.com", "google.com", "workspace.google.com",
                                      "www.microsoft.com", "microsoft.com", "www.office.com", "outlook.com", "www.outlook.com"]
        if !onService, !sentToSignIn, marketing.contains(host) {
            sentToSignIn = true
            webView.load(URLRequest(url: account.signInURL(for: service)))
        }
    }

    // MARK: Navigation

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard let url = action.request.url else { return .allow }
        if !Links.isWeb(url) && !Links.isInternal(url) {
            // zoommtg:, tel:, mailto:... only from a click or from the mail/calendar app itself, never an ad iframe.
            if Links.isAllowedToLeave(action) { Links.openExternally(url) }
            return .cancel
        }
        if action.shouldPerformDownload { return .download }
        guard action.navigationType == .linkActivated, Links.isWeb(url) else { return .allow }

        let target = Links.unwrapRedirect(url)
        // iCloud Mail's own attachment and download hosts load in place, like its sign-in.
        if Links.isAuth(target) || Links.isICloudContent(target) { return .allow }
        if let s = Links.service(for: target) {
            if s == service { return .allow }
            AppModel.shared.route(target, account: account.id, service: s)
            return .cancel
        }
        Links.openExternally(target)
        return .cancel
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        Downloads.policy(for: response)
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        download.delegate = Downloads.shared
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        download.delegate = Downloads.shared
    }

    // MARK: New windows (target=_blank, window.open)

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        // New windows only from a real click or from Gmail/Outlook itself; an ad iframe can't spawn tabs or apps.
        guard Links.isAllowedToLeave(action) else { return nil }
        if let url = action.request.url, Links.isWeb(url) {
            let target = Links.unwrapRedirect(url)
            if let s = Links.service(for: target), s != service {
                AppModel.shared.route(target, account: account.id, service: s)
                return nil
            }
            if Links.service(for: target) == service || Links.isAuth(target) || Links.isProviderContent(target) {
                // Window appears once the response shows it's a page or a previewable file, never for a plain download.
                return Popup.open(configuration: configuration, account: account, service: service, showNow: false).webView
            }
            Links.openExternally(target)
            return nil
        }
        if let url = action.request.url, !Links.isWeb(url), !Links.isInternal(url) {
            Links.openExternally(url)
            return nil
        }
        // about:blank popups. Sized ones (Gmail pop-out compose) are real windows Gmail draws into, so show now.
        // Unsized ones usually get a location set next; decide once we see it.
        let sized = windowFeatures.width != nil || windowFeatures.height != nil
        return Popup.open(configuration: configuration, account: account, service: service, showNow: sized).webView
    }

    // MARK: Panels

    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters,
                 initiatedByFrame frame: WKFrameInfo) async -> [URL]? {
        await UI.openPanel(parameters, in: webView.window)
    }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo) async {
        _ = UI.alert(message, buttons: ["OK"])
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo) async -> Bool {
        UI.alert(message, buttons: ["OK", "Cancel"]) == .alertFirstButtonReturn
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        webView.reload()
    }

    /// window.print() from the page (WebKit's private UI delegate hook, same one Safari uses).
    @objc(_webView:printFrame:)
    func _webView(_ webView: WKWebView, printFrame: Any) { UI.print(webView) }
}

// MARK: - Popup windows (compose pop-out, sign-in, print view, attachment previews)

@MainActor
final class Popup: NSObject, WKNavigationDelegate, WKUIDelegate, NSWindowDelegate, NSToolbarDelegate {
    private static var live: Set<Popup> = []

    let webView: WKWebView
    let account: Account
    let service: Service
    private var window: NSWindow?
    private var titleObservation: NSKeyValueObservation?
    private var previewing = false     // showing a file (PDF, image), not a Google page
    private var downloading = false    // a download started from this popup is still running

    static func open(configuration: WKWebViewConfiguration, account: Account, service: Service, showNow: Bool) -> Popup {
        let p = Popup(configuration: configuration, account: account, service: service)
        live.insert(p)
        if showNow {
            p.show()
        } else {
            // Blank popup that never navigates but gets content written into it: show it. Nothing at all: drop it.
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak p] in p?.checkBlank() }
        }
        return p
    }

    private init(configuration: WKWebViewConfiguration, account: Account, service: Service) {
        webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 1000, height: 800), configuration: configuration)
        self.account = account
        self.service = service
        super.init()
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.isInspectable = !Updater.enabled
        WebExtensionsHost.shared.webViewCreated(webView)
        titleObservation = webView.observe(\.title, options: [.new]) { [weak self] wv, _ in
            MainActor.assumeIsolated {
                guard let self, let t = wv.title, !t.isEmpty else { return }
                self.window?.title = t
            }
        }
    }

    static func closeAll(account id: String) {
        for p in live where p.account.id == id { p.finish() }
    }

    private func checkBlank() {
        guard window == nil, !downloading, Popup.live.contains(self) else { return }
        if webView.url.map(Links.isWeb) == true || webView.isLoading { return }
        webView.evaluateJavaScript("document.body ? document.body.innerHTML.length : 0") { [weak self] r, _ in
            MainActor.assumeIsolated {
                guard let self, self.window == nil else { return }
                if (r as? Int ?? 0) > 0 { self.show() } else { self.finish() }
            }
        }
    }

    private func show() {
        guard window == nil else { return }
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 800),
                         styleMask: [.titled, .closable, .miniaturizable, .resizable],
                         backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        w.collectionBehavior.insert(.moveToActiveSpace)
        w.contentView = webView
        w.delegate = self
        w.title = webView.title?.isEmpty == false ? webView.title! : account.email
        w.center()
        w.makeKeyAndOrderFront(nil)
        window = w
        WebExtensionsHost.shared.windowCreated(w)
        WebExtensionsHost.shared.webViewActivated(webView, in: w)
        if previewing { addPreviewToolbar() }
    }

    private func finish() {
        WebExtensionsHost.shared.webViewClosed(webView)
        if let w = window { WebExtensionsHost.shared.windowClosed(w) }
        window?.delegate = nil
        window?.close()
        window = nil
        webView.stopLoading()
        Popup.live.remove(self)
    }

    // MARK: File preview toolbar

    private func addPreviewToolbar() {
        guard let w = window, w.toolbar == nil else { return }
        let tb = NSToolbar(identifier: "preview")
        tb.delegate = self
        tb.displayMode = .iconAndLabel
        w.toolbar = tb
        w.toolbarStyle = .unified
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.flexibleSpace, .init("openPreview"), .init("download")]
    }
    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }
    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        let item = NSToolbarItem(itemIdentifier: id)
        item.target = self
        item.isBordered = true
        switch id.rawValue {
        case "openPreview":
            item.label = "Open in Preview"
            item.image = NSImage(systemSymbolName: "eye", accessibilityDescription: nil)
            item.action = #selector(openInPreview)
        case "download":
            item.label = "Download"
            item.image = NSImage(systemSymbolName: "arrow.down.circle", accessibilityDescription: nil)
            item.action = #selector(downloadFile)
        default: return nil
        }
        return item
    }

    @objc private func downloadFile() { save(then: .reveal) }
    @objc private func openInPreview() { save(then: .open) }

    private func save(then: Downloads.After) {
        guard let url = webView.url else { return }
        webView.startDownload(using: URLRequest(url: url)) { download in
            MainActor.assumeIsolated {
                download.delegate = Downloads.shared
                Downloads.shared.after(download, then)
            }
        }
    }

    // MARK: Navigation

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard let url = action.request.url else { return .allow }
        if !Links.isWeb(url) && !Links.isInternal(url) {
            if Links.isAllowedToLeave(action) { Links.openExternally(url) }
            if window == nil { finish() }
            return .cancel
        }
        if action.shouldPerformDownload { return .download }
        guard Links.isWeb(url) else { return .allow }
        let target = Links.unwrapRedirect(url)

        if window == nil {
            // First real navigation of a blank popup: keep Google pages here, send the rest out.
            if let s = Links.service(for: target), s != service {
                AppModel.shared.route(target, account: account.id, service: s)
                finish(); return .cancel
            }
            if Links.service(for: target) != nil || Links.isAuth(target) || Links.isProviderContent(target) {
                return .allow   // shown once the response arrives (a download needs no window)
            }
            // Intermediate sign-in hops only (not all of office.com / live.com).
            if (Links.host(target, is: "google.com") || Links.isAuth(target) || Links.host(target, is: "microsoftonline.com"))
                && action.navigationType != .linkActivated {
                return .allow   // intermediate Google hop, wait for the final URL
            }
            Links.openExternally(target)
            finish(); return .cancel
        }

        if action.navigationType == .linkActivated, Links.service(for: target) == nil,
           !Links.isAuth(target), !Links.isProviderContent(target) {
            Links.openExternally(target)
            return .cancel
        }
        return .allow
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        guard response.isForMainFrame else { return Downloads.policy(for: response) }
        // A popup opened on an attachment is a request to look at it: preview PDFs, images and text inline,
        // even when Gmail labels them as downloads.
        if Downloads.isPreviewable(response) {
            previewing = true
            show()
            addPreviewToolbar()
            return .allow
        }
        let policy = Downloads.policy(for: response)
        if policy == .download { return .download }   // stays windowless; file goes to Downloads
        show()
        return policy
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        adopt(download)
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        adopt(download)
    }

    /// A windowless popup that only existed to deliver a download goes away once the download ends.
    private func adopt(_ download: WKDownload) {
        download.delegate = Downloads.shared
        downloading = true
        Downloads.shared.onEnd(download) { [weak self] in
            guard let self else { return }
            self.downloading = false
            guard self.window == nil else { return }
            self.finish()
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if window == nil { checkBlank() }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        if window == nil { checkBlank() }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        if window == nil { checkBlank() }
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        guard Links.isAllowedToLeave(action) else { return nil }
        if let url = action.request.url, Links.isWeb(url), Links.service(for: url) == nil,
           !Links.isAuth(url), !Links.isProviderContent(url) {
            Links.openExternally(url); return nil
        }
        let sized = windowFeatures.width != nil || windowFeatures.height != nil
        return Popup.open(configuration: configuration, account: account, service: service, showNow: sized).webView
    }

    func webViewDidClose(_ webView: WKWebView) { finish() }

    @objc(_webView:printFrame:)
    func _webView(_ webView: WKWebView, printFrame: Any) { UI.print(webView) }

    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters,
                 initiatedByFrame frame: WKFrameInfo) async -> [URL]? {
        await UI.openPanel(parameters, in: webView.window)
    }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo) async {
        _ = UI.alert(message, buttons: ["OK"])
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo) async -> Bool {
        UI.alert(message, buttons: ["OK", "Cancel"]) == .alertFirstButtonReturn
    }

    func windowWillClose(_ notification: Notification) {
        WebExtensionsHost.shared.webViewClosed(webView)
        if let w = window { WebExtensionsHost.shared.windowClosed(w) }
        window = nil
        webView.stopLoading()
        Popup.live.remove(self)
        AppModel.shared.sessionChanged(account: account.id)
    }
}

// MARK: - Downloads (attachments go to ~/Downloads)

@MainActor
final class Downloads: NSObject, WKDownloadDelegate {
    enum After { case nothing, reveal, open }

    static let shared = Downloads()
    private var destinations: [ObjectIdentifier: URL] = [:]
    private var afterActions: [ObjectIdentifier: After] = [:]
    private var endHandlers: [ObjectIdentifier: () -> Void] = [:]

    func onEnd(_ download: WKDownload, _ handler: @escaping () -> Void) {
        endHandlers[ObjectIdentifier(download)] = handler
    }

    static func isAttachment(_ response: URLResponse) -> Bool {
        guard let http = response as? HTTPURLResponse,
              let cd = http.value(forHTTPHeaderField: "Content-Disposition") else { return false }
        return cd.lowercased().hasPrefix("attachment")
    }

    static func isPreviewable(_ response: WKNavigationResponse) -> Bool {
        guard response.canShowMIMEType, let mime = response.response.mimeType?.lowercased() else { return false }
        return mime == "application/pdf" || mime.hasPrefix("image/") || mime == "text/plain"
    }

    static func policy(for response: WKNavigationResponse) -> WKNavigationResponsePolicy {
        if isAttachment(response.response) { return .download }
        return response.canShowMIMEType ? .allow : .download
    }

    func after(_ download: WKDownload, _ action: After) {
        afterActions[ObjectIdentifier(download)] = action
    }

    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse,
                  suggestedFilename: String) async -> URL? {
        let dir = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
        let name = suggestedFilename.isEmpty ? "download" : suggestedFilename
        var dest = dir.appendingPathComponent(name)
        let base = dest.deletingPathExtension().lastPathComponent
        let ext = dest.pathExtension
        var i = 1
        while FileManager.default.fileExists(atPath: dest.path) {
            dest = dir.appendingPathComponent(ext.isEmpty ? "\(base) \(i)" : "\(base) \(i).\(ext)")
            i += 1
        }
        destinations[ObjectIdentifier(download)] = dest
        return dest
    }

    func downloadDidFinish(_ download: WKDownload) {
        let key = ObjectIdentifier(download)
        endHandlers.removeValue(forKey: key)?()
        let action = afterActions.removeValue(forKey: key) ?? .nothing
        guard let dest = destinations.removeValue(forKey: key) else { return }
        // Bounces the Downloads stack in the Dock, same as Safari.
        DistributedNotificationCenter.default().post(name: .init("com.apple.DownloadFileFinished"), object: dest.path)
        switch action {
        case .open: NSWorkspace.shared.open(dest)
        case .reveal: NSWorkspace.shared.activateFileViewerSelecting([dest])
        case .nothing: break
        }
    }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        let key = ObjectIdentifier(download)
        destinations.removeValue(forKey: key)
        afterActions.removeValue(forKey: key)
        endHandlers.removeValue(forKey: key)?()
    }
}

// MARK: - Small AppKit helpers

@MainActor
enum UI {
    static func alert(_ message: String, buttons: [String]) -> NSApplication.ModalResponse {
        let a = NSAlert()
        a.messageText = message
        buttons.forEach { a.addButton(withTitle: $0) }
        return a.runModal()
    }

    static func openPanel(_ parameters: WKOpenPanelParameters, in window: NSWindow?) async -> [URL]? {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = parameters.allowsMultipleSelection
        panel.canChooseDirectories = parameters.allowsDirectories
        panel.canChooseFiles = true
        let result: NSApplication.ModalResponse
        if let window { result = await panel.beginSheetModal(for: window) } else { result = panel.runModal() }
        return result == .OK ? panel.urls : nil
    }

    /// Suspends until this app is the one in front. Used so background prompts never steal focus.
    static func whenActive() async {
        if NSApp.isActive { return }
        for await _ in NotificationCenter.default.notifications(named: NSApplication.didBecomeActiveNotification) {
            return
        }
    }

    static func print(_ wv: WKWebView) {
        guard let win = wv.window else { return }
        let op = wv.printOperation(with: .shared)
        op.view?.frame = wv.bounds
        op.runModal(for: win, delegate: nil, didRun: nil, contextInfo: nil)
    }
}
