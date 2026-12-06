import CoreGraphics
import CryptoKit
import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers

// Compile with the same sources as PhoneProfiles.swift, replacing that test with this one.
// Run with the built launcher helper and both bundled icons.
@main
struct AppShortcutsTests {
    static func main() throws {
        guard CommandLine.arguments.count == 4 else {
            fatalError("Usage: app-shortcut-tests NATIVE_LAUNCHER APP_ICON.icns DEVICE_ICON.icns")
        }
        let helper = URL(fileURLWithPath: CommandLine.arguments[1])
        let icon = URL(fileURLWithPath: CommandLine.arguments[2])
        let deviceIcon = URL(fileURLWithPath: CommandLine.arguments[3])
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

        let entries = try fm.contentsOfDirectory(atPath: directory.path)
        precondition(!entries.contains { $0.hasPrefix(".paneo-mapping.") })
        // Foundation may keep the macOS /var alias; use the real path for strict no-symlink checks.
        guard let canonicalPath = realpath(root.path, nil) else { throw POSIXError(.ENOENT) }
        defer { free(canonicalPath) }
        let layoutRoot = URL(fileURLWithPath: String(cString: canonicalPath), isDirectory: true)
            .appendingPathComponent("profile-layouts", isDirectory: true)
        try testDeviceLaunchers(root: layoutRoot, helper: helper, icon: deviceIcon, previousIcon: icon)
        try testProfileDirectories(root: layoutRoot, helper: helper, icon: icon, iconBytes: sourceIcon)
        try testOldLaunchersAreUnmanaged(root: layoutRoot, helper: helper, icon: icon)
        try testReconciliationAfterProfileReplacement(root: layoutRoot, helper: helper, icon: icon)
        try testForeignActivePaths(root: layoutRoot, helper: helper, icon: icon)
        print("App shortcut naming, profile migration and deletion, active-folder switching, signatures, icons, and ownership checks passed")
    }

    private struct ShortcutPaths {
        let applications: URL
        let storage: URL
        var visible: URL { applications.appendingPathComponent("Paneo", isDirectory: true) }
        func directory(_ profile: UUID) -> URL { AppShortcuts.directory(for: profile, storage: storage) }

        init(_ root: URL, _ scenario: String) {
            let base = root.appendingPathComponent(scenario, isDirectory: true)
            applications = base.appendingPathComponent("Applications", isDirectory: true)
            storage = base.appendingPathComponent("Library/Application Support/Paneo/Shortcuts.noindex", isDirectory: true)
        }

        func activate(_ profile: UUID?, saved: Set<UUID>, packages: [UUID: Set<String>]? = nil) throws {
            try AppShortcuts.activate(profileID: profile, savedProfiles: saved, savedPackages: packages,
                                      applications: applications, storage: storage)
        }
    }

