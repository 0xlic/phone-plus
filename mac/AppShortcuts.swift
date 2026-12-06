import CryptoKit
import Darwin
import Foundation

/// Per-profile launchers managed by Paneo, separate from the native installer’s package-only apps.
enum AppShortcuts {
    static var defaultApplications: URL {
        fm.homeDirectoryForCurrentUser.appendingPathComponent("Applications", isDirectory: true)
    }

    static var defaultStorage: URL {
        fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Paneo/Shortcuts.noindex", isDirectory: true)
    }

    /// The stable Finder link, not the directory into which bundles are written.
    static var defaultDirectory: URL { defaultApplications.appendingPathComponent(linkName, isDirectory: true) }

    static var devicesDirectory: URL {
        defaultApplications.appendingPathComponent("Paneo Devices", isDirectory: true)
    }

    static func syncDevices(_ names: [UUID: String], directory: URL = devicesDirectory,
                            launcherURL: URL = defaultLauncherURL, iconURL: URL? = deviceIconURL) throws {
        try withManagedRoot(directory, create: !names.isEmpty) { parent in
            var firstError: Error?
            for filename in try appFilenames(at: parent) {
                do {
                    guard let installed = try ownedBundle(nil, at: parent, filename),
                          installed.mapping.package == nil, names[installed.mapping.profileID] == nil else { continue }
                    try retireBundle(installed, in: directory, parent: parent)
                } catch { if firstError == nil { firstError = error } }
            }
            for (id, name) in names.sorted(by: { $0.key.uuidString < $1.key.uuidString }) {
                do {
                    try install(Mapping(id, package: nil), displayName: name, refresh: true,
                                in: directory, parent: parent, launcherURL: launcherURL, iconURL: nil, fallbackIconURL: iconURL)
                } catch { if firstError == nil { firstError = error } }
            }
            if let firstError { throw firstError }
        }
    }

    static func directory(for profileID: UUID, storage: URL = defaultStorage) -> URL {
        storage.appendingPathComponent(profileFolderName(profileID), isDirectory: true)
    }

    /// Reconcile persisted mappings, then publish only the active profile under ~/Applications.
    /// Without a package snapshot, only mappings for deleted profiles are treated as obsolete.
    static func activate(profileID: UUID?, savedProfiles: Set<UUID>, savedPackages: [UUID: Set<String>]? = nil,
                         applications: URL = defaultApplications, storage: URL = defaultStorage) throws {
        let active = profileID.flatMap { savedProfiles.contains($0) ? $0 : nil }
        func wanted(_ mapping: Mapping) -> Bool {
            guard let package = mapping.package, savedProfiles.contains(mapping.profileID) else { return false }
            return savedPackages.map { $0[mapping.profileID]?.contains(package) == true } ?? true
        }
        var firstError: Error?
        func attempt(_ work: () throws -> Void) {
            do { try work() } catch { if firstError == nil { firstError = error } }
        }
        attempt {
            try reconcileStorage(at: storage, savedProfiles: savedProfiles, wanted: wanted)
        }
        try withManagedRoot(applications, create: active != nil) { parent in
            attempt { try migratePaneoDirectory(in: applications, parent: parent, storage: storage, wanted: wanted) }
            if let active {
                _ = try withProfileDirectory(active, storage: storage, create: true) { target, _ in
                    try publishLink(to: target, in: applications, parent: parent, storage: storage)
                }
            } else {
                try publishLink(to: nil, in: applications, parent: parent, storage: storage)
            }
        }
        if let firstError { throw firstError }
    }

    /// Retire only validated bundles belonging to the removed profile; leave arbitrary files alone.
    static func removeProfile(profileID: UUID, storage: URL = defaultStorage) throws {
        try withManagedRoot(storage, create: false) { parent in
            try reconcileProfile(profileID, at: storage, parent: parent, removeDirectory: true, wanted: { _ in false })
        }
    }

    static var defaultLauncherURL: URL {
        Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/\(executable)")
    }

    private static var deviceIconURL: URL? { Bundle.main.url(forResource: "DeviceIcon", withExtension: "icns") }

    static var defaultIconURL: URL? { paneoIconURL }

