import UIKit
import WebKit

/// Shared setup: Safari's user agent (so Google and Microsoft sign-in treat this as Safari and Gmail serves
/// its mobile web UI), the account's own data store, and two small page scripts.
@MainActor
enum WebConfig {
    /// "Version/17.5 Mobile/15E148 Safari/604.1", matching the iOS this runs on. WebKit puts the
    /// "Mozilla/5.0 (iPhone; CPU iPhone OS 17_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko)" part in front.
    static var safariApplicationName: String {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return "Version/\(v.majorVersion).\(v.minorVersion) Mobile/15E148 Safari/604.1"
    }

    static func make(store: WKWebsiteDataStore) -> WKWebViewConfiguration {
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = store
        cfg.applicationNameForUserAgent = safariApplicationName
        cfg.allowsInlineMediaPlayback = true
        cfg.preferences.javaScriptCanOpenWindowsAutomatically = true
        let ucc = cfg.userContentController
        ucc.addUserScript(WKUserScript(source: quietNotifications, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        ucc.addUserScript(WKUserScript(source: skipAppInterstitial, injectionTime: .atDocumentEnd, forMainFrameOnly: true))
        return cfg
    }

    /// The app sends its own alerts, so the web apps are told notifications are off (no nag banner).
    static let quietNotifications = """
    try { if (window.Notification) {
      Object.defineProperty(window.Notification, 'permission', { get: () => 'denied' });
      window.Notification.requestPermission = () => Promise.resolve('denied');
    } } catch (e) {}
    """

    /// Gmail, Calendar and Outlook sometimes show a "get the app" page to iPhone browsers before the web app.
    /// When the page talks about the app and has a "use the web version" style button, tap it, a few times at most.
    /// Best effort: if Google renames the button this does nothing and the page just shows; tap through by hand.
    static let skipAppInterstitial = """
    (function () {
      var host = location.hostname;
      if (!/(^|\\.)(google\\.com|office\\.com|office365\\.com|live\\.com)$/.test(host)) return;
      var about = /(gmail|calendar|google|outlook) app|get the app|open (in )?the app|use the app|download the app/i;
      var go = /^(use (the )?(mobile )?web( version| site)?|use (the )?web version|continue (to|in|on) (the )?(mobile )?(browser|web|site)|stay (on|in) (the )?(browser|web)|not now|no thanks|go to (the )?(mobile )?(site|web( version)?))\\b/i;
      var tries = 0;
      function attempt() {
        if (++tries > 12) return;
        var text = document.body ? (document.body.innerText || '').slice(0, 5000) : '';
        if (about.test(text)) {
          var els = document.querySelectorAll('a, button, [role=button], [role=link], input[type=submit], input[type=button]');
          for (var i = 0; i < els.length; i++) {
            var t = ((els[i].innerText || els[i].value || els[i].getAttribute('aria-label') || '') + '').trim();
            if (t.length > 0 && t.length < 60 && go.test(t)) { els[i].click(); return; }
          }
        }
        setTimeout(attempt, 500);
      }
      attempt();
    })();
    """
}

/// One Mail or Calendar web view for one account. Kept alive for the whole app session.
@MainActor
final class WebPane: NSObject, WKNavigationDelegate, WKUIDelegate {
    let service: Service
    var account: Account
    let webView: WKWebView
    private let refresh = UIRefreshControl()
    /// A Gmail conversation to open once the mobile web app has loaded.
    private var pendingHash: String?
    private var sentToSignIn = false

    init(service: Service, account: Account, store: WKWebsiteDataStore) {
        self.service = service
        self.account = account
        webView = WKWebView(frame: .zero, configuration: WebConfig.make(store: store))
        super.init()
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = true
        webView.allowsLinkPreview = true
        #if DEBUG
        webView.isInspectable = true
        #endif
        refresh.addTarget(self, action: #selector(pulled), for: .valueChanged)
        webView.scrollView.refreshControl = refresh
        webView.load(URLRequest(url: account.url(for: service)))
    }

    func reloadHome() { webView.load(URLRequest(url: account.url(for: service))) }

    /// Brings the pane to its start page only if it has wandered off it (iCloud updates its inbox live).
    func showHome() {
        let here = webView.url.flatMap { Links.service(for: $0, provider: account.provider) }
        if here != service { reloadHome() }
    }

    func close() {
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        webView.removeFromSuperview()
    }

    @objc private func pulled() {
        if webView.url == nil { reloadHome() } else { webView.reload() }
        // Some pages never finish (long polling); don't leave the spinner up.
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in self?.refresh.endRefreshing() }
    }

    // MARK: Opening a conversation from a push

    /// Gmail's mobile web app routes by hash: #cv/<list>/<threadId> shows a conversation. The list is the Primary tab
    /// (^smartlabel_personal) so Back lands on Primary. If Gmail ignores the hash, the person is left on the inbox.
    static func threadHash(_ threadId: String) -> String? {
        let safe = threadId.filter(\.isHexDigit)
        guard !safe.isEmpty, safe.count <= 32 else { return nil }
        return "#cv/priority/%5Esmartlabel_personal/\(safe)"
    }

    private var isOnGmailMobile: Bool {
        guard let u = webView.url else { return false }
        return u.host == "mail.google.com" && u.path.hasPrefix("/mail/mu/")
    }

    func openThread(_ threadId: String) {
        guard account.provider == .google, service == .mail, let hash = Self.threadHash(threadId) else { reloadHome(); return }
        if isOnGmailMobile, !webView.isLoading {
            // Already running: change the route in place, no reload.
            webView.evaluateJavaScript("location.hash = '\(hash)'")
        } else {
            pendingHash = hash
            webView.load(URLRequest(url: URL(string: "https://mail.google.com/mail/mu/mp/\(hash)")!))
        }
    }

    // MARK: Opening an Outlook message from a push

    /// Outlook on the web opens a message at /mail/inbox/id/<id>. The id is Graph's (URL-safe base64);
    /// an older-style id with / and + is turned URL-safe the way Outlook's own links do it.
    static func outlookMessageURL(_ messageId: String, provider: Provider) -> URL? {
        let base64url = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"
        let allowed = CharacterSet(charactersIn: base64url + "=+/")
        guard !messageId.isEmpty, messageId.count <= 512,
              messageId.unicodeScalars.allSatisfy(allowed.contains) else { return nil }
        let safe = messageId.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: "+", with: "_")
        // Only the = padding is left to escape (as %3D, like Outlook's own links).
        guard let id = safe.addingPercentEncoding(withAllowedCharacters: CharacterSet(charactersIn: base64url)) else { return nil }
        switch provider {
        case .microsoftWork: return URL(string: "https://outlook.office.com/mail/inbox/id/\(id)")
        case .microsoftPersonal: return URL(string: "https://outlook.live.com/mail/0/inbox/id/\(id)")
        default: return nil
        }
    }

    func openOutlookMessage(_ messageId: String) {
        guard service == .mail, let url = Self.outlookMessageURL(messageId, provider: account.provider) else { reloadHome(); return }
        webView.load(URLRequest(url: url))
    }

    // MARK: Navigation

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        refresh.endRefreshing()
        let onService = webView.url.flatMap { Links.service(for: $0, provider: account.provider) } == service
        if onService { sentToSignIn = false }

        if let hash = pendingHash, isOnGmailMobile {
            pendingHash = nil
            // The redirect into /mail/mu/mp/<n>/ may have dropped the hash. Put it back.
            if webView.url?.fragment.map({ "#" + $0 }) != hash {
                webView.evaluateJavaScript("location.hash = '\(hash)'")
            }
        }

        // Signed out: Google and Microsoft bounce to product pages. Skip those and go straight to sign-in (once).
        let host = webView.url?.host?.lowercased() ?? ""
        let marketing: Set<String> = ["www.google.com", "google.com", "workspace.google.com",
                                      "www.microsoft.com", "microsoft.com", "www.office.com", "outlook.com", "www.outlook.com"]
        if !onService, !sentToSignIn, marketing.contains(host) {
            sentToSignIn = true
            webView.load(URLRequest(url: account.signInURL(for: service)))
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        refresh.endRefreshing()
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        refresh.endRefreshing()
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard let url = action.request.url else { return .allow }
        if !Links.isWeb(url) && !Links.isInternal(url) {
            // zoomus:, tel:, mailto:... only from a tap or from the mail/calendar app itself, never an ad iframe.
            // Anything else (googlegmail:, itms-apps: from an app banner) is dropped.
            if Links.isAllowedToLeave(action) { Links.openExternally(url) }
            return .cancel
        }
        if action.shouldPerformDownload { return .download }
        guard action.navigationType == .linkActivated, action.targetFrame?.isMainFrame != false else { return .allow }

        let target = Links.unwrapGoogleRedirect(url)
        let provider = account.provider
        if Links.isAuth(target, provider: provider) { return .allow }
        if let s = Links.service(for: target, provider: provider) {
            if s == service { return .allow }
            AppModel.shared.route(target, account: account.id, service: s)
            return .cancel
        }
        if Links.isProviderContent(target, provider: provider) {
            // An attachment or preview: open it over the mail, never in place of it.
            Popup.open(request: URLRequest(url: target), from: webView, account: account, service: service)
            return .cancel
        }
        Links.openExternally(url)
        return .cancel
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        // A file in the main frame (PDF, image, download) goes to Quick Look instead of replacing the mail app.
        if response.isForMainFrame, Attachments.isFile(response) { return .download }
        return Attachments.policy(for: response)
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        download.delegate = Attachments.shared
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        download.delegate = Attachments.shared
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        // iOS reclaimed the page's memory in the background. Load it again.
        if webView.url == nil { reloadHome() } else { webView.reload() }
    }

    // MARK: New windows (target=_blank, window.open)

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        // Only from a real tap or from Gmail/Outlook itself; an ad iframe can't spawn sheets or apps.
        guard Links.isAllowedToLeave(action) else { return nil }
        if let url = action.request.url, Links.isWeb(url) {
            let target = Links.unwrapGoogleRedirect(url)
            let provider = account.provider
            if let s = Links.service(for: target, provider: provider), s != service {
                AppModel.shared.route(target, account: account.id, service: s)
                return nil
            }
            if Links.service(for: target, provider: provider) == service || Links.isAuth(target, provider: provider)
                || Links.isProviderContent(target, provider: provider) {
                return Popup.make(configuration: configuration, account: account, service: service, showNow: false).webView
            }
            Links.openExternally(url)
            return nil
        }
        if let url = action.request.url, !Links.isWeb(url), !Links.isInternal(url) {
            Links.openExternally(url)
            return nil
        }
        // about:blank popups usually get a location next; the popup decides once it sees it.
        return Popup.make(configuration: configuration, account: account, service: service, showNow: false).webView
    }

