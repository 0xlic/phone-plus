import CoreGraphics
import CryptoKit
import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers

// Compile with the same sources as PhoneProfiles.swift, replacing that test with this one.
// Run with the built paneo-native-launcher and an .icns file as the two arguments.
@main
struct AppShortcutsTests {
    static func main() throws {
        guard CommandLine.arguments.count == 3 else {
            fatalError("Usage: app-shortcut-tests NATIVE_LAUNCHER APP_ICON.icns")
        }
        let helper = URL(fileURLWithPath: CommandLine.arguments[1])
        let icon = URL(fileURLWithPath: CommandLine.arguments[2])
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("paneo-shortcuts-test-\(UUID())", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let directory = root.appendingPathComponent("Paneo", isDirectory: true)
        let profile = UUID(), otherProfile = UUID(), package = "com.example.Test_App"
        let sourceIcon = try Data(contentsOf: icon)
        let missingIcon = root.appendingPathComponent("missing.icns")
        let fallbackIcon = root.appendingPathComponent("fallback.icns")
        let fallbackBytes = Data("distinct fallback fixture".utf8)  // These checks compare resource bytes, not rendering.
        try fallbackBytes.write(to: fallbackIcon)

        func install(_ profile: UUID, _ name: String, refresh: Bool = false, launcher: URL? = nil,
                     iconURL: URL? = nil, fallback: URL? = nil) throws -> URL {
            try AppShortcuts.install(profileID: profile, package: package, displayName: name, refresh: refresh,
                                     directory: directory, launcherURL: launcher ?? helper,
                                     iconURL: iconURL, fallbackIconURL: fallback)
        }
        func path(_ name: String) -> URL { directory.appendingPathComponent(name, isDirectory: true) }
        func remove(_ profile: UUID) throws -> Bool {
            try AppShortcuts.remove(profileID: profile, package: package, directory: directory)
        }

        func iconData(_ profile: UUID) throws -> Data? {
            try AppShortcuts.iconData(profileID: profile, package: package, directory: directory)
        }

        let absent = try remove(profile)
        let absentIcon = try iconData(profile)
        precondition(!absent && absentIcon == nil && !fm.fileExists(atPath: directory.path))
        try fails {
            try AppShortcuts.install(profileID: profile, package: "com.bad.';echo hi", displayName: "Bad",
                                     directory: directory, launcherURL: helper, iconURL: icon)
        }
        let name = "应用 / Example: & \"wow\""
        let app = try install(profile, name, iconURL: icon, fallback: fallbackIcon)
        let firstInfo = try plist(app)
        let firstID = firstInfo["CFBundleIdentifier"] as! String
        let firstInode = try inode(app)
        precondition(app == path("应用 - Example- & \"wow\".app"))
        precondition(firstInfo["CFBundleName"] as? String == name && firstInfo["CFBundleDisplayName"] as? String == name)
        precondition(firstInfo["PhonePlusProfileID"] as? String == profile.uuidString.lowercased())
        precondition(firstInfo["PhonePlusAndroidPackage"] as? String == package)
        precondition(firstInfo["CFBundleURLTypes"] == nil && firstInfo["LSUIElement"] as? Bool == true)
        precondition(firstInfo["CFBundleExecutable"] as? String == "paneo-native-launcher")
        precondition(fm.isExecutableFile(atPath: app.appendingPathComponent("Contents/MacOS/paneo-native-launcher").path))
        try expectIcon(app, sourceIcon)
        try verifySignature(app)

        let unchanged = try install(profile, "New name")
        let unchangedInfo = try plist(app)
        let sameInode = try inode(app)
        precondition(unchanged == app && unchangedInfo["CFBundleDisplayName"] as? String == name && sameInode == firstInode)
        let withoutIcon = try install(profile, name, refresh: true, fallback: fallbackIcon)
        let stillSameInode = try inode(app)
        precondition(withoutIcon == app && stillSameInode == firstInode)
        let updated = try install(profile, "New name", refresh: true, iconURL: missingIcon, fallback: fallbackIcon)
        let updatedInfo = try plist(updated)
        let updatedInode = try inode(updated)
        precondition(updated == path("New name.app") && !fm.fileExists(atPath: app.path))
        precondition(updatedInfo["CFBundleDisplayName"] as? String == "New name")
        precondition(updatedInfo["CFBundleIdentifier"] as? String == firstID && updatedInode != firstInode)
        try expectIcon(updated, sourceIcon)
        try verifySignature(updated)

        let caseRenamed = try install(profile, "new name", refresh: true)
        precondition(caseRenamed == path("new name.app"))
        let caseRenamedInfo = try plist(caseRenamed)
        let caseRenamedInode = try inode(caseRenamed)
        precondition(caseRenamedInfo["CFBundleDisplayName"] as? String == "new name")
        precondition(caseRenamedInfo["CFBundleIdentifier"] as? String == firstID)
        try expectIcon(caseRenamed, sourceIcon)

        // Metadata of a legacy shortcut is the same; only its filename had the mapping hash.
        let legacyHash = SHA256.hash(data: Data("\(profile.uuidString.lowercased())\n\(package)".utf8))
            .map { String(format: "%02x", $0) }.joined()
        precondition(firstID == "io.github.0xlic.phone-plus.mapping.\(legacyHash)")
        let legacy = path("new name [\(legacyHash.prefix(16))].app")
        try fm.moveItem(at: caseRenamed, to: legacy)
        let brokenHelper = root.appendingPathComponent("broken-launcher")
        try Data().write(to: brokenHelper)
        try fails { try install(profile, "Do not commit", refresh: true, launcher: brokenHelper) }
        let rollbackInode = try inode(legacy)
        precondition(rollbackInode == caseRenamedInode && !fm.fileExists(atPath: path("Do not commit.app").path))
        try verifySignature(legacy)
        let migrated = try install(profile, "Ignored without refresh", launcher: brokenHelper)
        let migratedInode = try inode(migrated)
        let migratedInfo = try plist(migrated)
        precondition(migrated == caseRenamed && !fm.fileExists(atPath: legacy.path))
        precondition(migratedInode == caseRenamedInode && migratedInfo["CFBundleIdentifier"] as? String == firstID)
        try expectIcon(migrated, sourceIcon)
        try verifySignature(migrated)

        // A second phone's mapping uses a readable suffix only while there is a conflict.
        let otherApp = try install(otherProfile, "new name", iconURL: missingIcon, fallback: fallbackIcon)
        let otherInfo = try plist(otherApp)
        precondition(otherApp == path("new name (2).app") && otherInfo["CFBundleIdentifier"] as? String != firstID)
        precondition(otherInfo["CFBundleDisplayName"] as? String == "new name")
        try expectIcon(otherApp, fallbackBytes)
        let savedPrimaryIcon = try iconData(profile)
        let savedOtherIcon = try iconData(otherProfile)
        precondition(savedPrimaryIcon == sourceIcon && savedOtherIcon == fallbackBytes)
        let defaults = UserDefaults(suiteName: "paneo-shortcut-tests.\(UUID())")!
        let settings = SettingsModel(store: PhoneStore(defaults: defaults))
        settings.setAppIcon(savedPrimaryIcon, profileID: profile, package: package)
        settings.setAppIcon(nil, profileID: otherProfile, package: package)
        precondition(settings.appIcons[profile]?[package]?.isValid == true && settings.appIcons[otherProfile] == nil)
        let refreshedOther = try install(otherProfile, "new name", refresh: true, iconURL: icon)
        let otherInode = try inode(refreshedOther)
        precondition(refreshedOther == otherApp)
        try expectIcon(refreshedOther, sourceIcon)
        settings.setAppIcon(try iconData(otherProfile), profileID: otherProfile, package: package)
        precondition(settings.appIcons[otherProfile]?[package]?.isValid == true)
        let removed = try remove(profile)
        let removedAgain = try remove(profile)
        let removedIcon = try iconData(profile)
        settings.setAppIcon(removedIcon, profileID: profile, package: package)
        precondition(removed && !removedAgain && removedIcon == nil && fm.fileExists(atPath: otherApp.path))
        precondition(settings.appIcons[profile] == nil && settings.appIcons[otherProfile]?[package]?.isValid == true)
        let reclaimed = try install(otherProfile, "new name", refresh: true, fallback: fallbackIcon)
        let reclaimedInode = try inode(reclaimed)
        precondition(reclaimed == migrated && reclaimedInode == otherInode && !fm.fileExists(atPath: otherApp.path))
        try expectIcon(reclaimed, sourceIcon)

        // Treat directories, symlinks, and bundles from other profiles as foreign occupants.
        let foreign = path("Foreign.app"), symlink = path("Foreign (2).app"), foreignMapping = path("Foreign (3).app")
        try fm.createDirectory(at: foreign, withIntermediateDirectories: false)
        let sentinel = foreign.appendingPathComponent("sentinel")
        try Data("user file".utf8).write(to: sentinel)
        try fm.createSymbolicLink(at: symlink, withDestinationURL: reclaimed)
        try fm.moveItem(at: reclaimed, to: foreignMapping)
        try fm.copyItem(at: foreignMapping, to: legacy)  // A hash in a filename proves nothing about ownership.
        let notOwned = try remove(profile)
        precondition(!notOwned)
        let contended = try install(profile, "Foreign")
        let contendedInfo = try plist(contended)
        precondition(contended == path("Foreign (4).app") && contendedInfo["CFBundleIdentifier"] as? String == firstID)
        precondition(contendedInfo["CFBundleIconFile"] == nil)
        let renamedByUser = path("Custom shortcut name.app")
        try fm.moveItem(at: contended, to: renamedByUser)
        let duplicate = path("Duplicate.app")
        try fm.copyItem(at: renamedByUser, to: duplicate)
        try fails { try install(profile, "Foreign", refresh: true) }
        try fails { try remove(profile) }
        try verifySignature(renamedByUser)
        try verifySignature(duplicate)
        try fm.removeItem(at: duplicate)
        let removedCustom = try remove(profile)
        precondition(removedCustom && !fm.fileExists(atPath: renamedByUser.path))
        let linkDestination = try fm.destinationOfSymbolicLink(atPath: symlink.path)
        precondition(linkDestination == reclaimed.path && fm.fileExists(atPath: sentinel.path))
        try verifySignature(foreignMapping)
        try verifySignature(legacy)
        let androidProfile = UUID()
        let androidName = "Android icon"
        let rawIcon = makeAndroidIcon(package: package)
        let androidIconURL = root.appendingPathComponent("android.icns")
        try rawIcon.write(to: androidIconURL)
        let androidApp = try install(androidProfile, androidName, refresh: true, iconURL: androidIconURL)
        guard let roundedIcon = try iconData(androidProfile) else { preconditionFailure("Missing Android shortcut icon") }
        precondition(roundedIcon != rawIcon, "Refresh should round a raw Android icon")
        expectRoundedCorners(roundedIcon, preserving: rawIcon)
        try verifySignature(androidApp)
        let firstAndroidInode = try inode(androidApp)
        let repeatedWithSource = try install(androidProfile, androidName, refresh: true, iconURL: androidIconURL)
        let repeatedWithSourceInode = try inode(repeatedWithSource)
        precondition(repeatedWithSource == androidApp && repeatedWithSourceInode == firstAndroidInode)
        try expectIcon(repeatedWithSource, roundedIcon)

        // Simulate a legacy resource without changing current mapping metadata. Matching the
        // rounded icon's stored hash is not enough: refresh must replace the actual raw bytes.
        try rawIcon.write(to: iconResource(androidApp))
        try expectIcon(androidApp, rawIcon)
        let migratedAndroid = try install(androidProfile, androidName, refresh: true, iconURL: missingIcon,
                                          fallback: fallbackIcon)
        let migratedAndroidInode = try inode(migratedAndroid)
        precondition(migratedAndroid == androidApp && migratedAndroidInode != firstAndroidInode)
        try expectIcon(migratedAndroid, roundedIcon)
        try verifySignature(migratedAndroid)
        let repeatedWithoutSource = try install(androidProfile, androidName, refresh: true)
        let repeatedWithoutSourceInode = try inode(repeatedWithoutSource)
        precondition(repeatedWithoutSource == androidApp && repeatedWithoutSourceInode == migratedAndroidInode)
        try expectIcon(repeatedWithoutSource, roundedIcon)

        // The name of the embedded helper must not prevent a compatible shortcut from being managed.
        let legacyProfile = UUID(), legacyName = "Legacy helper"
        let legacyApp = try install(legacyProfile, legacyName, iconURL: icon)
        try makeLegacyExecutable(legacyApp)
        let legacyInfo = try plist(legacyApp)
        let legacyIcon = try iconData(legacyProfile)
        precondition(legacyIcon == sourceIcon)
        let refreshed = try install(legacyProfile, legacyName, refresh: true)
        let refreshedInfo = try plist(refreshed)
        precondition(refreshed == legacyApp && refreshedInfo["CFBundleExecutable"] as? String == "paneo-native-launcher")
        precondition(refreshedInfo["CFBundleIdentifier"] as? String == legacyInfo["CFBundleIdentifier"] as? String)
        try expectIcon(refreshed, sourceIcon)
        try verifySignature(refreshed)
        try makeLegacyExecutable(refreshed)
        let removedLegacy = try remove(legacyProfile)
        precondition(removedLegacy && !fm.fileExists(atPath: refreshed.path))

        let entries = try fm.contentsOfDirectory(atPath: directory.path)
        precondition(!entries.contains { $0.hasPrefix(".paneo-mapping.") })
        print("App shortcut naming, migration, signatures, icon retention and rounding, and ownership checks passed")
    }

    private static let iconSize = 256

    private static func rgbaContext() -> CGContext {
        CGContext(data: nil, width: iconSize, height: iconSize, bitsPerComponent: 8, bytesPerRow: iconSize * 4,
                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                  bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue)!
    }

    private static func makeAndroidIcon(package: String) -> Data {
        let context = rgbaContext()
        context.setFillColor(red: 0.2, green: 0.35, blue: 0.75, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: iconSize, height: iconSize))
        context.setFillColor(red: 0.9, green: 0.45, blue: 0.15, alpha: 1)
        context.fill(CGRect(x: 96, y: 96, width: 64, height: 64))
        let png = NSMutableData()
        let destination = CGImageDestinationCreateWithData(png, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, nil)
        precondition(CGImageDestinationFinalize(destination), "Could not encode Android icon fixture")
        let line = package + "\t" + png.base64EncodedString()
        return AndroidAppIcons.parse(line, packages: [package])[package]!
    }

