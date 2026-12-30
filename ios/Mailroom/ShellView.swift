import SwiftUI
import WebKit

/// The whole app: the current account's web app, with a slim native bar at the bottom
/// (account menu, Mail / Calendar switch, Settings). Thumb-reachable, and it never stacks on top of
/// Gmail's own header.
struct ShellView: View {
    @ObservedObject private var model = AppModel.shared
    @ObservedObject private var store = AccountStore.shared
    @State private var showSettings = false
    @State private var settingsFocus: String?
    @State private var adding = false

    var body: some View {
        Group {
            if let account = model.current {
                PaneHost(pane: model.pane(account, model.service(for: account)))
                    .id(account.id)   // a fresh host per account, the web views themselves persist
                    .safeAreaInset(edge: .bottom, spacing: 0) {
                        BottomBar(account: account, showSettings: $showSettings, adding: $adding)
                    }
            } else {
                Welcome(adding: $adding)
            }
        }
        .ignoresSafeArea(.keyboard, edges: .bottom)
        .sheet(isPresented: $showSettings, onDismiss: { settingsFocus = nil }) { SettingsView(focusAccount: settingsFocus) }
        .sheet(isPresented: $adding) { AddAccountView() }
        .onReceive(NotificationCenter.default.publisher(for: .openSettings)) { note in
            settingsFocus = note.object as? String
            showSettings = true
        }
    }
}

private struct BottomBar: View {
    let account: Account
    @Binding var showSettings: Bool
    @Binding var adding: Bool
    @ObservedObject private var model = AppModel.shared
    @ObservedObject private var store = AccountStore.shared

    private var service: Binding<Service> {
        Binding(get: { model.service(for: account) }, set: { model.show($0, for: account.id) })
    }

    var body: some View {
        HStack(spacing: 12) {
            Menu {
                Section {
                    ForEach(store.accounts) { a in
                        Button {
                            model.select(a.id)
                        } label: {
                            if a.id == account.id {
                                Label("\(a.label)  \(a.email)", systemImage: "checkmark")
                            } else {
                                Text("\(a.label)  \(a.email)")
                            }
                        }
                    }
                }
                Section {
                    Button {
                        model.goHome()
                    } label: {
                        Label(model.service(for: account) == .mail ? "Go to Inbox" : "Go to Today", systemImage: "house")
                    }
                    Button { adding = true } label: { Label("Add account", systemImage: "plus") }
                }
            } label: {
                HStack(spacing: 8) {
                    AccountBadge(account: account, size: 26)
                    Text(account.label)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            .foregroundStyle(.primary)
            .accessibilityLabel("Account: \(account.label)")

            Spacer(minLength: 0)

            Picker("Service", selection: service) {
                ForEach(Service.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .frame(width: 168)

            Button {
                showSettings = true
            } label: {
                Image(systemName: "gearshape")
                    .font(.body.weight(.medium))
                    .frame(width: 36, height: 36)
            }
            .foregroundStyle(.primary)
            .accessibilityLabel("Settings")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
    }
}

/// A round initial in a color that stays the same for an account.
struct AccountBadge: View {
    let account: Account
    var size: CGFloat = 28

    static let palette: [Color] = [.blue, .indigo, .teal, .orange, .pink, .green, .purple, .red]

    var color: Color {
        let n = account.storeID.uuidString.unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) & 0xFFFF }
        return Self.palette[n % Self.palette.count]
    }

    var body: some View {
        Text(account.initial)
            .font(.system(size: size * 0.48, weight: .semibold, design: .rounded))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(Circle().fill(color.gradient))
    }
}

private struct Welcome: View {
    @Binding var adding: Bool

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "tray.full")
                .font(.system(size: 52, weight: .light))
                .foregroundStyle(.tint)
            Text("Mailroom")
                .font(.title.bold())
            Text("Gmail, Outlook and iCloud Mail, each account signed in on its own.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 32)
            Button {
                adding = true
            } label: {
                Text("Add an account").frame(maxWidth: 240)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .padding(.top, 8)
        }
    }
}

/// Hosts one live WKWebView. Switching account or service swaps which web view is inside;
/// the others stay loaded off screen.
struct PaneHost: UIViewRepresentable {
    let pane: WebPane

    func makeUIView(context: Context) -> PaneContainer { PaneContainer() }

    func updateUIView(_ view: PaneContainer, context: Context) {
        view.show(pane.webView)
    }
}

final class PaneContainer: UIView {
    func show(_ webView: WKWebView) {
        guard webView.superview !== self else { return }
        subviews.forEach { $0.removeFromSuperview() }
        webView.removeFromSuperview()
        webView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(webView)
        NSLayoutConstraint.activate([
            webView.leadingAnchor.constraint(equalTo: leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: trailingAnchor),
            webView.topAnchor.constraint(equalTo: topAnchor),
            webView.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }
}
