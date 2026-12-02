import CoreGraphics
import CryptoKit
import Darwin
import Foundation
import ImageIO

private let defaultDirectory = "/Applications/Paneo"
private let launcherExecutable = "paneo-native-launcher"
private let legacyLauncherExecutable = "phone-plus-native-launcher"
private let ownershipKey = "PhonePlusNativeLauncherFormat"
private let ownershipValue = "io.github.0xlic.phone-plus.native-launcher.v1"
private let packageKey = "PhonePlusAndroidPackage"

private let usage = """
Usage:
  paneo-native-installer install --package PACKAGE --name NAME --icon PNG_OR_ICNS [--directory DIR]
  paneo-native-installer remove  --package PACKAGE --name NAME [--directory DIR]

Install or update DIR/NAME.app, or remove it if it was generated for PACKAGE.
DIR defaults to /Applications/Paneo. No phone connection is needed.
"""

private struct InstallerError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

private struct Options {
    enum Action: String { case install, remove }
    let action: Action
    let package: String
    let name: String
    let icon: URL?
    let directory: URL

    var filename: String { name + ".app" }
    var bundleIdentifier: String {
        let prefix = "io.github.0xlic.phone-plus.android"
        // Android permits underscores; macOS bundle IDs do not. A hyphen
        // cannot occur in an Android package, so this mapping is reversible.
        let readable = prefix + "." + package.replacingOccurrences(of: "_", with: "-")
        if readable.utf8.count <= 255 { return readable }
        let hash = SHA256.hash(data: Data(package.utf8)).map { String(format: "%02x", $0) }.joined()
        return prefix + "-hash." + hash
    }

    init(_ arguments: [String]) throws {
        guard let first = arguments.first, let action = Action(rawValue: first) else {
            throw InstallerError("Expected 'install' or 'remove'. Use --help for usage.")
        }
        self.action = action
        let flags = action == .install ? ["--package", "--name", "--directory", "--icon"]
                                      : ["--package", "--name", "--directory"]
        var values = [String: String]()
        var args = arguments.dropFirst().makeIterator()
        while let flag = args.next() {
            guard flags.contains(flag) else { throw InstallerError("Unknown option: \(flag)") }
            guard values[flag] == nil else { throw InstallerError("Duplicate option: \(flag)") }
            guard let value = args.next(), !value.isEmpty else {
                throw InstallerError("Missing value for \(flag). Use --help for usage.")
            }
            values[flag] = value
        }
        guard let package = values["--package"], package.utf8.count <= 255,
              package.range(of: #"\A[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z][A-Za-z0-9_]*)+\z"#,
                            options: .regularExpression) != nil else {
            throw InstallerError("--package must be an Android package name, e.g. com.example.app.")
        }
        guard let name = values["--name"], name.utf8.first != 0x2e,
              name == name.trimmingCharacters(in: .whitespacesAndNewlines),
              !name.unicodeScalars.contains(where: {
                  $0 == "/" || $0 == ":" || CharacterSet.controlCharacters.contains($0)
              }) else {
            throw InstallerError("--name must be a visible file name without slashes, colons, or control characters.")
        }
        if action == .install && values["--icon"] == nil {
            throw InstallerError("--icon is required for install (PNG or ICNS).")
        }
        self.package = package
        self.name = name
        self.icon = values["--icon"].map { Self.fileURL($0) }
        self.directory = Self.fileURL(values["--directory"] ?? defaultDirectory, isDirectory: true)
    }

    private static func fileURL(_ path: String, isDirectory: Bool = false) -> URL {
        URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: isDirectory)
    }
}

private struct Identity: Equatable {
    let device: dev_t
    let inode: ino_t

    init(_ info: stat) {
        device = info.st_dev
        inode = info.st_ino
    }
}

private let directoryFlags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
private let manager = FileManager.default

private func posixError(_ what: String, _ code: Int32 = errno) -> InstallerError {
    InstallerError("\(what): \(String(cString: strerror(code)))")
}

private func status(at parent: Int32, _ name: String, followSymlinks: Bool = false) throws -> stat? {
    var info = stat()
    guard fstatat(parent, name, &info, followSymlinks ? 0 : AT_SYMLINK_NOFOLLOW) == 0 else {
        let code = errno
        if code == ENOENT { return nil }
        throw posixError("Cannot inspect \(name)", code)
    }
    return info
}

private func isType(_ info: stat, _ type: mode_t) -> Bool {
    info.st_mode & S_IFMT == type
}

