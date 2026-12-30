import Foundation
import Network
import Security
import Combine

/// iCloud Mail on the web has no feed the app can read, so the badge, alerts and sign-in codes for iCloud
/// accounts come over IMAP instead: imap.mail.me.com:993 with TLS, signed in with an Apple app-specific
/// password the person saves in Settings (kept in the macOS Keychain, read per poll, never logged).
///
/// One short connection per poll: LOGIN, STATUS INBOX (UIDNEXT UNSEEN UIDVALIDITY), and only when UIDNEXT grew,
/// EXAMINE INBOX (read only) and UID FETCH of the new messages with BODY.PEEK, so nothing is marked read.
/// This file only needs Foundation, Network and Security, so it can be compiled on its own for tests.
enum ICloudMail {
    struct Endpoint: Sendable {
        var host: String
        var port: UInt16
        var useTLS: Bool
        static let iCloud = Endpoint(host: "imap.mail.me.com", port: 993, useTLS: true)
    }

    /// Where the last poll left off. A new UIDVALIDITY means the old UIDs mean nothing: start over, no alerts.
    struct Baseline: Codable, Equatable, Sendable {
        var uidValidity: UInt32
        var uidNext: UInt32
    }

    struct Message: Equatable, Sendable {
        let uid: UInt32
        let seen: Bool
        let sender: String
        let subject: String
        let messageID: String
        let preview: String
    }

    struct PollResult: Sendable {
        let unseen: Int
        let baseline: Baseline
        /// New messages since the previous baseline, oldest first. Empty on the first poll and after a reset.
        let messages: [Message]
        /// The user name that worked, so the next poll tries it first.
        let user: String
    }

    enum Failure: Error, Equatable {
        case rejected            // login refused: the password is wrong or was revoked
        case unreachable(String) // network, TLS, timeout or a server hiccup; try again later
    }

    /// At most this many new messages are fetched per poll (after a long sleep, only the newest).
    static let maxFetch: UInt32 = 50
    static let previewLength = 400

    /// User names to try. Apple says the full address usually works and the name part is the fallback.
    /// With a sign-in name (an iCloud address on the person's own domain signs in with the Apple Account address):
    /// that name, then the full address, nothing else. Names are never made up from a custom domain.
    /// Same rules as the push server (push/src/icloud.ts imapUsers).
    static func userNames(for email: String, signInName: String? = nil) -> [String] {
        let e = email.trimmingCharacters(in: .whitespacesAndNewlines)
        if let n = signInName?.trimmingCharacters(in: .whitespacesAndNewlines), !n.isEmpty,
           isValidSignInName(n), n.caseInsensitiveCompare(e) != .orderedSame {
            return [n, e]
        }
        let parts = e.split(separator: "@", maxSplits: 1).map(String.init)
        guard parts.count == 2, ["icloud.com", "me.com", "mac.com"].contains(parts[1].lowercased()) else { return [e] }
        return [e, parts[0]]
    }

    /// A sign-in name the person typed: a full address of printable ASCII, no spaces or quotes, at most 254
    /// characters. Same check as the push server, so it can never break out of the quoted LOGIN argument.
    static func isValidSignInName(_ s: String) -> Bool {
        let bad: Set<UInt8> = [0x22, 0x27, 0x5C]   // " ' \
        return s.utf8.count <= 254 && s.contains("@")
            && s.utf8.allSatisfy { $0 >= 0x21 && $0 <= 0x7E && !bad.contains($0) }
    }

    // MARK: - Poll

