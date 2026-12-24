import AppKit

/// Checks GitHub Releases for a newer version and installs it with the signed installer package.
@MainActor
final class Updater {
    static let shared = Updater()
    static let repo = "hershey-g/mailroom"
    static var currentVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }

    /// Off for personal builds, which aren't the public apps.
    static var enabled: Bool { Bundle.main.object(forInfoDictionaryKey: "HGUpdates") as? Bool ?? false }

    private var timer: Timer?
    private var autoUpdate: Bool { UserDefaults.standard.object(forKey: "autoUpdate") as? Bool ?? true }
    /// Shared between both apps so only one of them asks about a given version.
    private var shared: UserDefaults { AccountStore.shared.defaults }

    func start() {
        guard Self.enabled else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in self?.autoCheck() }
        timer = Timer.scheduledTimer(withTimeInterval: 6 * 3600, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.autoCheck() }
        }
    }

    private func autoCheck() {
        guard autoUpdate else { return }
        Task { await check(silent: true) }
    }

    static func isNewer(_ a: String, than b: String) -> Bool {
        let x = a.split(separator: ".").map { Int($0) ?? 0 }, y = b.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(x.count, y.count) {
            let l = i < x.count ? x[i] : 0, r = i < y.count ? y[i] : 0
            if l != r { return l > r }
        }
        return false
    }

    func check(silent: Bool) async {
        var req = URLRequest(url: URL(string: "https://api.github.com/repos/\(Self.repo)/releases/latest")!)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.timeoutInterval = 20
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tag = json["tag_name"] as? String else {
            if !silent { info("Couldn't check for updates", "Check your connection and try again.") }
            return
        }
        let latest = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
        guard Self.isNewer(latest, than: Self.currentVersion) else {
            if !silent { info("You're up to date", "Version \(Self.currentVersion) is the latest.") }
            return
        }
        let assets = json["assets"] as? [[String: Any]] ?? []
        guard let pkg = assets.first(where: { ($0["name"] as? String)?.hasSuffix(".pkg") == true }),
              let urlString = pkg["browser_download_url"] as? String, let url = URL(string: urlString) else { return }

        if silent {
            // Ask once per version, and not twice within an hour across the two apps.
            if shared.string(forKey: "updateSkipped") == latest { return }
            let last = shared.double(forKey: "updatePromptedAt")
            if Date().timeIntervalSince1970 - last < 3600 { return }
        }
        shared.set(Date().timeIntervalSince1970, forKey: "updatePromptedAt")

        let alert = NSAlert()
        alert.messageText = "Version \(latest) is available"
        alert.informativeText = "You have \(Self.currentVersion). The installer updates Mailroom (and Dayroom, if you use it) and reopens it."
        alert.addButton(withTitle: "Install Update")
        alert.addButton(withTitle: "Later")
        if silent {
            alert.addButton(withTitle: "Skip This Version")
            await UI.whenActive()      // background check: wait until you're using the app, never pop up over other work
        }
        switch alert.runModal() {
        case .alertFirstButtonReturn: await install(url, version: latest)
        case .alertThirdButtonReturn: shared.set(latest, forKey: "updateSkipped")
        default: break
        }
    }

    private func install(_ url: URL, version: String) async {
        do {
            let (tmp, _) = try await URLSession.shared.download(from: url)
            let dest = FileManager.default.temporaryDirectory.appendingPathComponent("Mailroom-\(version).pkg")
            try? FileManager.default.removeItem(at: dest)
            try FileManager.default.moveItem(at: tmp, to: dest)
            guard Self.isTrustedInstaller(dest) else {
                try? FileManager.default.removeItem(at: dest)
                info("Update not installed", "The download wasn't signed by Hersheyg, so it was discarded.")
                return
            }
            NSWorkspace.shared.open(dest)   // macOS Installer takes it from here
        } catch {
            info("Update download failed", error.localizedDescription)
        }
    }

    /// Only open installers signed with Hersheyg's Developer ID (team 3L9KVW55SQ) and notarized by Apple.
    static let teamID = "3L9KVW55SQ"
    static func isTrustedInstaller(_ pkg: URL) -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/pkgutil")
        p.arguments = ["--check-signature", pkg.path]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        do { try p.run() } catch { return false }
        p.waitUntilExit()
        let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        return p.terminationStatus == 0
            && out.contains("Developer ID Installer:")
            && out.contains("(\(teamID))")
            && out.contains("Notarization: trusted by the Apple notary service")
    }

    private func info(_ title: String, _ text: String) {
        let a = NSAlert()
        a.messageText = title
        a.informativeText = text
        a.runModal()
    }
}
