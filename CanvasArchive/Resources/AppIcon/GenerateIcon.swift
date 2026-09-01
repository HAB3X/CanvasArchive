import AppKit

let size = 1024
let image = NSImage(size: NSSize(width: size, height: size))
image.lockFocus()

let rect = NSRect(x: 0, y: 0, width: size, height: size)
let corner: CGFloat = CGFloat(size) * 0.225   // macOS "squircle" continuous-corner feel
let path = NSBezierPath(roundedRect: rect, xRadius: corner, yRadius: corner)
path.addClip()

let gradient = NSGradient(colors: [
    NSColor(calibratedRed: 0.09, green: 0.36, blue: 0.86, alpha: 1),
    NSColor(calibratedRed: 0.42, green: 0.20, blue: 0.78, alpha: 1)
])
gradient?.draw(in: rect, angle: -60)

let symbolConfig = NSImage.SymbolConfiguration(pointSize: CGFloat(size) * 0.52, weight: .medium)
if let symbol = NSImage(systemSymbolName: "archivebox.fill", accessibilityDescription: nil)?
    .withSymbolConfiguration(symbolConfig) {
    let tinted = NSImage(size: symbol.size)
    tinted.lockFocus()
    NSColor.white.set()
    let symbolRect = NSRect(origin: .zero, size: symbol.size)
    symbol.draw(in: symbolRect)
    symbolRect.fill(using: .sourceAtop)
    tinted.unlockFocus()

    let drawSize = symbol.size
    let origin = NSPoint(x: (CGFloat(size) - drawSize.width) / 2,
                         y: (CGFloat(size) - drawSize.height) / 2 - CGFloat(size) * 0.02)
    tinted.draw(at: origin, from: .zero, operation: .sourceOver, fraction: 1.0)
}

image.unlockFocus()

guard let tiff = image.tiffRepresentation,
      let rep = NSBitmapImageRep(data: tiff),
      let png = rep.representation(using: .png, properties: [:]) else {
    fatalError("failed to render icon")
}

let outPath = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "AppIcon-1024.png"
try png.write(to: URL(fileURLWithPath: outPath))
print("wrote \(outPath)")
