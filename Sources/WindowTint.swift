import AppKit

/// Tells Mailroom and Dayroom apart at a glance. The main window's top bar (title bar and toolbar) wears
/// a soft wash of the app's own Dock-icon color, and the app name in the title takes that color too.
/// With two or more accounts the wash takes the showing account's color instead (Wash.accent), so the
/// personal and work accounts look different; the app name keeps the app's color.
/// Only the main window gets it: Settings and sheets keep the plain system look.
///
/// The wash: the window gets .fullSizeContentView, so its content view runs up under the title bar, and a
/// flat color layer fills just that strip (content top down to the safe-area top) on top of the window's
/// normal background material. The pages are pinned to the safe area, so nothing below moves.
///
/// The title: the system still draws it; only the app-name part of its label gets the app color
/// (see TitleColor).
///
/// Both follow light/dark mode and dim when the window isn't the active one, like the system title bar.
@MainActor
enum WindowTint {
    /// Returns the wash, so the caller can recolor it per account (Wash.accent).
    @discardableResult
    static func install(on window: NSWindow, palette: IconArt.Palette, appName: String) -> Wash? {
        guard let host = window.contentView else { return nil }
        window.styleMask.insert(.fullSizeContentView)

        let wash = Wash(palette: palette)
        wash.translatesAutoresizingMaskIntoConstraints = false
        host.addSubview(wash, positioned: .below, relativeTo: nil)
        NSLayoutConstraint.activate([
            wash.leadingAnchor.constraint(equalTo: host.leadingAnchor),
            wash.trailingAnchor.constraint(equalTo: host.trailingAnchor),
            wash.topAnchor.constraint(equalTo: host.topAnchor),
            wash.bottomAnchor.constraint(equalTo: host.safeAreaLayoutGuide.topAnchor),
        ])

        let title = TitleColor(window: window, palette: palette, appName: appName)
        wash.title = title
        title.refresh()

        // Redraw when the window or the app gains or loses active status, and recolor the title after full screen
        // moves the title bar into its own window and back. Light/dark reaches the wash through
        // updateLayer, and the title through the wash's appearance callback.
        let names: [Notification.Name] = [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification,
                                          NSWindow.didBecomeMainNotification, NSWindow.didResignMainNotification,
                                          NSWindow.didEnterFullScreenNotification, NSWindow.didExitFullScreenNotification]
        let appNames: [Notification.Name] = [NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification]
        for (n, object) in names.map({ ($0, window as AnyObject) }) + appNames.map({ ($0, NSApp as AnyObject) }) {
            NotificationCenter.default.addObserver(forName: n, object: object, queue: .main) { [weak wash] _ in
                MainActor.assumeIsolated { wash?.needsDisplay = true; wash?.title?.refresh() }
            }
        }
        return wash
    }

    /// The title bar looks active while its window is key, or main in the active app (an open sheet takes
    /// key but leaves its window main).
    static func isActive(_ window: NSWindow?) -> Bool {
        guard let window else { return false }
        return window.isKeyWindow || (window.isMainWindow && NSApp.isActive)
    }

    static func isDark(_ appearance: NSAppearance) -> Bool { appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua }

    /// App-name color: a touch deeper than the icon's dark shade on light bars (WCAG AA on the washed bar),
    /// the icon's main color lifted toward white on dark bars.
    static func nameColor(_ p: IconArt.Palette, dark: Bool) -> NSColor {
        dark ? p.main.blended(withFraction: 0.4, of: .white)! : p.deep.blended(withFraction: 0.1, of: .black)!
    }

    /// The color wash behind the title bar.
    @MainActor
    final class Wash: NSView {
        let palette: IconArt.Palette
        /// The showing account's color; nil keeps the app's own.
        var accent: IconArt.Palette? {
            didSet { if accent?.main != oldValue?.main { needsDisplay = true } }
        }
        fileprivate var title: TitleColor?   // owned here, so it lives exactly as long as the window's content
        private let hairline = CALayer()

