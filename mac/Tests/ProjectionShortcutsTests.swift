import Foundation

@main struct ProjectionShortcutsTests {
    static func main() throws {
        let suite = "paneo-shortcut-tests-\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = ProjectionShortcutStore(defaults: defaults)
        precondition(store.wireValue == nil)
        precondition(Set(ProjectionShortcut.all.map(\.id)).count == ProjectionShortcut.all.count)
        let custom = ProjectionKey(key: 91, modifiers: 8)
        precondition(store.set(custom, for: "back"))
        precondition(store.wireValue == "91,8,98,0")
        precondition(ProjectionShortcutStore(defaults: defaults).overrides["back"] == custom)
        precondition(!store.set(custom, for: "home"))
        precondition(!store.set(ProjectionKey(key: 115, modifiers: 8), for: "home"))
        precondition(!store.set(ProjectionKey(key: 8, modifiers: 8), for: "home")) // Back alias
        precondition(!store.set(ProjectionKey(key: 0x4000004F, modifiers: 9), for: "home")) // horizontal flip alias
        precondition(!store.set(ProjectionKey(key: 97, modifiers: 0), for: "home"))
        precondition(!store.set(custom, for: "unknown"))
        store.reset("back")
        precondition(store.wireValue == nil)
        precondition(store.set(ProjectionKey(key: 118, modifiers: 2), for: "paste"))
        precondition(store.wireValue == "118,2,118,0")
        store.reset()
        precondition(ProjectionShortcutStore(defaults: defaults).wireValue == nil)
        defaults.set(Data("invalid".utf8), forKey: ProjectionShortcutStore.defaultsKey)
        precondition(ProjectionShortcutStore(defaults: defaults).wireValue == nil)
        let invalid = ["unknown": custom, "home": ProjectionKey(key: 97, modifiers: 0)]
        defaults.set(try JSONEncoder().encode(invalid), forKey: ProjectionShortcutStore.defaultsKey)
        precondition(ProjectionShortcutStore(defaults: defaults).wireValue == nil)
        let env = ScreenMirror.scrcpyEnvironment(for: "/nonexistent/scrcpy", adb: "/test/adb",
            base: [ProjectionShortcutStore.environmentKey: "untrusted"])
        precondition(env[ProjectionShortcutStore.environmentKey] == nil)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let metadata = root.appendingPathComponent("paneo-scrcpy.json")
        try Data("{\"hiDPIFlex\":true,\"shortcutMapping\":1}".utf8).write(to: metadata)
        precondition(ScreenMirror.scrcpyMetadata(for: root.appendingPathComponent("scrcpy").path)?.shortcutMapping == true)
        print("Shortcut catalog, persistence, conflicts, resets, validation and engine capability passed")
    }
}
