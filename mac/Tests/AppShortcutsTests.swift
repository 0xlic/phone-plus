import Darwin
import Foundation

// Compile with the same sources as PhoneProfiles.swift, replacing that test with this one.
// Run with the built phone-plus-native-launcher and an .icns file as the two arguments.
@main
struct AppShortcutsTests {
    static func main() throws {
        guard CommandLine.arguments.count == 3 else {
            fatalError("Usage: app-shortcut-tests NATIVE_LAUNCHER APP_ICON.icns")
        }
        let helper = URL(fileURLWithPath: CommandLine.arguments[1])
        let icon = URL(fileURLWithPath: CommandLine.arguments[2])
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("phone-plus-shortcuts-test-\(UUID())", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let directory = root.appendingPathComponent("Phone Plus", isDirectory: true)
        let profile = UUID(), otherProfile = UUID(), package = "com.example.Test_App"

        func install(_ profile: UUID, _ name: String, refresh: Bool = false, launcher: URL? = nil) throws -> URL {
            try AppShortcuts.install(profileID: profile, package: package, displayName: name, refresh: refresh,
                                     directory: directory, launcherURL: launcher ?? helper, iconURL: icon)
        }
        func remove(_ profile: UUID) throws -> Bool {
            try AppShortcuts.remove(profileID: profile, package: package, directory: directory)
        }

        let absent = try remove(profile)
        precondition(!absent && !fm.fileExists(atPath: directory.path))
        try fails {
            try AppShortcuts.install(profileID: profile, package: "com.bad.';echo hi", displayName: "Bad",
                                     directory: directory, launcherURL: helper, iconURL: icon)
        }
        let name = "应用 / Example: & \"wow\""
        let app = try install(profile, name)
        let firstInfo = try plist(app)
        let firstID = firstInfo["CFBundleIdentifier"] as? String
        let firstInode = try inode(app)
        precondition(!app.lastPathComponent.contains(":"))
        precondition(app.deletingLastPathComponent().path == directory.path)
        precondition(firstInfo["CFBundleDisplayName"] as? String == name)
        precondition(firstInfo["PhonePlusProfileID"] as? String == profile.uuidString.lowercased())
        precondition(firstInfo["PhonePlusAndroidPackage"] as? String == package)
        precondition(firstInfo["CFBundleURLTypes"] == nil && firstInfo["LSUIElement"] as? Bool == true)
        precondition(fm.isExecutableFile(atPath: app.appendingPathComponent("Contents/MacOS/phone-plus-native-launcher").path))
        let copiedIcon = try Data(contentsOf: app.appendingPathComponent("Contents/Resources/AppIcon.icns"))
        let sourceIcon = try Data(contentsOf: icon)
        precondition(copiedIcon == sourceIcon)
        try verifySignature(app)

        let unchanged = try install(profile, "New name")
        let unchangedInfo = try plist(app)
        let sameInode = try inode(app)
        precondition(unchanged == app && unchangedInfo["CFBundleDisplayName"] as? String == name && sameInode == firstInode)
        let explicitUnchanged = try install(profile, name, refresh: true)
        let stillSameInode = try inode(app)
        precondition(explicitUnchanged == app && stillSameInode == firstInode)
        let updated = try install(profile, "New name", refresh: true)
        let updatedInfo = try plist(app)
        let updatedInode = try inode(app)
        precondition(updated == app && updatedInfo["CFBundleDisplayName"] as? String == "New name")
        precondition(updatedInfo["CFBundleIdentifier"] as? String == firstID && updatedInode != firstInode)
        try verifySignature(app)

        let brokenHelper = root.appendingPathComponent("broken-launcher")
        try Data().write(to: brokenHelper)
        try fails { try install(profile, "Do not commit", refresh: true, launcher: brokenHelper) }
        let rollbackInode = try inode(app)
        precondition(rollbackInode == updatedInode)
        try verifySignature(app)

        let otherApp = try install(otherProfile, name)
        let otherInfo = try plist(otherApp)
        precondition(otherApp != app && otherInfo["CFBundleIdentifier"] as? String != firstID)
        let removed = try remove(profile)
        let removedAgain = try remove(profile)
        precondition(removed && !removedAgain && fm.fileExists(atPath: otherApp.path))

        // A symlink to another owned bundle is not itself owned.
        try fm.createSymbolicLink(at: app, withDestinationURL: otherApp)
        try fails { try install(profile, name, refresh: true) }
        try fails { try remove(profile) }
        let linkDestination = try fm.destinationOfSymbolicLink(atPath: app.path)
        precondition(linkDestination == otherApp.path)
        try fm.removeItem(at: app)
        // A valid Phone Plus bundle for a different profile is foreign at this path.
        try fm.copyItem(at: otherApp, to: app)
        try fails { try install(profile, name, refresh: true) }
        try fails { try remove(profile) }
        try verifySignature(app)
        try fm.removeItem(at: app)
        // A user bundle with the expected pathname is not owned either.
        try fm.createDirectory(at: app, withIntermediateDirectories: false)
        let sentinel = app.appendingPathComponent("sentinel")
        try Data("user file".utf8).write(to: sentinel)
        try fails { try install(profile, "Different display name", refresh: true) }
        try fails { try remove(profile) }
        precondition(fm.fileExists(atPath: sentinel.path))
        try verifySignature(otherApp)
        let entries = try fm.contentsOfDirectory(atPath: directory.path)
        precondition(!entries.contains { $0.hasPrefix(".phone-plus-mapping.") })
        print("App shortcut packaging, signatures, stable identity, refresh and ownership checks passed")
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

    private static func verifySignature(_ app: URL) throws {
        let verifier = Process()
        verifier.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        verifier.arguments = ["--verify", "--strict", app.path]
        try verifier.run()
        verifier.waitUntilExit()
        precondition(verifier.terminationStatus == 0, "Shortcut failed signature verification")
    }

    private static func fails<T>(_ body: () throws -> T) throws {
        do { _ = try body() } catch { return }
        preconditionFailure("Expected this operation to be refused")
    }
}
