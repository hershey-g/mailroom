import AppKit

/// "Calendar as its own app": Mailroom carries a copy of Dayroom inside its bundle and installs it next to itself on request.
/// One switch in Settings turns it on or off; updates to Mailroom keep the installed copy in step.
@MainActor
enum CalendarApp {
    static var embedded: URL? {
        let url = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/\(AppRole.calendarAppName).app")
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// Installed next to Mailroom (normally /Applications), falling back to ~/Applications.
    static var installed: URL? {
        let candidates = [
            Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("\(AppRole.calendarAppName).app"),
            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications/\(AppRole.calendarAppName).app"),
        ]
        return candidates.first { isOurs($0) }
    }

    static var isAvailable: Bool { embedded != nil || installed != nil }

    private static func isOurs(_ url: URL) -> Bool {
        guard let b = Bundle(url: url) else { return false }
        return b.bundleIdentifier != nil && b.bundleIdentifier == AppRole.calendarBundleID
    }

    private static func version(_ url: URL) -> String? {
        Bundle(url: url)?.object(forInfoDictionaryKey: "CFBundleVersion") as? String
    }

    private static func running() -> [NSRunningApplication] {
        guard let id = AppRole.calendarBundleID else { return [] }
        return NSRunningApplication.runningApplications(withBundleIdentifier: id)
    }

    /// Copies the embedded app into place (replacing an older copy). Returns where it went.
    @discardableResult
    static func install() throws -> URL {
        guard let src = embedded else {
            if let i = installed { return i }
            throw NSError(domain: "Mailroom", code: 1, userInfo: [NSLocalizedDescriptionKey: "\(AppRole.calendarAppName) isn't included in this build."])
        }
        let fm = FileManager.default
        let targets = [
            Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("\(AppRole.calendarAppName).app"),
            fm.homeDirectoryForCurrentUser.appendingPathComponent("Applications/\(AppRole.calendarAppName).app"),
        ]
        var lastError: Error?
        for dest in targets {
            do {
                try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                if fm.fileExists(atPath: dest.path) {
                    guard isOurs(dest) else { continue }          // never overwrite someone else's app
                    if version(dest) == version(src) { return dest }
                    try fm.removeItem(at: dest)
                }
                try fm.copyItem(at: src, to: dest)
                NSWorkspace.shared.noteFileSystemChanged(dest.path)
                return dest
            } catch {
                lastError = error
            }
        }
        throw lastError ?? NSError(domain: "Mailroom", code: 2, userInfo: [NSLocalizedDescriptionKey: "Couldn't install \(AppRole.calendarAppName)."])
    }

    static func enable() {
        Task { @MainActor in
            await Task.yield()
            do {
                try install()
                AccountStore.shared.setSeparateCalendar(true)
                try? await Task.sleep(for: .milliseconds(500))
                Sibling.launch(.calendar, account: AppModel.shared.accountID)
            } catch {
                NSAlert(error: error).runModal()
            }
        }
    }

    static func disable() {
        // Dayroom sees this, clears its own reminders and quits.
        AccountStore.shared.setSeparateCalendar(false)
        guard let url = installed, embedded != nil else { return }
        Task { @MainActor in
            for _ in 0..<20 where !running().isEmpty {
                try? await Task.sleep(for: .milliseconds(300))
            }
            running().forEach { $0.terminate() }
            try? await Task.sleep(for: .milliseconds(500))
            // Only ever our own bundle id (checked by `installed`).
            NSWorkspace.shared.recycle([url]) { _, _ in }
        }
    }

    /// After Mailroom updates, bring the installed calendar app to the same version.
    static func keepInSync() {
        // The installer quits Dayroom during an update and leaves this flag so it comes back.
        let shared = AccountStore.shared.defaults
        let reopen = shared.bool(forKey: "reopenDayroom")
        if reopen { shared.removeObject(forKey: "reopenDayroom") }
        guard AccountStore.shared.separateCalendar, let src = embedded, let dest = installed else { return }
        guard version(src) != version(dest) else {
            if reopen, running().isEmpty { NSWorkspace.shared.openApplication(at: dest, configuration: NSWorkspace.OpenConfiguration()) }
            return
        }
        let wasRunning = !running().isEmpty || reopen
        running().forEach { $0.terminate() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            if (try? install()) != nil, wasRunning {
                NSWorkspace.shared.openApplication(at: dest, configuration: NSWorkspace.OpenConfiguration())
            }
        }
    }
}
