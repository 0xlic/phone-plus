import Foundation

@main
struct PhoneProfilesTests {
    static func main() {
        let suite = "PhonePlusTests.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("192.0.2.1:10000", forKey: "lastAddr")
        defaults.set("Primary", forKey: "lastPhoneName")
        defaults.set(MirrorQuality.high.rawValue, forKey: "mirrorQuality")
        let store = PhoneStore(defaults: defaults)
        let primary = store.phones[0]
        precondition(store.activeID == primary.id && primary.mirror.quality == .high)
        let backup = PhoneProfile(name: "Backup", model: "Pixel")
        store.add(backup)
        let app = ProjectionApp(package: "com.example.app", name: "Example")
        store.update(backup.id) { $0.mirror.audio = false; $0.apps.append(app) }
        precondition(store.activeID == primary.id && store.phones[0].mirror.audio)
        store.select(backup.id, paused: true)
        let reopened = PhoneStore(defaults: defaults)
        precondition(reopened.activeID == backup.id && reopened.paused)
        precondition(reopened.phone(backup.id)?.apps == [app] && reopened.phone(backup.id)?.mirror.audio == false)
        reopened.remove(backup.id)
        precondition(reopened.activeID == nil && reopened.phones.count == 1)
        reopened.remove(primary.id)
        precondition(PhoneStore(defaults: defaults).phones.isEmpty, "Removal must not resurrect the legacy profile")

        let output = """
        scrcpy 3.3.4
        [server] INFO: List of apps:
         * 系统应用                           com.example.system
         - 电影应用                           com.example.movies
         - A rather long application label that wraps onto another line
                                          com.example.longapp
         - Duplicate                         com.example.movies
         - Invalid                           com.example;invalid
         * Another system application with a long label
                                          com.example.systemlong
        """
        let apps = ProjectionCatalog.parse(output)!
        precondition(apps.count == 2)
        precondition(apps.contains(.init(package: "com.example.movies", name: "电影应用")))
        precondition(apps.contains(.init(package: "com.example.longapp", name: "A rather long application label that wraps onto another line")))
        precondition(ProjectionCatalog.parse(output.replacingOccurrences(of: "\n", with: "\r\n")) == apps)
        precondition(ProjectionCatalog.parse("[server] ERROR: device unavailable") == nil)
        precondition(ProjectionCatalog.parse("[server] INFO: List of apps:") == [])
        precondition(ProjectionCatalog.parse("[server] INFO: List of apps:\n * Settings   com.android.settings") == [])
        precondition(AndroidAppLaunch.package(from: URL(string: "phoneplus://launch?package=com.example.app")!) == app.package)
        precondition(AndroidAppLaunch.package(from: URL(string: "phoneplus://launch?package=com.example.app&extra=1")!) == nil)
        print("Phone profiles, migration, catalog and app routing tests passed")
    }
}
