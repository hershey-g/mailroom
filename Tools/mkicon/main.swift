import AppKit

// usage: mkicon mail|calendar|mailroom|dayroom|calendar-today|dayroom-today out.png
//        mkicon dayroom@2026-12-13@de_DE out.png   (a given date and locale, to check the date layout)
let kind = CommandLine.arguments[1]
let out = CommandLine.arguments[2]
let img: NSImage
switch kind {
case "mail", "mailroom": img = IconArt.mail(kind)
case "calendar-today": img = IconArt.calendar(date: Date(), style: "calendar")
case "dayroom-today": img = IconArt.calendar(date: Date(), style: "dayroom")
case let k where k.contains("@"):
    let parts = k.split(separator: "@").map(String.init)
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.dateFormat = "yyyy-MM-dd"
    img = IconArt.calendar(date: f.date(from: parts[1])!, style: parts[0],
                           locale: parts.count > 2 ? Locale(identifier: parts[2]) : .autoupdatingCurrent)
case let k where k.hasSuffix("-blank"): img = IconArt.calendar(date: nil, style: String(k.dropLast(6)), blank: true)
default: img = IconArt.calendar(date: nil, style: kind)
}
let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1024, pixelsHigh: 1024, bitsPerSample: 8,
                           samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                           bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
img.draw(in: NSRect(x: 0, y: 0, width: 1024, height: 1024))
NSGraphicsContext.restoreGraphicsState()
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