    private static func testProfileDirectories(root: URL, helper: URL, icon: URL, iconBytes: Data) throws {
        let fm = FileManager.default
        let first = UUID(), second = UUID(), deleted = UUID()
        let package = "com.example.migration", stalePackage = "com.example.unmapped"
        let paths = ShortcutPaths(root, "migration")
        func install(_ profile: UUID, _ directory: URL, package: String = "com.example.migration",
                     name: String = "Migrated shortcut", refresh: Bool = false, iconURL: URL? = nil) throws -> URL {
            try AppShortcuts.install(profileID: profile, package: package, displayName: name, refresh: refresh,
                                     directory: directory, launcherURL: helper, iconURL: iconURL, fallbackIconURL: nil)
        }
        let saved: Set<UUID> = [first, second]
        let packages: [UUID: Set<String>] = [first: [package], second: [package]]
        func activate(_ profile: UUID?) throws { try paths.activate(profile, saved: saved, packages: packages) }
        func expectVisible(_ profile: UUID, bundle: URL) throws {
            let visibleBundle = paths.visible.appendingPathComponent(bundle.lastPathComponent, isDirectory: true)
            try expect(fm.destinationOfSymbolicLink(atPath: paths.visible.path) == paths.directory(profile).path,
                       "The visible path must link directly to the active profile")
            try expect(fm.contentsOfDirectory(atPath: paths.visible.path) == [bundle.lastPathComponent],
                       "Only shortcuts for the active profile should be visible")
            try expect(inode(visibleBundle) == inode(bundle), "The visible bundle must be the stored bundle, not a copy")
            try expect(plist(visibleBundle)["PhonePlusProfileID"] as? String == profile.uuidString.lowercased(),
                       "Same-named shortcuts must switch to the active phone's mapping")
        }

        try activate(nil)
        try expect(!entryExists(paths.visible), "No phone should mean no active link")
        let oldFirst = try install(first, paths.visible, iconURL: icon)
        let oldSecond = try install(second, paths.visible, iconURL: icon)
        let deletedBundle = try install(deleted, paths.visible, name: "Deleted phone")
        let staleBundle = try install(first, paths.visible, package: stalePackage, name: "Removed mapping")
        try Data("Finder metadata".utf8).write(to: paths.visible.appendingPathComponent(".DS_Store"))

        // Even a current Paneo bundle in the pre-Paneo folder is outside the migration scope.
        let prePaneo = paths.applications.appendingPathComponent("Phone Plus", isDirectory: true)
        let skipped = try install(second, prePaneo, iconURL: icon)
        let skippedInode = try inode(skipped)
        let prePaneoInode = try inode(prePaneo)

        let plistPath = "Contents/Info.plist"
        let oldSecondMetadata = try plist(oldSecond)
        let firstInode = try inode(oldFirst), secondInode = try inode(oldSecond)
        let firstPlist = try Data(contentsOf: oldFirst.appendingPathComponent(plistPath))
        let secondPlist = try Data(contentsOf: oldSecond.appendingPathComponent(plistPath))

        try activate(first)
        let firstDir = paths.directory(first), secondDir = paths.directory(second)
        let firstApp = firstDir.appendingPathComponent(oldFirst.lastPathComponent, isDirectory: true)
        let secondApp = secondDir.appendingPathComponent(oldSecond.lastPathComponent, isDirectory: true)
        try expect(inode(firstApp) == firstInode && inode(secondApp) == secondInode, "Migration should move signed bundles intact")
        try expect(Data(contentsOf: firstApp.appendingPathComponent(plistPath)) == firstPlist &&
                   Data(contentsOf: secondApp.appendingPathComponent(plistPath)) == secondPlist, "Migration must preserve mapping metadata")
        try verifySignature(firstApp)
        try verifySignature(secondApp)
        try expectIcon(firstApp, iconBytes)
        try expectIcon(secondApp, iconBytes)
        try expect(!entryExists(deletedBundle) && !entryExists(staleBundle), "Obsolete Paneo mappings should be retired")
        try expect(!entryExists(paths.directory(deleted)), "A deleted phone must not be recreated by migration")
        try expect(inode(prePaneo) == prePaneoInode && inode(skipped) == skippedInode,
                   "Activation must leave the pre-Paneo directory and its shortcuts in place")
        try verifySignature(skipped)
        try expectVisible(first, bundle: firstApp)
        let resolvedNotif = AppShortcuts.notificationBundleURL(profileID: first, package: package,
                                                               directory: firstDir, launcherURL: helper)
        try expect(resolvedNotif?.standardizedFileURL == firstApp.standardizedFileURL &&
                   (try resolvedNotif.map(inode)) == firstInode,
                   "Matching launcher hash should resolve standalone notification bundle")
        let otherLauncher = root.appendingPathComponent("other-launcher")
        try Data([0xcf, 0xfa, 0xed, 0xfe, 0x01, 0x02]).write(to: otherLauncher)
        try expect(AppShortcuts.notificationBundleURL(profileID: first, package: package,
                                                      directory: firstDir, launcherURL: otherLauncher) == nil,
                   "Stale launcher hash must not be used for standalone notification delivery")
        try activate(first)
        try expectVisible(first, bundle: firstApp)
        try activate(second)
        try expectVisible(second, bundle: secondApp)
        try activate(nil)
        try expect(!entryExists(paths.visible) && inode(firstApp) == firstInode && inode(secondApp) == secondInode,
                   "Disconnect should unpublish the active link without touching the physical shortcuts")
        try activate(first)
        try expectVisible(first, bundle: firstApp)

        // Updating the inactive phone has no effect on either the active link or its app.
        let migratedIcon = try AppShortcuts.iconData(profileID: second, package: package, directory: secondDir)
        try expect(migratedIcon == iconBytes, "Inactive shortcuts must still supply their installed icons")
        let refreshed = try install(second, secondDir, package: package, refresh: true)
        let refreshedMetadata = try plist(refreshed)
        try expect(refreshed.lastPathComponent == firstApp.lastPathComponent && !entryExists(secondApp) &&
                   refreshedMetadata["CFBundleExecutable"] as? String == "paneo-native-launcher",
                   "After refresh, separate profile directories can use the same filename")
        try expect(refreshedMetadata["CFBundleIdentifier"] as? String == oldSecondMetadata["CFBundleIdentifier"] as? String,
                   "Refresh must preserve the mapping's bundle identifier")
        try expectIcon(refreshed, iconBytes)
        try verifySignature(refreshed)
        try expectVisible(first, bundle: firstApp)
        try expect(inode(firstApp) == firstInode, "An inactive refresh must not touch the active bundle")
        try activate(second)
        try expectVisible(second, bundle: refreshed)

        // Deleting a profile must not follow links or remove unrelated files in its directory.
        let note = Data("preserve user-owned entries".utf8)
        let foreign = firstDir.appendingPathComponent("Foreign.app", isDirectory: true)
        let foreignNote = foreign.appendingPathComponent("sentinel")
        let foreignLink = firstDir.appendingPathComponent("Other phone.app", isDirectory: true)
        try fm.createDirectory(at: foreign, withIntermediateDirectories: false)
        try note.write(to: foreignNote)
        try fm.createSymbolicLink(at: foreignLink, withDestinationURL: refreshed)
        try AppShortcuts.removeProfile(profileID: first, storage: paths.storage)
        try AppShortcuts.removeProfile(profileID: first, storage: paths.storage)
        try expect(!entryExists(firstApp), "Deleting a profile must remove its managed bundle")
        try expect(Data(contentsOf: foreignNote) == note && fm.destinationOfSymbolicLink(atPath: foreignLink.path) == refreshed.path,
                   "Deleting a profile must preserve foreign bundles and symlinks")
        try expectVisible(second, bundle: refreshed)
        try AppShortcuts.removeProfile(profileID: second, storage: paths.storage)
        try paths.activate(nil, saved: [])
        try expect(!entryExists(refreshed) && !entryExists(paths.visible), "Removing the active profile must not leave a visible link")
    }

