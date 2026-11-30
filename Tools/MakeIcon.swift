import AppKit
import Foundation

let folder = URL(fileURLWithPath: CommandLine.arguments[1])
try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
for side in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let px = side * scale
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px,
                                      bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                      colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        let context = NSGraphicsContext(bitmapImageRep: bitmap)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        context.cgContext.scaleBy(x: CGFloat(px) / 128, y: CGFloat(px) / 128)
        let tile = NSBezierPath(roundedRect: NSRect(x: 7, y: 7, width: 114, height: 114), xRadius: 27, yRadius: 27)
        let dark = NSColor(srgbRed: 0.02, green: 0.29, blue: 0.32, alpha: 1)
        let light = NSColor(srgbRed: 0.09, green: 0.50, blue: 0.47, alpha: 1)
        NSGradient(starting: dark, ending: light)!.draw(in: tile, angle: 65)
        NSColor(srgbRed: 0.68, green: 0.87, blue: 0.82, alpha: 1).setFill()
        NSBezierPath(roundedRect: NSRect(x: 32, y: 37, width: 57, height: 62), xRadius: 8, yRadius: 8).fill()
        NSColor(srgbRed: 0.97, green: 0.97, blue: 0.90, alpha: 1).setFill()
        NSBezierPath(roundedRect: NSRect(x: 41, y: 28, width: 57, height: 62), xRadius: 8, yRadius: 8).fill()
        dark.setFill()
        for (y, width) in [(68, 32), (57, 32), (46, 21)] {
            NSBezierPath(roundedRect: NSRect(x: 53, y: y, width: width, height: 4), xRadius: 2, yRadius: 2).fill()
        }
        NSGraphicsContext.restoreGraphicsState()
        let name = "icon_\(side)x\(side)" + (scale == 2 ? "@2x" : "") + ".png"
        try bitmap.representation(using: .png, properties: [:])!.write(to: folder.appendingPathComponent(name))
    }
}
