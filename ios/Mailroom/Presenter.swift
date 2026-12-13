import UIKit
import SafariServices

/// Presents UIKit screens (Safari, Quick Look, popups, alerts) over whatever is showing.
@MainActor
enum Presenter {
    static var keyWindow: UIWindow? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let active = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        return active?.windows.first { $0.isKeyWindow } ?? active?.windows.first
    }

    static var top: UIViewController? {
        var vc = keyWindow?.rootViewController
        while let next = vc?.presentedViewController, !next.isBeingDismissed { vc = next }
        return vc
    }

    static func present(_ vc: UIViewController) {
        top?.present(vc, animated: true)
    }

    /// Web links that leave the provider open in an in-app Safari sheet (own cookies, Reader, share).
    static func safari(_ url: URL) {
        guard Links.isWeb(url) else { return }
        let cfg = SFSafariViewController.Configuration()
        cfg.entersReaderIfAvailable = false
        cfg.barCollapsingEnabled = true
        let vc = SFSafariViewController(url: url, configuration: cfg)
        vc.dismissButtonStyle = .done
        present(vc)
    }

    /// Returns the index of the button tapped. The last button of two or more is the cancel button.
    static func alert(_ message: String, buttons: [String]) async -> Int {
        guard let host = top else { return buttons.count - 1 }
        return await withCheckedContinuation { (cont: CheckedContinuation<Int, Never>) in
            let a = UIAlertController(title: nil, message: message, preferredStyle: .alert)
            for (i, title) in buttons.enumerated() {
                let style: UIAlertAction.Style = (buttons.count > 1 && i == buttons.count - 1) ? .cancel : .default
                a.addAction(UIAlertAction(title: title, style: style) { _ in cont.resume(returning: i) })
            }
            host.present(a, animated: true)
        }
    }

    static func prompt(_ message: String, defaultText: String?) async -> String? {
        guard let host = top else { return nil }
        return await withCheckedContinuation { (cont: CheckedContinuation<String?, Never>) in
            let a = UIAlertController(title: nil, message: message, preferredStyle: .alert)
            a.addTextField { $0.text = defaultText }
            a.addAction(UIAlertAction(title: "OK", style: .default) { [weak a] _ in
                cont.resume(returning: a?.textFields?.first?.text ?? "")
            })
            a.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in cont.resume(returning: nil) })
            host.present(a, animated: true)
        }
    }
}
