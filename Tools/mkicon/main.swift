import AppKit

// usage: mkicon mail|calendar|mailroom|dayroom|calendar-today|dayroom-today out.png
let kind = CommandLine.arguments[1]
let out = CommandLine.arguments[2]
let img: NSImage
switch kind {
case "mail", "mailroom": img = IconArt.mail(kind)
case "calendar-today": img = IconArt.calendar(date: Date(), style: "calendar")
case "dayroom-today": img = IconArt.calendar(date: Date(), style: "dayroom")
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
