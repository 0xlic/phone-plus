// The Paneo mark is two vector layers in a 16 × 16 point grid.
// The menu bar masks are rendered from these paths; the app icon uses icon.png.
import CoreGraphics
import CoreImage
import CoreImage.CIFilterBuiltins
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

// The status light sits in the camera cutout, with a small gap around it.
let cameraCenter = CGPoint(x: 8, y: 12.75)

func cameraRect(radius: CGFloat) -> CGRect {
    CGRect(x: cameraCenter.x - radius, y: cameraCenter.y - radius, width: radius * 2, height: radius * 2)
}

func drawPhone(in context: CGContext, color: CGColor) {
    let bezel = CGMutablePath()
    bezel.addPath(rounded(CGRect(x: 2.625, y: 0.5, width: 10.75, height: 15), radius: 2.5))
    bezel.addPath(rounded(CGRect(x: 4.125, y: 2, width: 7.75, height: 12), radius: 1))
    fill(bezel, with: color, in: context, rule: .evenOdd)

    let notch = rounded(CGRect(x: 5.375, y: 10.5, width: 5.25, height: 4.25), radius: 1.25)
    fill(notch, with: color, in: context)

    // The cutout also crosses the inner edge of the top bezel.
    context.saveGState()
    context.setBlendMode(.clear)
    context.fillEllipse(in: cameraRect(radius: 1.8))
    context.restoreGState()
}

func drawStatusDot(in context: CGContext, color: CGColor) {
    context.setFillColor(color)
    context.fillEllipse(in: cameraRect(radius: 1.35))
}

func writePNG(_ image: CGImage, to url: URL) throws {
    guard let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)
    else { throw CocoaError(.fileWriteUnknown, userInfo: [NSURLErrorKey: url]) }
    CGImageDestinationAddImage(destination, image, nil)
    guard CGImageDestinationFinalize(destination) else {
        throw CocoaError(.fileWriteUnknown, userInfo: [NSURLErrorKey: url])
    }
}

func writePNG(to url: URL, size: Int, drawing: (CGContext) -> Void) throws {
    guard let context = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8,
                                  bytesPerRow: 0, space: sRGB,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
        throw CocoaError(.coderInvalidValue)
    }
    drawing(context)
    guard let image = context.makeImage() else { throw CocoaError(.coderInvalidValue) }
    try writePNG(image, to: url)
}

let sourcePixels = 1024

enum IconError: LocalizedError {
    case invalidSource(URL)
    case resizeFailed(Int)

    var errorDescription: String? {
        switch self {
        case .invalidSource(let url):
            return "Expected a \(sourcePixels)×\(sourcePixels) RGBA PNG at \(url.path)."
        case .resizeFailed(let pixels):
            return "Could not render the \(pixels)×\(pixels) app icon."
        }
    }
}

func hasAlpha(_ image: CGImage) -> Bool {
    switch image.alphaInfo {
    case .premultipliedLast, .premultipliedFirst, .last, .first: return true
    default: return false
    }
}

func generate(from sourceURL: URL, in output: URL) throws {
    let sourcePNG = try Data(contentsOf: sourceURL)
    guard let source = CGImageSourceCreateWithData(sourcePNG as CFData, nil),
          CGImageSourceGetType(source) as String? == UTType.png.identifier,
          CGImageSourceGetCount(source) == 1,
          let master = CGImageSourceCreateImageAtIndex(source, 0, nil),
          master.width == sourcePixels, master.height == sourcePixels,
          let colorSpace = master.colorSpace, colorSpace.model == .rgb, hasAlpha(master)
    else { throw IconError.invalidSource(sourceURL) }

    let iconset = output.appendingPathComponent("AppIcon.iconset", isDirectory: true)
    try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: false)
    let image = CIImage(cgImage: master)
    let context = CIContext()
    let resize = CIFilter.lanczosScaleTransform()
    resize.inputImage = image
    for points in [16, 32, 128, 256, 512] {
        for density in [1, 2] {
            let suffix = density == 2 ? "@2x" : ""
            let file = iconset.appendingPathComponent("icon_\(points)x\(points)\(suffix).png")
            let pixels = points * density
            if pixels == sourcePixels {
                // Keep the original pixels, alpha, and metadata at full resolution.
                try sourcePNG.write(to: file)
                continue
            }
            // Resize each slot directly from the master rather than cascading resizes.
            resize.scale = Float(pixels) / Float(sourcePixels)
            let bounds = CGRect(x: 0, y: 0, width: pixels, height: pixels)
            guard let scaled = resize.outputImage,
                  let rendered = context.createCGImage(scaled, from: bounds, format: .RGBA8, colorSpace: colorSpace)
            else { throw IconError.resizeFailed(pixels) }
            try writePNG(rendered, to: file)
        }
    }

    // Both PNGs are white alpha masks; their colors are applied at runtime.
    let maskSize = 72
    let maskScale = CGFloat(maskSize) / 16
    let layers: [(String, (CGContext, CGColor) -> Void)] = [
        ("status-body.png", drawPhone), ("status-dot.png", drawStatusDot)
    ]
    for (name, drawLayer) in layers {
        try writePNG(to: output.appendingPathComponent(name), size: maskSize) { context in
            context.scaleBy(x: maskScale, y: maskScale)
            drawLayer(context, rgb(0xffffff))
        }
    }
}

// Fit the Settings phone artwork onto the macOS icon grid without stretching it.
func generateDeviceIconset(from source: URL, in output: URL) throws {
    guard let input = CGImageSourceCreateWithURL(source as CFURL, nil),
          let phone = CGImageSourceCreateImageAtIndex(input, 0, nil) else {
        throw CocoaError(.fileReadCorruptFile, userInfo: [NSURLErrorKey: source])
    }
    let iconset = output.appendingPathComponent("DeviceIcon.iconset", isDirectory: true)
    try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: false)
    for points in [16, 32, 128, 256, 512] {
        for density in [1, 2] {
            let suffix = density == 2 ? "@2x" : ""
            let file = iconset.appendingPathComponent("icon_\(points)x\(points)\(suffix).png")
            let pixels = points * density
            try writePNG(to: file, size: pixels) { context in
                let side = CGFloat(pixels)
                let height = side * 0.84
                let width = height * CGFloat(phone.width) / CGFloat(phone.height)
                let artwork = CGRect(x: (side - width) / 2, y: (side - height) / 2, width: width, height: height)
                context.interpolationQuality = .high
                context.addPath(rounded(artwork, radius: width * 0.14))
                context.clip()
                context.draw(phone, in: artwork)
            }
        }
    }
}

let arguments = CommandLine.arguments
let deviceIcon = arguments.count == 4 && arguments[1] == "--device"
if arguments.count != 3 && !deviceIcon {
    fputs("Usage: swift compose_icon.swift [--device] <source-icon.png> <output-directory>\n", stderr)
    exit(64)
}
do {
    let source = URL(fileURLWithPath: arguments[arguments.count - 2])
    let output = URL(fileURLWithPath: arguments[arguments.count - 1], isDirectory: true)
    if deviceIcon { try generateDeviceIconset(from: source, in: output) }
    else { try generate(from: source, in: output) }
} catch {
    fputs("Icon generation failed: \(error.localizedDescription)\n", stderr)
    exit(1)
}
