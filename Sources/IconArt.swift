import AppKit

/// App icons, drawn in code. Generic shapes on Google-like colors, no Google marks.
enum IconArt {
    static let red = NSColor(srgbRed: 0xEA / 255, green: 0x43 / 255, blue: 0x35 / 255, alpha: 1)
    static let redDeep = NSColor(srgbRed: 0xC5 / 255, green: 0x22 / 255, blue: 0x1F / 255, alpha: 1)
    static let blue = NSColor(srgbRed: 0x1A / 255, green: 0x73 / 255, blue: 0xE8 / 255, alpha: 1)
    static let blueDeep = NSColor(srgbRed: 0x18 / 255, green: 0x5A / 255, blue: 0xBC / 255, alpha: 1)
    static let ink = NSColor(srgbRed: 0x3C / 255, green: 0x40 / 255, blue: 0x43 / 255, alpha: 1)
    static let mist = NSColor(srgbRed: 0xDA / 255, green: 0xDC / 255, blue: 0xE0 / 255, alpha: 1)

    // macOS icon grid: 824pt tile centered on a 1024 canvas.
    static let tile = NSRect(x: 100, y: 100, width: 824, height: 824)
    static let tilePath = NSBezierPath(roundedRect: tile, xRadius: 185, yRadius: 185)

    static func image(_ draw: @escaping () -> Void) -> NSImage {
        NSImage(size: NSSize(width: 1024, height: 1024), flipped: false) { _ in draw(); return true }
    }

    private static func shadow(_ y: CGFloat, _ blur: CGFloat, _ color: NSColor) {
        let s = NSShadow()
        s.shadowOffset = NSSize(width: 0, height: y)
        s.shadowBlurRadius = blur
        s.shadowColor = color
        s.set()
    }

    private static func drawTile() {
        NSGraphicsContext.saveGraphicsState()
        shadow(-10, 24, NSColor.black.withAlphaComponent(0.25))
        NSColor.white.setFill()
        tilePath.fill()
        NSGraphicsContext.restoreGraphicsState()
        NSGradient(starting: .white, ending: NSColor(srgbRed: 0.935, green: 0.94, blue: 0.95, alpha: 1))!
            .draw(in: tilePath, angle: -90)
    }

    private static func drawCentered(_ s: String, font: NSFont, color: NSColor, center: NSPoint, kern: CGFloat = 0) {
        let a = NSAttributedString(string: s, attributes: [.font: font, .foregroundColor: color, .kern: kern])
        let w = a.size().width - kern
        let baseline = center.y - font.capHeight / 2
        a.draw(at: NSPoint(x: center.x - w / 2, y: baseline + font.descender))
    }

    struct Palette { let main: NSColor; let deep: NSColor }
    static let mailPalettes: [String: Palette] = [
        "mail": Palette(main: red, deep: redDeep),
        "mailroom": Palette(main: NSColor(srgbRed: 0x25 / 255, green: 0x63 / 255, blue: 0xEB / 255, alpha: 1),
                            deep: NSColor(srgbRed: 0x1E / 255, green: 0x40 / 255, blue: 0xAF / 255, alpha: 1)),
    ]
    static let calendarPalettes: [String: Palette] = [
        "calendar": Palette(main: blue, deep: blueDeep),
        "dayroom": Palette(main: NSColor(srgbRed: 0xF9 / 255, green: 0x73 / 255, blue: 0x16 / 255, alpha: 1),
                           deep: NSColor(srgbRed: 0xC2 / 255, green: 0x41 / 255, blue: 0x0C / 255, alpha: 1)),
    ]
    /// Which look this build uses (Info.plist HGIcon).
    static var current: String { Bundle.main.object(forInfoDictionaryKey: "HGIcon") as? String ?? "calendar" }

    // MARK: Mail: envelope on white