    private static func testDeviceLaunchers(root: URL, helper: URL, icon: URL, previousIcon: URL) throws {
        let fm = FileManager.default
        let directory = root.appendingPathComponent("Paneo Devices", isDirectory: true)
        let first = UUID(), second = UUID()
        func sync(_ names: [UUID: String]) throws {
            try AppShortcuts.syncDevices(names, directory: directory, launcherURL: helper, iconURL: icon)
        }
        try sync([:])
        precondition(!entryExists(directory))
        let name = "测试手机"
        let apps = ["\(name).app", "\(name) (2).app"].map { directory.appendingPathComponent($0) }
        try AppShortcuts.syncDevices([first: name], directory: directory, launcherURL: helper, iconURL: previousIcon)
        let previous = try plist(apps[0])
        try sync([first: name])
        let original = try plist(apps[0])
        let originalInode = try inode(apps[0])
        let deviceArtwork = try Data(contentsOf: icon)
        try expect(deviceArtwork != Data(contentsOf: previousIcon), "Device and Paneo artwork should differ")
        try expectIcon(apps[0], deviceArtwork)
        precondition(original["CFBundleIdentifier"] as? String == previous["CFBundleIdentifier"] as? String)
        precondition(original["CFBundleDisplayName"] as? String == name)
        precondition(original["PhonePlusProfileID"] as? String == first.uuidString.lowercased())
        precondition(original["PhonePlusDeviceLauncher"] as? Bool == true)
        precondition(original["PhonePlusAndroidPackage"] == nil)
        try sync([first: name, second: name])
        let other = try plist(apps[1])
        try expect(inode(apps[0]) == originalInode, "Adding a same-name phone replaced the first launcher")
        precondition(other["PhonePlusProfileID"] as? String == second.uuidString.lowercased())
        precondition(original["CFBundleIdentifier"] as? String != other["CFBundleIdentifier"] as? String)
        try verifySignature(apps[0])
        try expectIcon(apps[1], deviceArtwork)
        try verifySignature(apps[1])

        let foreign = directory.appendingPathComponent("Unrelated.app")
        try fm.createDirectory(at: foreign, withIntermediateDirectories: false)
        try sync([first: "工作手机", second: name])
        let renamed = directory.appendingPathComponent("工作手机.app")
        let renamedInfo = try plist(renamed)
        precondition(renamedInfo["CFBundleIdentifier"] as? String == original["CFBundleIdentifier"] as? String)
        precondition(!entryExists(apps[0]) && entryExists(apps[1]))
        try sync([first: "工作手机"])
        precondition(entryExists(renamed) && !entryExists(apps[0]) && !entryExists(apps[1]))
        try sync([:])
        precondition(!entryExists(renamed) && entryExists(foreign))
    }