        init(palette: IconArt.Palette) {
            self.palette = palette
            super.init(frame: .zero)
            wantsLayer = true
            layer?.addSublayer(hairline)
        }
        required init?(coder: NSCoder) { fatalError() }

        override var wantsUpdateLayer: Bool { true }
        override var isFlipped: Bool { false }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }   // decoration only: clicks belong to the title bar

        override func layout() {
            super.layout()
            // The bar's bottom edge, which the system draws only when content doesn't run under the bar.
            let px = 1 / (window?.backingScaleFactor ?? 2)
            hairline.frame = CGRect(x: 0, y: 0, width: bounds.width, height: px)
        }

        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated { self?.title?.refresh() } }
        }

        override func updateLayer() {
            let dark = WindowTint.isDark(effectiveAppearance)
            // 12% light / 15% dark (a dark bar needs more to show), halved when inactive.
            // An account color goes a little stronger, so two accounts are clearly told apart.
            let base: CGFloat = accent == nil ? (dark ? 0.15 : 0.12) : (dark ? 0.20 : 0.16)
            let alpha = base * (WindowTint.isActive(window) ? 1 : 0.5)
            let color = (accent ?? palette).main
            effectiveAppearance.performAsCurrentDrawingAppearance {
                layer?.backgroundColor = color.withAlphaComponent(alpha).cgColor
                hairline.backgroundColor = NSColor.separatorColor.cgColor
            }
        }
    }

    /// Colors the app name inside the system's own title. NSWindow has no API for part of its title, and
    /// replacing the title with our own view reflows the whole toolbar (the system title is what holds
    /// the items to the right), so this finds the title bar's label showing window.title and gives that
    /// label an attributed string. Everything else stays the system's: font, position, truncation,
    /// full screen. If a future macOS draws the title some other way, no label matches and the title
    /// simply stays uncolored; the wash still works.
    @MainActor
    fileprivate final class TitleColor: NSObject {
        private weak var window: NSWindow?
        private let palette: IconArt.Palette
        private let appName: String

        init(window: NSWindow, palette: IconArt.Palette, appName: String) {
            self.window = window
            self.palette = palette
            self.appName = appName
            super.init()
            // Never removed: this object lives in the window's own view tree, so it can't outlive the window.
            window.addObserver(self, forKeyPath: "title", options: [], context: nil)
        }

        nonisolated override func observeValue(forKeyPath keyPath: String?, of object: Any?,
                                               change: [NSKeyValueChangeKey: Any]?, context: UnsafeMutableRawPointer?) {
            // The system relabels its title in the same pass; color it right after.
            Task { @MainActor in self.refresh() }
        }

        func refresh() {
            guard let window, let field = Self.titleField(in: window) else { return }
            let title = window.title
            let t = NSMutableAttributedString(attributedString: field.attributedStringValue)
            guard t.string == title, title.hasPrefix(appName) else { return }
            let dark = WindowTint.isDark(field.effectiveAppearance)
            let color = WindowTint.nameColor(palette, dark: dark)
                .withAlphaComponent(WindowTint.isActive(window) ? 1 : 0.55)
            // "Mailroom" or "Mailroom · Calendar": only the app name takes the color.
            t.addAttribute(.foregroundColor, value: color, range: NSRange(location: 0, length: (appName as NSString).length))
            field.attributedStringValue = t
        }

        /// The title bar's label whose text is the window title (the subtitle is a separate label).
        private static func titleField(in window: NSWindow) -> NSTextField? {
            guard let bar = window.standardWindowButton(.closeButton)?.superview else { return nil }
            var queue: [NSView] = [bar]
            while !queue.isEmpty {
                let v = queue.removeFirst()
                if let f = v as? NSTextField, !f.isEditable, f.stringValue == window.title { return f }
                queue += v.subviews
            }
            return nil
        }
    }
}
