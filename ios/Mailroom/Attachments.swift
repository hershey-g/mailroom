import UIKit
import WebKit
import QuickLook

/// Attachments and other files: saved to a temporary folder, then shown in Quick Look,
/// which has its own share button (Save to Files, AirDrop, Mail, Print...).
@MainActor
final class Attachments: NSObject, WKDownloadDelegate {
    static let shared = Attachments()

    private var destinations: [ObjectIdentifier: URL] = [:]
    private var endHandlers: [ObjectIdentifier: () -> Void] = [:]
    private var source: PreviewSource?

    static var folder: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("Attachments", isDirectory: true)
    }

    /// Files from earlier sessions. Called at launch.
    static func cleanUp() {
        try? FileManager.default.removeItem(at: folder)
    }

    static func isAttachment(_ response: URLResponse) -> Bool {
        guard let http = response as? HTTPURLResponse,
              let cd = http.value(forHTTPHeaderField: "Content-Disposition") else { return false }
        return cd.lowercased().hasPrefix("attachment")
    }

    /// A response that is a file to look at, not a page: downloads, PDFs, images, anything WebKit can't show.
    static func isFile(_ response: WKNavigationResponse) -> Bool {
        if isAttachment(response.response) || !response.canShowMIMEType { return true }
        let mime = response.response.mimeType?.lowercased() ?? ""
        return mime == "application/pdf" || mime.hasPrefix("image/") || mime.hasPrefix("video/") || mime.hasPrefix("audio/")
    }

    static func policy(for response: WKNavigationResponse) -> WKNavigationResponsePolicy {
        if isAttachment(response.response) { return .download }
        return response.canShowMIMEType ? .allow : .download
    }

    func onEnd(_ download: WKDownload, _ handler: @escaping () -> Void) {
        endHandlers[ObjectIdentifier(download)] = handler
    }

    /// Strips path tricks from a server-suggested name.
    static func safeName(_ suggested: String) -> String {
        let base = (suggested as NSString).lastPathComponent
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if base.isEmpty || base == "." || base == ".." { return "Attachment" }
        return String(base.prefix(120))
    }

    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse,
                  suggestedFilename: String) async -> URL? {
        let dir = Self.folder.appendingPathComponent(UUID().uuidString, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        } catch {
            return nil
        }
        let dest = dir.appendingPathComponent(Self.safeName(suggestedFilename))
        destinations[ObjectIdentifier(download)] = dest
        return dest
    }

    func downloadDidFinish(_ download: WKDownload) {
        let key = ObjectIdentifier(download)
        endHandlers.removeValue(forKey: key)?()
        guard let dest = destinations.removeValue(forKey: key) else { return }
        preview(dest)
    }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        let key = ObjectIdentifier(download)
        destinations.removeValue(forKey: key)
        endHandlers.removeValue(forKey: key)?()
        Task { _ = await Presenter.alert("Couldn't open the file. Try again.", buttons: ["OK"]) }
    }

    func preview(_ file: URL) {
        let ql = QLPreviewController()
        let s = PreviewSource(items: [file])
        source = s   // the controller holds its data source weakly
        ql.dataSource = s
        Presenter.present(ql)
    }
}

/// Immutable list of files for Quick Look.
final class PreviewSource: NSObject, QLPreviewControllerDataSource {
    let items: [URL]
    init(items: [URL]) { self.items = items }

    func numberOfPreviewItems(in controller: QLPreviewController) -> Int { items.count }

    func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem {
        items[index] as NSURL
    }
}