    /// Refresh updates an existing shortcut and its filename. A legacy hash-suffixed name is
    /// migrated even without refresh. Use `iconURL` for a new icon: if it can't be read, reuse
    /// the installed icon before trying `fallbackIconURL`. Pass a nil fallback to skip the default.
    @discardableResult
    static func install(profileID: UUID, package: String, displayName: String, refresh: Bool = false,
                        directory: URL? = nil, launcherURL: URL = defaultLauncherURL,
                        iconURL: URL? = nil, fallbackIconURL: URL? = defaultIconURL) throws -> URL {
        let mapping = try Mapping(profileID, package: package)
        let result: URL? = try withShortcutDirectory(profileID, explicit: directory, create: true) { directory, parent in
            try install(mapping, displayName: displayName, refresh: refresh, in: directory, parent: parent,
                        launcherURL: launcherURL, iconURL: iconURL, fallbackIconURL: fallbackIconURL)
        }
        guard let result else { throw Failure("Could not create the app shortcuts folder.") }
        return result
    }

    @discardableResult
    private static func install(_ mapping: Mapping, displayName: String, refresh: Bool, in directory: URL, parent: Int32,
                                launcherURL: URL, iconURL: URL?, fallbackIconURL: URL?) throws -> URL {
        let installed = try existingBundle(mapping, at: parent)
        let fallback = mapping.package ?? "Phone"
        let requestedName = displayLabel(displayName, fallback: fallback)
        if let installed, !refresh, !installed.filename.lowercased().hasSuffix(mapping.legacySuffix) {
            return directory.appendingPathComponent(installed.filename, isDirectory: true)
        }
        let previousName = installed?.name.map { displayLabel($0, fallback: fallback) }
        let name = refresh ? requestedName : (previousName ?? requestedName)
        let filename: String
        if mapping.package == nil, let installed, installed.name == name {
            // Removing a same-name phone should not move a surviving launcher's path.
            filename = installed.filename
        } else {
            filename = try availableFilename(for: name, at: parent, installed: installed)
        }
        let target = directory.appendingPathComponent(filename, isDirectory: true)
        if let installed, !refresh {
            try relocate(mapping, installed, to: filename, in: directory, parent: parent)
            return target
        }

        // Copy bytes rather than copying signatures/resource xattrs from the host app.
        let launcher = try Data(contentsOf: launcherURL)
        // codesign can also sign non-native files; reject an accidental script or empty helper.
        switch Array(launcher.prefix(4)) {
        case [0xcf, 0xfa, 0xed, 0xfe], [0xca, 0xfe, 0xba, 0xbe], [0xca, 0xfe, 0xba, 0xbf]: break
        default: throw Failure("The Paneo app shortcut helper is not a Mach-O executable.")
        }
        let existingIcon = try installed.flatMap { try installedIcon(at: parent, $0) }
        let icon: Data?
        if mapping.package == nil {
            icon = fallbackIconURL.flatMap(readIcon) ?? existingIcon
        } else {
            // Normalize raw cached artwork, or migrate the installed copy if the cache is gone.
            icon = (iconURL.flatMap(readIcon) ?? existingIcon).map(AndroidAppIcons.roundedForMac)
                ?? fallbackIconURL.flatMap(readIcon)
        }
        let launcherHash = digest(launcher), iconHash = icon.map(digest) ?? ""
        if let installed, installed.name == name, installed.launcherHash == launcherHash,
           installed.iconHash == iconHash, existingIcon == icon {
            try relocate(mapping, installed, to: filename, in: directory, parent: parent)
            return target
        }

        try withStage(in: directory, parent: parent) { stage, stageFD, preserve in
            let pending = "Shortcut.app"
            try build(mapping, name: name, launcher: launcher, launcherHash: launcherHash,
                      icon: icon, iconHash: iconHash, at: stage.appendingPathComponent(pending, isDirectory: true))
            guard let staged = try ownedBundle(mapping, at: stageFD, pending) else {
                throw Failure("The staged app shortcut is missing.")
            }
            if let installed, installed.filename == filename {
                // True replacement: the destination never disappears while refreshing in place.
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
            } else if let installed {
                try withRetired(mapping, installed, parent: parent, stage: stage, stageFD: stageFD,
                                preserve: &preserve) { _ in
                    try rename(stageFD, pending, parent, filename, flags: UInt32(RENAME_EXCL))
                }
            } else {
                try rename(stageFD, pending, parent, filename, flags: UInt32(RENAME_EXCL))
            }
        }
        return target
    }