    static func poll(endpoint: Endpoint = .iCloud, users: [String], password: String, since baseline: Baseline?,
                     timeout: TimeInterval = 15) async throws -> PollResult {
        let c = IMAPConnection(endpoint: endpoint, timeout: timeout)
        defer { c.close() }
        try await c.open()
        let user = try await c.login(users: users, password: password)

        let status = try await c.command("STATUS INBOX (UIDNEXT UNSEEN UIDVALIDITY)")
        guard status.ok, let s = status.untagged.lazy.compactMap({ parseStatus($0.text) }).first else {
            throw Failure.unreachable("status")
        }
        let now = Baseline(uidValidity: s.uidValidity, uidNext: s.uidNext)
        var messages: [Message] = []
        if let baseline, baseline.uidValidity == now.uidValidity, now.uidNext > baseline.uidNext {
            let from = max(baseline.uidNext, now.uidNext > maxFetch ? now.uidNext - maxFetch : 1)
            let ex = try await c.command("EXAMINE INBOX")
            guard ex.ok else { throw Failure.unreachable("examine") }
            let fetch = try await c.command("UID FETCH \(from):* (UID FLAGS BODY.PEEK[HEADER.FIELDS (FROM SUBJECT MESSAGE-ID CONTENT-TYPE CONTENT-TRANSFER-ENCODING)] BODY.PEEK[TEXT]<0.4096>)")
            guard fetch.ok else { throw Failure.unreachable("fetch") }
            // "n:*" also returns the last message when nothing is that new, so keep only real new UIDs.
            messages = fetch.untagged.compactMap(parseFetch).filter { $0.uid >= from }.sorted { $0.uid < $1.uid }
        }
        _ = try? await c.command("LOGOUT")
        return PollResult(unseen: s.unseen, baseline: now, messages: messages, user: user)
    }

    /// Settings' check right after the person pastes a password.
    static func checkLogin(endpoint: Endpoint = .iCloud, users: [String], password: String,
                           timeout: TimeInterval = 15) async -> Result<String, Failure> {
        let c = IMAPConnection(endpoint: endpoint, timeout: timeout)
        defer { c.close() }
        do {
            try await c.open()
            let user = try await c.login(users: users, password: password)
            _ = try? await c.command("LOGOUT")
            return .success(user)
        } catch let f as Failure {
            return .failure(f)
        } catch {
            return .failure(.unreachable("\(type(of: error))"))
        }
    }

    // MARK: - Parsing

    struct Status: Equatable { let uidNext: UInt32; let unseen: Int; let uidValidity: UInt32 }

    /// `STATUS INBOX (UIDNEXT 12 UNSEEN 3 UIDVALIDITY 99)` (mailbox may be quoted).
    static func parseStatus(_ line: String) -> Status? {
        guard line.uppercased().hasPrefix("STATUS "),
              let open = line.lastIndex(of: "("), let close = line.lastIndex(of: ")"), open < close else { return nil }
        let words = line[line.index(after: open)..<close].split(separator: " ").map(String.init)
        var d: [String: UInt64] = [:]
        var i = 0
        while i + 1 < words.count { d[words[i].uppercased()] = UInt64(words[i + 1]); i += 2 }
        guard let next = d["UIDNEXT"], let validity = d["UIDVALIDITY"], let unseen = d["UNSEEN"],
              next <= UInt64(UInt32.max), validity <= UInt64(UInt32.max) else { return nil }
        return Status(uidNext: UInt32(next), unseen: Int(unseen), uidValidity: UInt32(validity))
    }