    private static func testOldLaunchersAreUnmanaged(root: URL, helper: URL, icon: URL) throws {
        let fm = FileManager.default
        let profile = UUID(), package = "com.example.oldlauncher", name = "Old shortcut"
        let paths = ShortcutPaths(root, "old-launcher")
        func install(_ directory: URL, refresh: Bool = false) throws -> URL {
            try AppShortcuts.install(profileID: profile, package: package, displayName: name, refresh: refresh,
                                     directory: directory, launcherURL: helper, iconURL: icon, fallbackIconURL: nil)
        }
        let oldApp = try install(paths.visible)
        let plistURL = oldApp.appendingPathComponent("Contents/Info.plist")
        let binaries = oldApp.appendingPathComponent("Contents/MacOS", isDirectory: true)
        let oldExecutable = "phone-plus-native-launcher"
        var metadata = try plist(oldApp)
        metadata["CFBundleExecutable"] = oldExecutable
        try fm.moveItem(at: binaries.appendingPathComponent("paneo-native-launcher"),
                        to: binaries.appendingPathComponent(oldExecutable))
        try PropertyListSerialization.data(fromPropertyList: metadata, format: .xml, options: 0).write(to: plistURL)
        try codesign(["--force", "--sign", "-", oldApp.path])
        try verifySignature(oldApp)
        let visibleInode = try inode(paths.visible), oldInode = try inode(oldApp)

        try fails { try paths.activate(profile, saved: [profile]) }
        let storage = paths.directory(profile)
        let storedOldApp = storage.appendingPathComponent(oldApp.lastPathComponent, isDirectory: true)
        try expect(inode(paths.visible) == visibleInode && inode(oldApp) == oldInode && !entryExists(storedOldApp),
                   "Do not migrate an old launcher or replace the Paneo directory that contains it")

        try fm.createDirectory(at: storage, withIntermediateDirectories: true)
        try fm.copyItem(at: oldApp, to: storedOldApp)
        let storedOldInode = try inode(storedOldApp)
        try expect(AppShortcuts.iconData(profileID: profile, package: package, directory: storage) == nil,
                   "Do not read an old launcher as a managed shortcut")
        try expect(!AppShortcuts.remove(profileID: profile, package: package, directory: storage),
                   "Do not remove an old launcher as a managed shortcut")
        let current = try install(storage, refresh: true)
        try expect(current.lastPathComponent == "\(name) (2).app" && inode(storedOldApp) == storedOldInode,
                   "Treat an old launcher as a foreign filename occupant instead of refreshing it")
        try AppShortcuts.removeProfile(profileID: profile, storage: paths.storage)
        try expect(!entryExists(current) && inode(storedOldApp) == storedOldInode,
                   "Deleting a profile must remove its current shortcut but preserve the old launcher")
        try paths.activate(nil, saved: [])
        try expect(inode(storedOldApp) == storedOldInode && inode(oldApp) == oldInode,
                   "Reconciliation must leave old launchers in storage and under Applications untouched")
        try verifySignature(storedOldApp)
        try verifySignature(oldApp)
    }

    private static func testReconciliationAfterProfileReplacement(root: URL, helper: URL, icon: URL) throws {
        let fm = FileManager.default
        let old = UUID(), replacement = UUID()
        let package = "com.example.readded", obsolete = "com.example.unmapped"
        let paths = ShortcutPaths(root, "profile-replacement")
        func install(_ profile: UUID, _ package: String, name: String) throws -> URL {
            try AppShortcuts.install(profileID: profile, package: package, displayName: name,
                                     directory: paths.directory(profile), launcherURL: helper, iconURL: icon, fallbackIconURL: nil)
        }
        let oldApp = try install(old, package, name: "Re-added app")
        try paths.activate(old, saved: [old], packages: [old: [package]])
        let newApp = try install(replacement, package, name: "Re-added app")
        let newInode = try inode(newApp)
        let staleApp = try install(replacement, obsolete, name: "Unmapped app")

        // Simulate restarting after saving the replacement profile without explicit disk cleanup.
        try paths.activate(replacement, saved: [replacement], packages: [replacement: [package]])
        try expect(!entryExists(oldApp) && !entryExists(staleApp), "Activation must retire orphaned profiles and mappings in storage")
        try expect(fm.destinationOfSymbolicLink(atPath: paths.visible.path) == paths.directory(replacement).path &&
                   inode(paths.visible.appendingPathComponent(newApp.lastPathComponent)) == newInode,
                   "A re-added phone must expose only shortcuts belonging to its new UUID")
        try expect(plist(newApp)["PhonePlusProfileID"] as? String == replacement.uuidString.lowercased(),
                   "A replacement phone cannot inherit the deleted phone's mapping")
        try verifySignature(newApp)
    }