    /// Read the same icon resource Finder uses, even if the shortcut was renamed or the phone is offline.
    static func iconData(profileID: UUID, package: String, directory: URL? = nil) throws -> Data? {
        let mapping = try Mapping(profileID, package: package)
        return try withShortcutDirectory(profileID, explicit: directory, create: false) { _, parent -> Data? in
            guard let installed = try existingBundle(mapping, at: parent) else { return nil }
            return try installedIcon(at: parent, installed)
        } ?? nil
    }

    /// Returns the installed managed `.app` bundle URL for a configured standalone app when its
    /// embedded launcher binary matches the current Paneo helper (safe for `--notify-post`).
    static func notificationBundleURL(profileID: UUID, package: String, directory: URL? = nil,
                                      launcherURL: URL = defaultLauncherURL) -> URL? {
        guard let mapping = try? Mapping(profileID, package: package),
              let launcherData = try? Data(contentsOf: launcherURL), !launcherData.isEmpty else { return nil }
        let expectedHash = digest(launcherData)
        return (try? withShortcutDirectory(profileID, explicit: directory, create: false) { dir, parent -> URL? in
            guard let installed = try existingBundle(mapping, at: parent),
                  installed.launcherHash == expectedHash else { return nil }
            return dir.appendingPathComponent(installed.filename, isDirectory: true)
        }) ?? nil
    }

    /// Removes only a matching managed mapping. Missing directory/shortcut is a no-op.
    @discardableResult
    static func remove(profileID: UUID, package: String, directory: URL? = nil) throws -> Bool {
        let mapping = try Mapping(profileID, package: package)
        return try withShortcutDirectory(profileID, explicit: directory, create: false) { directory, parent in
            guard let installed = try existingBundle(mapping, at: parent) else { return false }
            try withStage(in: directory, parent: parent) { stage, stageFD, preserve in
                try withRetired(mapping, installed, parent: parent, stage: stage, stageFD: stageFD,
                                preserve: &preserve) { _ in }
            }
            return true
        } ?? false
    }

    private struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    private struct Mapping {
        let profileID: UUID
        let profile: String
        let package: String?
        let hash: String

        init(_ profileID: UUID, package: String?) throws {
            if let package, !AndroidAppLaunch.isValidPackage(package) { throw Failure("Invalid Android package name.") }
            self.profileID = profileID
            self.profile = AppShortcuts.profileFolderName(profileID)
            self.package = package
            self.hash = AppShortcuts.digest(Data((profile + "\n" + (package ?? "")).utf8))
        }

        var legacySuffix: String { " [\(hash.prefix(16))].app" }
        var bundleID: String { "io.github.0xlic.phone-plus.mapping.\(hash)" }
    }

    private struct Identity: Equatable {
        let device: dev_t
        let inode: ino_t
        init(_ info: stat) { device = info.st_dev; inode = info.st_ino }
    }

    private struct Installed {
        let filename: String
        let mapping: Mapping
        let identity: Identity
        let name: String?
        let launcherHash: String?
        let iconHash: String?
        let hasIcon: Bool
    }

    // These keys and the mapping bundle identifier are stable across Paneo branding changes.
    private static let markerKey = "PhonePlusMappingFormat"
    private static let markerValue = "io.github.0xlic.phone-plus.profile-mapping.v1"
    private static let profileKey = "PhonePlusProfileID"
    private static let packageKey = "PhonePlusAndroidPackage"
    private static let deviceKey = "PhonePlusDeviceLauncher"
    private static let launcherHashKey = "PhonePlusMappingLauncherSHA256"
    private static let iconHashKey = "PhonePlusMappingIconSHA256"
    private static let linkName = "Paneo"
    private static let executable = "paneo-native-launcher"
    private static let fm = FileManager.default
    private static let directoryFlags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC

    private static func profileFolderName(_ id: UUID) -> String { id.uuidString.lowercased() }

    private static func profileFolderID(_ name: String) -> UUID? {
        guard let id = UUID(uuidString: name), profileFolderName(id) == name else { return nil }
        return id
    }

