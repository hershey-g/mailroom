import SwiftUI
import UserNotifications

struct SettingsView: View {
    /// An account to scroll to (a "reconnect" alert was tapped).
    var focusAccount: String? = nil
    @ObservedObject private var store = AccountStore.shared
    @ObservedObject private var push = PushClient.shared
    @Environment(\.dismiss) private var dismiss
    @State private var adding = false

    private var version: String {
        let v = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        let b = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        return "\(v) (\(b))"
    }

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                Form {
                    Section {
                        ForEach(store.accounts) { a in
                            NavigationLink(value: a.id) {
                                HStack(spacing: 12) {
                                    AccountBadge(account: a, size: 30)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(a.label)
                                        Text(a.email).font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                        .onMove { store.move(from: $0, to: $1) }
                        Button {
                            adding = true
                        } label: {
                            Label("Add account", systemImage: "plus")
                        }
                    } header: {
                        Text("Accounts")
                    } footer: {
                        Text("Each account has its own sign-in. Drag to reorder (tap Edit).")
                    }

                    AlertsSection()

                    Section {
                        Link(destination: URL(string: "https://hersheyg.com/?ref=mailroom-ios")!) {
                            Label("Built by Hersheyg", systemImage: "sparkles")
                        }
                    } footer: {
                        Text("Mailroom \(version). Not affiliated with Google, Microsoft or Apple.")
                    }
                }
                .task {
                    guard let id = focusAccount else { return }
                    try? await Task.sleep(for: .milliseconds(400))
                    withAnimation { proxy.scrollTo(AccountAlertRow.rowID(id), anchor: .center) }
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .navigationDestination(for: String.self) { id in AccountDetailView(accountID: id) }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { EditButton() }
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .sheet(isPresented: $adding) { AddAccountView() }
        }
    }
}

/// Pairing with the push server, notification permission, and per-account alerts.
private struct AlertsSection: View {
    @ObservedObject private var store = AccountStore.shared
    @ObservedObject private var push = PushClient.shared
    @State private var code = ""

    private var pushable: [Account] { store.accounts.filter(\.supportsPush) }

    var body: some View {
        Section {
            TextField("Server", text: $push.serverURL, prompt: Text(PushClient.defaultServer))
                .keyboardType(.URL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .textContentType(.URL)

            if !push.isPaired {
                HStack {
                    TextField("Pairing code", text: $code, prompt: Text("XXXX-XXXX-XXXX"))
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                        .font(.body.monospaced())
                    Button("Pair") {
                        Task {
                            await push.pair(code: code)
                            if push.isPaired { code = "" }
                        }
                    }
                    .disabled(code.trimmingCharacters(in: .whitespaces).isEmpty || push.busy)
                }
            } else {
                permissionRow
                ForEach(pushable) { a in AccountAlertRow(account: a) }
                Button("Unpair this iPhone", role: .destructive) {
                    Task { await push.unpair() }
                }
            }

            if let m = push.message {
                Text(m).font(.footnote).foregroundStyle(.red)
            }
        } header: {
            Text("Alerts")
        } footer: {
            if push.isPaired {
                Text("Gmail alerts come for new unread mail in Primary only.")
            } else {
                Text("To pair, run npm run pair-code in the push folder on your Mac and type the code here.")
            }
        }
    }

    @ViewBuilder private var permissionRow: some View {
        switch push.permission {
        case .denied:
            Button("Turn on notifications in iOS Settings") {
                if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
            }
        case .notDetermined:
            Button("Allow notifications") { Task { await push.enableNotifications() } }
        default:
            EmptyView()
        }
    }
}

private struct AccountAlertRow: View {
    let account: Account
    @ObservedObject private var push = PushClient.shared
    @State private var askPassword = false

    private var alerts: Binding<Bool> {
        Binding(get: { AccountStore.shared.find(account.id)?.alerts ?? account.alerts },
                set: { on in
                    guard var a = AccountStore.shared.find(account.id) else { return }
                    a.alerts = on
                    AccountStore.shared.update(a)
                })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle(isOn: alerts) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(account.label)
                    Text(statusText).font(.caption).foregroundStyle(statusColor)
                }
            }
            if push.status(for: account) != .connected {
                if account.provider == .icloud {
                    Button(push.status(for: account) == .reconnect ? "Enter new password" : "Turn on alerts") {
                        askPassword = true
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(push.busy)
                } else {
                    Button(push.status(for: account) == .reconnect ? "Reconnect alerts" : "Connect alerts") {
                        Task { await push.connect(account) }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(push.busy)
                    if account.provider.isMicrosoft {
                        Text("Work accounts may need IT to approve the app.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .padding(.vertical, 2)
        .id(Self.rowID(account.id))
        .sheet(isPresented: $askPassword) { ICloudAlertsSheet(account: account) }
    }

    static func rowID(_ accountID: String) -> String { "alerts-" + accountID }

    private var statusText: String {
        switch push.status(for: account) {
        case .connected: return account.alerts ? "Connected" : "Connected, alerts off"
        case .reconnect:
            if account.provider == .icloud { return "Alerts paused, enter a new app-specific password" }
            return "\(account.provider.company) stopped access. Reconnect."
        case .notConnected: return "Not connected"
        }
    }

    private var statusColor: Color {
        switch push.status(for: account) {
        case .connected: return .secondary
        case .reconnect: return .orange
        case .notConnected: return .secondary
        }
    }
}

/// iCloud alerts: the push server signs in to iCloud Mail with an Apple app-specific password.
/// The password goes to the server once and is never kept on the phone.
struct ICloudAlertsSheet: View {
    let account: Account
    private static let badName = "Use the full Apple Account email as the sign-in name, like name@icloud.com"
    @ObservedObject private var push = PushClient.shared
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var password = ""
    @State private var signInName: String
    @State private var error: String?
    @FocusState private var focused: Bool

    private static let manageURL = URL(string: "https://account.apple.com/account/manage")!

    init(account: Account) {
        self.account = account
        _signInName = State(initialValue: account.icloudUser ?? "")
    }

    private var trimmed: String { password.trimmingCharacters(in: .whitespacesAndNewlines) }
    /// The sign-in name to send: nil when empty or the same as the address.
    private var name: String? {
        let n = signInName.trimmingCharacters(in: .whitespacesAndNewlines)
        return n.isEmpty || n.caseInsensitiveCompare(account.email) == .orderedSame ? nil : n
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text("An app-specific password lets Mailroom check iCloud Mail without your Apple Account password.")
                    Text("Make one at account.apple.com under Sign-In and Security, then paste it here.")
                    Button {
                        openURL(Self.manageURL)
                    } label: {
                        Label("Open account.apple.com", systemImage: "safari")
                    }
                }
                Section {
                    SecureField("App-specific password", text: $password, prompt: Text("xxxx-xxxx-xxxx-xxxx"))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .focused($focused)
                        .submitLabel(.go)
                        .onSubmit(send)
                } header: {
                    Text(account.email)
                } footer: {
                    if let error {
                        Text(error).foregroundStyle(.red)
                    } else {
                        Text("Mailroom doesn't keep this password on your iPhone.")
                    }
                }
                Section {
                    TextField("Sign-in name", text: $signInName, prompt: Text("Sign-in name (optional)"))
                        .textContentType(.username)
                        .keyboardType(.emailAddress)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } footer: {
                    Text("Only if your iCloud address uses your own domain. Enter your Apple Account email.")
                }
                Section {
                    Button(action: send) {
                        HStack {
                            Text("Turn on")
                            if push.busy {
                                Spacer()
                                ProgressView()
                            }
                        }
                    }
                    .disabled(trimmed.isEmpty || push.busy)
                }
            }
            .navigationTitle("iCloud alerts")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
        }
        .onDisappear { password = "" }
    }

    private func send() {
        let secret = trimmed
        guard !secret.isEmpty, !push.busy else { return }
        let user = name
        if let user, !PushClient.isValidSignInName(user) {
            error = Self.badName   // checked before the password is cleared, so nothing needs retyping
            return
        }
        password = ""   // cleared as soon as it's sent, whatever the answer
        error = nil
        Task {
            switch await push.turnOnICloud(account, password: secret, signInName: user) {
            case .on:
                // Kept with the account (not a secret) so the next try fills it in.
                if var a = AccountStore.shared.find(account.id), a.icloudUser != user {
                    a.icloudUser = user
                    AccountStore.shared.update(a)
                }
                dismiss()
            case .wrongPassword: error = "That password didn't work"; focused = true
            case .badSignInName: error = Self.badName
            case .failed(let m): error = m
            }
        }
    }
}

struct AccountDetailView: View {
    let accountID: String
    @ObservedObject private var store = AccountStore.shared
    @Environment(\.dismiss) private var dismiss
    @State private var confirmRemove = false

    private var account: Account? { store.find(accountID) }

    private func binding<T>(_ path: WritableKeyPath<Account, T>, _ fallback: T) -> Binding<T> {
        Binding(get: { store.find(accountID)?[keyPath: path] ?? fallback },
                set: { v in
                    guard var a = store.find(accountID) else { return }
                    a[keyPath: path] = v
                    store.update(a)
                })
    }

    var body: some View {
        Form {
            if let a = account {
                Section {
                    TextField("Label", text: binding(\.label, a.label))
                    LabeledContent("Email", value: a.email)
                    LabeledContent("Type", value: a.provider.short)
                } footer: {
                    Text("The label shows in the account menu and on alerts.")
                }
                if a.supportsPush {
                    Section {
                        Toggle("Alerts", isOn: binding(\.alerts, a.alerts))
                    }
                }
                Section {
                    Button("Remove account", role: .destructive) { confirmRemove = true }
                } footer: {
                    Text("Signs this account out on this iPhone and deletes its data here. Nothing changes in the account itself.")
                }
            }
        }
        .navigationTitle(account?.label ?? "Account")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("Remove \(account?.label ?? "this account")?", isPresented: $confirmRemove, titleVisibility: .visible) {
            Button("Remove", role: .destructive) {
                store.remove(accountID)
                dismiss()
            }
        }
    }
}

struct AddAccountView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var email = ""
    @State private var label = ""
    @State private var provider: Provider = .google
    @State private var pickedByHand = false

    private var valid: Bool {
        let e = email.trimmingCharacters(in: .whitespaces)
        return e.contains("@") && e.contains(".") && !e.contains(" ")
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Email address", text: $email)
                        .keyboardType(.emailAddress)
                        .textContentType(.emailAddress)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("Label", text: $label, prompt: Text(valid ? Account.defaultLabel(for: email) : "Work, Personal..."))
                }
                Section {
                    Picker("Type", selection: Binding(get: { provider }, set: { provider = $0; pickedByHand = true })) {
                        ForEach(Provider.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                } header: {
                    Text("Account type")
                } footer: {
                    Text("You'll sign in on Google's, Microsoft's or Apple's own page next.")
                }
            }
            .navigationTitle("Add account")
            .navigationBarTitleDisplayMode(.inline)
            .onChange(of: email) { _, new in
                if !pickedByHand, let guess = Provider.guess(for: new) { provider = guess }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add") {
                        if let a = AccountStore.shared.add(email: email, label: label, provider: provider) {
                            AppModel.shared.select(a.id)
                            AppModel.shared.show(.mail, for: a.id)
                        }
                        dismiss()
                    }
                    .disabled(!valid)
                }
            }
        }
    }
}
