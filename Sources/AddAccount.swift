import SwiftUI
import dnssd

/// Works out whether a custom-domain address is on Google, Microsoft or Apple from the domain's MX
/// records, looked up with the system resolver (nothing leaves the Mac but the DNS query).
enum MailHost {
    /// Mail servers each provider uses for custom domains. Every MX host has to be one of them, all the same
    /// provider: a domain behind a filter (Proofpoint, Mimecast, Barracuda...) or with an unknown backup gets nil.
    private static let known: [(suffix: String, provider: Provider)] = [
        ("google.com", .google), ("googlemail.com", .google),
        ("mail.protection.outlook.com", .microsoftWork),      // Microsoft 365
        ("mx.microsoft", .microsoftWork),                     // Microsoft 365 with DNSSEC (o-v1.mx.microsoft)
        ("mail.protection.office365.us", .microsoftWork),     // GCC High / DoD
        ("mail.protection.partner.outlook.cn", .microsoftWork),
        ("olc.protection.outlook.com", .microsoftPersonal),   // Outlook.com personalized domains
        ("hotmail.com", .microsoftPersonal),                  // older Outlook.com custom domains (pamx1.hotmail.com)
        ("mail.icloud.com", .icloud),
    ]

    static func provider(forMX hosts: [String]) -> Provider? {
        let found = hosts.map { h in known.first { h == $0.suffix || h.hasSuffix("." + $0.suffix) }?.provider }
        guard let first = found.first ?? nil, found.allSatisfy({ $0 == first }) else { return nil }
        return first
    }

    static func mxHosts(_ domain: String, timeout: TimeInterval = 3) async -> [String] {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async { cont.resume(returning: query(domain, timeout)) }
        }
    }

    private final class Box { var hosts: [String] = []; var failed = false }

    private static func query(_ domain: String, _ timeout: TimeInterval) -> [String] {
        let box = Box()
        let ctx = Unmanaged.passUnretained(box).toOpaque()
        let reply: DNSServiceQueryRecordReply = { _, flags, _, err, _, rrtype, _, rdlen, rdata, _, ctx in
            guard let ctx else { return }
            let box = Unmanaged<Box>.fromOpaque(ctx).takeUnretainedValue()
            guard err == kDNSServiceErr_NoError else { box.failed = true; return }   // no such record or name
            // ReturnIntermediates also hands over CNAMEs along the way, and removals come without the Add flag.
            guard rrtype == UInt16(kDNSServiceType_MX), flags & DNSServiceFlags(kDNSServiceFlagsAdd) != 0 else { return }
            guard let rdata, rdlen > 3 else { box.failed = true; return }                  // "null MX": no mail here
            let p = rdata.assumingMemoryBound(to: UInt8.self)
            let len = Int(rdlen)
            var i = 2                                  // skip the 16-bit preference
            var labels: [String] = []
            while i < len {
                let n = Int(p[i]); i += 1
                if n == 0 || n > 63 || i + n > len { break }
                labels.append(String(decoding: UnsafeBufferPointer(start: p + i, count: n), as: UTF8.self))
                i += n
            }
            if labels.isEmpty { box.failed = true } else { box.hosts.append(labels.joined(separator: ".").lowercased()) }
        }
        var ref: DNSServiceRef?
        // ReturnIntermediates: also report "no such record" at once, instead of waiting out the timeout.
        let flags = DNSServiceFlags(kDNSServiceFlagsReturnIntermediates)
        guard DNSServiceQueryRecord(&ref, flags, 0, domain, UInt16(kDNSServiceType_MX), UInt16(kDNSServiceClass_IN),
                                    reply, ctx) == kDNSServiceErr_NoError, let ref else { return [] }
        // Callbacks only run inside DNSServiceProcessResult below, and the ref is gone before box is released.
        return withExtendedLifetime(box) {
            defer { DNSServiceRefDeallocate(ref) }
            let fd = DNSServiceRefSockFD(ref)
            guard fd >= 0 else { return [] }
            let deadline = Date().addingTimeInterval(timeout)
            while Date() < deadline {
                var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                let left = Int32(max(0, deadline.timeIntervalSinceNow) * 1000)
                let r = poll(&pfd, 1, min(left, 300))
                if r > 0 {
                    if pfd.revents & Int16(POLLIN) == 0 { break }   // POLLHUP / POLLERR: the daemon went away
                    if DNSServiceProcessResult(ref) != kDNSServiceErr_NoError || (box.failed && box.hosts.isEmpty) { break }
                } else if r < 0 {
                    if errno == EINTR { continue }
                    break
                } else if !box.hosts.isEmpty {
                    break                                  // answers in, and quiet for 300 ms
                }
            }
            return box.hosts
        }
    }
}

