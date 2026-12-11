import AppKit
import Combine
import Network

// MARK: - Native alerts

private func whenNotModal(_ action: @escaping () -> Void) {
    guard NSApp.modalWindow != nil else { action(); return }
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { whenNotModal(action) }
}

private enum AppAlert {
    private static var pending: [() -> Void] = []
    private static var presenting = false

    static func show(title: String, body: String,
                     actions: [(title: String, run: () -> Void)] = [], onDismissed: (() -> Void)? = nil) {
        // Present after the current action finishes updating the app's state.
        DispatchQueue.main.async {
            pending.append {
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = title
                alert.informativeText = body
                for action in actions { alert.addButton(withTitle: action.title) }
                alert.addButton(withTitle: L("Close")).keyEquivalent = actions.isEmpty ? "\r" : "\u{1b}"
                NSApp.activate(ignoringOtherApps: true)
                let response = alert.runModal()
                let index = response.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
                if actions.indices.contains(index) { actions[index].run() }
                if let onDismissed { DispatchQueue.main.async(execute: onDismissed) }
            }
            presentNext()
        }
    }

    private static func presentNext() {
        // AppKit runs a nested event loop while the dialog is open.
        guard !presenting, !pending.isEmpty else { return }
        presenting = true
        // Direct confirmation dialogs also run a modal loop; never stack a queued alert over one.
        whenNotModal {
            let present = pending.removeFirst()
            present()
            presenting = false
            if !pending.isEmpty { DispatchQueue.main.async { presentNext() } }
        }
    }
}

// MARK: - Menu Bar UI

/// Menu bar status icon: phone outline with a status indicator inside the notch.
/// Outline is black on light menu bars and white on dark menu bars.
/// Gray = connected, red = disconnected, orange = reconnecting.
enum LinkState { case connected, disconnected, working }

enum MenuBarPreferences {
    static let showBatteryKey = "menuBar.showBattery"

    static func showBattery(_ defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: showBatteryKey)
    }
}

/// Pixel-snapped CoreGraphics vector drawing of the Paneo phone icon (11 × 15 pt bezel in an 18 pt bar)
/// so straight edges align cleanly to integer Retina pixels with zero bitmap downsampling blur.
private func drawStatusPhone(originX: CGFloat, ink: NSColor, accent: NSColor, in ctx: CGContext) {
    let centerX = originX + 5.5
    let cameraCenter = CGPoint(x: centerX, y: 13.75)

    ctx.saveGState()
    ctx.beginTransparencyLayer(auxiliaryInfo: nil)
    ctx.setFillColor(ink.cgColor)

    let bezel = CGMutablePath()
    bezel.addRoundedRect(in: CGRect(x: originX, y: 1.5, width: 11.0, height: 15.0), cornerWidth: 2.5, cornerHeight: 2.5)
    bezel.addRoundedRect(in: CGRect(x: originX + 1.5, y: 3.0, width: 8.0, height: 12.0), cornerWidth: 1.0, cornerHeight: 1.0)
    ctx.addPath(bezel)
    ctx.fillPath(using: .evenOdd)

    let notch = CGPath(roundedRect: CGRect(x: centerX - 2.5, y: 11.5, width: 5.0, height: 4.0),
                       cornerWidth: 1.25, cornerHeight: 1.25, transform: nil)
    ctx.addPath(notch)
    ctx.fillPath()

    ctx.setBlendMode(.clear)
    let cutoutRadius: CGFloat = 1.75
    ctx.fillEllipse(in: CGRect(x: cameraCenter.x - cutoutRadius, y: cameraCenter.y - cutoutRadius,
                               width: cutoutRadius * 2, height: cutoutRadius * 2))
    ctx.endTransparencyLayer()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.setFillColor(accent.cgColor)
    let dotRadius: CGFloat = 1.25
    ctx.fillEllipse(in: CGRect(x: cameraCenter.x - dotRadius, y: cameraCenter.y - dotRadius,
                               width: dotRadius * 2, height: dotRadius * 2))
    ctx.restoreGState()
}

/// Rendered as an 11x15pt vector (18pt height). System menu bar provides horizontal padding, so internal margins are minimized.
func statusImage(_ state: LinkState, battery: AndroidBattery? = nil, lowBatteryThreshold: Int = AlertSettings.defaultLowBatteryThreshold) -> NSImage {
    let font = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)
    let label = battery.map { "\($0.level)%" }
    let textSize = label.map { ($0 as NSString).size(withAttributes: [.font: font]) } ?? .zero
    let showsBolt = battery?.isCharging == true
    let boltBaseConfig = NSImage.SymbolConfiguration(pointSize: 8.5, weight: .semibold)
    let boltMetricsSymbol = showsBolt
        ? NSImage(systemSymbolName: "bolt.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(boltBaseConfig)
        : nil
    let boltSize = boltMetricsSymbol?.size ?? .zero
    let originX: CGFloat = battery == nil ? 1.5 : 0.5
    let contentStartX: CGFloat = 14.0 // Bezel spans 0.5...11.5; 2.5pt gap, aligned to integer pixels.
    let boltGap: CGFloat = boltMetricsSymbol != nil ? 1 : 0
    let textStartX = contentStartX + boltSize.width + boltGap
    let totalWidth: CGFloat = battery == nil ? 14 : ceil(textStartX + textSize.width + 0.5)

    let img = NSImage(size: NSSize(width: totalWidth, height: 18), flipped: false) { bounds in
        let dark = NSAppearance.currentDrawing().bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        let ink: NSColor = dark ? .white : .black
        let accent: NSColor
        switch state {
        case .connected:
            accent = NSColor(white: dark ? 0.72 : 0.34, alpha: 1)
        case .disconnected:
            accent = NSColor(srgbRed: dark ? 1 : 0.82, green: dark ? 0.28 : 0.08, blue: dark ? 0.30 : 0.14, alpha: 1)
        case .working:
            accent = dark ? NSColor(srgbRed: 1, green: 0.72, blue: 0.23, alpha: 1)
                          : NSColor(srgbRed: 0.73, green: 0.36, blue: 0.02, alpha: 1)
        }
        if let ctx = NSGraphicsContext.current?.cgContext {
            drawStatusPhone(originX: originX, ink: ink, accent: accent, in: ctx)
        }

        if let battery, let label {
            if showsBolt {
                let boltColor = dark
                    ? NSColor(srgbRed: 0.28, green: 0.88, blue: 0.46, alpha: 1)
                    : NSColor(srgbRed: 0.10, green: 0.62, blue: 0.25, alpha: 1)
                let tintedBolt = NSImage(systemSymbolName: "bolt.fill", accessibilityDescription: nil)?
                    .withSymbolConfiguration(boltBaseConfig.applying(.init(paletteColors: [boltColor])))
                if let tintedBolt {
                    let boltRect = NSRect(
                        x: contentStartX,
                        y: round((bounds.height - boltSize.height) / 2),
                        width: boltSize.width,
                        height: boltSize.height
                    )
                    tintedBolt.draw(in: boltRect)
                }
            }
            let textColor: NSColor
            if battery.isLow(threshold: lowBatteryThreshold) {
                textColor = dark
                    ? NSColor(srgbRed: 1, green: 0.36, blue: 0.34, alpha: 1)
                    : NSColor(srgbRed: 0.82, green: 0.12, blue: 0.14, alpha: 1)
            } else {
                textColor = ink
            }
            let textOrigin = NSPoint(
                x: textStartX,
                y: round((bounds.height - textSize.height) / 2)
            )
            (label as NSString).draw(at: textOrigin, withAttributes: [
                .font: font,
                .foregroundColor: textColor,
            ])
        }
        return true
    }
    img.isTemplate = false
    img.accessibilityDescription = battery.map { "\(appName), \($0.accessibilityDescription)" } ?? appName
    return img
}

// A single TCP handshake to the connected ADB endpoint. No ADB command,
// payload, background polling, or interaction with the current transport.
final class MenuLatencyProbe {
    private let queue = DispatchQueue(label: "menu-latency")
    private var connection: NWConnection? // main run loop only

    static func endpoint(_ address: String) -> (host: String, port: UInt16)? {
        guard let separator = address.lastIndex(of: ":"),
              let port = UInt16(address[address.index(after: separator)...]), port > 0 else { return nil }
        var host = String(address[..<separator])
        if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        // Stored wireless addresses are numeric IP literals, not hostnames.
        let ip = host.split(separator: "%", maxSplits: 1).first.map(String.init) ?? ""
        guard IPv4Address(ip) != nil || IPv6Address(ip) != nil else { return nil }
        return (host, port)
    }

    func start(address: String, complete: @escaping (Int?) -> Void) {
        cancel()
        guard let (host, rawPort) = Self.endpoint(address), let port = NWEndpoint.Port(rawValue: rawPort) else {
            complete(nil)
            return
        }
        let probe = NWConnection(host: NWEndpoint.Host(host), port: port, using: .tcp)
        connection = probe
        let start = DispatchTime.now().uptimeNanoseconds
        let finish: (Int?) -> Void = { [weak self, weak probe] result in
            RunLoop.main.perform(inModes: [.default, .eventTracking]) {
                guard let self, let probe, self.connection === probe else { return }
                self.cancel()
                complete(result)
            }
        }
        probe.stateUpdateHandler = { state in
            switch state {
            case .ready:
                let duration = DispatchTime.now().uptimeNanoseconds - start
                finish(max(1, Int((duration + 500_000) / 1_000_000)))
            case .failed: finish(nil)
            default: break
            }
        }
        probe.start(queue: queue)
        queue.asyncAfter(deadline: .now() + .seconds(2)) { finish(nil) }
    }