    private static func expectRoundedCorners(_ icon: Data, preserving original: Data) {
        func pixels(_ data: Data) -> [UInt8] {
            func length(at index: Int) -> Int {
                data.dropFirst(index).prefix(4).reduce(0) { ($0 << 8) | Int($1) }
            }
            precondition(data.count > 16 && data.prefix(4) == Data("icns".utf8) && length(at: 4) == data.count &&
                         data.dropFirst(8).prefix(4) == Data("ic08".utf8) && length(at: 12) == data.count - 8,
                         "Expected exactly one ic08 representation")
            let context = rgbaContext()
            let source = CGImageSourceCreateWithData(Data(data.dropFirst(16)) as CFData, nil)!
            precondition(CGImageSourceGetType(source) == UTType.png.identifier as CFString)
            let image = CGImageSourceCreateImageAtIndex(source, 0, nil)!
            precondition(image.width == iconSize && image.height == iconSize)
            context.setBlendMode(.copy)
            context.draw(image, in: CGRect(x: 0, y: 0, width: iconSize, height: iconSize))
            let count = iconSize * iconSize * 4
            let bytes = context.data!.assumingMemoryBound(to: UInt8.self)
            return withExtendedLifetime(context) { Array(UnsafeBufferPointer(start: bytes, count: count)) }
        }
        func rgba(_ bytes: [UInt8], _ x: Int, _ y: Int) -> ArraySlice<UInt8> {
            let index = (y * iconSize + x) * 4
            return bytes[index..<index + 4]
        }
        let raw = pixels(original), rounded = pixels(icon)
        let mid = iconSize / 2, last = iconSize - 1
        for inset in [0, 8] {
            for x in [inset, last - inset] {
                for y in [inset, last - inset] {
                    precondition(rgba(raw, x, y).last == 255 && rgba(rounded, x, y).last == 0, "Expected transparent corners")
                }
            }
        }
        for (x, y) in [(0, mid), (mid, 0), (last, mid), (mid, last), (mid, mid), (mid, mid - 40)] {
            let before = rgba(raw, x, y)
            precondition(before.last == 255 && rgba(rounded, x, y) == before, "Expected unchanged interior artwork and edges")
        }
    }