    private static func reconcileStorage(at storage: URL, savedProfiles: Set<UUID>,
                                         wanted: (Mapping) -> Bool) throws {
        try withManagedRoot(storage, create: false) { parent in
            var firstError: Error?
            for name in try filenames(at: parent).sorted() {
                do {
                    guard let id = profileFolderID(name), let status = try info(at: parent, name),
                          isSafeDirectory(status) else { continue }
                    try reconcileProfile(id, at: storage, parent: parent, removeDirectory: !savedProfiles.contains(id),
                                         wanted: wanted)
                } catch { if firstError == nil { firstError = error } }
            }
            if let firstError { throw firstError }
        }
    }

    private static func reconcileProfile(_ id: UUID, at storage: URL, parent: Int32, removeDirectory: Bool,
                                          wanted: (Mapping) -> Bool) throws {
        let name = profileFolderName(id)
        try withManagedChild(name, at: parent, create: false) { fd, identity in
            let folder = directory(for: id, storage: storage)
            for filename in try appFilenames(at: fd) {
                guard let installed = try ownedBundle(nil, at: fd, filename), installed.mapping.profileID == id,
                      installed.mapping.package != nil, !wanted(installed.mapping) else { continue }
                try retireBundle(installed, in: folder, parent: fd)
            }
            if removeDirectory {
                // Direct UUID directories under the dedicated storage root are Paneo's layout.
                try retireEmptyDirectory(name, at: parent, fd: fd, identity: identity, in: storage,
                                         allowFinderMetadata: true)
            }
        }
    }

    private static func retireBundle(_ installed: Installed, in directory: URL, parent: Int32) throws {
        try withStage(in: directory, parent: parent) { stage, stageFD, preserve in
            try withRetired(installed.mapping, installed, parent: parent, stage: stage, stageFD: stageFD,
                            preserve: &preserve) { _ in }
        }
    }

    private static func migratePaneoDirectory(in applications: URL, parent: Int32, storage: URL,
                                              wanted: (Mapping) -> Bool) throws {
        guard let status = try info(at: parent, linkName), isSafeDirectory(status) else { return }
        let previous = applications.appendingPathComponent(linkName, isDirectory: true)
        try withManagedChild(linkName, at: parent, create: false) { fd, identity in
            let bundles = try appFilenames(at: fd).sorted().compactMap { try ownedBundle(nil, at: fd, $0) }
                .filter { $0.mapping.package != nil }
            guard !bundles.isEmpty else { return }  // Without owned bundles, leave the directory alone.
            var firstError: Error?
            for bundle in bundles {
                do {
                    let mapping = bundle.mapping
                    guard let package = mapping.package else { continue }
                    if !wanted(mapping) {
                        try retireBundle(bundle, in: previous, parent: fd)
                        continue
                    }
                    try withProfileDirectory(mapping.profileID, storage: storage, create: true) { _, destination in
                        if try existingBundle(mapping, at: destination) != nil {
                            // A newer copy is already in place. Retire the legacy duplicate only.
                            try retireBundle(bundle, in: previous, parent: fd)
                            return
                        }
                        let filename = try info(at: destination, bundle.filename) == nil ? bundle.filename :
                            availableFilename(for: displayLabel(bundle.name ?? package, fallback: package),
                                              at: destination, installed: nil)
                        try withStage(in: previous, parent: fd) { stage, stageFD, preserve in
                            try withRetired(mapping, bundle, parent: fd, stage: stage, stageFD: stageFD,
                                            preserve: &preserve) { retired in
                                // Same-volume rename preserves the original signature, icon, and inode.
                                try rename(stageFD, retired, destination, filename, flags: UInt32(RENAME_EXCL))
                            }
                        }
                    }
                } catch { if firstError == nil { firstError = error } }
            }
            if let firstError { throw firstError }
            try retireEmptyDirectory(linkName, at: parent, fd: fd, identity: identity, in: applications,
                                     allowFinderMetadata: true)
        }
    }