    func cancel() {
        let previous = connection
        connection = nil
        previous?.stateUpdateHandler = nil
        previous?.cancel()
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    let reviver = Reviver()
    let queue = DispatchQueue(label: "phone-connection")
    let store = PhoneStore()
    let mirror = ScreenMirror()
    lazy var settingsModel = SettingsModel(store: store)
    lazy var panelModel = PanelModel(mirror: mirror)
    private var storeObserver: AnyCancellable?
    private var item: NSStatusItem!
    private var panel: MenuPanel!
    private let capturePreviewHUD = CapturePreviewHUD()
    private let menuLatencyProbe = MenuLatencyProbe()
    private let notificationMonitor = PhoneNotificationMonitor()
    private let notificationDeliverer = PhoneNotificationDeliverer()
    private let callMonitor = PhoneCallMonitor()
    private let callHUD = CallHUD()
    private var callPreviewToggle = false
    private let smsMonitor = PhoneSmsMonitor()
    private let smsHUD = SmsHUD()
    private let fileMountManager = PhoneFileMountManager()
    private var smsPreviewToggle = false
    private let batteryHUD = BatteryHUD()
    private var lowBatteryTracker = LowBatteryAlertTracker()
    private var usbMonitor: USBDeviceMonitor?
    private var attachedUSBSerials: Set<String> = []
    private var dismissedUSBUpgradeSerials: Set<String> = []
    private var usbUpgradeProbeToken = 0
    private var pendingUSBCheck = false
    private var pendingNewlyAttachedUSBSerials: Set<String> = []
    private var deferredUSBUpgradeForRecording = false
    private var setupWindow: NSWindow?
    private var settingsWindow: NSWindow?
    private var pendingLaunches: [ProjectionLaunch] = []
    private var openingLaunch: ProjectionLaunch?
    private var launchQueueWaitingForModal = false
    private var appStartupFeedbackID: String?
    private var appStartupNotificationInput: FileHandle?
    private var appStartupDecisionPending = false
    private var catalogResult: Result<[ProjectionApp], Error>?
    private var catalogReaders: [(Result<[ProjectionApp], Error>) -> Void] = []
    private var needsCatalogRefresh = false
    private struct ShortcutKey: Hashable {
        let profileID: UUID
        let package: String
    }
    private var shortcutNames: [ShortcutKey: String] = [:]
    private var deviceShortcutNames: [UUID: String]?
    private var shortcutProfiles: Set<UUID>? // nil until the first sync, including an empty store
    private var shortcutActiveID: UUID?
    private let shortcutQueue = DispatchQueue(label: "phone-app-shortcuts", qos: .utility)
    private var pendingIconPackages: Set<String> = []
    private var readingIcons = false
    private var ready = false
    private var busy = false {
        didSet { panelModel.busy = busy; settingsModel.working = busy }
    }
    private var lastPoll = 0
    private var pollInFlight = false
    private var lastBatteryFetch = Date.distantPast
    private var batteryFetchInFlight = false
    private let batteryPollInterval: TimeInterval = 30
    private var retryAfter = Date.distantPast
    private var autoRetry = true

    func applicationWillFinishLaunching(_ note: Notification) {
        if let paneoIconURL, let icon = NSImage(contentsOf: paneoIconURL) {
            NSApp.applicationIconImage = icon
        }
    }

    func applicationDidFinishLaunching(_ note: Notification) {
        PaneoAppearance.applySaved()
        GlobalSettingsMigration.migrateIfNeeded(store: store)
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.target = self
        item.button?.action = #selector(statusClicked(_:))
        item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        panelModel.act = { [weak self] in self?.panelAction($0) }
        panel = MenuPanel(model: panelModel)
        panel.didOpen = { [weak self] in
            self?.measureMenuLatency()
            self?.refreshBatteryIfNeeded(minAge: 5)
        }
        panel.didClose = { [weak self] in self?.clearMenuLatency() }
        storeObserver = store.objectWillChange.sink { [weak self] in
            DispatchQueue.main.async {
                self?.syncProfiles()
                self?.syncShortcuts()
            }
        }
        syncProfiles()
        syncShortcuts()
        settingsModel.add = { [weak self] in self?.addPhone() }
        settingsModel.connect = { [weak self] in self?.connect($0) }
        settingsModel.disconnect = { [weak self] in self?.disconnect() }
        settingsModel.remove = { [weak self] in self?.remove($0) }
        settingsModel.repair = { [weak self] in self?.addPhone(repair: $0) }
        settingsModel.catalog = { [weak self] id, refresh, done in self?.loadCatalog(id, refresh: refresh, done: done) }
        settingsModel.performProjectionAction = { [weak self] action, id in
            guard let self, self.settingsModel.connectedID == id, self.store.activeID == id else { return }
            self.performProjectionAction(action)
        }
        settingsModel.launch = { [weak self] id, package in self?.openApp(id, package: package) }
        settingsModel.revealShortcuts = { [weak self] id in
            self?.shortcutQueue.async {
                DispatchQueue.main.async { NSWorkspace.shared.open(AppShortcuts.directory(for: id)) }
            }
        }
        settingsModel.testNotification = { [weak self] in self?.sendTestPhoneNotification() }
        settingsModel.testCall = { [weak self] in self?.previewCallHUD() }
        settingsModel.testSms = { [weak self] in self?.previewSmsHUD() }
        settingsModel.testLowBattery = { [weak self] in self?.previewLowBatteryHUD() }
        settingsModel.diagnostics = { [weak self] in self?.openLog() }
        settingsModel.refreshBattery = { [weak self] in self?.refreshBatteryIfNeeded(minAge: 5) }
        settingsModel.onMenuBarDisplayChanged = { [weak self] in
            guard let self else { return }
            self.updateStatusItem()
            if MenuBarPreferences.showBattery(), self.panelModel.battery == nil {
                self.refreshBatteryIfNeeded(minAge: 0)
            }
        }
        settingsModel.onAlertSettingsChanged = { [weak self] in
            self?.handleAlertSettingsChanged()
        }
        settingsModel.onFileMountSettingsChanged = { [weak self] in
            self?.syncFileMount()
        }
        fileMountManager.onStateChange = { [weak self] state in
            self?.panelModel.filesMounted = (state.mountedURL != nil)
            self?.panelModel.filesMounting = (state == .mounting)
        }
        fileMountManager.cleanupOrphanMounts()
        settingsModel.loadNotificationAppIcons = { [weak self] id in
            self?.loadNotificationAppIcons(for: id)
        }
        notificationMonitor.onDeliver = { [weak self] profileID, item in
            self?.deliverPhoneNotification(profileID: profileID, item: item)
        }
        notificationMonitor.onRemove = { [weak self] ids in
            self?.notificationDeliverer.remove(identifiers: ids)
        }
        callMonitor.onSnapshotChange = { [weak self] profileID, snapshot in
            self?.handlePhoneCallSnapshot(profileID: profileID, snapshot: snapshot)
        }
        callHUD.onAnswer = { [weak self] in self?.performPhoneCallAction(.accept) }
        callHUD.onEnd = { [weak self] in self?.performPhoneCallAction(.end) }
        callHUD.onSilence = { [weak self] in self?.performPhoneCallAction(.silence) }
        callHUD.onMirror = { [weak self] in self?.openOrFocusPhoneScreen() }
        smsMonitor.onSmsReceived = { [weak self] profileID, message in
            self?.handleIncomingSms(profileID: profileID, message: message)
        }
        mirror.onScreenOffFailed = {
            AppAlert.show(title: L("Couldn’t turn off the phone screen"), body: L("Check the connection and mirroring log."))
        }
        mirror.onExit = { [weak self] target, code, user in self?.mirrorDidExit(target, code: code, byUser: user) }
        mirror.onAppResolutionChange = { [weak self] profileID, package, resolution in
            self?.store.setAppResolution(resolution, profileID: profileID, package: package)
        }
        mirror.onAppDisplayResetRequested = { [weak self] context in self?.resetAppDisplay(context) }
        mirror.onAppLaunchError = { [weak self] package, message in self?.appLaunchFailed(package, message) }
        mirror.onAppStartupTimeout = { [weak self] profileID, package in self?.appStartupTimedOut(profileID, package: package) }
        mirror.onCaptureCompleted = { [weak self] result, windowID in
            self?.capturePreviewHUD.show(result, nearWindowID: windowID)
        }
        mirror.onCaptureFailed = { title, message in
            AppAlert.show(title: title, body: message)
        }
        DispatchQueue.global().async { [weak self] in
            let version = self?.reviver.adbVersion()
            DispatchQueue.main.async { self?.panelModel.adbVersion = version }
        }
        Timer.scheduledTimer(withTimeInterval: 8, repeats: true) { [weak self] _ in self?.refresh() }
        let monitor = USBDeviceMonitor { [weak self] attached, added, removed in
            self?.handleUSBEvent(attached: attached, added: added, removed: removed)
        }
        monitor.start()
        attachedUSBSerials = monitor.currentSerials
        usbMonitor = monitor
        if CommandLine.arguments.contains("--after-move"), UserDefaults.standard.bool(forKey: "wantLogin") {
            AppInstall.setLoginItem(true)
        }
        ready = true
        restingStatus()
        if !pendingLaunches.isEmpty { openNextProjection() }
        else if store.phones.isEmpty && (!UserDefaults.standard.bool(forKey: "setupShown") || CommandLine.arguments.contains("--after-move")) {
            addPhone()
        } else if UserDefaults.standard.bool(forKey: "mirrorOnStartup"), !store.paused,
                  let profile = store.phone(store.activeID) {
            // Use the launch queue so startup shares connection and retry handling
            // with device shortcuts, and never toggles an existing mirror off.
            enqueueLaunch(.screen(profile.id))
            openNextProjection()
        } else if CommandLine.arguments.contains("--after-move"), store.activeID != nil {
            reviveNow()
        } else { refresh() }
        if CommandLine.arguments.contains("--network-help") { openNetworkSettings() }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if let setupWindow { setupWindow.makeKeyAndOrderFront(nil) }
        else if ready, store.activeID != nil { reviveNow() }
        else if ready { showPhoneSettings() }
        return false
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            guard let request = ProjectionLaunch.parse(url) else { continue }
            enqueueLaunch(request)
        }
        openNextProjection()
    }

    func applicationWillTerminate(_ n: Notification) {
        notificationMonitor.stop()
        callMonitor.stop()
        callHUD.dismiss(animated: false)
        smsMonitor.stop()
        smsHUD.dismiss(animated: false)
        fileMountManager.stopSynchronously()
        batteryHUD.dismiss(animated: false)
        usbMonitor?.stop()
        capturePreviewHUD.dismiss(animated: false)
        endAppStartupFeedback()
        mirror.stopAll()
        reviver.shutdown()
    }

    private func syncProfiles() {
        panelModel.phones = store.phones
        panelModel.activeID = store.activeID
        panelModel.lastName = store.phone(store.activeID)?.name
        panelModel.paused = store.paused
        if var info = panelModel.phone, let name = store.phone(settingsModel.connectedID)?.name, info.name != name {
            info.name = name
            panelModel.phone = info
        }
        syncNotificationMonitor()
        syncCallMonitor()
        syncSmsMonitor()
        syncFileMount()
        evaluateLowBatteryReminder()
    }

    private func syncShortcuts() {
        var desired: [ShortcutKey: String] = [:]
        for phone in store.phones {
            for app in phone.apps { desired[ShortcutKey(profileID: phone.id, package: app.package)] = app.name }
        }
        let changed = desired.filter { shortcutNames[$0.key] != $0.value }
        let removed = shortcutNames.keys.filter { desired[$0] == nil }
        if let connectedID = settingsModel.connectedID {
            for key in changed.keys where key.profileID == connectedID && shortcutNames[key] == nil {
                pendingIconPackages.insert(key.package)
            }
            for key in removed where key.profileID == connectedID { pendingIconPackages.remove(key.package) }
        }
        shortcutNames = desired
        let deviceNames = Dictionary(uniqueKeysWithValues: store.phones.map { ($0.id, $0.name) })
        let updateDevices = deviceShortcutNames != deviceNames
        deviceShortcutNames = deviceNames
        let packages = Dictionary(uniqueKeysWithValues: store.phones.map { ($0.id, Set($0.apps.map(\.package))) })
        let profiles = Set(packages.keys), activeID = store.activeID
        let updateLink = shortcutProfiles != profiles || shortcutActiveID != activeID
        shortcutProfiles = profiles
        shortcutActiveID = activeID
        guard updateDevices || updateLink || !changed.isEmpty || !removed.isEmpty else { return }
        shortcutQueue.async {
            var firstError: Error?
            func record(_ error: Error) {
                log("Mac app shortcut: \(error)")
                if firstError == nil { firstError = error }
            }
            if updateDevices {
                do { try AppShortcuts.syncDevices(deviceNames) }
                catch { record(error) }
            }
            if updateLink {
                do { try AppShortcuts.activate(profileID: activeID, savedProfiles: profiles, savedPackages: packages) }
                catch { record(error) }
            }
            for (key, name) in changed {
                do { try Self.installShortcut(key, name: name) }
                catch { record(error) }
                self.publishShortcutIcon(key)
            }
            for key in removed {
                // On a profile change, activate already reconciled every folder with this snapshot.
                if !updateLink {
                    do { _ = try AppShortcuts.remove(profileID: key.profileID, package: key.package) }
                    catch { record(error) }
                }
                DispatchQueue.main.async {
                    self.settingsModel.setAppIcon(nil, profileID: key.profileID, package: key.package)
                }
            }
            if let error = firstError {
                DispatchQueue.main.async {
                    AppAlert.show(title: L("Couldn’t update Mac apps"), body: error.localizedDescription)
                }
            }
        }
        readShortcutIconsIfNeeded()
    }