    private static func testForeignActivePaths(root: URL, helper: URL, icon: URL) throws {
        let fm = FileManager.default
        let profile = UUID()
        let blocked = ShortcutPaths(root, "unmanaged-visible-directory")
        try fm.createDirectory(at: blocked.visible, withIntermediateDirectories: true)
        let oldDirectoryInode = try inode(blocked.visible)
        try fails { try blocked.activate(profile, saved: [profile]) }
        try expect(inode(blocked.visible) == oldDirectoryInode, "Do not replace a preexisting directory, even if it is empty")

        let mixed = ShortcutPaths(root, "mixed-visible-directory")
        let owned = try AppShortcuts.install(profileID: profile, package: "com.example.mixed", displayName: "Managed",
                                             directory: mixed.visible, launcherURL: helper, iconURL: icon, fallbackIconURL: nil)
        let ownedInode = try inode(owned)
        let note = Data("unmanaged user data".utf8)
        let marker = mixed.visible.appendingPathComponent("Note.txt")
        try note.write(to: marker)
        try fails { try mixed.activate(profile, saved: [profile]) }
        let migrated = mixed.directory(profile).appendingPathComponent(owned.lastPathComponent, isDirectory: true)
        try expect(Data(contentsOf: marker) == note && !entryExists(owned) && inode(migrated) == ownedInode,
                   "Migrate managed bundles but leave a mixed real directory and its foreign files in place")
        try verifySignature(migrated)

        let linked = ShortcutPaths(root, "foreign-visible-link")
        try fm.createDirectory(at: linked.applications, withIntermediateDirectories: true)
        let missingTarget = linked.applications.appendingPathComponent("Missing", isDirectory: true)
        try fm.createSymbolicLink(at: linked.visible, withDestinationURL: missingTarget)
        try fails { try linked.activate(profile, saved: [profile]) }
        try linked.activate(nil, saved: [profile])
        try expect(fm.destinationOfSymbolicLink(atPath: linked.visible.path) == missingTarget.path && !entryExists(missingTarget),
                   "Do not overwrite or follow a dangling foreign link, including on disconnect")

        let linkedParent = ShortcutPaths(root, "linked-storage-ancestor")
        let linkedSupport = linkedParent.storage.deletingLastPathComponent()
        try fm.createDirectory(at: linkedSupport.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: linkedSupport, withDestinationURL: mixed.storage.deletingLastPathComponent())
        try fails { try linkedParent.activate(profile, saved: [profile]) }
        try expect(!entryExists(linkedParent.visible) && inode(migrated) == ownedInode,
                   "Do not use storage accessed through a symlink ancestor")

        let linkedProfile = ShortcutPaths(root, "linked-profile-directory")
        let profileLink = linkedProfile.directory(profile)
        try fm.createDirectory(at: linkedProfile.storage, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: profileLink, withDestinationURL: mixed.directory(profile))
        try fails { try linkedProfile.activate(profile, saved: [profile]) }
        try fails { try AppShortcuts.removeProfile(profileID: profile, storage: linkedProfile.storage) }
        try expect(fm.destinationOfSymbolicLink(atPath: profileLink.path) == mixed.directory(profile).path &&
                   !entryExists(linkedProfile.visible) && inode(migrated) == ownedInode,
                   "Do not activate, delete, or follow a symlink masquerading as a profile directory")
    }

    private static func entryExists(_ url: URL) -> Bool {
        var result = stat()
        return lstat(url.path, &result) == 0
    }

    private static func expect(_ condition: @autoclosure () throws -> Bool, _ message: String,
                               file: StaticString = #fileID, line: UInt = #line) throws {
        let passed = try condition()
        precondition(passed, message, file: file, line: line)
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