// Check the exact path without following a symlink at the bundle, Contents or
// plist level. The marker, Android package and macOS bundle ID must all agree.
private func managedBundle(_ options: Options, parent: Int32, filename: String, path: String) throws -> Identity? {
    guard let info = try status(at: parent, filename) else { return nil }
    let conflict = InstallerError("Refusing to change \(path): it is not a Paneo launcher for \(options.package).")
    guard isType(info, S_IFDIR) else { throw conflict }
    let bundle = openat(parent, filename, directoryFlags)
    guard bundle >= 0 else { throw conflict }
    defer { close(bundle) }
    var opened = stat()
    guard fstat(bundle, &opened) == 0, Identity(opened) == Identity(info) else { throw conflict }

    let contents = openat(bundle, "Contents", directoryFlags)
    guard contents >= 0 else { throw conflict }
    defer { close(contents) }
    let plist = openat(contents, "Info.plist", O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    guard plist >= 0 else { throw conflict }
    let handle = FileHandle(fileDescriptor: plist, closeOnDealloc: true)
    var plistInfo = stat()
    guard fstat(plist, &plistInfo) == 0, isType(plistInfo, S_IFREG),
          plistInfo.st_size > 0, plistInfo.st_size <= 65_536,
          let data = try? handle.read(upToCount: 65_537),
          let dict = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any],
          dict[ownershipKey] as? String == ownershipValue,
          dict[packageKey] as? String == options.package,
          dict["CFBundleIdentifier"] as? String == options.bundleIdentifier,
          let executable = dict["CFBundleExecutable"] as? String,
           executable == launcherExecutable || executable == legacyLauncherExecutable,
          dict["CFBundlePackageType"] as? String == "APPL" else { throw conflict }
    return Identity(info)
}

private func tool(_ executable: String, _ args: [String]) throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = args
    process.standardInput = FileHandle.nullDevice
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = pipe
    try process.run()
    let output = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else {
        let detail = String(decoding: output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        throw InstallerError("\(executable) failed (\(process.terminationStatus))\(detail.isEmpty ? "." : ": " + detail)")
    }
}

private func copyLauncher(to destination: URL) throws {
    // argv[0] need not be an executable path (e.g. when found via PATH).
    var size: UInt32 = 0
    _ = _NSGetExecutablePath(nil, &size)
    var path = [CChar](repeating: 0, count: Int(size))
    guard size > 0, _NSGetExecutablePath(&path, &size) == 0 else {
        throw InstallerError("Cannot locate the installer executable.")
    }
    let installer = URL(fileURLWithPath: String(cString: path)).resolvingSymlinksInPath()
    let launcher = installer.deletingLastPathComponent().appendingPathComponent(launcherExecutable)
    guard let info = try status(at: AT_FDCWD, launcher.path, followSymlinks: true),
          isType(info, S_IFREG), access(launcher.path, X_OK) == 0 else {
        throw InstallerError("Missing executable launcher helper: \(launcher.path)")
    }
    // Copy bytes rather than propagating the containing app's quarantine or
    // other xattrs. The complete new bundle is signed below.
    try Data(contentsOf: launcher).write(to: destination, options: .withoutOverwriting)
    guard chmod(destination.path, 0o755) == 0 else { throw posixError("Cannot mark launcher executable") }
}

private func saveSquarePNG(_ image: CGImage, side: Int, at url: URL) throws {
    guard let context = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
        throw InstallerError("Cannot allocate a \(side)×\(side) icon image.")
    }
    let scale = CGFloat(side) / CGFloat(max(image.width, image.height))
    let width = CGFloat(image.width) * scale
    let height = CGFloat(image.height) * scale
    context.interpolationQuality = .high
    context.draw(image, in: CGRect(x: (CGFloat(side) - width) / 2, y: (CGFloat(side) - height) / 2,
                                   width: width, height: height))
    guard let square = context.makeImage(),
          let encoder = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else {
        throw InstallerError("Cannot create PNG representation for the app icon.")
    }
    CGImageDestinationAddImage(encoder, square, nil)
    guard CGImageDestinationFinalize(encoder) else { throw InstallerError("Cannot write \(url.path)") }
}

private func writeIcon(_ input: URL, to output: URL, in stage: URL) throws {
    guard let info = try status(at: AT_FDCWD, input.path, followSymlinks: true), isType(info, S_IFREG) else {
        throw InstallerError("Icon is not a regular file: \(input.path)")
    }
    let data = try Data(contentsOf: input)
    let invalid = InstallerError("Icon must be a valid PNG or ICNS image: \(input.path)")
    guard let source = CGImageSourceCreateWithData(data as CFData, nil),
          let type = CGImageSourceGetType(source) as String?, CGImageSourceGetCount(source) > 0,
          CGImageSourceGetStatus(source) == .statusComplete else { throw invalid }
    if type == "com.apple.icns" {
        guard CGImageSourceCreateImageAtIndex(source, 0, nil) != nil else { throw invalid }
        try data.write(to: output, options: .withoutOverwriting)
        return
    }
    let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                     kCGImageSourceCreateThumbnailWithTransform: true,
                                     kCGImageSourceThumbnailMaxPixelSize: 1024]
    guard type == "public.png",
          let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { throw invalid }
    let iconset = stage.appendingPathComponent("AppIcon.iconset", isDirectory: true)
    try manager.createDirectory(at: iconset, withIntermediateDirectories: false)
    for size in [16, 32, 128, 256, 512] {
        for scale in [1, 2] {
            let suffix = scale == 2 ? "@2x" : ""
            let png = iconset.appendingPathComponent("icon_\(size)x\(size)\(suffix).png")
            try saveSquarePNG(image, side: size * scale, at: png)
        }
    }
    try tool("/usr/bin/iconutil", ["-c", "icns", "-o", output.path, iconset.path])
}