    private static func installShortcut(_ key: ShortcutKey, name: String) throws {
        let icon = AndroidAppIcons.cachedIcon(profileID: key.profileID, package: key.package)
        try AppShortcuts.install(profileID: key.profileID, package: key.package, displayName: name, refresh: true, iconURL: icon)
    }

    // Called on shortcutQueue, after installation or refresh of the Finder icon.
    private func publishShortcutIcon(_ key: ShortcutKey) {
        let data = try? AppShortcuts.iconData(profileID: key.profileID, package: key.package)
        DispatchQueue.main.async {
            self.settingsModel.setAppIcon(data, profileID: key.profileID, package: key.package)
        }
    }

    private func readShortcutIconsIfNeeded() {
        guard !busy, !readingIcons, !pendingIconPackages.isEmpty, let id = settingsModel.connectedID,
              let serial = panelModel.phone?.serial else { return }
        let generation = settingsModel.connectionGeneration
        let packages = Array(pendingIconPackages.sorted().prefix(AndroidAppIcons.batchSize))
        pendingIconPackages.subtract(packages)
        readingIcons = true
        queue.async {
            let icons = AndroidAppIcons.fetch(packages, serial: serial) { args, timeout in
                self.reviver.adbCommand(args, timeout: timeout)
            }
            DispatchQueue.main.async {
                self.readingIcons = false
                if self.settingsModel.connectedID == id, self.settingsModel.connectionGeneration == generation,
                   self.panelModel.phone?.serial == serial {
                    self.applyShortcutIcons(icons, profileID: id)
                }
                self.readShortcutIconsIfNeeded()
            }
        }
    }

    private func applyShortcutIcons(_ icons: [String: Data], profileID: UUID) {
        // Use current membership and names, not the selection from before the ADB request.
        guard !icons.isEmpty, let phone = store.phone(profileID) else { return }
        let projectionByPackage = Dictionary(uniqueKeysWithValues: phone.apps.map { ($0.package, $0) })
        let notificationPackages = Set(phone.notificationApps.map(\.package))
        let relevant = icons.filter { projectionByPackage[$0.key] != nil || notificationPackages.contains($0.key) }
        guard !relevant.isEmpty else { return }
        shortcutQueue.async {
            for (package, data) in relevant {
                let target = AndroidAppIcons.cachedIcon(profileID: profileID, package: package)
                do {
                    if (try? Data(contentsOf: target)) != data {
                        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                        try data.write(to: target, options: .atomic)
                    }
                    if let app = projectionByPackage[package] {
                        let key = ShortcutKey(profileID: profileID, package: app.package)
                        try Self.installShortcut(key, name: app.name)
                        self.publishShortcutIcon(key)
                    } else {
                        DispatchQueue.main.async {
                            self.settingsModel.setAppIcon(data, profileID: profileID, package: package)
                        }
                    }
                } catch { log("Couldn’t update Mac app icon for \(package): \(error)") }
            }
        }
    }

    private func loadNotificationAppIcons(for profileID: UUID) {
        guard let phone = store.phone(profileID), !phone.notificationApps.isEmpty else { return }
        let packages = phone.notificationApps.map(\.package)
        let isConnected = settingsModel.connectedID == profileID
        shortcutQueue.async {
            var missing: [String] = []
            for package in packages {
                let cached = AndroidAppIcons.cachedIcon(profileID: profileID, package: package)
                if let data = try? Data(contentsOf: cached), !data.isEmpty {
                    DispatchQueue.main.async {
                        self.settingsModel.setAppIcon(data, profileID: profileID, package: package)
                    }
                } else if isConnected {
                    missing.append(package)
                }
            }
            if !missing.isEmpty {
                DispatchQueue.main.async {
                    guard self.settingsModel.connectedID == profileID else { return }
                    self.pendingIconPackages.formUnion(missing)
                    self.readShortcutIconsIfNeeded()
                }
            }
        }
    }

    private var menuBarBattery: AndroidBattery? {
        guard MenuBarPreferences.showBattery(), settingsModel.connectedID != nil else { return nil }
        return panelModel.battery
    }

    private func updateStatusItem() {
        let state = panelModel.link
        let title = panelModel.status
        let threshold = AlertSettings.load().lowBatteryThreshold
        item.button?.image = statusImage(state, battery: menuBarBattery, lowBatteryThreshold: threshold)
        if settingsModel.connectedID != nil, let battery = panelModel.battery {
            item.button?.toolTip = "\(appName) — \(title) · \(battery.statusDescription)"
        } else {
            item.button?.toolTip = "\(appName) — \(title)"
        }
    }

    private func setBattery(_ battery: AndroidBattery?) {
        let changed = panelModel.battery != battery || settingsModel.liveBattery != battery
        panelModel.battery = battery
        settingsModel.liveBattery = battery
        if changed { updateStatusItem() }
        evaluateLowBatteryReminder()
    }

    private func handleAlertSettingsChanged() {
        updateStatusItem()
        syncNotificationMonitor()
        syncCallMonitor()
        syncSmsMonitor()
        syncFileMount()
        evaluateLowBatteryReminder()
    }

    private func evaluateLowBatteryReminder() {
        let alerts = AlertSettings.load()
        let connectedID = store.paused ? nil : settingsModel.connectedID
        let action = lowBatteryTracker.evaluate(
            profileID: connectedID,
            battery: panelModel.battery,
            enabled: alerts.lowBatteryEnabled,
            threshold: alerts.lowBatteryThreshold
        )
        switch action {
        case .none:
            break
        case .dismiss:
            batteryHUD.dismiss(animated: true)
        case .show(let level):
            let phoneName = store.phone(connectedID)?.name ?? ""
            batteryHUD.show(
                level: level,
                phoneName: phoneName,
                avoidingFrames: [callHUD.visibleFrame, smsHUD.visibleFrame].compactMap { $0 }
            )
        }
    }

    private func previewLowBatteryHUD() {
        let alerts = AlertSettings.load()
        let phoneName = store.phone(settingsModel.connectedID ?? store.activeID)?.name
            ?? store.phones.first?.name ?? L("Phone")
        batteryHUD.show(
            level: alerts.lowBatteryThreshold,
            phoneName: phoneName,
            avoidingFrames: [callHUD.visibleFrame, smsHUD.visibleFrame].compactMap { $0 }
        )
    }

    private func show(_ state: LinkState, _ title: String) {
        panelModel.link = state
        panelModel.status = title
        updateStatusItem()
    }

    private func syncProjectionState() {
        let targets = mirror.activeTargets
        settingsModel.projectionTargets = targets
        panelModel.mirroring = targets.contains(.screen)
        panelModel.hasAppProjection = targets.contains { $0 != .screen }
    }

    private func restingStatus() {
        syncProfiles()
        if let phone = store.phone(settingsModel.connectedID) {
            show(.connected, L("Connected · ") + phone.name)
        } else if store.paused {
            show(.disconnected, L("Auto-reconnect paused"))
        } else if let phone = store.phone(settingsModel.failedID) {
            show(.disconnected, L("Couldn't reconnect to {0}", phone.name))
        } else {
            show(.disconnected, L("No phone connected"))
        }
        syncProjectionState()
    }

    private func setConnected(_ id: UUID?, info: PhoneInfo? = nil, battery: AndroidBattery? = nil) {
        let deviceChanged = settingsModel.connectedID != id || panelModel.phone?.serial != info?.serial
        if deviceChanged {
            catalogResult = nil
            needsCatalogRefresh = id != nil
            pendingIconPackages = Set(store.phone(id)?.apps.map(\.package) ?? [])
            lastBatteryFetch = .distantPast
        }
        if settingsModel.connectedID != id || panelModel.phone?.addr != info?.addr { clearMenuLatency() }
        settingsModel.connectedID = id
        settingsModel.liveAddress = id == nil ? nil : info?.addr
        settingsModel.liveTransport = id == nil ? nil : info?.transport
        panelModel.phone = info
        if id == nil {
            setBattery(nil)
        } else if let battery {
            lastBatteryFetch = Date()
            setBattery(battery)
        } else if deviceChanged {
            setBattery(nil)
        }
        syncNotificationMonitor()
        syncCallMonitor()
        syncSmsMonitor()
        syncFileMount()
        evaluateLowBatteryReminder()
    }

    private func syncNotificationMonitor() {
        let alerts = AlertSettings.load()
        guard !store.paused,
              alerts.notificationsEnabled,
              let id = settingsModel.connectedID,
              store.phone(id) != nil,
              let serial = panelModel.phone?.serial,
              let adb = reviver.adb else {
            notificationMonitor.stop()
            return
        }
        notificationMonitor.start(PhoneNotificationMonitor.Target(
            profileID: id,
            serial: serial,
            adbPath: adb,
            socket: Reviver.socket,
            environment: Reviver.clientEnvironment
        ))
    }

    private func syncCallMonitor() {
        let alerts = AlertSettings.load()
        guard !store.paused,
              alerts.callsEnabled,
              let id = settingsModel.connectedID,
              let profile = store.phone(id),
              let serial = panelModel.phone?.serial,
              let adb = reviver.adb else {
            callMonitor.stop()
            panelModel.activeCall = nil
            callHUD.dismiss(animated: true)
            return
        }
        callMonitor.start(PhoneCallMonitor.Target(
            profileID: id,
            serial: serial,
            adbPath: adb,
            socket: Reviver.socket,
            environment: Reviver.clientEnvironment,
            helperURL: Bundle.main.url(forResource: "android-icon-reader", withExtension: "jar")
        ))
        if let activeCall = panelModel.activeCall {
            callHUD.update(
                snapshot: activeCall,
                phoneName: profile.name,
                showActiveBar: alerts.showActiveCallBar,
                avoidingFrames: [smsHUD.visibleFrame, batteryHUD.visibleFrame].compactMap { $0 }
            )
        }
    }

    private func syncSmsMonitor() {
        let alerts = AlertSettings.load()
        guard !store.paused,
              alerts.smsEnabled,
              let id = settingsModel.connectedID,
              store.phone(id) != nil,
              let serial = panelModel.phone?.serial,
              let adb = reviver.adb else {
            smsMonitor.stop()
            smsHUD.dismiss(animated: true)
            return
        }
        smsMonitor.start(PhoneSmsMonitor.Target(
            profileID: id,
            serial: serial,
            adbPath: adb,
            socket: Reviver.socket,
            environment: Reviver.clientEnvironment,
            helperURL: Bundle.main.url(forResource: "android-icon-reader", withExtension: "jar")
        ))
    }

