import Foundation
import ImageIO
import UniformTypeIdentifiers

enum AndroidShellHelper {
    typealias ADBCommand = ([String], TimeInterval) -> (code: Int32, out: String)?

    static func run(_ entryPoint: String, arguments: [String] = [], serial: String, command: ADBCommand,
                    helper: URL? = Bundle.main.url(forResource: "android-icon-reader", withExtension: "jar"))
        -> (code: Int32, out: String)? {
        guard let helper else { return nil }
        let remote = "/data/local/tmp/paneo-icons-\(UUID().uuidString.lowercased()).jar"
        let prefix = ["-s", serial]
        defer { _ = command(prefix + ["shell", "rm", "-f", remote], 3) }
        guard command(prefix + ["push", helper.path, remote], 8)?.code == 0,
              command(prefix + ["shell", "chmod", "400", remote], 5)?.code == 0,
              let result = command(prefix + ["shell", "-T", "CLASSPATH=" + remote, "app_process", "/", entryPoint] + arguments, 12) else { return nil }
        return result
    }
}

/// Reads Android-rendered launcher icons without parsing APKs or installing an Android app.
enum AndroidAppIcons {
    typealias ADBCommand = AndroidShellHelper.ADBCommand
    static let batchSize = 8

    static func fetch(_ packages: [String], serial: String, command: ADBCommand,
                      helper: URL? = Bundle.main.url(forResource: "android-icon-reader", withExtension: "jar")) -> [String: Data] {
        let packages = Array(Set(packages.filter(AndroidAppLaunch.isValidPackage)).sorted().prefix(batchSize))
        guard !packages.isEmpty, let helper else { return [:] }
        guard let result = AndroidShellHelper.run("com.lichen.paneo.IconReader", arguments: packages,
                                                  serial: serial, command: command, helper: helper),
              result.code == 0 else {
            log("Couldn’t read Android launcher icons for \(packages.count) app(s)")
            return [:]
        }
        let icons = parse(result.out, packages: Set(packages))
        if icons.count < packages.count { log("Read \(icons.count) of \(packages.count) Android launcher icons") }
        return icons
    }

    /// Each ICNS holds one native-size PNG representation (`ic07`/`ic08`).
    static func parse(_ output: String, packages: Set<String>) -> [String: Data] {
        var icons: [String: Data] = [:]
        for line in output.split(whereSeparator: \.isNewline) {
            let fields = line.split(separator: "\t", maxSplits: 1)
            guard fields.count == 2 else { continue }
            let package = String(fields[0])
            guard packages.contains(package), icons[package] == nil, fields[1].utf8.count <= 400_000,
                  let png = Data(base64Encoded: String(fields[1])),
                  let source = CGImageSourceCreateWithData(png as CFData, nil),
                  CGImageSourceGetType(source) == UTType.png.identifier as CFString,
                  let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
                  let width = properties[kCGImagePropertyPixelWidth as String] as? Int,
                  (width == 128 || width == 256), properties[kCGImagePropertyPixelHeight as String] as? Int == width,
                  CGImageSourceCreateImageAtIndex(source, 0, nil) != nil else { continue }
            icons[package] = wrapPNG(png, width: width)
        }
        return icons
    }

    /// Adjust only the alpha at the corners of Android artwork. Keep the raw download in
    /// the cache so the mask can be changed without asking the phone for the icon again.
    static func roundedForMac(_ icon: Data) -> Data {
        guard icon.count > 16, icon.count <= 300_016 else { return icon }
        let header = Array(icon.prefix(16))
        func length(at offset: Int) -> Int {
            header[offset..<(offset + 4)].reduce(0) { ($0 << 8) | Int($1) }
        }
        guard header[0..<4].elementsEqual("icns".utf8), length(at: 4) == icon.count,
              length(at: 12) == icon.count - 8 else { return icon }
        let size: Int
        switch String(decoding: header[8..<12], as: UTF8.self) {
        case "ic07": size = 128
        case "ic08": size = 256
        default: return icon
        }
        let png = Data(icon.dropFirst(16))
        guard let source = CGImageSourceCreateWithData(png as CFData, nil),
              CGImageSourceGetType(source) == UTType.png.identifier as CFString,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
              properties[kCGImagePropertyPixelWidth as String] as? Int == size,
              properties[kCGImagePropertyPixelHeight as String] as? Int == size,
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return icon }
        let space = image.colorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? CGColorSpace(name: CGColorSpace.sRGB)!
        guard let bitmap = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8,
                                     bytesPerRow: size * 4, space: space,
                                     bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
              let data = bitmap.data else { return icon }
        bitmap.setBlendMode(.copy)
        bitmap.draw(image, in: CGRect(x: 0, y: 0, width: size, height: size))
        let pixels = data.bindMemory(to: UInt8.self, capacity: size * size * 4)
        // The tested full-bleed silhouette has a radius of about 58 px at 256 px.
        let radius = Double(size) * (58.0 / 256)
        let corner = Int(radius.rounded(.up))
        var changed = false
        for y in 0..<corner {
            for x in 0..<corner {
                let distance = hypot(radius - Double(x) - 0.5, radius - Double(y) - 0.5)
                let coverage = Int((max(0, min(1, radius + 0.5 - distance)) * 255).rounded())
                if coverage == 255 { continue }
                for row in [y, size - 1 - y] {
                    for column in [x, size - 1 - x] {
                        let offset = (row * size + column) * 4
                        let alpha = Int(pixels[offset + 3])
                        // Clamp instead of multiplying so reapplying the mask is idempotent.
                        guard alpha > coverage else { continue }
                        for channel in 0..<3 {
                            let color = Int(pixels[offset + channel])
                            pixels[offset + channel] = UInt8((color * coverage + alpha / 2) / alpha)
                        }
                        pixels[offset + 3] = UInt8(coverage)
                        changed = true
                    }
                }
            }
        }
        let output = NSMutableData()
        guard changed, let rounded = bitmap.makeImage(),
              let destination = CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil) else { return icon }
        CGImageDestinationAddImage(destination, rounded, nil)
        guard CGImageDestinationFinalize(destination) else { return icon }
        return wrapPNG(output as Data, width: size)
    }

    private static func wrapPNG(_ png: Data, width: Int) -> Data {
        func length(_ size: Int) -> Data {
            var value = UInt32(size).bigEndian
            return withUnsafeBytes(of: &value) { Data($0) }
        }
        var icon = Data("icns".utf8)
        icon.append(length(png.count + 16))
        icon.append(Data((width == 128 ? "ic07" : "ic08").utf8))
        icon.append(length(png.count + 8))
        icon.append(png)
        return icon
    }

    static func cachedIcon(profileID: UUID, package: String) -> URL {
        // Keep the pre-Paneo cache path so existing icons are reused without migration.
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("phone-plus/android-icons", isDirectory: true)
            .appendingPathComponent(profileID.uuidString, isDirectory: true)
            .appendingPathComponent(package + ".icns")
    }
}