    private static func retireEmptyDirectory(_ name: String, at parent: Int32, fd: Int32, identity: Identity,
                                             in folder: URL, allowFinderMetadata: Bool = false) throws {
        func isOnlyFinderMetadata(_ names: [String]) throws -> Bool {
            guard allowFinderMetadata, names == [".DS_Store"], let status = try info(at: fd, ".DS_Store") else { return false }
            return status.st_mode & S_IFMT == S_IFREG && status.st_uid == geteuid()
        }
        let names = try filenames(at: fd)
        guard try names.isEmpty || isOnlyFinderMetadata(names) else { return }
        try withDisplacedEntry(name, at: parent, identity: identity, in: folder) { retired in
            let remaining = try filenames(at: fd)
            if try isOnlyFinderMetadata(remaining) { return }  // Preserve Finder metadata intact in the hidden retired folder.
            guard remaining.isEmpty else { throw conflict(name) }
            guard unlinkat(parent, retired, AT_REMOVEDIR) == 0 else { throw posix("Could not remove the old shortcuts folder") }
        }
    }

    private static func withDisplacedEntry(_ name: String, at parent: Int32, identity expected: Identity, in folder: URL,
                                           finish: (String) throws -> Void) throws {
        guard try identity(at: parent, name) == expected else { throw conflict(name) }
        let retired = ".paneo-shortcuts-retired-\(UUID().uuidString)"
        try rename(parent, name, parent, retired, flags: UInt32(RENAME_EXCL))
        do {
            guard try identity(at: parent, retired) == expected else { throw conflict(name) }
            try finish(retired)
        } catch {
            guard (try? rename(parent, retired, parent, name, flags: UInt32(RENAME_EXCL))) != nil else {
                throw recoveryError(folder, retired)
            }
            throw error
        }
    }

    private static func managedLink(at parent: Int32, _ name: String, storage: URL) throws -> (Identity, String)? {
        guard let status = try info(at: parent, name), status.st_mode & S_IFMT == S_IFLNK,
              status.st_uid == geteuid() else { return nil }
        var buffer = [UInt8](repeating: 0, count: Int(PATH_MAX))
        let size = buffer.withUnsafeMutableBytes { raw in
            readlinkat(parent, name, raw.baseAddress!.assumingMemoryBound(to: CChar.self), raw.count)
        }
        guard size >= 0, size < buffer.count, let target = String(bytes: buffer.prefix(size), encoding: .utf8),
              let profile = profileFolderID((target as NSString).lastPathComponent),
              target == directory(for: profile, storage: storage).path,
              try identity(at: parent, name) == Identity(status) else { return nil }
        return (Identity(status), target)
    }

    private static func publishLink(to target: URL?, in applications: URL, parent: Int32, storage: URL) throws {
        let current = try managedLink(at: parent, linkName, storage: storage)
        guard let target else {
            if let current {
                try withDisplacedEntry(linkName, at: parent, identity: current.0, in: applications) { retired in
                    guard try managedLink(at: parent, retired, storage: storage)?.0 == current.0 else { throw conflict(linkName) }
                    guard unlinkat(parent, retired, 0) == 0 else { throw posix("Could not remove the Paneo shortcut link") }
                }
            }
            return
        }
        if current?.1 == target.path { return }
        if current == nil, try info(at: parent, linkName) != nil {
            let path = applications.appendingPathComponent(linkName).path
            throw Failure("Could not publish the active Paneo shortcuts: an unmanaged item already exists at \(path).")
        }
        let pending = ".paneo-shortcuts-link-\(UUID().uuidString)"
        guard symlinkat(target.path, parent, pending) == 0 else { throw posix("Could not stage the Paneo shortcut link") }
        guard let staged = try managedLink(at: parent, pending, storage: storage), staged.1 == target.path else {
            throw conflict(linkName)
        }
        defer {
            if (try? identity(at: parent, pending)) == staged.0 { _ = unlinkat(parent, pending, 0) }
        }
        if let current {
            guard try identity(at: parent, linkName) == current.0 else { throw conflict(linkName) }
            try rename(parent, pending, parent, linkName, flags: UInt32(RENAME_SWAP))
            guard (try? managedLink(at: parent, pending, storage: storage)?.0) == current.0 else {
                if (try? identity(at: parent, linkName)) == staged.0,
                   (try? rename(parent, pending, parent, linkName, flags: UInt32(RENAME_SWAP))) != nil {
                    throw conflict(linkName)
                }
                throw recoveryError(applications, pending)
            }
            guard unlinkat(parent, pending, 0) == 0 else { throw posix("Could not remove the previous Paneo shortcut link") }
        } else {
            try rename(parent, pending, parent, linkName, flags: UInt32(RENAME_EXCL))
        }
    }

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
        Failure("Refusing to change \(name): it does not match this Paneo app shortcut.")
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

