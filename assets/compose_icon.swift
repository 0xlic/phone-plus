// The Phone Plus mark is two vector layers in a 16 × 16 point grid.
// App icons and the two menu bar masks are rendered directly from these paths.
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!

func rgb(_ hex: UInt32, alpha: CGFloat = 1) -> CGColor {
    let channels = [16, 8, 0].map { CGFloat((hex >> $0) & 0xff) / 255 }
    return CGColor(colorSpace: sRGB, components: channels + [alpha])!
}

func rounded(_ rect: CGRect, radius: CGFloat) -> CGPath {
    CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
}

func fill(_ path: CGPath, with color: CGColor, in context: CGContext,
          rule: CGPathFillRule = .winding) {
    context.addPath(path)
    context.setFillColor(color)
    context.fillPath(using: rule)
}

// Use an even-odd cutout for the screen, then join a small notch to the top bezel.
func drawPhone(in context: CGContext, color: CGColor) {
    let bezel = CGMutablePath()
    bezel.addPath(rounded(CGRect(x: 0.625, y: 0.625, width: 8.375, height: 14.75), radius: 2.25))
    bezel.addPath(rounded(CGRect(x: 2.125, y: 2.125, width: 5.375, height: 11.75), radius: 0.875))
    fill(bezel, with: color, in: context, rule: .evenOdd)
    fill(rounded(CGRect(x: 3.375, y: 12.875, width: 2.875, height: 1.5), radius: 0.625),
         with: color, in: context)
}

// Leave a full point of space between the two layers at the menu bar's 16 pt size.
func drawPlus(in context: CGContext, color: CGColor) {
    let plus = CGMutablePath()
    plus.addPath(rounded(CGRect(x: 10, y: 7.125, width: 5.5, height: 1.75), radius: 0.875))
    plus.addPath(rounded(CGRect(x: 11.875, y: 5.25, width: 1.75, height: 5.5), radius: 0.875))
    fill(plus, with: color, in: context)
}

func gradient(_ colors: [CGColor]) -> CGGradient {
    CGGradient(colorsSpace: sRGB, colors: colors as CFArray, locations: nil)!
}

func drawAppIcon(in context: CGContext, size: Int) {
    let scale = CGFloat(size) / 1024
    context.scaleBy(x: scale, y: scale)

    let tile = rounded(CGRect(x: 92, y: 96, width: 840, height: 840), radius: 194)
    context.saveGState()
    // Shadow parameters are in device space, unlike the vector paths.
    context.setShadow(offset: CGSize(width: 0, height: -11 * scale), blur: 25 * scale,
                      color: rgb(0x071a2d, alpha: 0.35))
    fill(tile, with: rgb(0x0b2943), in: context)
    context.restoreGState()

    context.saveGState()
    context.addPath(tile)
    context.clip()
    context.drawLinearGradient(gradient([rgb(0x126e85), rgb(0x0b2943)]),
                               start: CGPoint(x: 235, y: 920), end: CGPoint(x: 800, y: 100),
                               options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    context.drawRadialGradient(gradient([rgb(0x4ce6ce, alpha: 0.27), rgb(0x4ce6ce, alpha: 0)]),
                               startCenter: CGPoint(x: 215, y: 890), startRadius: 0,
                               endCenter: CGPoint(x: 215, y: 890), endRadius: 675, options: [])
    context.addPath(tile)
    context.setStrokeColor(rgb(0xffffff, alpha: 0.18))
    context.setLineWidth(5)
    context.strokePath()
    context.restoreGState()

    // The mark fills about 70% of the tile after its own inset; it remains legible down to 16 px.
    context.translateBy(x: 210, y: 200)
    context.scaleBy(x: 39, y: 39)
    drawPhone(in: context, color: rgb(0xf3fbff))
    drawPlus(in: context, color: rgb(0x91ffe1))
}

func writePNG(to url: URL, size: Int, drawing: (CGContext) -> Void) throws {
    guard let context = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8,
                                  bytesPerRow: 0, space: sRGB,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
        throw CocoaError(.coderInvalidValue)
    }
    drawing(context)
    guard let image = context.makeImage(),
          let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)
    else { throw CocoaError(.fileWriteUnknown, userInfo: [NSURLErrorKey: url]) }
    CGImageDestinationAddImage(destination, image, nil)
    guard CGImageDestinationFinalize(destination) else {
        throw CocoaError(.fileWriteUnknown, userInfo: [NSURLErrorKey: url])
    }
}

func generate(in output: URL) throws {
    let iconset = output.appendingPathComponent("AppIcon.iconset", isDirectory: true)
    try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: false)
    for points in [16, 32, 128, 256, 512] {
        for density in [1, 2] {
            let suffix = density == 2 ? "@2x" : ""
            let file = iconset.appendingPathComponent("icon_\(points)x\(points)\(suffix).png")
            let pixels = points * density
            try writePNG(to: file, size: pixels) { drawAppIcon(in: $0, size: pixels) }
        }
    }
    // The 512 pt @2x entry is also the public 1024 px PNG.
    try FileManager.default.copyItem(at: iconset.appendingPathComponent("icon_512x512@2x.png"),
                                     to: output.appendingPathComponent("icon.png"))

    // Both PNGs are white alpha masks. Their color is applied at runtime; "waves" is the
    // existing resource name for the status-colored layer, even though it now draws a plus.
    let maskSize = 72
    let maskScale = CGFloat(maskSize) / 16
    let layers: [(String, (CGContext, CGColor) -> Void)] = [
        ("status-body.png", drawPhone), ("status-waves.png", drawPlus)
    ]
    for (name, drawLayer) in layers {
        try writePNG(to: output.appendingPathComponent(name), size: maskSize) { context in
            context.scaleBy(x: maskScale, y: maskScale)
            drawLayer(context, rgb(0xffffff))
        }
    }
}

let arguments = CommandLine.arguments
if arguments.count != 2 {
    fputs("Usage: swift compose_icon.swift <output-directory>\n", stderr)
    exit(64)
}
do {
    try generate(in: URL(fileURLWithPath: arguments[1], isDirectory: true))
} catch {
    fputs("Icon generation failed: \(error)\n", stderr)
    exit(1)
}