    // MARK: JavaScript dialogs (Gmail asks "Discard draft?" with confirm())

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo) async {
        _ = await Presenter.alert(message, buttons: ["OK"])
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo) async -> Bool {
        await Presenter.alert(message, buttons: ["OK", "Cancel"]) == 0
    }

    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String,
                 defaultText: String?, initiatedByFrame frame: WKFrameInfo) async -> String? {
        await Presenter.prompt(prompt, defaultText: defaultText)
    }
}

// MARK: - Popups (sign-in windows, attachment previews, print views)

/// A page a web app opened in a new window. Shown as a sheet once it turns out to be a page;
/// files go to Quick Look; external links go out; a popup that never loads anything is dropped.
@MainActor
final class Popup: NSObject, WKNavigationDelegate, WKUIDelegate, UIAdaptivePresentationControllerDelegate {
    private static var live: Set<Popup> = []

    let webView: WKWebView
    let account: Account
    let service: Service
    private var controller: UINavigationController?
    private var downloading = false
    private var titleObservation: NSKeyValueObservation?

    @discardableResult
    static func make(configuration: WKWebViewConfiguration, account: Account, service: Service, showNow: Bool) -> Popup {
        let p = Popup(configuration: configuration, account: account, service: service)
        live.insert(p)
        if showNow {
            p.show()
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak p] in p?.checkBlank() }
        }
        return p
    }

    /// Opens a provider URL (attachment, preview) in a popup that shares the pane's sign-in.
    static func open(request: URLRequest, from source: WKWebView, account: Account, service: Service) {
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = source.configuration.websiteDataStore
        cfg.applicationNameForUserAgent = WebConfig.safariApplicationName
        let p = make(configuration: cfg, account: account, service: service, showNow: false)
        p.webView.load(request)
    }

    static func closeAll(storeID: UUID) {
        for p in live where p.account.storeID == storeID { p.finish() }
    }

    private init(configuration: WKWebViewConfiguration, account: Account, service: Service) {
        webView = WKWebView(frame: .zero, configuration: configuration)
        self.account = account
        self.service = service
        super.init()
        webView.navigationDelegate = self
        webView.uiDelegate = self
        titleObservation = webView.observe(\.title, options: [.new]) { [weak self] wv, _ in
            MainActor.assumeIsolated {
                guard let self, let t = wv.title, !t.isEmpty else { return }
                self.controller?.topViewController?.title = t
            }
        }
    }

    private func checkBlank() {
        guard controller == nil, !downloading, Popup.live.contains(self) else { return }
        if webView.url.map(Links.isWeb) == true || webView.isLoading { return }
        webView.evaluateJavaScript("document.body ? document.body.innerHTML.length : 0") { [weak self] r, _ in
            MainActor.assumeIsolated {
                guard let self, self.controller == nil else { return }
                if (r as? Int ?? 0) > 0 { self.show() } else { self.finish() }
            }
        }
    }

    private func show() {
        guard controller == nil else { return }
        let vc = UIViewController()
        vc.view = webView
        vc.title = webView.title?.isEmpty == false ? webView.title : account.label
        vc.navigationItem.leftBarButtonItem = UIBarButtonItem(systemItem: .done, primaryAction: UIAction { [weak self] _ in
            self?.finish()
        })
        vc.navigationItem.rightBarButtonItem = UIBarButtonItem(systemItem: .action, primaryAction: UIAction { [weak self] _ in
            self?.share()
        })
        let nav = UINavigationController(rootViewController: vc)
        nav.presentationController?.delegate = self
        controller = nav
        Presenter.present(nav)
    }

    /// Saves what's showing and hands it to Quick Look (which has the share sheet).
    private func share() {
        guard let url = webView.url, Links.isWeb(url) else { return }
        webView.startDownload(using: URLRequest(url: url)) { download in
            MainActor.assumeIsolated { download.delegate = Attachments.shared }
        }
    }

    private func finish() {
        if let c = controller, c.presentingViewController != nil { c.dismiss(animated: true) }
        controller = nil
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        Popup.live.remove(self)
    }

    func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        controller = nil
        finish()
    }

    // MARK: Navigation

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard let url = action.request.url else { return .allow }
        if !Links.isWeb(url) && !Links.isInternal(url) {
            if Links.isAllowedToLeave(action) { Links.openExternally(url) }
            if controller == nil { finish() }
            return .cancel
        }
        if action.shouldPerformDownload { return .download }
        guard Links.isWeb(url), action.targetFrame?.isMainFrame != false else { return .allow }
        let target = Links.unwrapGoogleRedirect(url)
        let provider = account.provider

        if controller == nil {
            // First real navigation of a hidden popup: keep provider pages here, send the rest out.
            if let s = Links.service(for: target, provider: provider), s != service {
                AppModel.shared.route(target, account: account.id, service: s)
                finish(); return .cancel
            }
            if Links.service(for: target, provider: provider) != nil || Links.isAuth(target, provider: provider)
                || Links.isProviderContent(target, provider: provider) {
                return .allow   // shown once the response shows it's a page (files go to Quick Look)
            }
            // Intermediate sign-in hops only.
            if Links.isSignInHop(target, provider: provider), action.navigationType != .linkActivated {
                return .allow
            }
            Links.openExternally(url)
            finish(); return .cancel
        }

        if action.navigationType == .linkActivated, Links.service(for: target, provider: provider) == nil,
           !Links.isAuth(target, provider: provider), !Links.isProviderContent(target, provider: provider) {
            Links.openExternally(url)
            return .cancel
        }
        return .allow
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        guard response.isForMainFrame else { return Attachments.policy(for: response) }
        if Attachments.isFile(response) { return .download }   // stays hidden; the file opens in Quick Look
        show()
        return .allow
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        adopt(download)
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        adopt(download)
    }

    /// A hidden popup that only existed to deliver a file goes away once the file is in.
    private func adopt(_ download: WKDownload) {
        download.delegate = Attachments.shared
        downloading = true
        Attachments.shared.onEnd(download) { [weak self] in
            guard let self else { return }
            self.downloading = false
            if self.controller == nil { self.finish() }
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if controller == nil { checkBlank() }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        if controller == nil { checkBlank() }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        if controller == nil { checkBlank() }
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        guard Links.isAllowedToLeave(action) else { return nil }
        if let url = action.request.url, Links.isWeb(url) {
            let target = Links.unwrapGoogleRedirect(url)
            let provider = account.provider
            if Links.service(for: target, provider: provider) == nil, !Links.isAuth(target, provider: provider),
               !Links.isProviderContent(target, provider: provider) {
                Links.openExternally(url); return nil
            }
        }
        return Popup.make(configuration: configuration, account: account, service: service, showNow: false).webView
    }

    func webViewDidClose(_ webView: WKWebView) { finish() }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo) async {
        _ = await Presenter.alert(message, buttons: ["OK"])
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo) async -> Bool {
        await Presenter.alert(message, buttons: ["OK", "Cancel"]) == 0
    }
}
