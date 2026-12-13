import SwiftUI
import AppKit
import UniformTypeIdentifiers

/// Settings tab body for browser extensions. Same grouped-Form style as the other tabs.
struct ExtensionsSettingsView: View {
    @ObservedObject private var host = WebExtensionsHost.shared
    @State private var removing: WebExtensionRecord?

    var body: some View {
        Form {
            if !host.isSupported {
                Section {
                    Text("Extensions need macOS 15.4 or later.").foregroundStyle(.secondary)
                }
            } else {
                Section {
                    if host.safariFound.isEmpty {
                        Text("No Safari extensions found on this Mac.").foregroundStyle(.secondary)
                    }
                    ForEach(host.safariFound) { info in
                        let record = host.record(forSafari: info.bundleID)
                        HStack(spacing: 12) {
                            ExtensionLabel(name: info.name, version: info.version,
                                           error: record.flatMap { host.errors[$0.id] })
                            Spacer()
                            Toggle("Turn on", isOn: Binding(
                                get: { record?.enabled ?? false },
                                set: { host.setSafari(info, enabled: $0) }
                            ))
                            .labelsHidden()
                            .toggleStyle(.switch)
                        }
                    }
                } header: {
                    Text("Safari extensions on this Mac")
                }

                Section {
                    if host.added.isEmpty {
                        Text("None yet. Add a folder with a manifest.json file, a .zip, or a .crx file.")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(host.added) { r in
                        HStack(spacing: 12) {
                            ExtensionLabel(name: r.name, version: r.version, error: host.errors[r.id])
                            Spacer()
                            Toggle("Turn on", isOn: Binding(
                                get: { r.enabled },
                                set: { host.setEnabled($0, recordID: r.id) }
                            ))
                            .labelsHidden()
                            .toggleStyle(.switch)
                            Button { removing = r } label: {
                                Image(systemName: "minus.circle.fill").foregroundStyle(.secondary)
                            }
                            .buttonStyle(.borderless)
                            .help("Remove extension")
                        }
                    }
                    if let e = host.addError {
                        Text(e).font(.caption).foregroundStyle(.red)
                    }
                    HStack {
                        Button("Show in Finder") { host.showInFinder() }
                        Spacer()
                        if host.isAdding { ProgressView().controlSize(.small) }
                        Button("Add Extension\u{2026}", action: chooseFile)
                            .disabled(host.isAdding)
                    }
                } header: {
                    Text("Added extensions")
                } footer: {
                    Text("Gmail add-ons and Outlook add-ins work without this. Extensions built only for Chrome may not work.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .task { if host.isSupported { await host.refreshSafari() } }
        .confirmationDialog("Remove \(removing?.name ?? "")?", isPresented: Binding(
            get: { removing != nil }, set: { if !$0 { removing = nil } }
        )) {
            Button("Remove Extension", role: .destructive) {
                if let r = removing { host.remove(recordID: r.id) }
                removing = nil
            }
        } message: {
            Text("This deletes the copy kept by this app. Your mail and calendar data stay as they are.")
        }
    }

    private func chooseFile() {
        let panel = NSOpenPanel()
        panel.title = "Add Extension"
        panel.message = "Choose a folder with a manifest.json file, a .zip, or a .crx file."
        panel.prompt = "Add"
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        var types: [UTType] = [.zip]
        if let crx = UTType(filenameExtension: "crx") { types.append(crx) }
        panel.allowedContentTypes = types
        guard panel.runModal() == .OK, let url = panel.url else { return }
        host.add(from: url)
    }
}

private struct ExtensionLabel: View {
    let name: String
    let version: String?
    let error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Text(name).font(.body.weight(.medium))
                if let version, !version.isEmpty {
                    Text(version).font(.caption.monospaced()).foregroundStyle(.secondary)
                }
            }
            if let error, !error.isEmpty {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
        }
    }
}
