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

    /// Draws a one-line label centered on `center` (by cap height, like drawCentered), shrinking it (font and
    /// tracking together) when it is wider than maxWidth, and keeping its ink between `low` and `high`:
    /// weekday and month names in some scripts (Khmer, Burmese) stack far above or below Latin capitals.
    private static func drawLabel(_ s: String, size: CGFloat, weight: NSFont.Weight, color: NSColor, kern: CGFloat,
                                  center: NSPoint, maxWidth: CGFloat, low: CGFloat, high: CGFloat) {
        func line(_ scale: CGFloat) -> (NSAttributedString, NSFont, CGFloat, CGRect) {
            let font = NSFont.systemFont(ofSize: size * scale, weight: weight)
            let a = NSAttributedString(string: s, attributes: [.font: font, .foregroundColor: color, .kern: kern * scale])
            let ink = CTLineGetBoundsWithOptions(CTLineCreateWithAttributedString(a), .useGlyphPathBounds)
            return (a, font, a.size().width - kern * scale, ink)   // ink is relative to the baseline
        }
        var (a, font, width, ink) = line(1)
        var scale: CGFloat = 1
        if width > maxWidth { scale = maxWidth / width; (a, font, width, ink) = line(scale) }
        var baseline = center.y - font.capHeight / 2
        if ink.height > high - low {
            scale *= (high - low) / ink.height
            (a, font, width, ink) = line(scale)
            baseline = (low + high) / 2 - ink.midY
        } else if baseline + ink.minY < low {
            baseline = low - ink.minY
        } else if baseline + ink.maxY > high {
            baseline = high - ink.maxY
        }
        a.draw(at: NSPoint(x: center.x - width / 2, y: baseline + font.descender))
    }

    /// The icon's three labels for a date: abbreviated weekday and month in the user's language, uppercased,
    /// without a trailing abbreviation dot ("SO." becomes "SO"), and the day of the month. The weekday is
    /// kept narrower than the band (maxWidth 520) so the Dock's badge corner stays clear.
    static func dateLabels(_ date: Date, locale: Locale = .autoupdatingCurrent) -> (weekday: String, day: String, month: String) {
        let f = DateFormatter()
        f.locale = locale
        f.calendar = Calendar.current   // the same calendar as the day number
        func label(_ format: String) -> String {
            f.dateFormat = format   // stand-alone forms: the label isn't part of a longer date
            var s = f.string(from: date).uppercased(with: locale)
            while s.hasSuffix(".") { s.removeLast() }
            return s
        }
        return (label("ccc"), String(Calendar.current.component(.day, from: date)), label("LLL"))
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
    /// This app's Dock-icon colors, for UI that should match the icon (the window's tinted title bar).
    static func palette(calendar: Bool, style: String = current) -> Palette {
        calendar ? calendarPalettes[style] ?? calendarPalettes["calendar"]! : mailPalettes[style] ?? mailPalettes["mail"]!
    }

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

    static func calendar(date: Date?, style: String = current, blank: Bool = false, locale: Locale = .autoupdatingCurrent) -> NSImage {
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
                // Weekday in the band, the day large, the month small under it. Same layout, sizes and
                // colors as Tools/DateTile/DateTile.m (the Dock tile while the app is closed): change both.
                let t = dateLabels(date, locale: locale)
                drawLabel(t.weekday, size: 112, weight: .bold, color: .white, kern: 5,
                          center: NSPoint(x: 512, y: headerBottom + 80), maxWidth: 520,
                          low: headerBottom + 18, high: tile.maxY - 56)
                drawCentered(t.day, font: .systemFont(ofSize: 360, weight: .medium), color: ink,
                             center: NSPoint(x: 512, y: 458), kern: -10)
                drawLabel(t.month, size: 80, weight: .semibold, color: blueDeep, kern: 6,
                          center: NSPoint(x: 512, y: 224), maxWidth: 560, low: tile.minY + 36, high: 306)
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
