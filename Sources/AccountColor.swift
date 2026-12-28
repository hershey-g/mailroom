import AppKit

/// Each account's own color, so the personal and the work account look different at a glance. With two or
/// more accounts, the main window's top bar takes the color of the account showing (WindowTint), and the
/// selected account in the toolbar switch takes it too. Picked automatically when an account is added, and
/// changed in Settings > Accounts.
enum AccountColor {
    struct Choice: Identifiable, Hashable {
        let id: String      // saved in Account.color
        let name: String
        let main: NSColor
        let deep: NSColor
        var palette: IconArt.Palette { IconArt.Palette(main: main, deep: deep) }
    }

    private static func rgb(_ hex: UInt32) -> NSColor {
        NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
    }

    /// In the order new accounts get them. Neighbors are far apart in hue, so the first few accounts
    /// (usually one personal, one or two work) never look alike.
    static let all: [Choice] = [
        Choice(id: "blue", name: "Blue", main: rgb(0x2563EB), deep: rgb(0x1E40AF)),
        Choice(id: "green", name: "Green", main: rgb(0x16A34A), deep: rgb(0x166534)),
        Choice(id: "purple", name: "Purple", main: rgb(0x7C3AED), deep: rgb(0x5B21B6)),
        Choice(id: "orange", name: "Orange", main: rgb(0xEA580C), deep: rgb(0x9A3412)),
        Choice(id: "pink", name: "Pink", main: rgb(0xDB2777), deep: rgb(0x9D174D)),
        Choice(id: "teal", name: "Teal", main: rgb(0x0D9488), deep: rgb(0x115E59)),
        Choice(id: "yellow", name: "Yellow", main: rgb(0xCA8A04), deep: rgb(0x854D0E)),
        Choice(id: "gray", name: "Gray", main: rgb(0x64748B), deep: rgb(0x334155)),
    ]

    static func choice(_ id: String?) -> Choice? { all.first { $0.id == id } }

    /// The account's color; an unknown or missing key falls back to the first color.
    static func of(_ account: Account) -> Choice { choice(account.color) ?? all[0] }

    /// The first color no other account uses yet; once all are taken, they repeat in order.
    static func next(after accounts: [Account]) -> String {
        let used = Set(accounts.compactMap(\.color))
        return (all.first { !used.contains($0.id) } ?? all[accounts.count % all.count]).id
    }

    /// Gives a color to every account that has none, in list order, without changing any that has one.
    static func fillMissing(_ accounts: [Account]) -> [Account] {
        var out: [Account] = []
        for var a in accounts {
            if choice(a.color) == nil {
                a.color = next(after: out + accounts.filter { choice($0.color) != nil && $0.id != a.id })
            }
            out.append(a)
        }
        return out
    }
}

extension AccountColor {
    /// A filled dot in the color, for Settings. Not a template image, so menus keep its color.
    static func swatch(_ c: Choice, size: CGFloat = 12, checked: Bool = false) -> NSImage {
        let img = NSImage(size: NSSize(width: size, height: size), flipped: false) { r in
            c.main.setFill()
            NSBezierPath(ovalIn: r.insetBy(dx: 0.5, dy: 0.5)).fill()
            if checked {
                NSColor.white.setStroke()
                let p = NSBezierPath()
                p.lineWidth = max(1.5, size / 8)
                p.lineCapStyle = .round
                p.lineJoinStyle = .round
                p.move(to: NSPoint(x: r.width * 0.28, y: r.height * 0.52))
                p.line(to: NSPoint(x: r.width * 0.44, y: r.height * 0.34))
                p.line(to: NSPoint(x: r.width * 0.72, y: r.height * 0.68))
                p.stroke()
            }
            return true
        }
        img.isTemplate = false
        img.accessibilityDescription = c.name
        return img
    }
}
