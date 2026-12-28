import SwiftUI
import ServiceManagement
import UserNotifications

let projectPage = URL(string: "https://hersheyg.com/tools/mailroom?ref=mailroom-app")!
/// "Built by Hersheyg" always opens the home page, so people can see who built it.
let authorPage = URL(string: "https://hersheyg.com/?ref=mailroom-app")!
let sourcePage = URL(string: "https://github.com/hershey-g/mailroom")!

// MARK: - Settings window

struct SettingsView: View {
    @ObservedObject private var store = AccountStore.shared

    var body: some View {
        TabView {
            AccountsSettings()
                .tabItem { Label("Accounts", systemImage: "person.2") }
            if AppRole.current == .calendar || !store.separateCalendar {
                RemindersSettings()
                    .tabItem { Label("Reminders", systemImage: "bell") }
            }
            if WebExtensionsHost.shared.isSupported {
                ExtensionsSettingsView()
                    .tabItem { Label("Extensions", systemImage: "puzzlepiece.extension") }
            }
            GeneralSettings()
                .tabItem { Label("General", systemImage: "gearshape") }
        }
        .frame(width: 540, height: 440)
    }
}

struct AccountsSettings: View {
    @ObservedObject private var store = AccountStore.shared
    @State private var newEmail = ""
    @State private var newLabel = ""
    @StateObject private var guesser = TypeGuesser()
    @State private var removing: Account?

    var body: some View {
        Form {
            Section {
                if store.accounts.isEmpty {
                    Text("No accounts yet. Add one below.").foregroundStyle(.secondary)
                }
                ForEach(store.accounts) { a in
                    AccountRow(account: a) { removing = a }
                }
            } header: {
                Text("Accounts")
            } footer: {
                Text("Mail and calendar share one sign-in per account. \(AppRole.calendarAppName), if you use it, signs in on its own and shares this list.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section("Add an account") {
                TextField("Email", text: $newEmail, prompt: Text("you@example.com"))
                    .onChange(of: newEmail) { _, e in guesser.emailChanged(e) }
                Picker("Type", selection: Binding(get: { guesser.provider }, set: { guesser.pick($0) })) {
                    ForEach(Provider.allCases) { Text($0.title).tag($0) }
                }
                if let note = guesser.note {
                    Text(note).font(.caption).foregroundStyle(.secondary)
                }
                TextField("Label", text: $newLabel, prompt: Text("Optional, like Work or Personal"))
                HStack {
                    Spacer()
                    Button("Add Account", action: add)
                        .disabled(!newEmail.contains("@") || guesser.checking)
                        .keyboardShortcut(.defaultAction)
                }
            }
        }
        .formStyle(.grouped)
        .confirmationDialog("Remove \(removing?.email ?? "")?", isPresented: Binding(
            get: { removing != nil }, set: { if !$0 { removing = nil } }
        )) {
            Button("Remove Account", role: .destructive) {
                if let a = removing {
                    store.remove(a.id)   // also deletes an iCloud account's saved password
                    ICloudStatus.shared.clear(a.id)
                }
                removing = nil
            }
        } message: {
            Text("This signs it out on this Mac. Nothing changes in your \(removing?.provider.company ?? "Google") account.")
        }
    }

    private func add() {
        guard !guesser.checking else { return }
        if store.add(email: newEmail, label: newLabel, provider: guesser.provider) != nil {
            newEmail = ""; newLabel = ""; guesser.reset()
        }
    }
}

struct AccountRow: View {
    let account: Account
    let onRemove: () -> Void
    @State private var label: String

    init(account: Account, onRemove: @escaping () -> Void) {
        self.account = account
        self.onRemove = onRemove
        _label = State(initialValue: account.label)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            row
            if account.provider == .icloud && AppRole.current == .mail {
                ICloudPasswordRow(account: account)
            }
        }
    }