private func buildBundle(_ options: Options, at bundle: URL, in stage: URL) throws {
    guard let icon = options.icon else { throw InstallerError("Missing app icon.") }
    let contents = bundle.appendingPathComponent("Contents", isDirectory: true)
    let bin = contents.appendingPathComponent("MacOS", isDirectory: true)
    let resources = contents.appendingPathComponent("Resources", isDirectory: true)
    try manager.createDirectory(at: bin, withIntermediateDirectories: true)
    try manager.createDirectory(at: resources, withIntermediateDirectories: false)
    try copyLauncher(to: bin.appendingPathComponent(launcherExecutable))
    try writeIcon(icon, to: resources.appendingPathComponent("AppIcon.icns"), in: stage)
    let plist: [String: Any] = [
        "CFBundleName": options.name, "CFBundleDisplayName": options.name,
        "CFBundleIdentifier": options.bundleIdentifier, "CFBundleExecutable": launcherExecutable,
        "CFBundleIconFile": "AppIcon.icns", "CFBundlePackageType": "APPL",
        "CFBundleVersion": "1", "CFBundleShortVersionString": "1.0", "CFBundleInfoDictionaryVersion": "6.0",
        "CFBundleDevelopmentRegion": "en", "LSMinimumSystemVersion": "13.0", "LSUIElement": true,
        ownershipKey: ownershipValue, packageKey: options.package
    ]
    let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
    try data.write(to: contents.appendingPathComponent("Info.plist"), options: .withoutOverwriting)
    // Seal the generated plist and icon as well as the copied Mach-O.
    try tool("/usr/bin/codesign", ["--force", "--sign", "-", bundle.path])
}

private func exclusiveRename(from: Int32, _ source: String, to: Int32, _ destination: String) throws {
    guard renameatx_np(from, source, to, destination, UInt32(RENAME_EXCL)) == 0 else {
        throw posixError("Cannot move \(source) to \(destination)")
    }
}

private func apply(_ options: Options) throws -> String {
    let directory = options.directory
    let target = directory.appendingPathComponent(options.filename, isDirectory: true)
    if try status(at: AT_FDCWD, directory.path) == nil {
        if options.action == .remove { return "Not installed: \(target.path)" }
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
    }
    let parent = open(directory.path, directoryFlags)
    guard parent >= 0 else { throw posixError("Cannot open destination directory \(directory.path)") }
    defer { close(parent) }
    // Serialize cooperating installers without leaving a lock or index file.
    guard flock(parent, LOCK_EX) == 0 else { throw posixError("Cannot lock \(directory.path)") }
    let old = try managedBundle(options, parent: parent, filename: options.filename, path: target.path)
    if options.action == .remove && old == nil { return "Not installed: \(target.path)" }

    var template = Array(directory.appendingPathComponent(".paneo-native.XXXXXX").path.utf8CString)
    guard mkdtemp(&template) != nil else { throw posixError("Cannot stage changes in \(directory.path)") }
    let stage = URL(fileURLWithPath: String(cString: template), isDirectory: true)
    var preserveStage = false
    defer {
        if !preserveStage {
            do { try manager.removeItem(at: stage) }
            catch { fputs("Warning: cannot clean up \(stage.path): \(error.localizedDescription)\n", stderr) }
        }
    }
    let stageFD = open(stage.path, directoryFlags)
    guard stageFD >= 0 else { throw posixError("Cannot open temporary staging directory") }
    defer { close(stageFD) }
    let pending = "New.app", retired = "Previous.app"
    if options.action == .install {
        try buildBundle(options, at: stage.appendingPathComponent(pending, isDirectory: true), in: stage)
    }
    do {
        if let old = old {
            try exclusiveRename(from: parent, options.filename, to: stageFD, retired)
            preserveStage = true
            guard try managedBundle(options, parent: stageFD, filename: retired, path: target.path) == old else {
                throw InstallerError("\(target.path) changed while being managed; no replacement was installed.")
            }
        }
        if options.action == .install {
            try exclusiveRename(from: stageFD, pending, to: parent, options.filename)
        }
    } catch {
        if preserveStage {
            let originalError = error
            do { try exclusiveRename(from: stageFD, retired, to: parent, options.filename) }
            catch {
                let recoveryPath = stage.appendingPathComponent(retired).path
                throw InstallerError("\(originalError.localizedDescription). Earlier item saved at \(recoveryPath); could not restore it: \(error.localizedDescription)")
            }
            preserveStage = false
        }
        throw error
    }
    preserveStage = false
    return "\(options.action == .remove ? "Removed" : "Installed"): \(target.path)"
}

let arguments = Array(CommandLine.arguments.dropFirst())
if arguments.isEmpty || arguments == ["--help"] || arguments == ["install", "--help"] || arguments == ["remove", "--help"] {
    print(usage)
} else {
    do { print(try apply(Options(arguments))) }
    catch {
        fputs("Paneo installer: \(error.localizedDescription)\n", stderr)
        exit(EXIT_FAILURE)
    }
}
