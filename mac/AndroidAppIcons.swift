import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Reads Android-rendered launcher icons without parsing APKs or installing an Android app.
enum AndroidAppIcons {
    typealias ADBCommand = ([String], TimeInterval) -> (code: Int32, out: String)?
    static let batchSize = 8

    static func fetch(_ packages: [String], serial: String, command: ADBCommand,
                      helper: URL? = Bundle.main.url(forResource: "android-icon-reader", withExtension: "jar")) -> [String: Data] {
        let packages = Array(Set(packages.filter(AndroidAppLaunch.isValidPackage)).sorted().prefix(batchSize))
        guard !packages.isEmpty, let helper else { return [:] }
        let remote = "/data/local/tmp/phone-plus-icons-\(UUID().uuidString.lowercased()).jar"
        let prefix = ["-s", serial]
        defer { _ = command(prefix + ["shell", "rm", "-f", remote], 3) }
        guard command(prefix + ["push", helper.path, remote], 8)?.code == 0,
              command(prefix + ["shell", "chmod", "400", remote], 5)?.code == 0,
              let result = command(prefix + ["shell", "-T", "CLASSPATH=" + remote, "app_process", "/", "com.lichen.phoneplus.IconReader"] + packages, 12),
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
            func length(_ size: Int) -> Data {
                var value = UInt32(size).bigEndian
                return withUnsafeBytes(of: &value) { Data($0) }
            }
            var icon = Data("icns".utf8)
            icon.append(length(png.count + 16))
            icon.append(Data((width == 128 ? "ic07" : "ic08").utf8))
            icon.append(length(png.count + 8))
            icon.append(png)
            icons[package] = icon
        }
        return icons
    }

    static func cachedIcon(profileID: UUID, package: String) -> URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("phone-plus/android-icons", isDirectory: true)
            .appendingPathComponent(profileID.uuidString, isDirectory: true)
            .appendingPathComponent(package + ".icns")
    }
}