    static func mail(_ style: String = "mail") -> NSImage {
        let p = mailPalettes[style] ?? mailPalettes["mail"]!
        let red = p.main, redDeep = p.deep
        return image {
            drawTile()
            let body = NSRect(x: 222, y: 296, width: 580, height: 432)
            let bodyPath = NSBezierPath(roundedRect: body, xRadius: 58, yRadius: 58)

            NSGraphicsContext.saveGraphicsState()
            shadow(-10, 22, redDeep.withAlphaComponent(0.35))
            red.setFill()
            bodyPath.fill()
            NSGraphicsContext.restoreGraphicsState()
            NSGradient(starting: red, ending: redDeep)!.draw(in: bodyPath, angle: -90)

            // Lower folds, a shade darker.
            NSGraphicsContext.saveGraphicsState()
            bodyPath.addClip()
            let fold = NSBezierPath()
            fold.move(to: NSPoint(x: body.minX, y: body.minY))
            fold.line(to: NSPoint(x: body.midX, y: body.midY - 30))
            fold.line(to: NSPoint(x: body.maxX, y: body.minY))
            fold.close()
            redDeep.withAlphaComponent(0.45).setFill()
            fold.fill()
            NSGraphicsContext.restoreGraphicsState()

            // Top flap.
            let flap = NSBezierPath()
            flap.move(to: NSPoint(x: body.minX + 72, y: body.maxY - 66))
            flap.line(to: NSPoint(x: body.midX, y: body.midY - 6))
            flap.line(to: NSPoint(x: body.maxX - 72, y: body.maxY - 66))
            flap.lineWidth = 48
            flap.lineCapStyle = .round
            flap.lineJoinStyle = .round
            NSColor.white.setStroke()
            flap.stroke()
        }
    }

    // MARK: Calendar: colored-header page. With a date, shows that day (used live in the Dock).

    static func calendar(date: Date?, style: String = current, blank: Bool = false) -> NSImage {
        let p = calendarPalettes[style] ?? calendarPalettes["calendar"]!
        let blue = p.main, blueDeep = p.deep
        return image {
            drawTile()
            let headerBottom = tile.maxY - 214
            NSGraphicsContext.saveGraphicsState()
            tilePath.addClip()
            let header = NSBezierPath(rect: NSRect(x: tile.minX, y: headerBottom, width: tile.width, height: 214))
            NSGradient(starting: blue, ending: blueDeep)!.draw(in: header, angle: -90)
            NSGraphicsContext.restoreGraphicsState()

            // Binder rings.
            for x in [370.0, 654.0] {
                let ring = NSBezierPath(roundedRect: NSRect(x: x - 20, y: tile.maxY - 64, width: 40, height: 96), xRadius: 20, yRadius: 20)
                NSColor.white.withAlphaComponent(0.92).setFill()
                ring.fill()
            }

            let bodyCenter = NSPoint(x: 512, y: (tile.minY + headerBottom) / 2)
            if let date {
                let f = DateFormatter()
                f.dateFormat = "MMM"
                drawCentered(f.string(from: date).uppercased(), font: .systemFont(ofSize: 104, weight: .bold),
                             color: .white, center: NSPoint(x: 512, y: headerBottom + 92), kern: 10)
                let day = String(Calendar.current.component(.day, from: date))
                drawCentered(day, font: .systemFont(ofSize: 400, weight: .medium), color: ink,
                             center: NSPoint(x: 512, y: bodyCenter.y - 6), kern: -8)
            } else if !blank {
                // Generic month grid with one day picked out.
                let size: CGFloat = 96, gap: CGFloat = 138
                for row in 0..<3 {
                    for col in 0..<4 {
                        let cx = 512 + (CGFloat(col) - 1.5) * gap
                        let cy = bodyCenter.y + (1 - CGFloat(row)) * gap
                        let r = NSRect(x: cx - size / 2, y: cy - size / 2, width: size, height: size)
                        let dot = NSBezierPath(roundedRect: r, xRadius: 26, yRadius: 26)
                        (row == 1 && col == 2 ? blue : mist).setFill()
                        dot.fill()
                    }
                }
            }
        }
    }
}
