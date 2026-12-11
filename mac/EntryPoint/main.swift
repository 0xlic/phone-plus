import AppKit
import Darwin

// Never let a broken pipe (e.g. writing to an ADB/scrcpy helper whose child
// exited on phone disconnect) terminate the app with SIGPIPE.
signal(SIGPIPE, SIG_IGN)

// Exercise the actual settings window (including its native toolbar) in the
// existing developer snapshot mode. Never load real profiles or start ADB.
private func saveSettingsSnapshots(to directory: URL) {
    let suite = "Paneo.Snapshots.\(UUID().uuidString)"
    guard let defaults = UserDefaults(suiteName: suite) else { return }
    defer { defaults.removePersistentDomain(forName: suite) }
    let store = PhoneStore(defaults: defaults)
    let phone = PhoneProfile(name: "V2339A", model: "V2339A")
    store.add(phone)
    store.add(PhoneProfile(name: "Pixel 8", model: "Pixel 8", transport: .usb))
    store.select(phone.id, paused: true)
    let window = makePhoneSettingsWindow(model: SettingsModel(store: store), onClose: {})
    defer { window.close() }
    for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", NSAppearance.Name.darkAqua)] {
        window.appearance = NSAppearance(named: appearance)
        window.displayIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.12))
        guard let frame = window.contentView?.superview else { continue }
        frame.layoutSubtreeIfNeeded()
        guard let rep = frame.bitmapImageRepForCachingDisplay(in: frame.bounds) else { continue }
        frame.cacheDisplay(in: frame.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: directory.appendingPathComponent("settings-\(name).png"))
    }
}

// MARK: - Executable entry point
let app = NSApplication.shared
if CommandLine.arguments.contains("--uninstall") {
    AppInstall.uninstall()
    exit(0)
}
if let i = CommandLine.arguments.firstIndex(of: "--snapshot"), i + 1 < CommandLine.arguments.count {
    app.setActivationPolicy(.prohibited)
    let directory = URL(fileURLWithPath: CommandLine.arguments[i + 1])
    saveSnapshots(to: directory)
    saveSettingsSnapshots(to: directory)
    exit(0)
}
// (Dev) Log Local Network permission status and exit: open -n <app> --args --check-network
// Launching the binary directly from Terminal checks Terminal's permission, so launch via `open`.
if CommandLine.arguments.contains("--check-network") {
    app.setActivationPolicy(.prohibited)
    LocalNetwork.check(timeout: 5) { s in log(L("Local Network check: ") + "\(s)"); exit(0) }
    app.run()
}
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