    private var row: some View {
        HStack(spacing: 12) {
            colorMenu
            VStack(alignment: .leading, spacing: 2) {
                TextField("Label", text: $label)
                    .labelsHidden()
                    .textFieldStyle(.plain)
                    .font(.body.weight(.medium))
                    .onSubmit(saveLabel)
                    .onDisappear(perform: saveLabel)
                    .onChange(of: account.label) { _, new in label = new }
                Text("\(account.email.lowercased())  ·  \(account.provider.short)")
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if AppRole.current == .mail {
                Picker("Alerts", selection: Binding(
                    get: { account.alerts.effective(for: account.provider) },
                    set: { var a = account; a.alerts = $0; AccountStore.shared.update(a) }
                )) {
                    ForEach(AlertMode.options(for: account.provider)) { Text($0.title(for: account.provider)).tag($0) }
                }
                .labelsHidden()
                .frame(width: 150)
                .help("Which new mail gets a notification")
            }
            Button(action: onRemove) {
                Image(systemName: "minus.circle.fill").foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
            .help("Remove account")
        }
    }

    /// The account's color, shown as a dot beside its name; click to pick another.
    private var colorMenu: some View {
        let current = AccountColor.of(account)
        return Menu {
            ForEach(AccountColor.all) { c in
                Button {
                    var a = account; a.color = c.id; AccountStore.shared.update(a)
                } label: {
                    Label { Text(c.name) } icon: { Image(nsImage: AccountColor.swatch(c, checked: c.id == current.id)).renderingMode(.original) }
                }
            }
        } label: {
            Image(nsImage: AccountColor.swatch(current, size: 14)).renderingMode(.original)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Color for this account's top bar")
        .accessibilityLabel("Color: \(current.name)")
    }

    private func saveLabel() {
        let t = label.trimmingCharacters(in: .whitespaces)
        guard !t.isEmpty, t != account.label else { return }
        var a = account; a.label = t
        AccountStore.shared.update(a)
    }
}

/// iCloud has no feed the app can read, so unread counts, alerts and sign-in codes use IMAP with an
/// Apple app-specific password. It's checked before it's saved, then kept in the Keychain.
/// An iCloud address on the person's own domain may sign in with a different name (the Apple Account address):
/// that optional sign-in name is saved with the account, not in the Keychain, since it isn't a secret.
struct ICloudPasswordRow: View {
    let account: Account
    @ObservedObject private var status = ICloudStatus.shared
    @State private var password = ""
    @State private var signInName: String
    @State private var nameError = false
    @State private var checking = false
    @State private var result: (text: String, ok: Bool)?
    @State private var saved = false

    static let manageURL = URL(string: "https://account.apple.com/account/manage")!

    init(account: Account) {
        self.account = account
        _signInName = State(initialValue: account.icloudUser ?? "")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                SecureField("App-specific password", text: $password,
                            prompt: Text(saved ? "Saved. Paste a new one to replace it." : "xxxx-xxxx-xxxx-xxxx"))
                    .onSubmit(save)
                Button(checking ? "Checking…" : "Save", action: save)
                    .disabled(checking || password.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            TextField("Sign-in name", text: $signInName,
                      prompt: Text("Sign-in name (only if your iCloud address uses your own domain)"))
                .textContentType(.username)
                .autocorrectionDisabled()
                .onSubmit { _ = saveName() }
                .onDisappear { _ = saveName() }
                .onChange(of: signInName) { _, _ in nameError = false }
                .onChange(of: account.icloudUser) { _, new in signInName = new ?? "" }
                .help("Your Apple Account email, if Apple's mail server doesn't take the address itself")
            if nameError {
                Text("Use the full Apple Account email, like name@icloud.com")
                    .font(.caption).foregroundStyle(.red)
            }
            Text("Lets the app count unread mail and alert you. Make one at account.apple.com, under Sign-In and Security.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Open account.apple.com") { NSWorkspace.shared.open(Self.manageURL) }
                    .buttonStyle(.link)
                    .font(.caption)
                Spacer()
                if let line = statusLine {
                    Text(line.text).font(.caption).foregroundStyle(line.ok ? Color.secondary : Color.red)
                }
            }
        }
        .onAppear { saved = ICloudKeychain.exists(account.id) }
        .onChange(of: status.states[account.id]) { _, _ in if !checking { result = nil } }
    }

    private var statusLine: (text: String, ok: Bool)? {
        if let result { return result }
        switch status.states[account.id] {
        case .needsPassword?: return ("That password didn't work", false)
        case .offline?: return ("Can't reach iCloud right now", false)
        case .ok?: return ("Saved", true)
        case .noPassword?, nil: return saved ? ("Saved", true) : nil
        }
    }

    /// Saves the sign-in name with the account when it changed, and polls again with it.
    /// `name` is what to sign in with (nil for none); `valid` is false when it isn't a usable address.
    private func saveName() -> (valid: Bool, name: String?) {
        let n = signInName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard n.isEmpty || ICloudMail.isValidSignInName(n) else { nameError = true; return (false, nil) }
        nameError = false
        let value: String? = n.isEmpty || n.caseInsensitiveCompare(account.email) == .orderedSame ? nil : n
        if var a = AccountStore.shared.find(account.id), a.icloudUser != value {
            a.icloudUser = value
            AccountStore.shared.update(a)
            NotificationCenter.default.post(name: ICloudStatus.passwordSaved, object: a.id)
        }
        return (true, value)
    }

    private func save() {
        let pw = password.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !pw.isEmpty, !checking else { return }
        let (valid, name) = saveName()
        guard valid else { return }
        checking = true
        result = nil
        let a = account
        Task { @MainActor in
            let check = await ICloudMail.checkLogin(users: ICloudMail.userNames(for: a.email, signInName: name), password: pw)
            checking = false
            switch check {
            case .failure(.rejected):
                result = ("That password didn't work", false)
                return
            case .success:
                result = ("Saved", true)
            case .failure(.unreachable):
                result = ("Saved. Couldn't check it right now.", true)
            }
            guard ICloudKeychain.save(pw, accountID: a.id, label: "\(AppRole.current.name) iCloud Mail (\(a.email.lowercased()))") else {
                result = ("Couldn't save it to the Keychain", false)
                return
            }
            password = ""
            saved = true
            NotificationCenter.default.post(name: ICloudStatus.passwordSaved, object: a.id)
        }
    }
}

struct RemindersSettings: View {
    @AppStorage("reminderLead") private var lead = 5
    @AppStorage("reminderAtStart") private var atStart = true

    var body: some View {
        Form {
            Section {
                Picker("Remind me", selection: $lead) {
                    Text("Off").tag(0)
                    ForEach([1, 2, 5, 10, 15, 30], id: \.self) { m in
                        Text("\(m) minute\(m == 1 ? "" : "s") before").tag(m)
                    }
                }
                Toggle("Also remind me when it starts", isOn: $atStart)
            } header: {
                Text("Meeting reminders")
            } footer: {
                Text("Covers meetings on every account signed in here, skipping all-day events and ones you declined. Meetings with a Zoom, Teams or Meet link get a Join button."
                     + (AccountStore.shared.accounts.contains { $0.provider == .icloud } ? " iCloud calendars aren't covered yet." : ""))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

struct GeneralSettings: View {
    @ObservedObject private var store = AccountStore.shared
    @State private var launchAtLogin = LoginItem.isEnabled
    @AppStorage("autoUpdate") private var autoUpdate = true
    @State private var checking = false
    @State private var notificationsOn = true
    @State private var codesTick = 0

    var body: some View {
        Form {
            if !notificationsOn {
                Section {
                    HStack {
                        Label(AppRole.current == .mail ? "Notifications are off, so new mail and meeting alerts won't show."
                                                       : "Notifications are off, so meeting reminders won't show.",
                              systemImage: "bell.slash")
                        Spacer()
                        Button("Turn On…") { Notifs.openSettings() }
                    }
                }
            }
            if AppRole.current == .mail {
                Section {
                    Picker("When an email has a sign-in code", selection: Binding(
                        get: { VerificationCodes.mode }, set: { VerificationCodes.setMode($0); codesTick += 1 })) {
                        ForEach(CodeMode.allCases) { Text($0.title).tag($0) }
                    }
                    .id(codesTick)
                } header: {
                    Text("Verification codes")
                } footer: {
                    Text("Works for every account and every inbox tab, even with alerts off. A copied code is cleared from the clipboard after 3 minutes.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if AppRole.current == .mail && CalendarApp.isAvailable {
                Section {
                    Toggle("Give Calendar its own app (\(AppRole.calendarAppName))", isOn: Binding(
                        get: { store.separateCalendar },
                        set: { $0 ? CalendarApp.enable() : CalendarApp.disable() }
                    ))
                } header: {
                    Text("Calendar")
                } footer: {
                    Text(store.separateCalendar
                         ? "\(AppRole.calendarAppName) has its own window and Dock icon, and handles meeting reminders. It signs in once on its own."
                         : "Calendar is a tab in this window (⌥⌘2). Turn this on to get it as a separate app with its own Dock icon.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Section {
                Toggle("Open at login", isOn: $launchAtLogin)
                    .onChange(of: launchAtLogin) { _, on in
                        LoginItem.set(on)
                        if LoginItem.isEnabled != on { launchAtLogin = LoginItem.isEnabled }
                    }
            }
            if Updater.enabled { Section("Updates") {
                Toggle("Check for updates automatically", isOn: $autoUpdate)
                HStack {
                    Text("Version \(Updater.currentVersion)").foregroundStyle(.secondary)
                    Spacer()
                    Button(checking ? "Checking…" : "Check Now") {
                        checking = true
                        Task { await Updater.shared.check(silent: false); checking = false }
                    }
                    .disabled(checking)
                }
            } }
            Section {
                HStack {
                    Link("Built by Hersheyg", destination: authorPage)
                    Spacer()
                    Link("hersheyg.com", destination: authorPage)
                }
                Link("About this app", destination: projectPage)
                Link("Source code on GitHub", destination: sourcePage)
            } footer: {
                Text("Free and open source. Not affiliated with Google, Microsoft or Apple. Gmail, Google Calendar, Outlook and iCloud are trademarks of their owners.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .task { notificationsOn = await Notifs.isOn() }
    }
}

// MARK: - Notification permission

@MainActor
enum Notifs {
    static func isOn() async -> Bool {
        let s = await UNUserNotificationCenter.current().notificationSettings()
        return s.authorizationStatus == .authorized || s.authorizationStatus == .provisional
    }

    static func openSettings() {
        let id = Bundle.main.bundleIdentifier ?? ""
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=\(id)")!)
    }

    /// The whole point of these apps is alerts, so say so plainly when macOS has them turned off.
    static func warnIfOff() async {
        // Only a firm "denied". Never while macOS is still asking (not determined).
        let status = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
        guard status == .denied, !UserDefaults.standard.bool(forKey: "notifWarningMuted") else { return }
        await UI.whenActive()
        let a = NSAlert()
        a.messageText = "Notifications are off for \(AppRole.current.name)"
        a.informativeText = AppRole.current == .mail
            ? "New mail won't alert you until you allow notifications in System Settings."
            : "Meeting reminders won't show until you allow notifications in System Settings."
        a.addButton(withTitle: "Open Notification Settings")
        a.addButton(withTitle: "Not Now")
        a.showsSuppressionButton = true
        a.suppressionButton?.title = "Don't ask again"
        if a.runModal() == .alertFirstButtonReturn { openSettings() }
        if a.suppressionButton?.state == .on { UserDefaults.standard.set(true, forKey: "notifWarningMuted") }
    }
}

// MARK: - First run

struct AddAccountView: View {
    @State private var email = ""
    @State private var label = ""
    @StateObject private var guesser = TypeGuesser()
    @FocusState private var focused: Bool

    var body: some View {
        VStack(spacing: 16) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 104, height: 104)
            Text("Add your email account")
                .font(.title2.weight(.semibold))
            Text("Gmail, Outlook or iCloud Mail. Sign-in goes straight to Google, Microsoft or Apple. Add more accounts any time in Settings.")
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 340)
            VStack(spacing: 10) {
                TextField("you@example.com", text: $email)
                    .textFieldStyle(.roundedBorder)
                    .focused($focused)
                    .onSubmit(add)
                    .onChange(of: email) { _, e in guesser.emailChanged(e) }
                Picker("", selection: Binding(get: { guesser.provider }, set: { guesser.pick($0) })) {
                    ForEach(Provider.allCases) { Text($0.title).tag($0) }
                }
                .labelsHidden()
                if let note = guesser.note {
                    Text(note).font(.caption).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                TextField("Label, like Work or Personal (optional)", text: $label)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(add)
            }
            .frame(width: 320)
            .padding(.top, 4)
            Button("Continue", action: add)
                .keyboardShortcut(.defaultAction)
                .controlSize(.large)
                .disabled(!email.contains("@") || guesser.checking)
            Link("Built by Hersheyg", destination: authorPage)
                .help("hersheyg.com")
                .font(.footnote)
                .foregroundStyle(.tertiary)
                .padding(.top, 18)
        }
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear { focused = true }
    }

    private func add() {
        guard !guesser.checking, let a = AccountStore.shared.add(email: email, label: label, provider: guesser.provider) else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { AppModel.shared.select(a.id) }
    }
}

// MARK: - Login item

@MainActor
enum LoginItem {
    static var isEnabled: Bool { SMAppService.mainApp.status == .enabled }
    static func set(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            NSLog("Login item change failed: \(error)")
        }
    }
}