    private static func inode(_ app: URL) throws -> ino_t {
        var result = stat()
        guard lstat(app.path, &result) == 0 else { throw POSIXError(.ENOENT) }
        return result.st_ino
    }

    private static func plist(_ app: URL) throws -> [String: Any] {
        let data = try Data(contentsOf: app.appendingPathComponent("Contents/Info.plist"))
        return try PropertyListSerialization.propertyList(from: data, format: nil) as! [String: Any]
    }

    private static func iconResource(_ app: URL) -> URL {
        app.appendingPathComponent("Contents/Resources/AppIcon.icns")
    }

    private static func expectIcon(_ app: URL, _ expected: Data) throws {
        let data = try Data(contentsOf: iconResource(app))
        precondition(data == expected, "Shortcut icon was not preserved or updated as expected")
    }

    private static func makeLegacyExecutable(_ app: URL) throws {
        let binaries = app.appendingPathComponent("Contents/MacOS", isDirectory: true)
        var metadata = try plist(app)
        metadata["CFBundleExecutable"] = "phone-plus-native-launcher"
        try FileManager.default.moveItem(at: binaries.appendingPathComponent("paneo-native-launcher"),
                                         to: binaries.appendingPathComponent("phone-plus-native-launcher"))
        try PropertyListSerialization.data(fromPropertyList: metadata, format: .xml, options: 0)
            .write(to: app.appendingPathComponent("Contents/Info.plist"))
        try codesign(["--force", "--sign", "-", app.path])
        try verifySignature(app)
    }

    private static func verifySignature(_ app: URL) throws {
        try codesign(["--verify", "--strict", app.path])
    }

    private static func codesign(_ arguments: [String]) throws {
        let signer = Process()
        signer.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        signer.arguments = arguments
        try signer.run()
        signer.waitUntilExit()
        precondition(signer.terminationStatus == 0, "codesign failed for shortcut")
    }

    private static func fails<T>(_ body: () throws -> T) throws {
        do { _ = try body() } catch { return }
        preconditionFailure("Expected this operation to be refused")
    }
}
