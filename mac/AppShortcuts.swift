import CryptoKit
import Darwin
import Foundation

/// Per-profile launchers managed by Phone Plus, separate from the native installer’s package-only apps.
enum AppShortcuts {
    static var defaultDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Applications", isDirectory: true)
            .appendingPathComponent("Phone Plus", isDirectory: true)
    }

    static var defaultLauncherURL: URL {
        Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/phone-plus-native-launcher")
    }

    static var defaultIconURL: URL? { Bundle.main.url(forResource: "AppIcon", withExtension: "icns") }

    /// An existing mapping is untouched unless refreshing and the generated metadata has changed.
    /// The initial filename is kept on refresh to preserve Finder and Dock references.
    @discardableResult
    static func install(profileID: UUID, package: String, displayName: String, refresh: Bool = false,
                        directory: URL = defaultDirectory, launcherURL: URL = defaultLauncherURL,
                        iconURL: URL? = defaultIconURL) throws -> URL {
        let mapping = try Mapping(profileID, package: package)
        let result: URL? = try withDirectory(directory, create: true) { directory, parent in
            let name = displayLabel(displayName, fallback: package)
            let filename = try existingFilename(mapping, in: directory) ?? mapping.filename(for: name)
            let target = directory.appendingPathComponent(filename, isDirectory: true)
            let installed = try ownedBundle(mapping, at: parent, filename)
            if installed != nil, !refresh { return target }

            // Copy bytes rather than copying signatures/resource xattrs from the host app.
            let launcher = try Data(contentsOf: launcherURL)
            // codesign can also sign non-native files; reject an accidental script or empty helper.
            switch Array(launcher.prefix(4)) {
            case [0xcf, 0xfa, 0xed, 0xfe], [0xca, 0xfe, 0xba, 0xbe], [0xca, 0xfe, 0xba, 0xbf]: break
            default: throw Failure("The Phone Plus app shortcut helper is not a Mach-O executable.")
            }
            let icon = try iconURL.map { try Data(contentsOf: $0) }
            let launcherHash = digest(launcher), iconHash = icon.map(digest) ?? ""
            if let installed, installed.name == name, installed.launcherHash == launcherHash,
               installed.iconHash == iconHash { return target }

            try withStage(in: directory, parent: parent) { stage, stageFD, preserve in
                let pending = "Shortcut.app"
                try build(mapping, name: name, launcher: launcher, launcherHash: launcherHash,
                          icon: icon, iconHash: iconHash, at: stage.appendingPathComponent(pending, isDirectory: true))
                guard let staged = try ownedBundle(mapping, at: stageFD, pending) else {
                    throw Failure("The staged app shortcut is missing.")
                }
                if let installed {
                    // True replacement: the destination never disappears while refreshing.
                    guard try ownedBundle(mapping, at: parent, filename)?.identity == installed.identity else {
                        throw conflict(filename)
                    }
                    try rename(stageFD, pending, parent, filename, flags: UInt32(RENAME_SWAP))
                    preserve = true
                    guard (try? ownedBundle(mapping, at: stageFD, pending)?.identity) == installed.identity else {
                        // A non-cooperating writer raced the swap. Never delete the displaced item.
                        if (try? identity(at: parent, filename)) == staged.identity,
                           (try? rename(stageFD, pending, parent, filename, flags: UInt32(RENAME_SWAP))) != nil {
                            preserve = false
                            throw conflict(filename)
                        }
                        throw recoveryError(stage, pending)
                    }
                    preserve = false
                } else {
                    try rename(stageFD, pending, parent, filename, flags: UInt32(RENAME_EXCL))
                }
            }
            return target
        }
        guard let result else { throw Failure("Could not create the app shortcuts folder.") }
        return result
    }

    /// Removes only a matching managed mapping. Missing directory/shortcut is a no-op.
    @discardableResult
    static func remove(profileID: UUID, package: String, directory: URL = defaultDirectory) throws -> Bool {
        let mapping = try Mapping(profileID, package: package)
        return try withDirectory(directory, create: false) { directory, parent in
            guard let filename = try existingFilename(mapping, in: directory),
                  let installed = try ownedBundle(mapping, at: parent, filename) else { return false }
            try withStage(in: directory, parent: parent) { stage, stageFD, preserve in
                let retired = "Previous.app"
                try rename(parent, filename, stageFD, retired, flags: UInt32(RENAME_EXCL))
                preserve = true
                guard (try? ownedBundle(mapping, at: stageFD, retired)?.identity) == installed.identity else {
                    if (try? rename(stageFD, retired, parent, filename, flags: UInt32(RENAME_EXCL))) != nil {
                        preserve = false
                        throw conflict(filename)
                    }
                    throw recoveryError(stage, retired)
                }
                preserve = false
            }
            return true
        } ?? false
    }

    private struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    private struct Mapping {
        let profile: String
        let package: String
        let hash: String

        init(_ profileID: UUID, package: String) throws {
            guard AndroidAppLaunch.isValidPackage(package) else { throw Failure("Invalid Android package name.") }
            self.profile = profileID.uuidString.lowercased()
            self.package = package
            self.hash = AppShortcuts.digest(Data((profile + "\n" + package).utf8))
        }

        var suffix: String { " [\(hash.prefix(16))].app" }
        var bundleID: String { "io.github.0xlic.phone-plus.mapping.\(hash)" }

        func filename(for displayName: String) -> String {
            let label = displayName.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
            let visible = String(label.drop(while: { $0 == "." || $0.isWhitespace }))
            return AppShortcuts.limited(visible.isEmpty ? "Android app" : visible, bytes: 120) + suffix
        }
    }

    private struct Identity: Equatable {
        let device: dev_t
        let inode: ino_t
        init(_ info: stat) { device = info.st_dev; inode = info.st_ino }
    }

    private struct Installed {
        let identity: Identity
        let name: String?
        let launcherHash: String?
        let iconHash: String?
    }

    private static let markerKey = "PhonePlusMappingFormat"
    private static let markerValue = "io.github.0xlic.phone-plus.profile-mapping.v1"
    private static let profileKey = "PhonePlusProfileID"
    private static let packageKey = "PhonePlusAndroidPackage"
    private static let launcherHashKey = "PhonePlusMappingLauncherSHA256"
    private static let iconHashKey = "PhonePlusMappingIconSHA256"
    private static let executable = "phone-plus-native-launcher"
    private static let fm = FileManager.default
    private static let directoryFlags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func limited(_ input: String, bytes: Int) -> String {
        var result = "", length = 0
        for scalar in input.unicodeScalars {
            length += String(scalar).utf8.count
            if length > bytes { break }
            result.unicodeScalars.append(scalar)
        }
        return result
    }

    private static func displayLabel(_ input: String, fallback: String) -> String {
        let cleaned = input.components(separatedBy: .controlCharacters).joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return limited(cleaned.isEmpty ? fallback : cleaned, bytes: 512)
    }

    private static func posix(_ message: String, _ code: Int32 = errno) -> Failure {
        Failure("\(message): \(String(cString: strerror(code)))")
    }

    private static func conflict(_ name: String) -> Failure {
        Failure("Refusing to change \(name): it does not match this Phone Plus app shortcut.")
    }

    private static func recoveryError(_ stage: URL, _ item: String) -> Failure {
        Failure("The destination changed while being managed. The displaced item was preserved at \(stage.appendingPathComponent(item).path).")
    }

    private static func info(at parent: Int32, _ filename: String) throws -> stat? {
        var status = stat()
        guard fstatat(parent, filename, &status, AT_SYMLINK_NOFOLLOW) == 0 else {
            let code = errno
            if code == ENOENT { return nil }
            throw posix("Could not inspect \(filename)", code)
        }
        return status
    }

    private static func identity(at parent: Int32, _ filename: String) throws -> Identity? {
        try info(at: parent, filename).map(Identity.init)
    }

    private static func ownedBundle(_ mapping: Mapping, at parent: Int32, _ filename: String) throws -> Installed? {
        guard let status = try info(at: parent, filename) else { return nil }
        let error = conflict(filename)
        guard status.st_mode & S_IFMT == S_IFDIR, status.st_uid == geteuid() else { throw error }
        let bundle = openat(parent, filename, directoryFlags)
        guard bundle >= 0 else { throw error }
        defer { close(bundle) }
        var opened = stat()
        let identity = Identity(status)
        guard fstat(bundle, &opened) == 0, Identity(opened) == identity else { throw error }
        let contents = openat(bundle, "Contents", directoryFlags)
        guard contents >= 0 else { throw error }
        defer { close(contents) }
        let plist = openat(contents, "Info.plist", O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard plist >= 0 else { throw error }
        let handle = FileHandle(fileDescriptor: plist, closeOnDealloc: true)
        var plistStatus = stat()
        guard fstat(plist, &plistStatus) == 0, plistStatus.st_mode & S_IFMT == S_IFREG,
              plistStatus.st_size > 0, plistStatus.st_size <= 65_536,
              let data = try? handle.read(upToCount: 65_537), data.count <= 65_536,
              let p = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any],
              p[markerKey] as? String == markerValue, p[profileKey] as? String == mapping.profile,
              p[packageKey] as? String == mapping.package, p["CFBundleIdentifier"] as? String == mapping.bundleID,
              p["CFBundlePackageType"] as? String == "APPL", p["CFBundleExecutable"] as? String == executable else {
            throw error
        }
        return Installed(identity: identity, name: p["CFBundleDisplayName"] as? String,
                         launcherHash: p[launcherHashKey] as? String, iconHash: p[iconHashKey] as? String)
    }

    private static func existingFilename(_ mapping: Mapping, in directory: URL) throws -> String? {
        let names = try fm.contentsOfDirectory(atPath: directory.path).filter { $0.lowercased().hasSuffix(mapping.suffix) }
        guard names.count <= 1 else { throw Failure("Multiple items match this Phone Plus shortcut in \(directory.path).") }
        return names.first
    }

    private static func withDirectory<T>(_ requested: URL, create: Bool, _ body: (URL, Int32) throws -> T) throws -> T? {
        guard requested.isFileURL else { throw Failure("The app shortcuts folder must be a local file path.") }
        let directory = requested.standardizedFileURL
        if try info(at: AT_FDCWD, directory.path) == nil {
            guard create else { return nil }
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        let parent = open(directory.path, directoryFlags)
        guard parent >= 0 else { throw posix("Could not open app shortcuts folder \(directory.path)") }
        defer { close(parent) }
        // Directory flock serializes cooperating Phone Plus processes without leaving lockfiles.
        guard flock(parent, LOCK_EX) == 0 else { throw posix("Could not lock app shortcuts folder") }
        return try body(directory, parent)
    }

    private static func withStage(in directory: URL, parent: Int32, _ body: (URL, Int32, inout Bool) throws -> Void) throws {
        var template = Array(directory.appendingPathComponent(".phone-plus-mapping.XXXXXX").path.utf8CString)
        guard mkdtemp(&template) != nil else { throw posix("Could not stage app shortcut") }
        let stage = URL(fileURLWithPath: String(cString: template), isDirectory: true)
        let filename = stage.lastPathComponent
        let fd = openat(parent, filename, directoryFlags)
        guard fd >= 0 else { throw posix("The app shortcuts folder changed while staging") }
        defer { close(fd) }
        var status = stat()
        guard fstat(fd, &status) == 0 else { throw posix("Could not inspect the staging folder") }
        let stagedIdentity = Identity(status)
        guard try identity(at: AT_FDCWD, stage.path) == stagedIdentity else {
            throw Failure("The app shortcuts folder changed while staging.")
        }
        var preserve = false
        defer {
            if !preserve, (try? identity(at: AT_FDCWD, stage.path)) == stagedIdentity {
                try? fm.removeItem(at: stage)
            }
        }
        try body(stage, fd, &preserve)
    }

    private static func rename(_ source: Int32, _ from: String, _ destination: Int32, _ to: String, flags: UInt32) throws {
        guard renameatx_np(source, from, destination, to, flags) == 0 else { throw posix("Could not move \(from) to \(to)") }
    }

    private static func build(_ mapping: Mapping, name: String, launcher: Data, launcherHash: String,
                              icon: Data?, iconHash: String, at bundle: URL) throws {
        let contents = bundle.appendingPathComponent("Contents", isDirectory: true)
        let binaries = contents.appendingPathComponent("MacOS", isDirectory: true)
        try fm.createDirectory(at: binaries, withIntermediateDirectories: true)
        let binary = binaries.appendingPathComponent(executable)
        try launcher.write(to: binary, options: .withoutOverwriting)
        guard chmod(binary.path, 0o755) == 0 else { throw posix("Could not mark the app shortcut executable") }
        var plist: [String: Any] = [
            "CFBundleName": name, "CFBundleDisplayName": name, "CFBundlePackageType": "APPL",
            "CFBundleIdentifier": mapping.bundleID, "CFBundleExecutable": executable,
            "CFBundleVersion": "1", "CFBundleShortVersionString": "1.0", "CFBundleInfoDictionaryVersion": "6.0",
            "CFBundleDevelopmentRegion": "en", "LSMinimumSystemVersion": "13.0", "LSUIElement": true,
            markerKey: markerValue, profileKey: mapping.profile, packageKey: mapping.package,
            launcherHashKey: launcherHash, iconHashKey: iconHash
        ]
        if let icon {
            let resources = contents.appendingPathComponent("Resources", isDirectory: true)
            try fm.createDirectory(at: resources, withIntermediateDirectories: false)
            try icon.write(to: resources.appendingPathComponent("AppIcon.icns"), options: .withoutOverwriting)
            plist["CFBundleIconFile"] = "AppIcon.icns"
        }
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try data.write(to: contents.appendingPathComponent("Info.plist"), options: .withoutOverwriting)

        // The copied helper's original signature cannot seal the new plist and icon.
        let signer = Process()
        let output = Pipe()
        signer.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        signer.arguments = ["--force", "--sign", "-", bundle.path]
        signer.standardInput = FileHandle.nullDevice
        signer.standardOutput = output
        signer.standardError = output
        try signer.run()
        let detail = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        signer.waitUntilExit()
        guard signer.terminationStatus == 0 else { throw Failure("Could not sign the app shortcut: \(detail)") }
    }
}