/// The account type as you type an address: known domains at once, other domains from their mail servers.
/// Picking a type by hand always wins.
@MainActor
final class TypeGuesser: ObservableObject {
    @Published var provider: Provider = .google
    @Published private(set) var note: String?
    /// A lookup is pending: adding now would use a type that may be about to change.
    @Published private(set) var checking = false
    private var picked = false
    private var domain = ""
    private var task: Task<Void, Never>?

    func emailChanged(_ email: String) {
        guard !picked else { return }
        if let known = Provider.guess(for: email) {
            stop(); provider = known
            return
        }
        let parts = email.split(separator: "@", omittingEmptySubsequences: false)
        let d = parts.count == 2 ? parts[1].lowercased().trimmingCharacters(in: .whitespaces) : ""
        let ok = d.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "-") }
        guard ok, d.contains("."), (d.split(separator: ".").last?.count ?? 0) >= 2 else {
            stop(); provider = .google   // a guess made for an earlier domain no longer applies
            return
        }
        guard d != domain else { return }
        stop(); provider = .google
        domain = d
        checking = true
        task = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(450))
            guard !Task.isCancelled else { return }
            self?.note = "Checking \(d)…"
            let hosts = await MailHost.mxHosts(d)
            guard !Task.isCancelled, let self, !self.picked, self.domain == d else { return }
            self.checking = false
            if let p = MailHost.provider(forMX: hosts) {
                self.provider = p
                self.note = "\(d) mail runs on \(p.company), so this is set to \(p.short)."
            } else {
                self.note = nil
            }
        }
    }

    private func stop() { task?.cancel(); task = nil; domain = ""; note = nil; checking = false }

    func pick(_ p: Provider) { picked = true; stop(); provider = p }

    func reset() { picked = false; stop(); provider = .google }
}

/// The sheet behind the toolbar's + button and Add Account… in the menus.
struct AddAccountSheet: View {
    var done: () -> Void
    @StateObject private var guesser = TypeGuesser()
    @State private var email = ""
    @State private var label = ""
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Add an account")
                .font(.title3.weight(.semibold))
                .padding([.horizontal, .top], 20)
            Form {
                Section {
                    TextField("Email", text: $email, prompt: Text("you@example.com"))
                        .focused($focused)
                        .onChange(of: email) { _, e in guesser.emailChanged(e) }
                        .onSubmit(add)
                    Picker("Type", selection: Binding(get: { guesser.provider }, set: { guesser.pick($0) })) {
                        ForEach(Provider.allCases) { Text($0.title).tag($0) }
                    }
                    TextField("Label", text: $label, prompt: Text("Optional, like Work or Personal"))
                        .onSubmit(add)
                } footer: {
                    VStack(alignment: .leading, spacing: 4) {
                        if let note = guesser.note { Text(note) }
                        Text(footer)
                    }
                    .font(.caption).foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            .scrollDisabled(true)
            .fixedSize(horizontal: false, vertical: true)   // a grouped Form has no height of its own; the sheet came out ~80 pt tall
            HStack {
                Spacer()
                Button("Cancel", role: .cancel, action: done)
                    .keyboardShortcut(.cancelAction)
                Button("Add Account", action: add)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!email.contains("@") || guesser.checking)
            }
            .padding([.horizontal, .bottom], 20)
        }
        .frame(width: 460)
        .onAppear { focused = true }
    }

    private var footer: String {
        switch guesser.provider {
        case .google: return "You'll sign in on Google's own page next."
        case .microsoftWork, .microsoftPersonal: return "You'll sign in on Microsoft's own page next. Work accounts may need IT to approve it."
        case .icloud: return "You'll sign in on Apple's own page next. For the unread badge and alerts, add an app-specific password in Settings afterwards."
        }
    }

    private func add() {
        guard email.contains("@"), !guesser.checking,
              let a = AccountStore.shared.add(email: email, label: label, provider: guesser.provider) else { return }
        done()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { AppModel.shared.select(a.id) }
    }
}