    private static func isSafeDirectory(_ status: stat) -> Bool {
        status.st_mode & S_IFMT == S_IFDIR && status.st_uid == geteuid() && status.st_mode & (S_IWGRP | S_IWOTH) == 0
    }

    // A nil mapping recognizes any valid per-profile shortcut during migration and reconciliation.
    private static func ownedBundle(_ requested: Mapping?, at parent: Int32, _ filename: String) throws -> Installed? {
        guard let status = try info(at: parent, filename) else { return nil }
        guard status.st_mode & S_IFMT == S_IFDIR, status.st_uid == geteuid() else { return nil }
        let bundle = openat(parent, filename, directoryFlags)
        guard bundle >= 0 else { return nil }
        defer { close(bundle) }
        var opened = stat()
        let identity = Identity(status)
        guard fstat(bundle, &opened) == 0, Identity(opened) == identity else { return nil }
        let contents = openat(bundle, "Contents", directoryFlags)
        guard contents >= 0 else { return nil }
        defer { close(contents) }
        let plist = openat(contents, "Info.plist", O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard plist >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: plist, closeOnDealloc: true)
        var plistStatus = stat()
        guard fstat(plist, &plistStatus) == 0, plistStatus.st_mode & S_IFMT == S_IFREG,
              plistStatus.st_size > 0, plistStatus.st_size <= 65_536,
              let data = try? handle.read(upToCount: 65_537), data.count <= 65_536,
              let p = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any],
              p[markerKey] as? String == markerValue, p["CFBundlePackageType"] as? String == "APPL",
              p["CFBundleExecutable"] as? String == executable,
              let profile = p[profileKey] as? String else { return nil }
        let package = p[packageKey] as? String
        if package == nil {
            guard p[packageKey] == nil, p[deviceKey] as? Bool == true else { return nil }
        } else if p[deviceKey] != nil { return nil }
        let mapping: Mapping
        if let requested {
            mapping = requested
        } else {
            guard let profileID = UUID(uuidString: profile), let inferred = try? Mapping(profileID, package: package) else { return nil }
            mapping = inferred
        }
        guard profile == mapping.profile, package == mapping.package,
              p["CFBundleIdentifier"] as? String == mapping.bundleID else { return nil }
        return Installed(filename: filename, mapping: mapping, identity: identity, name: p["CFBundleDisplayName"] as? String,
                         launcherHash: p[launcherHashKey] as? String, iconHash: p[iconHashKey] as? String,
                         hasIcon: p["CFBundleIconFile"] as? String == "AppIcon.icns")
    }

    private static func appFilenames(at parent: Int32) throws -> [String] {
        try filenames(at: parent).filter { $0.lowercased().hasSuffix(".app") }
    }

    private static func filenames(at parent: Int32) throws -> [String] {
        // Enumerate the locked directory itself, not a path that could have been replaced.
        let fd = openat(parent, ".", directoryFlags)
        guard fd >= 0 else { throw posix("Could not list app shortcuts") }
        guard let entries = fdopendir(fd) else {
            let code = errno
            close(fd)
            throw posix("Could not list app shortcuts", code)
        }
        defer { closedir(entries) }
        var filenames: [String] = []
        while true {
            errno = 0
            guard let entry = readdir(entries) else {
                if errno != 0 { throw posix("Could not list app shortcuts") }
                return filenames
            }
            let length = Int(entry.pointee.d_namlen)
            let name = withUnsafeBytes(of: &entry.pointee.d_name) { bytes in
                String(bytes: bytes.prefix(length), encoding: .utf8)
            }
            if name != ".", name != ".." {
                // An undecodable foreign name still makes a directory nonempty.
                filenames.append(name ?? "\0")
            }
        }
    }

    private static func existingBundle(_ mapping: Mapping, at parent: Int32) throws -> Installed? {
        var installed: Installed?
        for name in try appFilenames(at: parent) {
            guard let bundle = try ownedBundle(mapping, at: parent, name) else { continue }
            guard installed == nil else { throw Failure("Multiple app shortcuts match this Paneo mapping.") }
            installed = bundle
        }
        return installed
    }

    private static func availableFilename(for displayName: String, at parent: Int32, installed: Installed?) throws -> String {
        let label = displayName.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        let visible = String(label.drop(while: { $0 == "." || $0.isWhitespace }))
        let stem = limited(visible.isEmpty ? "Android app" : visible, bytes: 120)
        for number in 1...Int.max {
            let filename = stem + (number == 1 ? "" : " (\(number))") + ".app"
            // Let the filesystem resolve case and normalization when checking for conflicts.
            let occupant = try identity(at: parent, filename)
            if occupant == nil || occupant == installed?.identity { return filename }
        }
        throw Failure("Could not find an available app shortcut filename.")
    }

    private static func readIcon(_ url: URL) -> Data? {
        guard url.isFileURL else {
            guard let data = try? Data(contentsOf: url), !data.isEmpty else { return nil }
            return data
        }
        return readIcon(at: AT_FDCWD, url.path, flags: 0)
    }

    private static func readIcon(at parent: Int32, _ filename: String, flags: Int32) -> Data? {
        let fd = openat(parent, filename, O_RDONLY | O_NONBLOCK | O_CLOEXEC | flags)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var status = stat()
        guard fstat(fd, &status) == 0, status.st_mode & S_IFMT == S_IFREG,
              status.st_size > 0, status.st_size <= 64 * 1024 * 1024,
              let data = try? handle.read(upToCount: Int(status.st_size)), data.count == status.st_size else { return nil }
        return data
    }

    private static func installedIcon(at parent: Int32, _ installed: Installed) throws -> Data? {
        guard installed.hasIcon else { return nil }
        let bundle = openat(parent, installed.filename, directoryFlags)
        guard bundle >= 0 else { throw conflict(installed.filename) }
        defer { close(bundle) }
        var status = stat()
        guard fstat(bundle, &status) == 0, Identity(status) == installed.identity else { throw conflict(installed.filename) }
        let contents = openat(bundle, "Contents", directoryFlags)
        guard contents >= 0 else { return nil }
        defer { close(contents) }
        let resources = openat(contents, "Resources", directoryFlags)
        guard resources >= 0 else { return nil }
        defer { close(resources) }
        // Fixed bundle-relative path; don't copy arbitrary resources from a symlink or plist path.
        return readIcon(at: resources, "AppIcon.icns", flags: O_NOFOLLOW)
    }

    private static func relocate(_ mapping: Mapping, _ installed: Installed, to filename: String,
                                 in directory: URL, parent: Int32) throws {
        guard installed.filename != filename else { return }
        // Move via staging to support a case-only rename on case-insensitive volumes.
        try withStage(in: directory, parent: parent) { stage, stageFD, preserve in
            try withRetired(mapping, installed, parent: parent, stage: stage, stageFD: stageFD,
                            preserve: &preserve) { retired in
                try rename(stageFD, retired, parent, filename, flags: UInt32(RENAME_EXCL))
            }
        }
    }

    private static func withRetired(_ mapping: Mapping, _ installed: Installed, parent: Int32,
                                    stage: URL, stageFD: Int32, preserve: inout Bool,
                                    finish: (String) throws -> Void) throws {
        let filename = installed.filename
        let retired = "Previous.app"
        guard try ownedBundle(mapping, at: parent, filename)?.identity == installed.identity else { throw conflict(filename) }
        try rename(parent, filename, stageFD, retired, flags: UInt32(RENAME_EXCL))
        preserve = true
        do {
            guard try ownedBundle(mapping, at: stageFD, retired)?.identity == installed.identity else { throw conflict(filename) }
            try finish(retired)
        } catch {
            // Restore the previous app if publication failed. Never overwrite a racing foreign item.
            guard (try? rename(stageFD, retired, parent, filename, flags: UInt32(RENAME_EXCL))) != nil else {
                throw recoveryError(stage, retired)
            }
            preserve = false
            throw error
        }
        preserve = false
    }

    private static func withShortcutDirectory<T>(_ profileID: UUID, explicit: URL?, create: Bool,
                                                _ body: (URL, Int32) throws -> T) throws -> T? {
        if let explicit { return try withDirectory(explicit, create: create, body) }
        return try withProfileDirectory(profileID, storage: defaultStorage, create: create, body)
    }

    private static func withProfileDirectory<T>(_ profileID: UUID, storage: URL, create: Bool,
                                               _ body: (URL, Int32) throws -> T) throws -> T? {
        try withManagedRoot(storage, create: create) { parent in
            try withManagedChild(profileFolderName(profileID), at: parent, create: create) { fd, _ in
                try body(directory(for: profileID, storage: storage), fd)
            }
        } ?? nil
    }

    // Don't standardize these paths: Foundation can turn e.g. /private/tmp into the /tmp symlink.
    private static func withManagedRoot<T>(_ url: URL, create: Bool, _ body: (Int32) throws -> T) throws -> T? {
        let path = url.path
        guard url.isFileURL, path.hasPrefix("/"), path != "/", !path.utf8.contains(0),
              !path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }) else {
            throw Failure("The app shortcuts folder must be a local file path.")
        }
        guard let fd = try openManagedPath(path, create: create) else { return nil }
        defer { close(fd) }
        var status = stat()
        guard flock(fd, LOCK_EX) == 0, fstat(fd, &status) == 0, isSafeDirectory(status),
              try identity(at: AT_FDCWD, path) == Identity(status) else {
            throw Failure("Could not use the Paneo shortcuts directory at \(path).")
        }
        return try body(fd)
    }

    private static func openManagedPath(_ path: String, create: Bool) throws -> Int32? {
        // No symlink components, including when creating a missing child of an existing directory.
        let flags = (directoryFlags & ~O_NOFOLLOW) | O_NOFOLLOW_ANY
        let fd = open(path, flags)
        if fd >= 0 { return fd }
        let code = errno
        guard code == ENOENT else { throw posix("Could not open shortcuts directory \(path)", code) }
        guard create else { return nil }
        let parentPath = (path as NSString).deletingLastPathComponent
        let name = (path as NSString).lastPathComponent
        guard parentPath != path, let parent = try openManagedPath(parentPath, create: true) else {
            throw Failure("Could not open the parent of \(path).")
        }
        defer { close(parent) }
        if mkdirat(parent, name, 0o755) != 0, errno != EEXIST {
            throw posix("Could not create shortcuts directory \(path)")
        }
        let created = openat(parent, name, directoryFlags)
        guard created >= 0 else { throw posix("Could not open shortcuts directory \(path)") }
        return created
    }

    private static func withManagedChild<T>(_ name: String, at parent: Int32, create: Bool,
                                            _ body: (Int32, Identity) throws -> T) throws -> T? {
        if try info(at: parent, name) == nil {
            guard create else { return nil }
            if mkdirat(parent, name, 0o755) != 0, errno != EEXIST { throw posix("Could not create \(name)") }
        }
        let fd = openat(parent, name, directoryFlags)
        guard fd >= 0 else { throw posix("Could not open shortcuts folder \(name)") }
        defer { close(fd) }
        var status = stat()
        guard flock(fd, LOCK_EX) == 0, fstat(fd, &status) == 0, isSafeDirectory(status),
              try identity(at: parent, name) == Identity(status) else { throw conflict(name) }
        return try body(fd, Identity(status))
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
        // Directory flock serializes cooperating Paneo processes without leaving lockfiles.
        guard flock(parent, LOCK_EX) == 0 else { throw posix("Could not lock app shortcuts folder") }
        // A resolver may have moved the legacy directory while this call waited for the lock.
        var opened = stat()
        guard fstat(parent, &opened) == 0, try identity(at: AT_FDCWD, directory.path) == Identity(opened) else {
            throw Failure("The app shortcuts folder moved. Try again.")
        }
        return try body(directory, parent)
    }

    private static func withStage(in directory: URL, parent: Int32, _ body: (URL, Int32, inout Bool) throws -> Void) throws {
        var template = Array(directory.appendingPathComponent(".paneo-mapping.XXXXXX").path.utf8CString)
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
            markerKey: markerValue, profileKey: mapping.profile,
            launcherHashKey: launcherHash, iconHashKey: iconHash
        ]
        if let package = mapping.package { plist[packageKey] = package }
        else { plist[deviceKey] = true }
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