    private func currentFileMountTarget() -> PhoneFileMountManager.Target? {
        guard !store.paused,
              let id = settingsModel.connectedID,
              let profile = store.phone(id),
              let serial = panelModel.phone?.serial,
              !serial.isEmpty else {
            return nil
        }
        return PhoneFileMountManager.Target(
            profileID: id,
            serial: serial,
            phoneName: profile.name,
            socketSpec: Reviver.socket
        )
    }

    private func syncFileMount() {
        fileMountManager.sync(
            target: currentFileMountTarget(),
            autoMount: FileMountPreferences.autoMountEnabled()
        )
    }

    private func togglePhoneFileMount() {
        if panelModel.filesMounted {
            fileMountManager.unmount()
            return
        }
        guard let target = currentFileMountTarget() else { return }
        fileMountManager.openInFinder(target: target) { result in
            if case .failure(let error) = result {
                AppAlert.show(
                    title: L("Couldn’t mount phone files in Finder"),
                    body: error.localizedDescription
                )
            }
        }
    }

    private func handleIncomingSms(profileID: UUID, message: AndroidSmsMessage) {
        let alerts = AlertSettings.load()
        guard settingsModel.connectedID == profileID,
              let profile = store.phone(profileID),
              alerts.smsEnabled else { return }
        let capture = AndroidSmsCodeExtractor.extract(from: message)
        if alerts.smsAutoCopy {
            SmsClipboard.copy(capture.copiedText)
        }
        if let code = capture.code {
            log("Phone SMS: extracted code (\(code.count) chars) from \(capture.displaySender ?? "unknown"), autoCopy=\(alerts.smsAutoCopy)")
        } else {
            log("Phone SMS: code extraction failed for \(capture.displaySender ?? "unknown"); copied full SMS=\(alerts.smsAutoCopy)")
        }
        smsHUD.show(
            capture,
            phoneName: profile.name,
            autoCopied: alerts.smsAutoCopy,
            avoidingFrames: [callHUD.visibleFrame, batteryHUD.visibleFrame].compactMap { $0 }
        )
    }

    private func previewCallHUD() {
        if panelModel.activeCall?.isActiveSession == true {
            callHUD.revealCurrentCall(
                avoidingFrames: [smsHUD.visibleFrame, batteryHUD.visibleFrame].compactMap { $0 }
            )
            return
        }
        let alerts = AlertSettings.load()
        let phoneName = store.phone(settingsModel.connectedID ?? store.activeID)?.name
            ?? store.phones.first?.name ?? L("Phone")
        if alerts.showActiveCallBar {
            callPreviewToggle.toggle()
        } else {
            callPreviewToggle = true
        }
        let now = Date()
        let sampleNumber = L("+1 (555) 019-2834")
        let snapshot: AndroidCallSnapshot
        if callPreviewToggle {
            snapshot = AndroidCallSnapshot(
                phase: .incoming,
                displayName: L("Sample Caller"),
                subtitle: sampleNumber,
                number: sampleNumber,
                startedAt: now,
                connectedAt: nil
            )
        } else {
            snapshot = AndroidCallSnapshot(
                phase: .active,
                displayName: L("Sample Caller"),
                subtitle: sampleNumber,
                number: sampleNumber,
                startedAt: now.addingTimeInterval(-45),
                connectedAt: now.addingTimeInterval(-42)
            )
        }
        callHUD.showPreview(
            snapshot,
            phoneName: phoneName,
            avoidingFrames: [smsHUD.visibleFrame, batteryHUD.visibleFrame].compactMap { $0 }
        )
    }

    private func previewSmsHUD() {
        let alerts = AlertSettings.load()
        let phoneName = store.phone(settingsModel.connectedID ?? store.activeID)?.name
            ?? store.phones.first?.name ?? L("Phone")
        smsPreviewToggle.toggle()
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let sampleBody: String
        if smsPreviewToggle {
            sampleBody = L("[Paneo] Your verification code is 482910. Valid for 5 minutes.")
        } else {
            sampleBody = L("[Paneo] Your package has arrived at the front desk. Please pick it up at your convenience.")
        }
        let message = AndroidSmsMessage(
            id: nil,
            address: "10690000",
            dateMs: nowMs,
            body: sampleBody,
            source: .inbox
        )
        let capture = AndroidSmsCodeExtractor.extract(from: message)
        if alerts.smsAutoCopy {
            SmsClipboard.copy(capture.copiedText)
        }
        smsHUD.show(
            capture,
            phoneName: phoneName,
            autoCopied: alerts.smsAutoCopy,
            avoidingFrames: [callHUD.visibleFrame, batteryHUD.visibleFrame].compactMap { $0 }
        )
    }

    private func handlePhoneCallSnapshot(profileID: UUID, snapshot: AndroidCallSnapshot?) {
        let alerts = AlertSettings.load()
        guard settingsModel.connectedID == profileID,
              let profile = store.phone(profileID),
              alerts.callsEnabled else {
            panelModel.activeCall = nil
            callHUD.dismiss(animated: true)
            return
        }
        panelModel.activeCall = snapshot
        callHUD.update(
            snapshot: snapshot,
            phoneName: profile.name,
            showActiveBar: alerts.showActiveCallBar,
            avoidingFrames: [smsHUD.visibleFrame, batteryHUD.visibleFrame].compactMap { $0 }
        )
    }

    private func performPhoneCallAction(_ action: PhoneCallControlAction) {
        callHUD.setPendingAction(action)
        callMonitor.performAction(action) { [weak self] _ in
            self?.callHUD.setPendingAction(nil)
        }
    }

    private func openOrFocusPhoneScreen() {
        if mirror.focus(.screen) { return }
        guard !mirror.isRunning, panelModel.canCast,
              let id = settingsModel.connectedID,
              let profile = store.phone(id) else { return }
        startMirror(.screen, profile: profile)
    }

    private func deliverPhoneNotification(profileID: UUID, item: AndroidNotificationTracker.DeliveredNotification) {
        let alerts = AlertSettings.load()
        guard settingsModel.connectedID == profileID,
              let phone = store.phone(profileID),
              alerts.notificationsEnabled else { return }
        // Incoming/active call banners (including OEM incallui alerts without category=call)
        // are handled by CallHUD when phone call controls are enabled.
        if alerts.callsEnabled && AndroidCallNotificationInfo.shouldSuppressForwardedNotification(
            package: item.package,
            category: item.category,
            callActive: panelModel.activeCall?.isActiveSession == true
        ) {
            return
        }
        if alerts.smsEnabled && AndroidSmsNotificationExtractor.isSmsPackage(item.package) {
            smsMonitor.nudgeForPossibleSms()
        }

        let displayApp = resolvedAppName(for: item.package, phone: phone)
        store.recordNotificationApp(profileID: profileID, package: item.package, name: displayApp)
        if settingsModel.appIcons[profileID]?[item.package] == nil {
            pendingIconPackages.insert(item.package)
            readShortcutIconsIfNeeded()
        }

        guard store.isNotificationAppEnabled(profileID: profileID, package: item.package) else {
            return
        }

        if alerts.muteNotificationsWhileMirroring {
            let targets = mirror.activeTargets
            if targets.contains(.screen) || targets.contains(.app(item.package)) {
                return
            }
        }

        let title: String
        let subtitle: String?
        if let rawTitle = item.title, !rawTitle.isEmpty, rawTitle.caseInsensitiveCompare(displayApp) != .orderedSame {
            title = displayApp
            subtitle = rawTitle
        } else {
            title = displayApp
            subtitle = nil
        }
        let body = item.body ?? L("New notification")
        let launchURL = "paneo://notification?package=\(item.package)&profile=\(profileID.uuidString.lowercased())"
        let isStandalone = phone.apps.contains { $0.package == item.package }
        notificationDeliverer.post(
            id: item.identifier,
            title: title,
            subtitle: subtitle,
            body: body,
            launchURL: launchURL,
            iconURL: AndroidAppIcons.cachedIcon(profileID: profileID, package: item.package),
            standaloneApp: isStandalone ? (profileID, item.package) : nil
        )
    }

    private func sendTestPhoneNotification() {
        let targetID = settingsModel.connectedID ?? store.activeID ?? store.phones.first?.id
        guard let targetID, let phone = store.phone(targetID) else { return }
        let launchURL = "paneo://mirror?profile=\(targetID.uuidString.lowercased())"
        notificationDeliverer.post(
            id: "paneo-phone-test-\(UUID().uuidString.lowercased())",
            title: phone.name,
            subtitle: L("Test notification from {0}", phone.name),
            body: L("Phone notifications are enabled. Click this banner to open {0} in Paneo.", phone.name),
            launchURL: launchURL
        )
    }

    private func resolvedAppName(for package: String, phone: PhoneProfile) -> String {
        if let saved = phone.apps.first(where: { $0.package == package }), !saved.name.isEmpty {
            return saved.name
        }
        if case .success(let catalog) = catalogResult,
           let listed = catalog.first(where: { $0.package == package }), !listed.name.isEmpty {
            return listed.name
        }
        let segment = package.split(separator: ".").last.map(String.init) ?? package
        return segment.isEmpty ? package : segment
    }

    private func measureMenuLatency() {
        clearMenuLatency()
        guard let id = settingsModel.connectedID, let addr = panelModel.phone?.addr else { return }
        panelModel.latency = .measuring
        menuLatencyProbe.start(address: addr) { [weak self] value in
            guard let self, self.panel.isShown, self.settingsModel.connectedID == id,
                  self.panelModel.phone?.addr == addr else { return }
            self.panelModel.latency = value.map(PanelLatency.measured) ?? .unavailable
        }
    }

    private func clearMenuLatency() {
        menuLatencyProbe.cancel()
        if panelModel.latency != .hidden { panelModel.latency = .hidden }
    }

    private func refreshBatteryIfNeeded(minAge: TimeInterval) {
        guard !busy, !store.paused, !batteryFetchInFlight,
              let id = settingsModel.connectedID,
              let serial = panelModel.phone?.serial,
              panelModel.battery == nil || Date().timeIntervalSince(lastBatteryFetch) >= minAge else { return }
        let generation = settingsModel.connectionGeneration
        batteryFetchInFlight = true
        queue.async {
            let device = self.reviver.connected()
            let battery: AndroidBattery? = (device?.serial == serial) ? device.flatMap { self.reviver.battery($0) } : nil
            RunLoop.main.perform(inModes: [.default, .eventTracking]) {
                self.batteryFetchInFlight = false
                guard self.settingsModel.connectedID == id,
                      self.settingsModel.connectionGeneration == generation,
                      self.panelModel.phone?.serial == serial,
                      let battery else { return }
                self.lastBatteryFetch = Date()
                self.setBattery(battery)
            }
        }
    }

    private func clearFailure() {
        settingsModel.failedID = nil
        settingsModel.previousID = nil
        settingsModel.failure = nil
        panelModel.failedPreviousID = nil
        panelModel.failedID = nil
        settingsModel.needsRepair = false
    }

