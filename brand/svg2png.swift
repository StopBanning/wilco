// svg2png.swift icon.svg out.png size: draws an SVG into a square PNG with the margin of a macOS app icon (make-app.sh).
import AppKit
let a = CommandLine.arguments
guard let img = NSImage(contentsOfFile: a[1]) else { print("cannot read svg"); exit(1) }
let n = Int(a[3])!
let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: n, pixelsHigh: n, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
let m = Double(n) * 0.09; img.draw(in: NSRect(x: m, y: m, width: Double(n) - 2 * m, height: Double(n) - 2 * m))   // the margin macOS icons have; NSGraphicsContext.restoreGraphicsState()
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: a[2]))