    /// One `n FETCH (...)` response into a message.
    static func parseFetch(_ r: IMAPResponseLine) -> Message? {
        var t = IMAPTokenizer(r)
        guard case .atom(let n)? = t.next(), UInt32(n) != nil,
              case .atom(let kw)? = t.next(), kw.uppercased() == "FETCH",
              case .open? = t.next() else { return nil }
        var uid: UInt32?
        var flags: [String] = []
        var header = Data()
        var text = Data()
        while let key = t.next() {
            guard case .atom(let name) = key else { if case .close = key { break }; continue }
            let k = name.uppercased()
            if k == "UID", case .atom(let v)? = t.next() {
                uid = UInt32(v)
            } else if k == "FLAGS" {
                flags = t.list()
            } else if k.hasPrefix("BODY[HEADER") {
                header = t.data() ?? Data()
            } else if k.hasPrefix("BODY[TEXT]") || k.hasPrefix("BODY[]") {
                text = t.data() ?? Data()
            } else {
                t.skipValue()
            }
        }
        guard let uid else { return nil }
        let h = MIME.headers(MIME.string(header, charset: nil))
        let from = MIME.displayName(MIME.decodeWords(h["from"] ?? ""))
        let subject = MIME.decodeWords(h["subject"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let body = MIME.plainText(h, body: text)
        let mid = (h["message-id"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return Message(uid: uid, seen: flags.contains { $0.caseInsensitiveCompare("\\Seen") == .orderedSame },
                       sender: from, subject: subject, messageID: mid,
                       preview: String(body.prefix(previewLength)))
    }
}

// MARK: - MIME, just enough for a preview

enum MIME {
    /// Header block into lowercased name -> unfolded value (first one wins).
    static func headers(_ block: String) -> [String: String] {
        var out: [String: String] = [:]
        var name: String?
        var value = ""
        func flush() { if let n = name, out[n] == nil { out[n] = value.trimmingCharacters(in: .whitespaces) } }
        for raw in block.components(separatedBy: "\n") {
            let line = raw.hasSuffix("\r") ? String(raw.dropLast()) : raw
            if line.isEmpty { continue }
            if line.first == " " || line.first == "\t" {
                value += " " + line.trimmingCharacters(in: .whitespaces)
            } else if let colon = line.firstIndex(of: ":") {
                flush()
                name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                value = String(line[line.index(after: colon)...])
            }
        }
        flush()
        return out
    }

    /// `text/plain; charset="utf-8"; boundary=x` -> ("text/plain", ["charset": "utf-8", "boundary": "x"]).
    static func contentType(_ raw: String?) -> (type: String, params: [String: String]) {
        guard let raw, !raw.isEmpty else { return ("text/plain", [:]) }
        var parts: [String] = []
        var cur = ""; var quoted = false
        for ch in raw {
            if ch == "\"" { quoted.toggle(); continue }
            if ch == ";" && !quoted { parts.append(cur); cur = "" } else { cur.append(ch) }
        }
        parts.append(cur)
        let type = parts.first?.trimmingCharacters(in: .whitespaces).lowercased() ?? "text/plain"
        var params: [String: String] = [:]
        for p in parts.dropFirst() {
            guard let eq = p.firstIndex(of: "=") else { continue }
            params[p[..<eq].trimmingCharacters(in: .whitespaces).lowercased()] = p[p.index(after: eq)...].trimmingCharacters(in: .whitespaces)
        }
        return (type.isEmpty ? "text/plain" : type, params)
    }

    static func encoding(for charset: String?) -> String.Encoding {
        guard let cs = charset?.trimmingCharacters(in: .whitespaces).lowercased(), !cs.isEmpty else { return .utf8 }
        switch cs {
        case "utf-8", "utf8": return .utf8
        case "us-ascii", "ascii": return .utf8
        case "iso-8859-1", "latin1": return .isoLatin1
        case "windows-1252", "cp1252": return .windowsCP1252
        default:
            let cf = CFStringConvertIANACharSetNameToEncoding(cs as CFString)
            guard cf != kCFStringEncodingInvalidId else { return .utf8 }
            return String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cf))
        }
    }

    /// Bytes to text in the given charset, falling back to UTF-8 then Latin-1 so something always comes out.
    static func string(_ data: Data, charset: String?) -> String {
        if let s = String(data: data, encoding: encoding(for: charset)) { return s }
        if let s = String(data: data, encoding: .utf8) { return s }
        return String(decoding: data, as: UTF8.self)
    }

    static func hex(_ c: UInt8) -> UInt8? {
        switch c {
        case 48...57: return c - 48
        case 65...70: return c - 55
        case 97...102: return c - 87
        default: return nil
        }
    }

    /// Quoted-printable bytes. `underscoreIsSpace` for RFC 2047 "Q" words.
    static func quotedPrintable(_ data: Data, underscoreIsSpace: Bool = false) -> Data {
        let b = [UInt8](data)
        var out = Data(capacity: b.count)
        var i = 0
        while i < b.count {
            let c = b[i]
            if c == 61 {   // "="
                if i + 1 < b.count, b[i + 1] == 10 { i += 2; continue }                          // soft break "=\n"
                if i + 2 < b.count, b[i + 1] == 13, b[i + 2] == 10 { i += 3; continue }          // soft break "=\r\n"
                if i + 2 < b.count, let h = hex(b[i + 1]), let l = hex(b[i + 2]) { out.append(h << 4 | l); i += 3; continue }
                if i + 1 >= b.count || (i + 2 >= b.count) { break }                               // cut mid-escape
                out.append(c); i += 1
            } else if underscoreIsSpace && c == 95 {
                out.append(32); i += 1
            } else {
                out.append(c); i += 1
            }
        }
        return out
    }

    /// Base64 that may be cut off (the fetch stops at 4096 bytes): decode the whole groups that arrived.
    static func base64(_ data: Data) -> Data {
        let clean = String(decoding: data, as: UTF8.self).unicodeScalars
            .filter { ("A"..."Z").contains($0) || ("a"..."z").contains($0) || ("0"..."9").contains($0) || "+/=".unicodeScalars.contains($0) }
        let s = String(String.UnicodeScalarView(clean))
        var whole = String(s.prefix(s.count / 4 * 4))
        while !whole.isEmpty {
            if let d = Data(base64Encoded: whole) { return d }
            whole = String(whole.dropLast(4))   // a padded group mid-stream or a broken tail: keep what decodes
        }
        return Data()
    }

    static func decodeTransfer(_ data: Data, _ cte: String?) -> Data {
        switch cte?.trimmingCharacters(in: .whitespaces).lowercased() {
        case "quoted-printable": return quotedPrintable(data)
        case "base64": return base64(data)
        default: return data
        }
    }

    private static let encodedWord = try! NSRegularExpression(pattern: #"=\?([^?\s]+)\?([BbQq])\?([^?\s]*)\?="#)

    /// RFC 2047 encoded words in a header. Whitespace between two encoded words is dropped.
    static func decodeWords(_ s: String) -> String {
        let ns = s as NSString
        let matches = encodedWord.matches(in: s, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return s }
        var out = ""
        var last = 0
        var prevWasWord = false
        for m in matches {
            let gap = ns.substring(with: NSRange(location: last, length: m.range.location - last))
            if !(prevWasWord && gap.allSatisfy(\.isWhitespace)) { out += gap }
            var charset = ns.substring(with: m.range(at: 1))
            if let star = charset.firstIndex(of: "*") { charset = String(charset[..<star]) }   // RFC 2231 language tag
            let kind = ns.substring(with: m.range(at: 2)).uppercased()
            let text = Data(ns.substring(with: m.range(at: 3)).utf8)
            let bytes = kind == "B" ? base64(text) : quotedPrintable(text, underscoreIsSpace: true)
            out += string(bytes, charset: charset)
            last = m.range.location + m.range.length
            prevWasWord = true
        }
        out += ns.substring(from: last)
        return out
    }

    /// `"Jane Doe" <jane@x.com>` -> "Jane Doe"; `<jane@x.com>` or `jane@x.com` -> "jane@x.com".
    static func displayName(_ from: String) -> String {
        var s = from.trimmingCharacters(in: .whitespacesAndNewlines)
        if let lt = s.lastIndex(of: "<") {
            let name = s[..<lt].trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            if !name.isEmpty { return name.replacingOccurrences(of: "\\\"", with: "\"") }
            s = String(s[s.index(after: lt)...]).trimmingCharacters(in: CharacterSet(charactersIn: "> "))
        }
        return s
    }

    /// The readable text of a (possibly cut off) message body: the first text/plain part, else text/html
    /// without its tags. Whitespace collapsed.
    static func plainText(_ headers: [String: String], body: Data) -> String {
        var plain: String?
        var html: String?
        walk(headers, body, depth: 0, plain: &plain, html: &html)
        if let plain, !plain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return collapse(plain) }
        if let html { return collapse(stripHTML(html)) }
        return ""
    }

    private static func walk(_ h: [String: String], _ body: Data, depth: Int, plain: inout String?, html: inout String?) {
        guard depth < 6, plain == nil else { return }
        let ct = contentType(h["content-type"])
        var type = ct.type
        let params = ct.params
        if h["content-type"] == nil, String(decoding: body.prefix(2), as: UTF8.self) == "--" { type = "multipart/mixed" }
        if type.hasPrefix("multipart/") {
            let raw = string(body, charset: "iso-8859-1")   // byte-for-byte, so parts keep their own bytes
            let boundary = params["boundary"] ?? guessBoundary(raw)
            guard let boundary, !boundary.isEmpty else { return }
            for part in raw.components(separatedBy: "--" + boundary).dropFirst() {
                if part.hasPrefix("--") { break }                       // closing boundary
                let (ph, pb) = split(part)
                walk(headers(ph), Data(pb.unicodeScalars.map { UInt8(truncatingIfNeeded: $0.value) }), depth: depth + 1,
                     plain: &plain, html: &html)
                if plain != nil { return }
            }
            return
        }
        let text = string(decodeTransfer(body, h["content-transfer-encoding"]), charset: params["charset"])
        if type == "text/plain" { plain = text }
        else if type == "text/html", html == nil { html = text }
    }

    /// A multipart body whose top header didn't arrive: take the first "--boundary" line.
    private static func guessBoundary(_ raw: String) -> String? {
        for line in raw.components(separatedBy: "\n").prefix(8) {
            let l = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if l.hasPrefix("--"), l.count > 4 { return String(l.dropFirst(2)) }
        }
        return nil
    }

    /// A part into its header block and body (split at the first blank line).
    private static func split(_ part: String) -> (String, String) {
        var s = part
        if s.hasPrefix("\r\n") { s.removeFirst() } else if s.hasPrefix("\n") { s.removeFirst() }
        for sep in ["\r\n\r\n", "\n\n"] {
            if let r = s.range(of: sep) { return (String(s[..<r.lowerBound]), String(s[r.upperBound...])) }
        }
        return (s, "")
    }

    private static let blocks = try! NSRegularExpression(pattern: #"<(style|script|head|title)\b[^>]*>.*?(</\1\s*>|$)"#,
                                                         options: [.caseInsensitive, .dotMatchesLineSeparators])
    private static let tags = try! NSRegularExpression(pattern: #"<[^>]*>?"#)
    private static let entity = try! NSRegularExpression(pattern: #"&(#x[0-9a-fA-F]+|#[0-9]+|[a-zA-Z]+);"#)

    static func stripHTML(_ html: String) -> String {
        var s = blocks.stringByReplacingMatches(in: html, range: NSRange(location: 0, length: (html as NSString).length), withTemplate: " ")
        s = tags.stringByReplacingMatches(in: s, range: NSRange(location: 0, length: (s as NSString).length), withTemplate: " ")
        let ns = s as NSString
        var out = ""
        var last = 0
        for m in entity.matches(in: s, range: NSRange(location: 0, length: ns.length)) {
            out += ns.substring(with: NSRange(location: last, length: m.range.location - last))
            let name = ns.substring(with: m.range(at: 1))
            out += decodeEntity(name) ?? ns.substring(with: m.range)
            last = m.range.location + m.range.length
        }
        out += ns.substring(from: last)
        return out
    }

    private static func decodeEntity(_ name: String) -> String? {
        if name.hasPrefix("#x") || name.hasPrefix("#X") {
            return UInt32(name.dropFirst(2), radix: 16).flatMap(Unicode.Scalar.init).map { String(Character($0)) }
        }
        if name.hasPrefix("#") { return UInt32(name.dropFirst()).flatMap(Unicode.Scalar.init).map { String(Character($0)) } }
        switch name.lowercased() {
        case "amp": return "&"
        case "lt": return "<"
        case "gt": return ">"
        case "quot": return "\""
        case "apos": return "'"
        case "nbsp": return " "
        case "zwnj", "zwj", "shy": return ""
        default: return nil
        }
    }

    static func collapse(_ s: String) -> String {
        s.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
            .replacingOccurrences(of: "\u{200B}", with: "")
            .replacingOccurrences(of: "\u{034F}", with: "")
    }
}

// MARK: - IMAP wire protocol

/// One untagged response, with any literals (`{n}` followed by n bytes) kept apart from the text.
/// In `text`, each literal is a NUL-framed placeholder "\0<index>\0".
struct IMAPResponseLine: Sendable {
    var text: String
    var literals: [Data]
}

struct IMAPReply: Sendable {
    let status: String            // OK, NO or BAD
    let statusText: String        // the rest of the tagged line, e.g. "[AUTHENTICATIONFAILED] Authentication failed."
    let untagged: [IMAPResponseLine]
    var ok: Bool { status == "OK" }
}

/// Reads IMAP values out of a response line: atoms, quoted strings, literals, lists.
struct IMAPTokenizer {
    enum Token: Equatable { case atom(String), string(String), literal(Data), open, close, nil_ }
    private let chars: [Character]
    private let literals: [Data]
    private var i = 0

    init(_ line: IMAPResponseLine) {
        chars = Array(line.text)
        literals = line.literals
    }

    mutating func next() -> Token? {
        while i < chars.count, chars[i] == " " { i += 1 }
        guard i < chars.count else { return nil }
        let c = chars[i]
        if c == "(" { i += 1; return .open }
        if c == ")" { i += 1; return .close }
        if c == "\"" {
            i += 1
            var s = ""
            while i < chars.count, chars[i] != "\"" {
                if chars[i] == "\\", i + 1 < chars.count { i += 1 }
                s.append(chars[i]); i += 1
            }
            i += 1
            return .string(s)
        }
        if c == "\u{0}" {
            i += 1
            var n = ""
            while i < chars.count, chars[i] != "\u{0}" { n.append(chars[i]); i += 1 }
            i += 1
            return .literal(Int(n).flatMap { literals.indices.contains($0) ? literals[$0] : nil } ?? Data())
        }
        var s = ""
        var depth = 0
        while i < chars.count {
            let ch = chars[i]
            if ch == "[" { depth += 1 } else if ch == "]" { depth -= 1 }
            if depth <= 0, ch == " " || ch == ")" || ch == "(" || ch == "\u{0}" { break }
            s.append(ch); i += 1
        }
        return s.uppercased() == "NIL" ? .nil_ : .atom(s)
    }

    /// `(a b c)` as strings.
    mutating func list() -> [String] {
        guard case .open? = next() else { return [] }
        var out: [String] = []
        while let t = next() {
            switch t {
            case .close: return out
            case .atom(let s), .string(let s): out.append(s)
            default: break
            }
        }
        return out
    }

    /// A literal, a quoted string or NIL.
    mutating func data() -> Data? {
        switch next() {
        case .literal(let d)?: return d
        case .string(let s)?: return Data(s.utf8)
        default: return nil
        }
    }

    /// Skips one value (a nested list counts as one).
    mutating func skipValue() {
        guard let t = next() else { return }
        guard case .open = t else { return }
        var depth = 1
        while depth > 0, let u = next() {
            if case .open = u { depth += 1 } else if case .close = u { depth -= 1 }
        }
    }
}

/// A single IMAP session over Network.framework. Every wait has a timeout; on timeout the connection is cancelled.
final class IMAPConnection: @unchecked Sendable {
    private let endpoint: ICloudMail.Endpoint
    private let timeout: TimeInterval
    private let queue = DispatchQueue(label: "com.hersheyg.mailroom.imap")
    private let connection: NWConnection
    private var buffer = Data()
    private var tag = 0

    init(endpoint: ICloudMail.Endpoint, timeout: TimeInterval) {
        self.endpoint = endpoint
        self.timeout = timeout
        let params: NWParameters
        if endpoint.useTLS {
            let tls = NWProtocolTLS.Options()
            sec_protocol_options_set_tls_server_name(tls.securityProtocolOptions, endpoint.host)
            params = NWParameters(tls: tls)
        } else {
            params = .tcp
        }
        connection = NWConnection(host: NWEndpoint.Host(endpoint.host),
                                  port: NWEndpoint.Port(rawValue: endpoint.port) ?? 993, using: params)
    }

    deinit { connection.cancel() }

    func close() {
        connection.cancel()
    }

    private final class Once: @unchecked Sendable { var done = false }

    /// Calls `body` with a finish function that takes effect once; a timer finishes it with a timeout first.
    /// Every finish runs on the connection's queue, so the flag needs no lock.
    private func wait<T: Sendable>(_ what: String,
                                   _ body: @escaping @Sendable (@escaping @Sendable (Result<T, Error>) -> Void) -> Void) async throws -> T {
        let q = queue
        let c = connection
        let limit = timeout
        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<T, Error>) in
            let once = Once()
            let finish: @Sendable (Result<T, Error>) -> Void = { r in
                q.async {
                    guard !once.done else { return }
                    once.done = true
                    cont.resume(with: r)
                }
            }
            q.asyncAfter(deadline: .now() + limit) {
                guard !once.done else { return }
                once.done = true
                c.cancel()
                cont.resume(throwing: ICloudMail.Failure.unreachable("timeout: \(what)"))
            }
            q.async { body(finish) }
        }
    }

    func open() async throws {
        let c = connection
        let q = queue
        try await wait("connect") { (finish: @escaping @Sendable (Result<Void, Error>) -> Void) in
            c.stateUpdateHandler = { state in
                switch state {
                case .ready: finish(.success(()))
                case .failed(let e): finish(.failure(ICloudMail.Failure.unreachable("failed: \(e)")))
                case .waiting(let e): finish(.failure(ICloudMail.Failure.unreachable("waiting: \(e)")))
                case .cancelled: finish(.failure(ICloudMail.Failure.unreachable("cancelled")))
                default: break
                }
            }
            c.start(queue: q)
        }
        let greeting = try await readLine()
        guard greeting.text.hasPrefix("* OK") || greeting.text.hasPrefix("* PREAUTH") else {
            throw ICloudMail.Failure.unreachable("greeting")
        }
    }

    /// Tries each user name with the password. Throws `.rejected` when every one is refused.
    func login(users: [String], password: String) async throws -> String {
        // Only printable ASCII goes into a quoted string. A CR or LF would end the LOGIN line and start another
        // command, so a password or address with one can't be sent at all, and it can't be right either.
        guard Self.isQuotable(password) else { throw ICloudMail.Failure.rejected }
        var lastRejected = false
        for user in users where !user.isEmpty {
            guard Self.isQuotable(user) else { lastRejected = true; continue }
            let reply = try await command("LOGIN \(Self.quote(user)) \(Self.quote(password))", redact: true)
            if reply.ok { return user }
            let code = reply.statusText.uppercased()
            if ["UNAVAILABLE", "SERVERBUG", "LIMIT", "INUSE", "CONTACTADMIN"].contains(where: { code.contains("[\($0)") }) {
                throw ICloudMail.Failure.unreachable("login: server busy")
            }
            lastRejected = true
        }
        throw lastRejected ? ICloudMail.Failure.rejected : ICloudMail.Failure.unreachable("no user")
    }

    /// Printable ASCII only (0x20 to 0x7E): no CR, LF, NUL or other control characters, nothing IMAP4rev1
    /// can't carry in a quoted string.
    static func isQuotable(_ s: String) -> Bool {
        s.utf8.allSatisfy { $0 >= 0x20 && $0 <= 0x7E }
    }

    /// IMAP quoted string. Callers check `isQuotable` first.
    static func quote(_ s: String) -> String {
        "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    /// Sends one tagged command and collects untagged responses until its tagged reply.
    /// `redact` is a reminder that the line holds a secret: nothing here logs command text either way.
    func command(_ cmd: String, redact: Bool = false) async throws -> IMAPReply {
        tag += 1
        let t = "a\(tag)"
        try await send(Data("\(t) \(cmd)\r\n".utf8))
        var untagged: [IMAPResponseLine] = []
        while true {
            let line = try await readLine()
            if line.text.hasPrefix("* ") {
                var l = line
                l.text.removeFirst(2)
                untagged.append(l)
            } else if line.text.hasPrefix(t + " ") {
                let rest = line.text.dropFirst(t.count + 1)
                let status = rest.prefix { $0 != " " }.uppercased()
                let text = rest.drop { $0 != " " }.trimmingCharacters(in: .whitespaces)
                return IMAPReply(status: status, statusText: text, untagged: untagged)
            } else if line.text.hasPrefix("+") {
                throw ICloudMail.Failure.unreachable("unexpected continuation")
            }
        }
    }

    private func send(_ data: Data) async throws {
        let c = connection
        try await wait("send") { (finish: @escaping @Sendable (Result<Void, Error>) -> Void) in
            c.send(content: data, completion: .contentProcessed { error in
                finish(error.map { .failure(ICloudMail.Failure.unreachable("send: \($0)")) } ?? .success(()))
            })
        }
    }

    private func receiveMore() async throws {
        let c = connection
        let more: Data = try await wait("receive") { (finish: @escaping @Sendable (Result<Data, Error>) -> Void) in
            c.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, isComplete, error in
                if let data, !data.isEmpty { finish(.success(data)); return }
                if let error { finish(.failure(ICloudMail.Failure.unreachable("receive: \(error)"))); return }
                if isComplete { finish(.failure(ICloudMail.Failure.unreachable("closed by server"))); return }
                finish(.success(Data()))
            }
        }
        buffer.append(more)
        if buffer.count > 8_000_000 { throw ICloudMail.Failure.unreachable("response too large") }
    }

    /// One logical response line, with literals read whole.
    private func readLine() async throws -> IMAPResponseLine {
        var text = ""
        var literals: [Data] = []
        while true {
            guard let nl = buffer.firstIndex(of: 10) else { try await receiveMore(); continue }
            var lineData = buffer[buffer.startIndex..<nl]
            if lineData.last == 13 { lineData = lineData.dropLast() }
            buffer.removeSubrange(buffer.startIndex...nl)
            let part = String(decoding: lineData, as: UTF8.self)
            // A line ending in {n} (or {n+}) is followed by exactly n bytes, then the line continues.
            if part.hasSuffix("}"), let open = part.lastIndex(of: "{"),
               case let inner = part[part.index(after: open)..<part.index(before: part.endIndex)],
               let n = Int(inner.hasSuffix("+") ? inner.dropLast() : inner), n >= 0, n < 8_000_000 {
                while buffer.count < n { try await receiveMore() }
                literals.append(Data(buffer.prefix(n)))
                buffer.removeFirst(n)
                text += String(part[..<open]) + "\u{0}\(literals.count - 1)\u{0}"
                continue
            }
            text += part
            return IMAPResponseLine(text: text, literals: literals)
        }
    }
}

// MARK: - Keychain

/// The app-specific password, one generic-password item per account:
/// service "com.hersheyg.mailroom.icloud", account = the app's account id.
enum ICloudKeychain {
    static let service = "com.hersheyg.mailroom.icloud"

    private static func query(_ accountID: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: accountID]
    }

    static func password(_ accountID: String) -> String? {
        var q = query(accountID)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }

    /// Whether one is saved, without reading the secret.
    static func exists(_ accountID: String) -> Bool {
        var q = query(accountID)
        q[kSecReturnAttributes as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        return SecItemCopyMatching(q as CFDictionary, nil) == errSecSuccess
    }

    @discardableResult
    static func save(_ password: String, accountID: String, label: String) -> Bool {
        let data = Data(password.utf8)
        let update: [String: Any] = [kSecValueData as String: data, kSecAttrLabel as String: label]
        let s = SecItemUpdate(query(accountID) as CFDictionary, update as CFDictionary)
        if s == errSecSuccess { return true }
        guard s == errSecItemNotFound else { return false }
        var add = query(accountID)
        add[kSecValueData as String] = data
        add[kSecAttrLabel as String] = label
        return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
    }

    static func delete(_ accountID: String) {
        SecItemDelete(query(accountID) as CFDictionary)
    }
}

// MARK: - Status for Settings

/// What Settings shows next to an iCloud account's password field.
@MainActor
final class ICloudStatus: ObservableObject {
    enum State: Equatable { case noPassword, ok, needsPassword, offline }
    static let shared = ICloudStatus()
    /// Posted (object: account id) when a password is saved, so that account polls right away.
    static let passwordSaved = Notification.Name("com.hersheyg.mailroom.icloudPasswordSaved")
    @Published private(set) var states: [String: State] = [:]

    func set(_ s: State, for accountID: String) {
        if states[accountID] != s { states[accountID] = s }
    }

    func clear(_ accountID: String) { states[accountID] = nil }
}