    private func connectionFailure(_ id: UUID, previous: UUID?, message: String, notify: Bool, denied: Bool, auth: Bool,
                                   retry: (() -> Void)? = nil) {
        setConnected(nil)
        settingsModel.failedID = id
        settingsModel.previousID = previous
        panelModel.failedPreviousID = previous
        panelModel.failedID = id
        settingsModel.failure = message
        settingsModel.needsRepair = auth
        panelModel.needsPermission = denied
        if denied { LocalNetwork.last = .denied }
        if notify {
            showReconnectAlert(title: L("Couldn't reconnect"), body: message) { [weak self] in
                guard let self, self.settingsModel.failedID == id else { return }
                if let retry { retry() } else { self.connect(id) }
            }
        }
    }

    private func showReconnectAlert(title: String, body: String, retry: @escaping () -> Void) {
        AppAlert.show(title: title, body: body, actions: [
            (L("Try again"), retry),
            (L("Diagnostics"), { [weak self] in self?.openLog() })
        ])
    }

    private func finishWork() {
        endAppStartupFeedback()
        settingsModel.connectingID = nil
        // Keep launches and catalog reads parked until the timeout alert has been dismissed.
        guard !appStartupDecisionPending else { restingStatus(); return }
        openingLaunch = nil
        busy = false
        restingStatus()
        resumePendingWork()
    }

    private func resumePendingWork() {
        openNextProjection()
        guard !busy, !launchQueueWaitingForModal else { return }
        if pendingUSBCheck {
            let newlyAttached = Array(pendingNewlyAttachedUSBSerials)
            pendingUSBCheck = false
            pendingNewlyAttachedUSBSerials.removeAll()
            evaluateUSBUpgrade(newlyAttachedSerials: newlyAttached)
            if busy { return }
        }
        refreshCatalogIfNeeded()
        readShortcutIconsIfNeeded()
    }

    private func phoneDetails(_ device: Device) -> (info: PhoneInfo, hardware: String?, service: String?, battery: AndroidBattery?) {
        let p = reviver.phoneInfo(device)
        return (PhoneInfo(serial: device.serial, name: p.name, android: p.android, addr: p.addr, since: Date(),
                          transport: device.transport),
                reviver.hardwareSerial(device), reviver.serviceName(for: device), reviver.battery(device))
    }

    private func adopt(_ profile: PhoneProfile, device: Device, details: (info: PhoneInfo, hardware: String?, service: String?, battery: AndroidBattery?)) {
        store.update(profile.id) {
            if device.isUSB {
                $0.usbSerial = device.serial
            } else {
                $0.address = details.info.addr ?? $0.address
                $0.service = details.service ?? $0.service
            }
            $0.hardwareSerial = details.hardware ?? $0.hardwareSerial
            $0.model = device.model ?? $0.model
        }
        var info = details.info
        info.name = store.phone(profile.id)?.name ?? profile.name
        setConnected(profile.id, info: info, battery: details.battery)
        clearFailure()
        panelModel.needsPermission = false
        if device.isWireless { LocalNetwork.last = .allowed }
        autoRetry = true
        retryAfter = .distantPast
    }

    @objc private func reviveNow() {
        guard let id = store.activeID else { showPhoneSettings(); return }
        connect(id)
    }

    private func connect(_ id: UUID, automatic: Bool = false) {
        guard !busy, let profile = store.phone(id) else { return }
        guard AppInstall.isInApplications, reviver.adb != nil else {
            if !automatic { showPrerequisites() }
            return
        }
        let force = settingsModel.connectedID == id
        if force && automatic { return }
        let different = store.activeID != id
        let previous = (different ? settingsModel.connectedID ?? store.activeID : settingsModel.previousID).flatMap { $0 == id ? nil : $0 }
        if (different || force) && !confirmEndingMirroring() { return }
        let preserve = !different && !force && mirror.hasActiveSessions
        lastPoll += 1
        busy = true
        settingsModel.connectingID = id
        store.select(id)
        clearFailure()
        if different || force { setConnected(nil) }
        syncProfiles()
        show(.working, different ? L("Connecting…") : L("Reconnecting…"))
        if !automatic { autoRetry = true }
        queue.async {
            let (device, message): (Device?, String)
            if (different || force) && !self.reviver.disconnect() {
                (device, message) = (nil, L("Couldn’t disconnect the previous phone."))
            } else {
                (device, message) = self.reviver.connect(profile, preservingMirrorSessions: preserve)
            }
            let details = device.map(self.phoneDetails)
            let denied = self.reviver.needsPermission, auth = self.reviver.authenticationFailed
            // The wireless toggle keeps the status menu in AppKit's tracking mode.
            RunLoop.main.perform(inModes: [.default, .eventTracking]) {
                if let device, let details {
                    self.adopt(profile, device: device, details: details)
                } else {
                    self.autoRetry = automatic && previous == nil && !auth && !denied
                    self.retryAfter = profile.hasWireless ? Date().addingTimeInterval(30) : .distantPast
                    self.connectionFailure(id, previous: previous, message: message, notify: !automatic, denied: denied, auth: auth)
                }
                self.finishWork()
            }
        }
    }

    private func normalizedUSBSerial(_ serial: String) -> String {
        serial.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private func isUSBUpgradeDismissed(for profile: PhoneProfile, serial: String?) -> Bool {
        let keys = [serial, profile.usbSerial, profile.hardwareSerial].compactMap { $0 }.map(normalizedUSBSerial).filter { !$0.isEmpty }
        return keys.contains { dismissedUSBUpgradeSerials.contains($0) }
    }

    private func markUSBUpgradeDismissed(for profile: PhoneProfile, serial: String?) {
        let keys = [serial, profile.usbSerial, profile.hardwareSerial].compactMap { $0 }.map(normalizedUSBSerial).filter { !$0.isEmpty }
        dismissedUSBUpgradeSerials.formUnion(keys)
    }

    private func clearDismissedUSBUpgrade(for profile: PhoneProfile, serial: String?) {
        let keys = [serial, profile.usbSerial, profile.hardwareSerial].compactMap { $0 }.map(normalizedUSBSerial).filter { !$0.isEmpty }
        dismissedUSBUpgradeSerials.subtract(keys)
    }

    private func handleUSBEvent(attached: Set<String>, added: [String], removed: [String]) {
        attachedUSBSerials = attached
        for serial in removed {
            let normalized = normalizedUSBSerial(serial)
            // Delay clearing dismissal so an Android USB mode re-enumeration doesn't re-pop the wizard.
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                guard let self else { return }
                let stillAttached = self.attachedUSBSerials.contains { self.normalizedUSBSerial($0) == normalized }
                guard !stillAttached else { return }
                self.dismissedUSBUpgradeSerials.remove(normalized)
                if let active = self.store.phone(self.store.activeID), active.matchesUSBSerial(serial) {
                    self.clearDismissedUSBUpgrade(for: active, serial: serial)
                    self.deferredUSBUpgradeForRecording = false
                }
            }
            if panelModel.phone?.transport == .usb,
               let liveSerial = panelModel.phone?.serial,
               liveSerial.caseInsensitiveCompare(serial) == .orderedSame {
                refresh()
            }
        }
        if !added.isEmpty {
            evaluateUSBUpgrade(newlyAttachedSerials: added)
        }
    }

    private func evaluateUSBUpgrade(newlyAttachedSerials: [String] = [], allowDelayedRecheck: Bool = true) {
        guard ready, !store.paused, AppInstall.isInApplications, reviver.adb != nil,
              setupWindow == nil, let id = store.activeID, let profile = store.phone(id) else { return }
        if settingsModel.connectedID == id && panelModel.phone?.transport == .usb { return }
        if busy {
            pendingUSBCheck = true
            pendingNewlyAttachedUSBSerials.formUnion(newlyAttachedSerials)
            return
        }
        if settingsModel.connectedID == nil {
            retryAfter = .distantPast
        }
        usbUpgradeProbeToken += 1
        let token = usbUpgradeProbeToken
        queue.async {
            guard self.reviver.ensureServer() else { return }
            let devices = self.reviver.devices()
            let match = self.reviver.matchingUSBDevice(for: profile, in: devices)
            DispatchQueue.main.async {
                guard token == self.usbUpgradeProbeToken, self.setupWindow == nil,
                      !self.store.paused, self.store.activeID == id,
                      let latestProfile = self.store.phone(id) else { return }
                if self.settingsModel.connectedID == id && self.panelModel.phone?.transport == .usb { return }
                if self.busy {
                    self.pendingUSBCheck = true
                    self.pendingNewlyAttachedUSBSerials.formUnion(newlyAttachedSerials)
                    return
                }
                switch match {
                case .ready(let usbDevice):
                    self.upgradeActivePhoneToUSB(profileID: id, device: usbDevice)
                case .unauthorized(let usbDevice):
                    if !self.isUSBUpgradeDismissed(for: latestProfile, serial: usbDevice.serial) {
                        self.openUSBUpgradeWizard(for: latestProfile, candidateSerial: usbDevice.serial)
                    }
                case .none:
                    guard let matchedSerial = newlyAttachedSerials.first(where: { latestProfile.matchesUSBSerial($0) }) else {
                        return
                    }
                    if allowDelayedRecheck {
                        // Give Android adbd a short window to enumerate over USB before assuming USB debugging is off.
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                            guard let self, token == self.usbUpgradeProbeToken else { return }
                            self.evaluateUSBUpgrade(newlyAttachedSerials: [matchedSerial], allowDelayedRecheck: false)
                        }
                        return
                    }
                    let stillAttached = self.attachedUSBSerials.contains { $0.caseInsensitiveCompare(matchedSerial) == .orderedSame }
                    guard stillAttached, latestProfile.usbSerial == nil,
                          !self.isUSBUpgradeDismissed(for: latestProfile, serial: matchedSerial) else { return }
                    self.openUSBUpgradeWizard(for: latestProfile, candidateSerial: matchedSerial)
                }
            }
        }
    }

    private func upgradeActivePhoneToUSB(profileID: UUID, device: Device, forceInterruptRecording: Bool = false) {
        guard !busy, store.activeID == profileID, let profile = store.phone(profileID) else { return }
        if settingsModel.connectedID == profileID && panelModel.phone?.transport == .usb && panelModel.phone?.serial == device.serial {
            return
        }
        if mirror.isRecording && !forceInterruptRecording {
            guard !deferredUSBUpgradeForRecording else { restingStatus(); return }
            deferredUSBUpgradeForRecording = true
            restingStatus()
            AppAlert.show(
                title: L("Switch to USB connection?"),
                body: L("A screen recording is in progress. Switching to USB will save the recording and reopen your mirroring windows."),
                actions: [
                    (L("Switch to USB"), { [weak self] in
                        self?.upgradeActivePhoneToUSB(profileID: profileID, device: device, forceInterruptRecording: true)
                    })
                ]
            )
            return
        }
        let openTargets = mirror.activeTargets
        if !openTargets.isEmpty { mirror.stopAll() }
        lastPoll += 1
        busy = true
        settingsModel.connectingID = profileID
        clearFailure()
        show(.working, L("Switching to USB…"))
        queue.async {
            let adopted = self.reviver.adoptUSB(device)
            let details = adopted.map(self.phoneDetails)
            RunLoop.main.perform(inModes: [.default, .eventTracking]) {
                if let usb = adopted, let details {
                    self.adopt(profile, device: usb, details: details)
                    self.clearDismissedUSBUpgrade(for: profile, serial: usb.serial)
                    self.deferredUSBUpgradeForRecording = false
                    for target in openTargets {
                        switch target {
                        case .screen: self.enqueueLaunch(.screen(profileID))
                        case .app(let package): self.enqueueLaunch(.app(AndroidAppLaunch(package: package, profileID: profileID)))
                        }
                    }
                    self.finishWork()
                } else {
                    self.setConnected(nil)
                    self.finishWork()
                    self.connect(profileID, automatic: true)
                }
            }
        }
    }

    private func openUSBUpgradeWizard(for profile: PhoneProfile, candidateSerial: String?) {
        guard setupWindow == nil, !busy, store.activeID == profile.id else { return }
        usbUpgradeProbeToken += 1
        busy = true
        var accepting = false
        setupWindow = makeSetupWindow(reviver: reviver, startAt: nil, requirePair: true,
                                      transport: .usb, lockTransport: true, usbUpgradePhone: profile,
                                      onAdbReady: {}, onPaired: { [weak self] selected, _ in
            guard let self else { return }
            accepting = true
            self.queue.async {
                let devices = self.reviver.devices()
                let valid = selected.isUSB && selected.state == "device" &&
                    Reviver.usbDevice(serial: selected.serial, in: devices)?.isSameConnection(as: selected) == true
                let observedHardware = valid ? self.reviver.hardwareSerial(selected) : nil
                DispatchQueue.main.async {
                    guard valid else {
                        let message = L("The USB connection was lost. Reconnect the cable and try again.")
                        AppAlert.show(title: L("Couldn't reconnect"), body: message)
                        self.finishPairingWindow()
                        return
                    }
                    if let savedHardware = profile.hardwareSerial, let observedHardware, savedHardware != observedHardware {
                        let message = L("A different phone was connected. Try again with the original phone.")
                        AppAlert.show(title: L("Couldn't reconnect"), body: message)
                        self.finishPairingWindow()
                        return
                    }
                    let window = self.setupWindow
                    self.setupWindow = nil
                    window?.close()
                    self.busy = false
                    self.upgradeActivePhoneToUSB(profileID: profile.id, device: selected)
                }
            }
        }, onClose: { [weak self] in
            guard let self else { return }
            self.setupWindow = nil
            guard !accepting else { return }
            self.markUSBUpgradeDismissed(for: profile, serial: candidateSerial)
            self.finishWork()
        })
        NSApp.activate(ignoringOtherApps: true)
        setupWindow?.makeKeyAndOrderFront(nil)
    }

    private func refresh() {
        guard !busy, !store.paused, let id = store.activeID, AppInstall.isInApplications else { return }
        guard settingsModel.connectedID == id else {
            // A data cable may be reattached or authorized at any time. Keep
            // polling USB-capable phones unless deliberately paused.
            if (store.phone(id)?.hasUSB == true || autoRetry) && Date() >= retryAfter {
                connect(id, automatic: true)
            }
            return
        }
        guard !pollInFlight, let profile = store.phone(id) else { return }
        pollInFlight = true
        lastPoll += 1
        let token = lastPoll
        let shouldFetchBattery = panelModel.battery == nil || Date().timeIntervalSince(lastBatteryFetch) >= batteryPollInterval
        queue.async {
            let devices = self.reviver.devices()
            let device = self.reviver.connected(in: devices)
            let battery: AndroidBattery? = shouldFetchBattery ? device.flatMap { self.reviver.battery($0) } : nil
            let usbMatch: Reviver.USBMatch
            if let device, device.isWireless {
                usbMatch = self.reviver.matchingUSBDevice(for: profile, in: devices)
            } else {
                usbMatch = .none
            }
            DispatchQueue.main.async {
                self.pollInFlight = false
                guard !self.busy, token == self.lastPoll, self.store.activeID == id else { return }
                if device == nil {
                    self.setConnected(nil)
                    self.connect(id, automatic: true)
                    return
                }
                if let battery {
                    self.lastBatteryFetch = Date()
                    self.setBattery(battery)
                }
                switch usbMatch {
                case .ready(let usbDevice):
                    self.upgradeActivePhoneToUSB(profileID: id, device: usbDevice)
                case .unauthorized(let usbDevice):
                    if self.setupWindow == nil, let latest = self.store.phone(id),
                       !self.isUSBUpgradeDismissed(for: latest, serial: usbDevice.serial) {
                        self.openUSBUpgradeWizard(for: latest, candidateSerial: usbDevice.serial)
                    }
                case .none:
                    break
                }
            }
        }
    }

    private func confirmEndingMirroring() -> Bool {
        guard mirror.hasActiveSessions else { return true }
        let alert = NSAlert()
        alert.messageText = L("End the current mirroring sessions?")
        alert.informativeText = mirror.isRecording
            ? L("Mirroring windows will close and the current recording will be saved.")
            : L("The current mirroring windows will close.")
        alert.addButton(withTitle: L("Continue"))
        alert.addButton(withTitle: L("Cancel"))
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return false }
        mirror.stopAll()
        return true
    }

    private func disconnect(removing idToRemove: UUID? = nil) {
        guard !busy, let id = store.activeID, idToRemove != nil || confirmEndingMirroring() else { return }
        if idToRemove != nil { mirror.stopAll() }  // the removal dialog already asked for confirmation
        lastPoll += 1
        busy = true
        autoRetry = false
        pendingLaunches.removeAll()
        clearFailure()
        show(.working, L("Disconnecting…"))
        queue.async {
            let ok = self.reviver.disconnect()
            RunLoop.main.perform(inModes: [.default, .eventTracking]) {
                self.setConnected(nil)
                if let idToRemove, ok { self.store.remove(idToRemove) }
                else { self.store.select(id, paused: true) }
                if !ok {
                    self.connectionFailure(id, previous: nil, message: L("Couldn’t disconnect the previous phone."), notify: true, denied: false, auth: false)
                }
                self.finishWork()
            }
        }
    }

    private func remove(_ id: UUID) {
        guard !busy else { return }
        if store.activeID == id { disconnect(removing: id) }
        else {
            store.remove(id)
            if settingsModel.previousID == id { settingsModel.previousID = nil; panelModel.failedPreviousID = nil }
        }
    }

    @objc private func showPhoneSettings() { openPhoneSettings(selecting: nil) }

    private func openPhoneSettings(selecting id: UUID?) {
        if let id, store.phone(id) != nil { settingsModel.requestedSelection = id }
        if settingsWindow == nil {
            settingsWindow = makePhoneSettingsWindow(model: settingsModel) { [weak self] in self?.settingsWindow = nil }
        }
        NSApp.activate(ignoringOtherApps: true)
        settingsWindow?.makeKeyAndOrderFront(nil)
    }

    private func showPrerequisites() {
        if store.phones.isEmpty { addPhone(); return }
        guard !busy else { return }
        openWizard(step: reviver.adb == nil ? .adb : .install, repair: nil, pair: false)
    }

    private func addPhone(repair: UUID? = nil) {
        if let setupWindow { setupWindow.makeKeyAndOrderFront(nil); return }
        guard !busy, repair == nil || store.phone(repair) != nil else { return }
        guard confirmEndingMirroring() else { return }
        lastPoll += 1
        busy = true
        let before = store.activeID
        pendingLaunches.removeAll()
        show(.working, L("Preparing to pair…"))
        queue.async {
            let disconnected = self.reviver.disconnect()
            DispatchQueue.main.async {
                if disconnected {
                    self.setConnected(nil)
                    if let before { self.store.select(before, paused: true) }
                    self.clearFailure()
                    self.openWizard(step: nil, repair: repair, pair: true)
                } else {
                    if let before {
                        self.connectionFailure(before, previous: nil, message: L("Couldn’t disconnect the previous phone."), notify: true, denied: false, auth: false)
                    }
                    self.finishWork()
                }
            }
        }
    }

    private func openWizard(step: SetupModel.Step?, repair: UUID?, pair: Bool) {
        guard setupWindow == nil else { return }
        UserDefaults.standard.set(true, forKey: "setupShown")
        busy = true
        // A successful pair owns the connection until its metadata has been
        // saved; closing the wizard must not release that ownership early.
        var accepting = false
        let repairTransport: PhoneTransport = store.phone(repair).map { $0.hasWireless ? .wireless : .usb } ?? .wireless
        setupWindow = makeSetupWindow(reviver: reviver, startAt: step, requirePair: pair,
                                      transport: repairTransport, lockTransport: repair != nil,
                                      onAdbReady: {}, onPaired: { [weak self] selected, guid in
            guard let self, pair else { return }
            accepting = true
            self.queue.async {
                guard let device = selected.isUSB ? self.reviver.adoptUSB(selected) : selected else {
                    let message = L("The USB connection was lost. Reconnect the cable and try again.")
                    DispatchQueue.main.async { self.finishSetupFailure(repair, message: message) }
                    return
                }
                let details = self.phoneDetails(device)
                DispatchQueue.main.async {
                    let service = device.isUSB ? nil : guid ?? details.service
                    let matching = self.store.phones.first { profile in
                        if device.isUSB, let savedUSB = profile.usbSerial, savedUSB == device.serial { return true }
                        if !device.isUSB, let savedService = profile.service, let service, savedService == service { return true }
                        if let savedHardware = profile.hardwareSerial, let observedHardware = details.hardware,
                           savedHardware == observedHardware { return true }
                        if device.isUSB, let savedHardware = profile.hardwareSerial, savedHardware == device.serial { return true }
                        return false
                    }
                    let repaired = self.store.phone(repair)
                    let wrongPhone: Bool
                    if let profile = repaired {
                        if let hardware = profile.hardwareSerial, let observed = details.hardware {
                            wrongPhone = hardware != observed
                        } else if device.isUSB, let savedUSB = profile.usbSerial, savedUSB != device.serial {
                            wrongPhone = true
                        } else if !device.isUSB, let saved = profile.service, let service {
                            wrongPhone = saved != service
                        } else {
                            wrongPhone = matching != nil && matching?.id != profile.id
                        }
                    } else if let profile = matching, device.isUSB,
                              let hardware = profile.hardwareSerial, let observed = details.hardware {
                        wrongPhone = hardware != observed
                    } else { wrongPhone = false }
                    if wrongPhone {
                        let message = device.isUSB
                            ? L("A different phone was connected. Try again with the original phone.")
                            : L("A different phone was paired. Try again with the original phone.")
                        self.queue.async {
                            self.reviver.disconnect()
                            DispatchQueue.main.async { self.finishSetupFailure(repair, message: message) }
                        }
                        return
                    }
                    let profile = repaired ?? matching ?? PhoneProfile(name: details.info.name, model: device.model ?? details.info.name,
                                                                      transport: device.transport, usbSerial: device.isUSB ? device.serial : nil)
                    if self.store.phone(profile.id) == nil { self.store.add(profile) }
                    if let service { self.store.update(profile.id) { $0.service = service } }
                    self.store.select(profile.id)
                    self.adopt(profile, device: device, details: (details.info, details.hardware, service, details.battery))
                    self.settingsModel.requestedSelection = profile.id
                    self.finishPairingWindow()
                }
            }
        }, onClose: { [weak self] in
            guard let self else { return }
            self.setupWindow = nil
            guard !accepting else { return }
            self.queue.async {
                if pair { self.reviver.disconnect() }
                DispatchQueue.main.async { self.finishWork() }
            }
        })
        NSApp.activate(ignoringOtherApps: true)
        setupWindow?.makeKeyAndOrderFront(nil)
    }

    private func finishSetupFailure(_ repair: UUID?, message: String) {
        if let repair {
            connectionFailure(repair, previous: nil, message: message, notify: false, denied: false, auth: false)
            settingsModel.requestedSelection = repair
        }
        AppAlert.show(title: L("Couldn't reconnect"), body: message)
        finishPairingWindow()
    }

    private func finishPairingWindow() {
        setupWindow?.close()
        finishWork()
    }

    private func loadCatalog(_ id: UUID, refresh: Bool, done: @escaping (Result<[ProjectionApp], Error>) -> Void) {
        guard settingsModel.connectedID == id else {
            done(.failure(ProjectionCatalogError(message: L("Connect this phone to browse its installed apps."))))
            return
        }
        if !refresh, let catalogResult, !settingsModel.readingCatalog { done(catalogResult); return }
        if refresh, let phone = store.phone(id) { pendingIconPackages.formUnion(phone.apps.map(\.package)) }
        catalogReaders.append(done)
        if !settingsModel.readingCatalog { needsCatalogRefresh = true }
        refreshCatalogIfNeeded()
        readShortcutIconsIfNeeded()
    }

    private func refreshCatalogIfNeeded() {
        guard !busy, needsCatalogRefresh, let serial = panelModel.phone?.serial else { return }
        needsCatalogRefresh = false
        guard let scrcpy = ScreenMirror.findScrcpy() else {
            completeCatalog(.failure(ProjectionCatalogError(message: L("scrcpy is required"))))
            return
        }
        // Listing and mirroring startup share scrcpy's remote server jar. Serialize
        // them and let an already queued projection launch go first.
        settingsModel.readingCatalog = true
        busy = true
        queue.async {
            var apps: [ProjectionApp]?
            if let adb = self.reviver.adb {
                let result = run(scrcpy, ["-s", serial, "--list-apps"], env: ScreenMirror.scrcpyEnvironment(for: scrcpy, adb: adb), timeout: 35)
                if result.code == 0 { apps = ProjectionCatalog.parse(result.out) }
                if apps == nil { log("scrcpy --list-apps failed: \(result.out.suffix(1500))") }
            }
            DispatchQueue.main.async {
                if let apps { self.completeCatalog(.success(apps)) }
                else { self.completeCatalog(.failure(ProjectionCatalogError(message: L("Couldn’t read apps. Check the connection and scrcpy version.")))) }
                self.settingsModel.readingCatalog = false
                self.finishWork()
            }
        }
    }

    private func completeCatalog(_ result: Result<[ProjectionApp], Error>) {
        catalogResult = result
        let readers = catalogReaders
        catalogReaders.removeAll()
        readers.forEach { $0(result) }
    }

    private func openApp(_ id: UUID, package: String) {
        guard AndroidAppLaunch.isValidPackage(package) else { return }
        enqueueLaunch(.app(AndroidAppLaunch(package: package, profileID: id)))
        openNextProjection()
    }

    private func enqueueLaunch(_ request: ProjectionLaunch) {
        guard openingLaunch != request, !pendingLaunches.contains(request) else { return }
        pendingLaunches.append(request)
    }

    private func openNextProjection() {
        guard ready, !busy, openingLaunch == nil, !pendingLaunches.isEmpty else { return }
        // A shortcut URL can arrive inside a confirmation's nested event loop.
        if NSApp.modalWindow != nil {
            guard !launchQueueWaitingForModal else { return }
            launchQueueWaitingForModal = true
            whenNotModal { [weak self] in
                self?.launchQueueWaitingForModal = false
                self?.resumePendingWork()
            }
            return
        }
        while !pendingLaunches.isEmpty {
            let request = pendingLaunches.removeFirst()
            let id = request.profileID ?? store.activeID
            let profile = store.phone(id)
            let target: ScreenMirror.Target
            var openOnPhoneScreenPackage: String?
            switch request {
            case .screen:
                guard profile != nil else {
                    AppAlert.show(title: L("Couldn't start mirroring"),
                                  body: L("This shortcut’s phone was removed from Paneo."))
                    continue
                }
                target = .screen
            case .app(let app):
                guard let profile, app.profileID == nil || profile.apps.contains(where: { $0.package == app.package }) else {
                    let message = app.profileID == nil
                        ? L("Choose a phone to connect.")
                        : L("This shortcut’s phone or app was removed from Paneo.")
                    appLaunchFailed(app.package, message)
                    continue
                }
                target = .app(app.package)
            case .notification(let app):
                guard let profile else {
                    AppAlert.show(title: L("Couldn't start mirroring"),
                                  body: L("This shortcut’s phone was removed from Paneo."))
                    continue
                }
                if profile.apps.contains(where: { $0.package == app.package }) {
                    target = .app(app.package)
                } else {
                    target = .screen
                    openOnPhoneScreenPackage = app.package
                }
            }
            guard let profile else { continue }
            if store.activeID == id, settingsModel.connectedID == id, mirror.focus(target) {
                if let package = openOnPhoneScreenPackage, let serial = panelModel.phone?.serial {
                    launchAppOnPhoneScreen(package: package, serial: serial)
                }
                continue
            }
            openingLaunch = request
            startMirror(target, profile: profile, openOnPhoneScreenPackage: openOnPhoneScreenPackage)
            return
        }
    }

    @objc private func mirrorNow() {
        if mirror.isRunning { mirror.stop(); return }
        guard panelModel.canCast, let id = settingsModel.connectedID, let profile = store.phone(id) else { return }
        startMirror(.screen, profile: profile)
    }

    private func startMirror(_ target: ScreenMirror.Target, profile: PhoneProfile, openOnPhoneScreenPackage: String? = nil) {
        guard AppInstall.isInApplications, reviver.adb != nil else { pendingLaunches.removeAll(); openingLaunch = nil; showPrerequisites(); return }
        guard let scrcpy = ScreenMirror.findScrcpy() else {
            pendingLaunches.removeAll(); openingLaunch = nil
            AppAlert.show(title: L("scrcpy is required"),
                          body: L("Built-in scrcpy is missing. Reinstall Paneo."))
            return
        }
        busy = true
        let different = store.activeID != profile.id
        let previous = different ? settingsModel.connectedID ?? store.activeID : settingsModel.previousID
        // After a failed switch, an old ADB transport may still exist. Don't
        // reuse it for a launcher bound to a different phone.
        let switchTransport = different || (settingsModel.connectedID == nil && previous != nil)
        if switchTransport {
            if case .screen = openingLaunch { mirror.stopAll() }
            else if !confirmEndingMirroring() { finishWork(); return }
        }
        lastPoll += 1
        store.select(profile.id)
        clearFailure()
        if switchTransport { setConnected(nil) }
        if case .app(let package) = target {
            beginAppStartupFeedback(name: profile.apps.first { $0.package == package }?.name ?? package)
        } else {
            show(.working, L("Preparing mirroring…"))
        }
        let preserve = !switchTransport && mirror.hasActiveSessions
        let wantsDisplayMetrics: Bool
        if case .app(let package) = target {
            let mode = profile.appDisplayModes[package] ?? .phone
            wantsDisplayMetrics = mode == .flexible || mode == .tablet
        } else { wantsDisplayMetrics = false }
        queue.async {
            let reusing = switchTransport ? nil : self.reviver.connected()
            let r: (device: Device?, message: String)
            if let reusing {
                r = (reusing, "")
            } else if switchTransport && !self.reviver.disconnect() {
                r = (nil, L("Couldn’t disconnect the previous phone."))
            } else {
                r = self.reviver.connect(profile, preservingMirrorSessions: preserve)
            }
            let details = r.device.map(self.phoneDetails)
            let denied = self.reviver.needsPermission, auth = self.reviver.authenticationFailed
            let adb = self.reviver.adb
            let appSupport = r.device.map { _ in ScreenMirror.appLaunchSupport(scrcpy) }
            let phoneMetrics: PhoneDisplayMetrics?
            if wantsDisplayMetrics, appSupport?.canLaunch == true, let device = r.device,
               let metrics = self.reviver.adbCommand(["-s", device.serial, "shell", "wm size; wm density"], timeout: 3),
               metrics.code == 0 {
                phoneMetrics = PhoneDisplayMetrics.parse(metrics.out)
            } else { phoneMetrics = nil }
            DispatchQueue.main.async {
                guard let device = r.device, let adb, let details else {
                    self.pendingLaunches.removeAll { $0.profileID == nil || $0.profileID == profile.id }
                    self.autoRetry = false
                    let request = self.openingLaunch
                    let retry: (() -> Void)? = request.map { request in
                        { [weak self] in
                            self?.enqueueLaunch(request)
                            self?.openNextProjection()
                        }
                    }
                    self.connectionFailure(profile.id, previous: previous, message: r.message, notify: true, denied: denied, auth: auth, retry: retry)
                    self.finishWork()
                    return
                }
                if reusing == nil { self.setConnected(nil) }
                self.adopt(profile, device: device, details: details)
                if case .app(let package) = target, appSupport?.canLaunch != true {
                    self.endAppStartupFeedback()
                    whenNotModal { [weak self] in
                        self?.offerScreenFallback(package, phone: profile, device: device, scrcpy: scrcpy, adb: adb, appSupport: appSupport)
                    }
                    return
                }
                self.launchMirror(target, phone: profile, device: device, scrcpy: scrcpy, adb: adb,
                                  appSupport: appSupport, phoneMetrics: phoneMetrics)
                if let package = openOnPhoneScreenPackage {
                    self.launchAppOnPhoneScreen(package: package, serial: device.serial)
                }
            }
        }
    }

    private func launchAppOnPhoneScreen(package: String, serial: String) {
        guard AndroidAppLaunch.isValidPackage(package) else { return }
        queue.async {
            let result = self.reviver.adbCommand(
                ["-s", serial, "shell", "monkey", "-p", package, "-c", "android.intent.category.LAUNCHER", "1"],
                timeout: 6
            )
            if result?.code != 0 {
                log("Phone notifications: could not open \(package) on phone screen")
            }
        }
    }

    private func offerScreenFallback(_ package: String, phone: PhoneProfile, device: Device, scrcpy: String, adb: String,
                                     appSupport: ScreenMirror.AppLaunchSupport?) {
        let alert = NSAlert()
        alert.messageText = L("Open in phone mirroring?")
        alert.informativeText = L("This version of scrcpy doesn’t support app windows. The app will open in the full phone mirror.")
        alert.addButton(withTitle: L("Open in Phone Mirror"))
        alert.addButton(withTitle: L("Cancel"))
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { finishWork(); return }
        queue.async {
            let result = self.reviver.adbCommand(["-s", device.serial, "shell", "monkey", "-p", package, "-c", "android.intent.category.LAUNCHER", "1"], timeout: 8)
            DispatchQueue.main.async {
                guard let result, result.code == 0, result.out.contains("Events injected: 1") else {
                    self.appLaunchFailed(package, L("The app could not be started on the phone.")); self.finishWork(); return
                }
                if self.mirror.isRunning { self.finishWork() }
                else { self.launchMirror(.screen, phone: phone, device: device, scrcpy: scrcpy, adb: adb, appSupport: appSupport) }
            }
        }
    }

    private func launchMirror(_ target: ScreenMirror.Target, phone: PhoneProfile, device: Device, scrcpy: String, adb: String,
                              appSupport: ScreenMirror.AppLaunchSupport?, phoneMetrics: PhoneDisplayMetrics? = nil) {
        let current = store.phone(phone.id) ?? phone
        let title: String
        let iconOption = appSupport?.iconOption
        var resolution: AppResolution?
        var displayMode: AppDisplayMode = .phone
        let iconURL: URL?
        switch target {
        case .screen:
            title = current.name
            iconURL = nil
        case .app(let package):
            resolution = current.appResolutions[package]
            displayMode = current.appDisplayModes[package] ?? .phone
            title = current.apps.first { $0.package == package }?.name ?? package
            iconURL = AndroidAppIcons.cachedIcon(profileID: current.id, package: package)
        }
        let targetScreen = NSScreen.screens.first ?? NSScreen.main
        let backingScale = targetScreen?.backingScaleFactor ?? 2
        let defaultFlexWindow = targetScreen.flatMap { screen in
            phoneMetrics?.defaultFlexWindow(available: screen.visibleFrame.size, backingScale: screen.backingScaleFactor)
        }
        let result = mirror.start(target, scrcpy: scrcpy, adb: adb, serial: device.serial,
                                  title: title + " · " + appName, preferences: MirrorPreferences.loadGlobal(), video: .load(),
                                  profileID: current.id, appLaunchSupport: appSupport, appResolution: resolution,
                                  appDisplayMode: displayMode, phoneMetrics: phoneMetrics,
                                  defaultFlexWindow: defaultFlexWindow, backingScale: backingScale,
                                  appIcon: (iconURL, iconOption),
                                  screenWindowSize: current.screenWindowSize,
                                  onScreenWindowSizeChanged: { [weak self, id = current.id] size in
                                      guard let store = self?.store, store.phone(id)?.screenWindowSize != size else { return }
                                      store.update(id) { $0.screenWindowSize = size }
                                  }) { [weak self] in self?.finishWork() }
        syncProjectionState()
        if !result.ok {
            if case .app(let package) = target { appLaunchFailed(package, result.message) }
            else {
                let request = openingLaunch
                showReconnectAlert(title: L("Couldn't start mirroring"), body: result.message) { [weak self] in
                    if let request {
                        self?.enqueueLaunch(request)
                        self?.openNextProjection()
                    } else { self?.reviveNow() }
                }
            }
            finishWork()
        }
    }

    private func beginAppStartupFeedback(name: String) {
        let message = L("Opening {0}…", name)
        show(.working, message)
        let id = UUID().uuidString
        appStartupFeedbackID = id
        // Wait before asking for permission or posting a banner, so fast launches stay quiet.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard self?.appStartupFeedbackID == id else { return }
            whenNotModal { [weak self] in
                guard let self, self.appStartupFeedbackID == id else { return }
                self.postAppStartupNotification(message, id: id)
            }
        }
    }

    private func postAppStartupNotification(_ message: String, id: String) {
        let helper = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/Paneo Notifications.app")
        guard let executable = Bundle(url: helper)?.executableURL else {
            log("Paneo notification helper is missing")
            return
        }
        let process = Process()
        let lifetime = Pipe()
        process.executableURL = executable
        process.arguments = [id, message]
        process.standardInput = lifetime
        if let output = openLogForAppending(logURL) { process.standardError = output }
        do {
            try process.run()
            appStartupNotificationInput = lifetime.fileHandleForWriting
        } catch {
            log("Could not start Paneo notification helper: \(error)")
        }
    }

    private func endAppStartupFeedback() {
        appStartupFeedbackID = nil
        // Closing the pipe also lets the helper clean up if Paneo exits during startup.
        try? appStartupNotificationInput?.close()
        appStartupNotificationInput = nil
    }

    private func appStartupTimedOut(_ profileID: UUID?, package: String) {
        endAppStartupFeedback()
        appStartupDecisionPending = true
        let request = openingLaunch
        let name = store.phone(profileID)?.apps.first { $0.package == package }?.name ?? package
        var retry = false
        var actions: [(title: String, run: () -> Void)] = []
        if profileID != nil { actions.append((L("Try again"), { retry = true })) }
        actions.append((L("Diagnostics"), { [weak self] in self?.openLog(.mirror) }))
        AppAlert.show(title: L("{0} took too long to open", name),
                      body: L("No video arrived from your phone, so Paneo stopped opening the app. Check your phone’s connection and try again."),
                      actions: actions, onDismissed: { [weak self] in
            guard let self else { return }
            self.appStartupDecisionPending = false
            if retry, let phone = self.store.phone(profileID),
               request?.profileID == nil || phone.apps.contains(where: { $0.package == package }) {
                // Retry the exact phone and app even if the original URL did not specify a phone.
                self.busy = false
                self.openingLaunch = request ?? .app(AndroidAppLaunch(package: package, profileID: phone.id))
                self.startMirror(.app(package), profile: phone)
            } else {
                self.finishWork()
            }
        })
    }

    private func appLaunchFailed(_ package: String, _ message: String) {
        log("Android app \(package): \(message)")
        AppAlert.show(title: L("Couldn't open Android app"), body: "\(package) · \(message)")
    }

    private func mirrorDidExit(_ target: ScreenMirror.Target, code: Int32, byUser: Bool) {
        syncProjectionState()
        if !mirror.isRecording { deferredUSBUpgradeForRecording = false }
        if !byUser && code != 0 {
            switch target {
            case .screen:
                showReconnectAlert(title: L("Mirroring stopped"),
                                   body: L("Check the connection and mirroring log.")) { [weak self] in
                    self?.reviveNow()
                }
            case .app(let package):
                appLaunchFailed(package, L("scrcpy exited. See the mirroring log."))
            }
        }
        refresh()
    }

    @objc private func statusClicked(_ sender: NSStatusBarButton) {
        if panel.isShown { panel.dismiss(); return }
        panelModel.now = Date()
        syncProjectionState()
        refresh()
        panel.show(from: item)
    }

    private func performProjectionAction(_ action: DeviceProjectionAction) {
        if action == .mirror {
            mirrorNow()
            return
        }
        guard !busy, !store.paused, let serial = panelModel.phone?.serial, mirror.isProjecting(to: serial) else { return }
        if action == .screenOff {
            mirror.turnScreenOff(serial: serial)
        } else {
            queue.async {
                let result = AndroidShellHelper.run("com.lichen.paneo.LockScreen", serial: serial,
                                                    command: self.reviver.adbCommand)
                if result?.code != 0 {
                    log("Lock screen failed: " + (result?.out ?? "ADB unavailable"))
                    AppAlert.show(title: L("Couldn’t lock the phone"), body: L("Check the phone connection and try again."))
                }
            }
        }
    }

    private func panelAction(_ action: PanelAction) {
        switch action {
        case .projection(let action):
            let id = settingsModel.connectedID
            panel.dismiss {
                guard self.settingsModel.connectedID == id else { return }
                self.performProjectionAction(action)
            }
        case .toggleLink(let id):
            let toggle = {
                if self.settingsModel.connectedID == id { self.disconnect() }
                else { self.connect(id) }
            }
            // Only leave tracking when we need a separate mirroring confirmation dialog.
            if mirror.hasActiveSessions && (settingsModel.connectedID == id || store.activeID != id) {
                panel.dismiss(perform: toggle)
            } else {
                toggle()
            }
        case .deviceSettings(let id): panel.dismiss { self.openPhoneSettings(selecting: id) }
        case .moreDevices: panel.dismiss {
            self.settingsModel.devicesRequest = UUID()
            self.showPhoneSettings()
        }
        case .switchPhone(let id), .retryPrevious(let id): panel.dismiss { self.connect(id) }
        case .launchApp(let package):
            if let id = store.activeID { panel.dismiss { self.openApp(id, package: package) } }
        case .copyAddress:
            if let addr = panelModel.phone?.addr {
                NSPasteboard.general.clearContents(); NSPasteboard.general.setString(addr, forType: .string)
            }
        case .pair: panel.dismiss { self.addPhone() }
        case .openLog(let log): panel.dismiss { self.openLog(log) }
        case .permission: panel.dismiss { self.openNetworkSettings() }
        case .settings: panel.dismiss { self.showPhoneSettings() }
        case .quit: panel.dismiss { NSApp.terminate(nil) }
        case .answerCall: panel.dismiss { self.performPhoneCallAction(.accept) }
        case .endCall: panel.dismiss { self.performPhoneCallAction(.end) }
        case .showCallHUD: panel.dismiss { self.callHUD.revealCurrentCall() }
        case .toggleFileMount: panel.dismiss { self.togglePhoneFileMount() }
        }
    }

    private func resetAppDisplay(_ context: ScreenMirror.AppDisplayReset) {
        let profileID = context.profileID, package = context.package
        guard !busy, store.activeID == profileID, settingsModel.connectedID == profileID,
              let phone = store.phone(profileID), mirror.appDisplayResets(for: profileID).contains(context) else { return }
        let connection = settingsModel.connectionGeneration
        let name = phone.apps.first { $0.package == package }?.name ?? package
        let alert = NSAlert()
        alert.messageText = L("Reset {0} to Default Size?", name)
        alert.informativeText = context.resetsAspectRatio
            ? L("The app window will reopen at its default size and aspect ratio. Unsaved changes in the app may be lost.")
            : L("The app window will reopen at its default size. Unsaved changes in the app may be lost.")
        alert.addButton(withTitle: L("Reset Size"))
        alert.addButton(withTitle: L("Cancel"))
        NSApp.activate(ignoringOtherApps: true)
        // A modal alert can process new launches or connection changes. Mirror also checks the live session token.
        guard alert.runModal() == .alertFirstButtonReturn, !busy, store.activeID == profileID,
              settingsModel.connectedID == profileID,
              settingsModel.connectionGeneration == connection else { return }
        if mirror.resetAppDisplay(context, onStartupFinished: { [weak self] in self?.finishWork() }) {
            busy = true
            openingLaunch = .app(AndroidAppLaunch(package: package, profileID: profileID))
            beginAppStartupFeedback(name: name)
        }
    }

    private func openLog(_ log: PhoneLog = .app) {
        guard NSWorkspace.shared.open(log.url) else {
            AppAlert.show(title: L("Couldn’t open log"), body: log.url.path)
            return
        }
    }
    @objc private func openNetworkSettings() {
        NetworkHelp.shared.show { [weak self] in
            guard let self else { return }
            self.panelModel.needsPermission = false
            if !self.store.paused { self.reviveNow() }
        }
    }
}
