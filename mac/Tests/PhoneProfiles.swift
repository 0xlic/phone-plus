import AppKit
import Foundation
import ImageIO
import Network
import UniformTypeIdentifiers

@main
struct PhoneProfilesTests {
    static func main() {
        let suite = "PaneoTests.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("192.0.2.1:10000", forKey: "lastAddr")
        defaults.set("Primary", forKey: "lastPhoneName")
        defaults.set(MirrorQuality.high.rawValue, forKey: "mirrorQuality")
        let store = PhoneStore(defaults: defaults)
        let primary = store.phones[0]
        precondition(store.activeID == primary.id && primary.mirror.quality == .high)
        precondition(primary.transport == .wireless && primary.usbSerial == nil)
        testSavedTransport()
        testProjectionSizes()
        let backup = PhoneProfile(name: "Backup", model: "Pixel")
        store.add(backup)
        let app = ProjectionApp(package: "com.example.app", name: "Example")
        store.update(backup.id) {
            $0.mirror.audio = false
            $0.mirror.preventAutoLock = true
            $0.apps.append(app)
        }
        precondition(store.activeID == primary.id && store.phones[0].mirror.audio && !primary.mirror.preventAutoLock)
        store.select(backup.id, paused: true)
        let reopened = PhoneStore(defaults: defaults)
        precondition(reopened.activeID == backup.id && reopened.paused)
        precondition(reopened.phone(backup.id)?.apps == [app] && reopened.phone(backup.id)?.mirror.audio == false)
        precondition(reopened.phone(backup.id)?.mirror.preventAutoLock == true)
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
         * Duplicate                         com.example.movies
         - Invalid                           com.example;invalid
         * Another system application named looks.like.package
                                          com.example.systemlong
         * Invalid wrapped package
                                          com.example;invalid
                                          com.example.orphan
         -                                   com.example.nolabel
        """
        let apps = ProjectionCatalog.parse(output)!
        let systemApp = ProjectionApp(package: "com.example.system", name: "系统应用", isSystem: true)
        precondition(apps.count == 5)
        precondition(apps.contains(systemApp))
        precondition(apps.contains(.init(package: "com.example.movies", name: "电影应用")))
        precondition(apps.contains(.init(package: "com.example.longapp", name: "A rather long application label that wraps onto another line")))
        precondition(apps.contains(.init(package: "com.example.systemlong", name: "Another system application named looks.like.package", isSystem: true)))
        precondition(apps.contains(.init(package: "com.example.nolabel", name: "com.example.nolabel")))
        precondition(ProjectionCatalog.parse(output.replacingOccurrences(of: "\n", with: "\r\n")) == apps)
        precondition(ProjectionCatalog.parse("[server] ERROR: device unavailable") == nil)
        precondition(ProjectionCatalog.parse("[server] INFO: List of apps:") == [])
        precondition(ProjectionCatalog.parse("[server] INFO: List of apps:\n * Settings   com.android.settings") ==
                     [.init(package: "com.android.settings", name: "Settings", isSystem: true)])
        let savedSystemApp = try! JSONEncoder().encode(systemApp)
        let savedFields = try! JSONSerialization.jsonObject(with: savedSystemApp) as! [String: String]
        precondition(savedFields == ["package": systemApp.package, "name": systemApp.name])
        precondition(try! JSONDecoder().decode(ProjectionApp.self, from: savedSystemApp) ==
                     .init(package: systemApp.package, name: systemApp.name))
        testUSBTransport()
        testSetupRoutes()
        testAndroidAppIcons()
        testMirrorAudio()
        testVideoSettings()
        testProjectionLaunchSizes()
        testSeamlessFlexResize()
        testBundledHiDPIFlexDisplay()
        testProjectionStartupTimeout()
        testMirrorAutoLock()
        testScreenWindowObservation()
        testSharedWindowSampling()
        testCastAvailability()
        testLatencyProbe()
        testPhoneNotifications()
        testPhoneSms()
        testMenuBarBattery()
        testGlobalSettingsAndMigration()
        testNotificationAppManagement()
        testLowBatteryReminder()
        testBridgeDisconnectNoSigpipe()
        print("Phone profiles, projection sizing and reset, migration, USB, wizard, catalog, routing, icons, notifications, SMS, battery, global settings, and menu tests passed")
    }

    private static func testVideoSettings() {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let folder = root.appendingPathComponent("My Recordings", isDirectory: true)
        try! files.createDirectory(at: folder, withIntermediateDirectories: true)
        let suite = "PaneoVideoTests.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        let mirror = ScreenMirror()
        defer {
            mirror.stopAll()
            defaults.removePersistentDomain(forName: suite)
            try? files.removeItem(at: root)
        }
        defaults.set(true, forKey: VideoSettings.customBitRateKey)
        defaults.set(12, forKey: VideoSettings.bitRateKey)
        defaults.set(60, forKey: VideoSettings.frameRateKey)
        defaults.set(1920, forKey: VideoSettings.resolutionKey)
        defaults.set(folder.path, forKey: VideoSettings.recordingsFolderKey)
        let fake = root.appendingPathComponent("scrcpy")
        let script = #"""
        #!/bin/bash
        cd "$(dirname "$0")" || exit 1
        if [[ " $* " == *" --no-window "* ]]; then
            printf '%s\n' "$@" > relay-args
            echo '[server] INFO: Device: Test'
        else
            printf '%s\n' "$@" > screen-args
            echo 'INFO: Texture: 800x600'
        fi
        trap 'exit 0' TERM
        while :; do sleep 0.1; done
        """#
        try! script.write(to: fake, atomically: true, encoding: .utf8)
        try! files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.path)
        let support = ScreenMirror.AppLaunchSupport(help: "--no-video\n--no-window\n--no-control\n", exitCode: 0)
        func start(_ preferences: MirrorPreferences, video: VideoSettings) -> (ok: Bool, message: String) {
            mirror.start(.screen, scrcpy: fake.path, adb: "/usr/bin/true", serial: "test", title: "Test",
                         preferences: preferences, video: video, appLaunchSupport: support) {}
        }
        let screen = root.appendingPathComponent("screen-args")
        let relay = root.appendingPathComponent("relay-args")
        var exits = 0
        mirror.onExit = { _, _, _ in exits += 1 }
        let video = VideoSettings.load(defaults)
        precondition(start(MirrorPreferences(audio: false, record: true), video: video).ok)
        wait("Recording arguments were not written") {
            (try? String(contentsOf: screen, encoding: .utf8).contains("--record=")) == true
        }
        var args = try! String(contentsOf: screen, encoding: .utf8).split(separator: "\n")
        precondition(["--video-bit-rate=12M", "--max-fps=60", "--max-size=1920", "--no-audio-playback"].allSatisfy { args.contains(Substring($0)) })
        precondition(!args.contains("--no-audio") && args.contains { $0.hasPrefix("--record=\(folder.path)/") && $0.hasSuffix(".mp4") })
        mirror.stop()
        wait("Recording did not stop") { exits == 1 }
        try! files.removeItem(at: screen)

        defaults.set(false, forKey: VideoSettings.recordAudioKey)
        let preferences = MirrorPreferences(quality: .low, record: true, frameRate: .device, resolution: .original)
        let restored = try! JSONDecoder().decode(MirrorPreferences.self, from: JSONEncoder().encode(preferences))
        precondition(start(restored, video: .load(defaults)).ok)
        wait("Silent recording did not start audio playback separately") { files.isReadableFile(atPath: relay.path) }
        args = try! String(contentsOf: screen, encoding: .utf8).split(separator: "\n")
        precondition(args.contains("--video-bit-rate=4M") && args.contains("--no-audio"))
        precondition(!args.contains { $0.hasPrefix("--max-fps=") || $0.hasPrefix("--max-size=") })
        mirror.stop()
        wait("Screen recording did not release its audio relay") { exits == 2 && !mirror.hasActiveSessions }

        defaults.set(root.appendingPathComponent("Missing").path, forKey: VideoSettings.recordingsFolderKey)
        precondition(!start(restored, video: .load(defaults)).ok && !mirror.hasActiveSessions)
    }

    private static func testMirrorAutoLock() {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try! files.createDirectory(at: root, withIntermediateDirectories: true)
        let mirror = ScreenMirror()
        defer { mirror.stopAll(); try? files.removeItem(at: root) }
        let fake = root.appendingPathComponent("scrcpy")
        let script = #"""
        #!/bin/bash
        cd "$(dirname "$0")" || exit 1
        if [[ " $* " == *" --no-window "* ]]; then
            printf '%s\n' "$@" >> keep-awake
            trap 'touch keeper-stopped; exit 0' TERM
            echo '[server] INFO: Device: Test'
        else
            printf '%s\n' "$@" >> windows
            echo 'INFO: Texture: 800x600'
        fi
        while :; do sleep 0.05; done
        """#
        try! script.write(to: fake, atomically: true, encoding: .utf8)
        try! files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.path)
        func args(_ receipt: String) -> [String] {
            let value = try? String(contentsOf: root.appendingPathComponent(receipt), encoding: .utf8)
            return value?.split(whereSeparator: \.isNewline).map(String.init) ?? []
        }
        let app = ScreenMirror.Target.app("com.example.app")
        let flags = "--new-display\n--start-app=name\n--no-vd-system-decorations\n"
        let modern = ScreenMirror.AppLaunchSupport(help: flags + "--keep-active\n", exitCode: 0)
        let legacy = ScreenMirror.AppLaunchSupport(help: flags, exitCode: 0)
        func launch(_ target: ScreenMirror.Target, support: ScreenMirror.AppLaunchSupport = modern,
                    preventAutoLock: Bool = true, screenOff: Bool = true) {
            var ready = false
            let result = mirror.start(target, scrcpy: fake.path, adb: "/usr/bin/false", serial: "phone", title: "Test",
                                      preferences: MirrorPreferences(audio: false, turnScreenOff: screenOff,
                                                                     preventAutoLock: preventAutoLock),
                                      appLaunchSupport: support) { ready = true }
            precondition(result.ok, result.message)
            wait("Timed out starting mirror") { ready }
        }
        launch(app, preventAutoLock: false)
        precondition(args("keep-awake").isEmpty)
        mirror.stop(app)
        wait("Unprotected app did not exit") { !mirror.hasActiveSessions }

        launch(.screen, support: legacy)
        precondition(args("keep-awake").isEmpty && args("windows").contains("--turn-screen-off"))
        mirror.stop(.screen)
        wait("Legacy mirror did not exit") { !mirror.hasActiveSessions }

        launch(app)
        let keeper = args("keep-awake")
        precondition(["--keep-active", "--turn-screen-off", "--no-power-on", "--no-video", "--no-window"]
            .allSatisfy(keeper.contains) && !keeper.contains("--new-display"),
            "App-only projection must keep the physical screen active and allow it to be turned off")
        launch(.screen)
        precondition(mirror.activeTargets == [.screen, app])
        precondition(args("keep-awake") == keeper, "Both windows must share one keep-awake connection")
        precondition(args("windows").filter { $0 == "--turn-screen-off" }.count == 1,
                     "Only the keeper controls screen power when auto-lock prevention is enabled")
        let stopped = root.appendingPathComponent("keeper-stopped").path
        var appExited = false
        mirror.onExit = { target, _, _ in if target == app { appExited = true } }
        mirror.stop(app)
        wait("App projection did not exit") { appExited }
        precondition(mirror.isRunning(.screen) && !files.fileExists(atPath: stopped))
        mirror.stop(.screen)
        wait("Keep-awake session must stop after the last projection") {
            files.fileExists(atPath: stopped) && !mirror.hasActiveSessions
        }

        launch(.screen, screenOff: false)
        precondition(args("keep-awake").filter { $0 == "--keep-active" }.count == 2)
        precondition(args("keep-awake").filter { $0 == "--turn-screen-off" }.count == 1,
                     "Preventing auto-lock must also work with the physical screen on")
        mirror.turnScreenOff(serial: "phone")
        wait("Manual screen-off must also work with keep-active enabled") {
            args("keep-awake").filter { $0 == "--turn-screen-off" }.count == 2
        }
        precondition(mirror.isRunning)
        mirror.stop()
        wait("Manual screen-off helper did not exit") { !mirror.hasActiveSessions }

        launch(app, preventAutoLock: false, screenOff: false)
        let before = args("keep-awake")
        mirror.turnScreenOff(serial: "other")
        precondition(args("keep-awake") == before)
        mirror.turnScreenOff(serial: "phone")
        wait("App-only projection did not blank the physical display") {
            args("keep-awake").count > before.count
        }
        let manual = args("keep-awake").dropFirst(before.count)
        precondition(manual.contains("--turn-screen-off") && !manual.contains("--keep-active"))
        precondition(mirror.isRunning(app))

    }

    private static func testSavedTransport() {
        let suite = "PaneoTests.USB.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let legacy = PhoneProfile(name: "Wireless phone", model: "Pixel", hardwareSerial: "H123", address: "192.0.2.2:35845")
        let encoded = try! JSONEncoder().encode(legacy)
        var oldProfile = (try! JSONSerialization.jsonObject(with: encoded)) as! [String: Any]
        oldProfile.removeValue(forKey: "transport")
        var oldMirror = oldProfile["mirror"] as! [String: Any]
        oldMirror.removeValue(forKey: "preventAutoLock")
        oldProfile["mirror"] = oldMirror
        defaults.set(try! JSONSerialization.data(withJSONObject: ["activeID": legacy.id.uuidString, "paused": false, "phones": [oldProfile]]), forKey: "phoneProfiles.v1")
        let store = PhoneStore(defaults: defaults)
        precondition(store.phone(legacy.id)?.transport == .wireless && store.phone(legacy.id)?.address == legacy.address)
        precondition(store.phone(legacy.id)?.mirror.preventAutoLock == false)
        let wired = PhoneProfile(name: "USB phone", model: "Pixel", hardwareSerial: "H123", transport: .usb, usbSerial: "CableSerial123")
        store.add(wired)
        store.select(wired.id, paused: true)
        let restored = PhoneStore(defaults: defaults)
        precondition(restored.activeID == wired.id && restored.paused && restored.phones.count == 2)
        precondition(restored.phone(wired.id)?.transport == .usb && restored.phone(wired.id)?.usbSerial == "CableSerial123")
        precondition(restored.phone(wired.id)?.address == nil && restored.phone(wired.id)?.service == nil)
        precondition(restored.phone(legacy.id)?.transport == .wireless)
    }

    private static func testProjectionSizes() {
        let metrics = PhoneDisplayMetrics.parse("""
        Physical size: 1440x3200
        Override size: 1080x2400
        Physical density: 520
        Override density: 480
        """)!
        let flexWindow = metrics.defaultFlexWindow(available: CGSize(width: 1600, height: 1000), backingScale: 2)!
        precondition(metrics.size == AppResolution(width: 1080, height: 2400) && metrics.dpi == 480)
        precondition(flexWindow == AppResolution(width: 404, height: 900))
        precondition(metrics.tabletDisplay == VirtualDisplaySpec(size: AppResolution(width: 2560, height: 1600)!, dpi: 420))
        precondition(PhoneDisplayMetrics.fallback.tabletDisplay == VirtualDisplaySpec(size: AppResolution(width: 1920, height: 1200)!, dpi: 320))
        let observedPhone = PhoneDisplayMetrics(size: AppResolution(width: 1260, height: 2800)!, dpi: 560)
        let compactWindow = observedPhone.defaultFlexWindow(available: CGSize(width: 1920, height: 965), backingScale: 2)!
        precondition(compactWindow == AppResolution(width: 390, height: 868))
        let compactDisplay = observedPhone.virtualDisplay(forWindow: compactWindow)
        precondition(compactDisplay.size == AppResolution(width: 1256, height: 2800) && compactDisplay.dpi == 516,
                     "Free resize must keep virtual display resolution and DPI near the handset's native metrics")
        let wideDisplay = observedPhone.virtualDisplay(forWindow: AppResolution(width: 960, height: 600)!)
        precondition(wideDisplay.size == AppResolution(width: 2432, height: 1520) && wideDisplay.dpi == 405)
        let tinyDisplay = observedPhone.virtualDisplay(forWindow: AppResolution(width: 300, height: 668)!)
        precondition(tinyDisplay.size.width >= 1200 && tinyDisplay.dpi >= 500,
                     "Narrow windows must preserve at least 360 dp at high DPI")
        precondition(!FlexibleDisplayGeometry.shouldReapplyDisplay(from: AppResolution(width: 390, height: 868)!,
                                                                   to: AppResolution(width: 430, height: 956)!))
        precondition(!FlexibleDisplayGeometry.shouldReapplyDisplay(from: AppResolution(width: 960, height: 600)!,
                                                                   to: AppResolution(width: 1020, height: 600)!),
                     "Small aspect-ratio nudges should stay smoothly scaled without recreating the display")
        precondition(FlexibleDisplayGeometry.shouldReapplyDisplay(from: AppResolution(width: 490, height: 510)!,
                                                                  to: AppResolution(width: 510, height: 490)!),
                     "Crossing portrait to landscape must reapply the virtual display")
        precondition(FlexibleDisplayGeometry.shouldReapplyDisplay(from: AppResolution(width: 390, height: 868)!,
                                                                  to: AppResolution(width: 700, height: 800)!))
        precondition(FlexibleDisplayGeometry.shouldReapplyDisplay(from: AppResolution(width: 480, height: 480)!,
                                                                  to: AppResolution(width: 640, height: 640)!))
        precondition(ScreenMirror.virtualDisplayID("[server] INFO: New display: 2560x1600/420 (id=71)") == 71)
        precondition(ScreenMirror.virtualDisplayID("[server] INFO: New display: 1260x2800/560 (id=0)") == nil)
        precondition(PhoneDisplayMetrics.parse("Physical size: 1080x2400") == nil)
        let suite = "PaneoTests.ProjectionSizes.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let firstApp = ProjectionApp(package: "com.example.first", name: "First")
        let secondApp = ProjectionApp(package: "com.example.second", name: "Second")
        let phone = PhoneProfile(name: "Phone", model: "Pixel", apps: [firstApp, secondApp])
        let other = PhoneProfile(name: "Other phone", model: "Pixel", apps: [firstApp])
        let firstSize = AppResolution(width: 960, height: 1440)!
        let secondSize = AppResolution(width: 1120, height: 640)!
        let otherSize = AppResolution(width: 720, height: 1280)!
        let screenSize = ScreenWindowSize(width: 393, height: 824)!
        let otherScreenSize = ScreenWindowSize(width: 520, height: 930)!

        let encoded = try! JSONEncoder().encode(phone)
        var oldProfile = (try! JSONSerialization.jsonObject(with: encoded)) as! [String: Any]
        oldProfile.removeValue(forKey: "appResolutions")
        oldProfile.removeValue(forKey: "screenWindowSize")
        let storageKey = "phoneProfiles.v1"
        defaults.set(try! JSONSerialization.data(withJSONObject: ["activeID": phone.id.uuidString, "paused": false, "phones": [oldProfile]]),
                     forKey: storageKey)
        let store = PhoneStore(defaults: defaults)
        precondition(store.activeID == phone.id && store.phone(phone.id)?.apps == phone.apps)
        precondition(store.phone(phone.id)?.appResolutions.isEmpty == true && store.phone(phone.id)?.screenWindowSize == nil,
                     "Legacy profiles without size fields must load with the default projection sizes")
        store.add(other)
        store.setAppResolution(firstSize, profileID: phone.id, package: firstApp.package)
        store.setAppResolution(secondSize, profileID: phone.id, package: secondApp.package)
        store.setAppResolution(otherSize, profileID: other.id, package: firstApp.package)
        store.setAppResolution(firstSize, profileID: phone.id, package: "not a package")
        store.update(phone.id) { $0.screenWindowSize = screenSize }
        store.update(other.id) { $0.screenWindowSize = otherScreenSize }
        store.select(other.id, paused: true)

        let reopened = PhoneStore(defaults: defaults)
        precondition(reopened.activeID == other.id && reopened.paused)
        precondition(reopened.phone(phone.id)?.appResolutions == [firstApp.package: firstSize, secondApp.package: secondSize])
        precondition(reopened.phone(other.id)?.appResolutions == [firstApp.package: otherSize])
        precondition(reopened.phone(phone.id)?.screenWindowSize == screenSize)
        precondition(reopened.phone(other.id)?.screenWindowSize == otherScreenSize)
        reopened.setAppResolution(nil, profileID: phone.id, package: firstApp.package)

        let reset = PhoneStore(defaults: defaults)
        precondition(reset.phone(phone.id)?.apps == phone.apps, "Reset must not remove shortcuts")
        precondition(reset.phone(phone.id)?.appResolutions == [secondApp.package: secondSize], "Reset must affect only this package")
        precondition(reset.phone(other.id)?.appResolutions == [firstApp.package: otherSize], "Reset must not clear the same package on another phone")
        precondition(reset.phone(phone.id)?.screenWindowSize == screenSize && reset.phone(other.id)?.screenWindowSize == otherScreenSize,
                     "App reset must not affect either full-mirror size")

        oldProfile["appResolutions"] = [firstApp.package: ["width": 0, "height": 720],
                                        secondApp.package: ["width": secondSize.width, "height": secondSize.height],
                                        "not a package": ["width": 960, "height": 1440]]
        oldProfile["screenWindowSize"] = ["width": 393, "height": -1]
        let recovered = try! JSONDecoder().decode(PhoneProfile.self, from: JSONSerialization.data(withJSONObject: oldProfile))
        precondition(recovered.apps == phone.apps && recovered.appResolutions == [secondApp.package: secondSize],
                     "Invalid saved dimensions or package keys must not discard the phone or its valid app size")
        precondition(recovered.screenWindowSize == nil, "Invalid saved screen dimensions must fall back to the default")

        oldProfile["screenWindowSize"] = ["width": 1, "height": 2]
        let recoveredTiny = try! JSONDecoder().decode(PhoneProfile.self, from: JSONSerialization.data(withJSONObject: oldProfile))
        precondition(recoveredTiny.screenWindowSize == nil, "Collapsed saved screen dimensions (e.g. 1x2) must fall back to the default")
        oldProfile["screenWindowSize"] = ["width": 23, "height": 33]
        let recoveredCollapsed = try! JSONDecoder().decode(PhoneProfile.self, from: JSONSerialization.data(withJSONObject: oldProfile))
        precondition(recoveredCollapsed.screenWindowSize == nil, "Unusably small saved screen dimensions must fall back to the default")
    }

    private static func testUSBTransport() {
        let fixture = """
        adb warning before the listing
        List of devices attached
        ABC123                  device usb:336592896X product:husky model:Pixel_8_Pro device:husky transport_id:4
        DEF987                  unauthorized usb:2-1.3 transport_id:5
        QRS555                  offline usb:2-1.5 transport_id:9
        adb-X._adb-tls-connect._tcp   device product:husky model:Pixel_8_Pro transport_id:6
        192.0.2.7:5555          unauthorized transport_id:7
        emulator-5554           device model:sdk_gphone64_arm64 transport_id:8
        lab.example:5555        device transport_id:10
        duplicated              device usb:3-4 transport_id:11
        duplicated              device transport_id:12
        (no serial number)      device usb:3-5 transport_id:13
        """
        let devices = Device.parseADBListing(fixture.replacingOccurrences(of: "\n", with: "\r\n"))!
        let usb = Reviver.usbDevices(in: devices)
        precondition(usb.map(\.serial) == ["ABC123", "DEF987", "QRS555"])
        precondition(usb.map(\.state) == ["device", "unauthorized", "offline"])
        precondition(usb.first?.model == "Pixel-8-Pro" && usb.first?.transportID == "4")
        precondition(devices.filter(\.isWireless).map(\.serial) == ["adb-X._adb-tls-connect._tcp", "192.0.2.7:5555"])
        precondition(Reviver.usbDevice(serial: "emulator-5554", in: devices) == nil)
        precondition(Reviver.usbDevice(serial: "duplicated", in: devices) == nil)
        precondition(Reviver.usbDevice(serial: "DEF987", in: devices)?.state == "unauthorized")
        let attached = Reviver.usbDevice(serial: "ABC123", in: devices)!
        precondition(Reviver.usbDevice(serial: attached.serial, in: devices.filter { $0.serial != attached.serial }) == nil)
        let reattached = Device(serial: attached.serial, state: "device", usbPath: "2-3.1", transportID: "21")
        precondition(Reviver.usbDevice(serial: attached.serial, in: [reattached])?.transportID == "21")
        precondition(!attached.isSameConnection(as: reattached), "Replug retains profile identity, not the old ADB session")
        precondition(Device.parseADBListing("List of devices attached")?.isEmpty == true)
        precondition(Device.parseADBListing("could not connect to server") == nil)

        // Dual-transport profile matching (wireless profile upgraded to USB).
        let wirelessOnly = PhoneProfile(name: "Wireless", model: "Pixel 8 Pro", service: "adb-X", hardwareSerial: "ABC123", address: "192.0.2.7:35845")
        precondition(wirelessOnly.hasWireless && !wirelessOnly.hasUSB)
        precondition(wirelessOnly.matchesUSBSerial("ABC123") && wirelessOnly.matchesUSBSerial("abc123") && !wirelessOnly.matchesUSBSerial("OTHER"))
        precondition(Reviver.directUSBMatch(for: wirelessOnly, in: devices) == .ready(attached),
                     "Wireless profile must match an already-authorized USB device via hardwareSerial")

        let wirelessUnauthorized = PhoneProfile(name: "NeedAuth", model: "Pixel", service: "adb-Y", hardwareSerial: "DEF987")
        let unauthorizedDevice = Reviver.usbDevice(serial: "DEF987", in: devices)!
        precondition(Reviver.directUSBMatch(for: wirelessUnauthorized, in: devices) == .unauthorized(unauthorizedDevice),
                     "Wireless profile must recognize an unauthorized USB match to trigger the USB wizard")

        let usbOnly = PhoneProfile(name: "Wired", model: "Pixel", hardwareSerial: "QRS555", transport: .usb, usbSerial: "QRS555")
        precondition(!usbOnly.hasWireless && usbOnly.hasUSB)
        precondition(Reviver.directUSBMatch(for: usbOnly, in: devices) == .none, "Offline USB device is not ready")

        let dual = PhoneProfile(name: "Dual", model: "Pixel", service: "adb-Z", hardwareSerial: "H1", address: "192.0.2.9:40000", transport: .wireless, usbSerial: "ABC123")
        precondition(dual.hasWireless && dual.hasUSB)
        precondition(Reviver.directUSBMatch(for: dual, in: devices) == .ready(attached))
    }

    private static func testSetupRoutes() {
        let reviver = Reviver()
        let wizard = SetupModel(reviver: reviver, startAt: .method, requirePair: true)
        wizard.skipped = [.adb, .install]
        wizard.transport = .usb
        wizard.next()
        precondition(wizard.step == .pair && !wizard.visibleSteps.contains(.network))
        wizard.back()
        precondition(wizard.step == .method)
        wizard.transport = .wireless
        wizard.next()
        precondition(wizard.step == .network)
        let repair = SetupModel(reviver: reviver, requirePair: true, transport: .usb, lockTransport: true)
        precondition(!repair.visibleSteps.contains(.method) && !repair.visibleSteps.contains(.network))

        let upgradeProfile = PhoneProfile(name: "Pixel", model: "Pixel", service: "adb-1", hardwareSerial: "ABC123")
        let upgrade = SetupModel(reviver: reviver, requirePair: true, transport: .usb, lockTransport: true, usbUpgradePhone: upgradeProfile)
        precondition(upgrade.usbUpgradePhone?.id == upgradeProfile.id && upgrade.pair.autoConnectUSBProfile?.id == upgradeProfile.id)
        precondition(!upgrade.visibleSteps.contains(.method) && !upgrade.visibleSteps.contains(.network))

        // The single-pane UI may navigate back, but must not bypass required
        // pairing or remember the USB branch after the user chooses Wi-Fi.
        wizard.next()
        precondition(wizard.step == .pair)
        wizard.next()
        precondition(wizard.step == .pair, "Continue must not bypass pairing")
        wizard.back()
        precondition(wizard.step == .network)
        wizard.back()
        precondition(wizard.step == .method && !wizard.canGoBack)
        wizard.transport = .usb
        precondition(wizard.visibleSteps == [.method, .pair, .done])
        wizard.next()
        precondition(wizard.step == .pair && wizard.canGoBack)
    }

    private static func testAndroidAppIcons() {
        let image = CGContext(data: nil, width: 128, height: 128, bitsPerComponent: 8, bytesPerRow: 0,
                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        image.setFillColor(red: 0.5, green: 0.1, blue: 0.9, alpha: 1)
        image.fill(CGRect(x: 0, y: 0, width: 128, height: 128))
        let png = NSMutableData()
        let destination = CGImageDestinationCreateWithData(png, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, image.makeImage()!, nil)
        precondition(CGImageDestinationFinalize(destination))
        let valid = png.base64EncodedString()
        let package = "com.example.app"
        let output = "warning\n\(package)\tnot-base64!\r\ncom.other.app\t\(valid)\r\n\(package)\t\(valid)\r\n"
        let helper = URL(fileURLWithPath: "/tmp/paneo-test-icon-reader.jar")
        var commands: [[String]] = []
        let icons = AndroidAppIcons.fetch([package, "foo;echo"], serial: "phone-123", command: { args, _ in
            commands.append(args)
            return (0, args.contains("app_process") ? output : "")
        }, helper: helper)
        precondition(icons.count == 1 && commands.count == 4)
        let icon = icons[package]!
        precondition(String(decoding: icon.prefix(4), as: UTF8.self) == "icns")
        precondition(CGImageSourceCreateImageAtIndex(CGImageSourceCreateWithData(icon as CFData, nil)!, 0, nil)?.width == 128)
        precondition(NSImage(data: icon)?.isValid == true, "The settings list must be able to display Android ICNS data")
        let remote = commands[0].last!
        precondition(commands[0] == ["-s", "phone-123", "push", helper.path, remote])
        precondition(remote.hasPrefix("/data/local/tmp/paneo-icons-") && remote.hasSuffix(".jar"))
        precondition(commands[2].contains("CLASSPATH=" + remote) &&
                     commands[2].contains("com.lichen.paneo.IconReader") && commands[2].last == package)
        precondition(commands[3] == ["-s", "phone-123", "shell", "rm", "-f", remote])
        commands.removeAll()
        let failure = AndroidAppIcons.fetch([package], serial: "phone-123", command: { args, _ in
            commands.append(args)
            return (1, "offline")
        }, helper: helper)
        precondition(failure.isEmpty && commands.count == 2 && commands[1].contains("rm"))
        testMirrorIcons(icon)
    }

    private static func testMirrorIcons(_ icon: Data) {
        let flags = "  --new-display[=size]\r\n  --start-app=name\r\n  --no-vd-system-decorations\r\n"
        typealias Support = ScreenMirror.AppLaunchSupport
        precondition(Support(help: flags + "  SCRCPY_ICON_DIR", exitCode: 0).iconOption == .directory)
        precondition(Support(help: flags + "  SCRCPY_ICON_PATH", exitCode: 0).iconOption == .file)
        precondition(Support(help: flags, exitCode: 0).canLaunch && Support(help: flags, exitCode: 0).iconOption == nil)
        let screenOnly = Support(help: "  SCRCPY_ICON_PATH", exitCode: 0)
        precondition(!screenOnly.canLaunch && screenOnly.iconOption == .file)
        let failedProbe = Support(help: flags + "  SCRCPY_ICON_DIR", exitCode: 1)
        precondition(!failedProbe.canLaunch && failedProbe.iconOption == nil)

        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("paneo-mirror-tests-\(UUID())")
        try! files.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: root) }
        let size = 256
        let paneoIcon = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../assets/AppIcon.icns").standardizedFileURL
        let icns = root.appendingPathComponent("app.icns")
        try! icon.write(to: icns)
        let paddedICNS = root.appendingPathComponent("padded.icns")
        let paddedPackage = "com.example.padded"
        let paddedArtwork = CGRect(x: 23, y: 43, width: 160, height: 80)
        let padded = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                               space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        padded.clear(CGRect(x: 0, y: 0, width: size, height: size))
        padded.setFillColor(red: 0.5, green: 0.1, blue: 0.9, alpha: 1)
        padded.fill(paddedArtwork)
        // A faint, distant pixel must not make the visible artwork smaller or shift it.
        padded.setFillColor(red: 0.5, green: 0.1, blue: 0.9, alpha: 0.05)
        padded.fill(CGRect(x: 229, y: 207, width: 1, height: 1))
        let paddedPNG = NSMutableData()
        let destination = CGImageDestinationCreateWithData(paddedPNG, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, padded.makeImage()!, nil)
        precondition(CGImageDestinationFinalize(destination))
        let paddedIcon = AndroidAppIcons.parse("\(paddedPackage)\t\(paddedPNG.base64EncodedString())", packages: [paddedPackage])[paddedPackage]!
        try! paddedIcon.write(to: paddedICNS)

        let fake = root.appendingPathComponent("fake-scrcpy")
        try! #"""
        #!/bin/sh
        for arg do
            case "$arg" in --window-title=*) receipt=${arg#*=} ;; esac
        done
        printf '%s\n%s\n%s\n' "$SCRCPY_ICON_DIR" "$SCRCPY_ICON_PATH" "$0" > "$receipt"
        case "$receipt" in
            */modern-*|*/legacy|*/screen|*/missing|*/bundle-only)
                contents=${0%/MacOS/scrcpy}
                /usr/bin/plutil -lint "$contents/Info.plist" > /dev/null || exit 1
                icon=$(/usr/libexec/PlistBuddy -c 'Print CFBundleIconFile' "$contents/Info.plist")
                [ "$icon" = scrcpy.png ] &&
                /usr/bin/cmp -s "$contents/Resources/$icon" "$contents/../../$icon" || exit 1 ;;
        esac
        case "$receipt" in
            */screen)
                id=$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$contents/Info.plist")
                [ "$id" = io.github.0xlic.phone-plus.projection.screen ] || exit 1 ;;
        esac
        case "$receipt" in
            */modern-*|*/screen|*/missing)
                [ -z "$SCRCPY_ICON_PATH" ] || exit 1
                /bin/cp "$SCRCPY_ICON_DIR/scrcpy.png" "$receipt.png" &&
                /usr/bin/cmp -s "$SCRCPY_ICON_DIR/scrcpy.png" "$SCRCPY_ICON_DIR/disconnected.png" ;;
            */legacy)
                /bin/cp "$SCRCPY_ICON_PATH" "$receipt.png" ;;
            */bundle-only)
                /bin/cp "$contents/Resources/$icon" "$receipt.png" ;;
        esac
        """#.write(to: fake, atomically: true, encoding: .utf8)
        try! files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fake.path)

        let mirror = ScreenMirror()
        var exits: [ScreenMirror.Target: Int32] = [:]
        mirror.onExit = { target, code, _ in exits[target] = code }
        let cases: [(ScreenMirror.Target, String, URL?, ScreenMirror.IconOption?)] = [
            (.app("com.example.first"), "modern-first", icns, .directory),
            (.app("com.example.second"), "modern-second", icns, .directory),
            (.app(paddedPackage), "modern-padded", paddedICNS, .directory),
            (.app("com.example.legacy"), "legacy", icns, .file),
            (.app("com.example.missing"), "missing", root.appendingPathComponent("missing.icns"), .directory),
            (.app("com.example.bundleonly"), "bundle-only", nil, nil),
            (.screen, "screen", nil, .directory),
        ]
        for (target, receipt, url, option) in cases {
            let result = mirror.start(target, scrcpy: fake.path, adb: "/usr/bin/false", serial: "test",
                                      title: root.appendingPathComponent(receipt).path, preferences: MirrorPreferences(),
                                      appIcon: (url, option), fallbackIconURL: paneoIcon) {}
            precondition(result.ok, result.message)
        }
        let deadline = Date().addingTimeInterval(5)
        while exits.count < cases.count && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        precondition(exits.count == cases.count && exits.values.allSatisfy { $0 == 0 })

        let midpoint = size / 2
        let center = (midpoint, midpoint)
        let inset = 25 // 206 px artwork on a 256 px canvas (824/1024 macOS grid).
        let last = size - inset - 1 // Inclusive artwork edge.
        let canvasCorners = [(0, 0), (size - 1, 0), (0, size - 1), (size - 1, size - 1)]
        let artworkCorners = [(inset, inset), (last, inset), (inset, last), (last, last)]
        let marginMidpoints = [(inset - 1, midpoint), (last + 1, midpoint), (midpoint, inset - 1), (midpoint, last + 1)]
        let artworkMidpoints = [(inset, midpoint), (last, midpoint), (midpoint, inset), (midpoint, last)]
        func pixelSampler(in image: CGImage) -> ([(Int, Int)]) -> [[UInt8]] {
            let bitmap = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size * 4,
                                   space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                   bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue)!
            bitmap.setBlendMode(.copy)
            bitmap.draw(image, in: CGRect(x: 0, y: 0, width: size, height: size))
            return { points in
                let bytes = bitmap.data!.assumingMemoryBound(to: UInt8.self)
                return withExtendedLifetime(bitmap) {
                    points.map { x, y in
                        let offset = (y * size + x) * 4
                        return Array(UnsafeBufferPointer(start: bytes + offset, count: 4))
                    }
                }
            }
        }
        let originalSource = CGImageSourceCreateWithData(icon as CFData, nil)!
        let original = pixelSampler(in: CGImageSourceCreateImageAtIndex(originalSource, 0, nil)!)
        let originalCenter = original([center])[0]
        let samplePoints = canvasCorners + artworkCorners + marginMidpoints + artworkMidpoints + [center]
        precondition(original(samplePoints).allSatisfy { $0[3] == 255 }, "The input fixture must be opaque at every sample point")

        let paneoSource = CGImageSourceCreateWithURL(paneoIcon as CFURL, nil)!
        let paneoRaster = (0..<CGImageSourceGetCount(paneoSource)).lazy
            .compactMap { CGImageSourceCreateImageAtIndex(paneoSource, $0, nil) }
            .first { $0.width == size && $0.height == size }!
        let paneoPixels = pixelSampler(in: paneoRaster)(samplePoints)
        let env = ProcessInfo.processInfo.environment
        var directories = Set<URL>()
        for (_, name, _, option) in cases {
            let url = root.appendingPathComponent(name)
            let receipt = try! String(contentsOf: url, encoding: .utf8).components(separatedBy: "\n")
            let directory: URL
            if option == nil {
                precondition(receipt[0] == (env["SCRCPY_ICON_DIR"] ?? "") && receipt[1] == (env["SCRCPY_ICON_PATH"] ?? ""))
                directory = URL(fileURLWithPath: receipt[2]).deletingLastPathComponent()
                    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            } else {
                let path = option == .directory ? receipt[0] : receipt[1]
                precondition(!path.isEmpty)
                directory = option == .directory ? URL(fileURLWithPath: path) : URL(fileURLWithPath: path).deletingLastPathComponent()
            }
            precondition(directories.insert(directory).inserted && !files.fileExists(atPath: directory.path))
            let pngURL = url.appendingPathExtension("png")
            let source = CGImageSourceCreateWithURL(pngURL as CFURL, nil)!
            precondition(CGImageSourceGetType(source) == UTType.png.identifier as CFString)
            let image = CGImageSourceCreateImageAtIndex(source, 0, nil)!
            precondition(image.width == size && image.height == size, "\(name): expected a 256 × 256 macOS icon raster")
            let received = pixelSampler(in: image)
            precondition(received(canvasCorners).allSatisfy { $0[3] == 0 }, "\(name): scrcpy PNG canvas corners must be transparent")
            if name == "screen" || name == "missing" || name == "bundle-only" {
                precondition(received(samplePoints) == paneoPixels, "\(name): expected the Paneo icon with its native padding")
                continue
            }
            if name == "modern-padded" {
                var minX = size, minY = size, maxX = -1, maxY = -1
                for y in 0..<size {
                    let row = received((0..<size).map { ($0, y) })
                    guard let left = row.firstIndex(where: { $0[3] >= 128 }),
                          let right = row.lastIndex(where: { $0[3] >= 128 }) else { continue }
                    minX = min(minX, left)
                    minY = min(minY, y)
                    maxX = max(maxX, right)
                    maxY = max(maxY, y)
                }
                let width = maxX - minX + 1
                let height = maxY - minY + 1
                let expectedWidth = size - 2 * inset
                let expectedHeight = Int(CGFloat(expectedWidth) * paddedArtwork.height / paddedArtwork.width)
                let tolerance = 2 // Allow the resampled alpha edge to vary by a pixel or two.
                precondition(abs(width - expectedWidth) <= tolerance && abs(height - expectedHeight) <= tolerance,
                             "\(name): expected visible artwork of \(expectedWidth) × \(expectedHeight) px, got \(width) × \(height) px")
                precondition(abs(minX + maxX - (size - 1)) <= 2 * tolerance && abs(minY + maxY - (size - 1)) <= 2 * tolerance,
                             "\(name): visible artwork bounds (\(minX), \(minY))–(\(maxX), \(maxY)) must be centered")
                continue
            }
            precondition(received(marginMidpoints).allSatisfy { $0[3] == 0 }, "\(name): scrcpy PNG must be transparent just outside every artwork edge")
            precondition(received(artworkMidpoints).allSatisfy { $0[3] == 255 }, "\(name): scrcpy PNG artwork must be opaque at each edge midpoint")
            precondition(received(artworkCorners).allSatisfy { $0[3] == 0 }, "\(name): scrcpy PNG must round the corners of the inset artwork")
            precondition(received([center])[0] == originalCenter, "\(name): scrcpy PNG must preserve the opaque center pixel")
        }
    }

    private static func testMirrorAudio() {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("paneo-audio-tests-\(UUID())")
        try! files.createDirectory(at: root, withIntermediateDirectories: false)
        let mirror = ScreenMirror()
        defer {
            mirror.stopAll()
            try? files.removeItem(at: root)
        }
        let fake = root.appendingPathComponent("fake-scrcpy")
        try! #"""
        #!/bin/sh
        for arg do
            case "$arg" in --window-title=*) receipt=${arg#*=} ;; esac
        done
        printf '%s\n' "$@" > "$receipt.tmp"
        /bin/mv "$receipt.tmp" "$receipt"
        exec /bin/sleep 30
        """#.write(to: fake, atomically: true, encoding: .utf8)
        try! files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fake.path)

        func check(_ target: ScreenMirror.Target, _ name: String, audio: Bool, expected: Bool, serial: String = "phone") {
            let receipt = root.appendingPathComponent(name)
            let result = mirror.start(target, scrcpy: fake.path, adb: "/usr/bin/false", serial: serial,
                                      title: receipt.path, preferences: MirrorPreferences(audio: audio)) {}
            precondition(result.ok, result.message)
            wait("Timed out waiting for scrcpy arguments") { files.fileExists(atPath: receipt.path) }
            let args = try! String(contentsOf: receipt, encoding: .utf8).split(separator: "\n")
            precondition(args.filter { $0 == "--no-audio" }.count == (expected ? 0 : 1), name)
            if case .app(let package) = target {
                precondition(args.contains("--new-display") && args.contains("--start-app=\(package)") && args.contains("--no-power-on"), name)
            } else {
                precondition(!args.contains { $0.hasPrefix("--window-width") || $0.hasPrefix("--window-height") },
                             "Full mirroring without a saved size must keep scrcpy's default sizing")
            }
        }
        func close(_ target: ScreenMirror.Target) {
            var exited = false
            mirror.onExit = { ended, _, _ in if ended == target { exited = true } }
            mirror.stop(target)
            wait("Timed out waiting for scrcpy to stop") { exited }
            mirror.onExit = { _, _, _ in }
        }

        let app = ScreenMirror.Target.app("com.example.audio")
        check(.screen, "screen-off", audio: false, expected: false)
        check(app, "app-off", audio: false, expected: false)
        close(app)
        check(app, "app-on", audio: true, expected: true)
        close(.screen)
        check(.screen, "screen-shares-app-audio", audio: true, expected: false)
        check(.app("com.example.other"), "other-phone", audio: true, expected: true, serial: "another-phone")
        close(app)
        close(.screen)
        check(.screen, "screen-on", audio: true, expected: true)
        check(app, "app-shares-screen-audio", audio: true, expected: false)
    }

    private static func testProjectionLaunchSizes() {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("paneo-projection-sizes-\(UUID())")
        try! files.createDirectory(at: root, withIntermediateDirectories: false)
        let suite = "PaneoTests.ProjectionLaunchSizes.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        let store = PhoneStore(defaults: defaults)
        let mirror = ScreenMirror()
        defer {
            mirror.stopAll()
            defaults.removePersistentDomain(forName: suite)
            try? files.removeItem(at: root)
        }
        let fake = root.appendingPathComponent("fake-scrcpy")
        let fakeAdb = root.appendingPathComponent("fake-adb")
        let adbLog = root.appendingPathComponent("adb.log")
        try! """
        #!/bin/sh
        printf '%s\\n' "$*" >> "\(adbLog.path)"
        """.write(to: fakeAdb, atomically: true, encoding: .utf8)
        try! files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fakeAdb.path)
        try! #"""
        #!/bin/sh
        for arg do
            case "$arg" in
                --window-title=*) receipt=${arg#*=} ;;
            esac
        done
        printf '%s\n' "$$" "$@" > "$receipt.tmp"
        /bin/mv "$receipt.tmp" "$receipt"
        case "$receipt" in
            */tablet-bilibili)
                printf '[server] INFO: New display: 2560x1600/420 (id=71)\r\n'
                printf 'INFO: Texture (VideoToolbox): 2560x1600\r\n' ;;
            */quick-exit)
                printf 'INFO: Texture: 1256x2800'
                exit 0 ;;
            *)
                printf 'INFO: Texture: 1256x2800\r\n' ;;
        esac
        exec /bin/sleep 15
        """#.write(to: fake, atomically: true, encoding: .utf8)
        try! files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fake.path)

        let package = "com.example.learn"
        let sibling = "com.example.sibling"
        let legacyPackage = "com.example.legacy"
        let appTarget = ScreenMirror.Target.app(package)
        let siblingTarget = ScreenMirror.Target.app(sibling)
        let oldSize = AppResolution(width: 700, height: 800)!
        let siblingSize = AppResolution(width: 960, height: 600)!
        let screenSize = ScreenWindowSize(width: 393, height: 824)!
        let tabletPackage = "com.example.tablet"
        let phone = PhoneProfile(name: "Phone", model: "Pixel", apps: [.init(package: tabletPackage, name: "Tablet")],
                                 appResolutions: [package: oldSize, sibling: siblingSize], screenWindowSize: screenSize)
        let other = PhoneProfile(name: "Other", model: "Pixel", appResolutions: [package: siblingSize])
        store.add(phone)
        store.add(other)
        var changes: [(UUID, String, AppResolution?)] = []
        mirror.onAppResolutionChange = { profileID, package, size in
            changes.append((profileID, package, size))
            store.setAppResolution(size, profileID: profileID, package: package)
        }
        let coreFlags = "  --new-display[=size]\n  --start-app=name\n  --no-vd-system-decorations\n"
        let legacySupport = ScreenMirror.AppLaunchSupport(help: coreFlags, exitCode: 0)
        let flexFlags = coreFlags + "  -x, --flex-display\n"
        let flexSupport = ScreenMirror.AppLaunchSupport(help: flexFlags + "  --no-window-aspect-ratio-lock\n  --render-fit=mode\n", exitCode: 0)
        let flexWithoutAspectFlag = ScreenMirror.AppLaunchSupport(help: flexFlags, exitCode: 0)
        let highDPIPhone = PhoneDisplayMetrics(size: AppResolution(width: 1260, height: 2800)!, dpi: 560)
        let defaultWindow = AppResolution(width: 390, height: 868)!

        func receipt(_ name: String) -> [String] {
            let text = try? String(contentsOf: root.appendingPathComponent(name), encoding: .utf8)
            return text?.split(separator: "\n").map(String.init) ?? []
        }
        func launch(_ target: ScreenMirror.Target, _ name: String, _ support: ScreenMirror.AppLaunchSupport,
                    _ size: AppResolution?, mode: AppDisplayMode = .flexible,
                    phoneMetrics: PhoneDisplayMetrics? = nil, defaultFlexWindow: AppResolution? = nil) -> [String] {
            var startupFinished = false
            let result = mirror.start(target, scrcpy: fake.path, adb: fakeAdb.path, serial: "phone",
                                      title: root.appendingPathComponent(name).path,
                                      preferences: MirrorPreferences(audio: false, alwaysOnTop: true, turnScreenOff: true, record: true),
                                      profileID: phone.id, appLaunchSupport: support, appResolution: size,
                                      appDisplayMode: mode, phoneMetrics: phoneMetrics,
                                      defaultFlexWindow: defaultFlexWindow, screenWindowSize: screenSize) { startupFinished = true }
            precondition(result.ok, result.message)
            wait("Timed out waiting for \(name) scrcpy startup") { startupFinished && !receipt(name).isEmpty }
            return receipt(name)
        }
        func assertFlexArgs(_ args: [String], display: String, window: AppResolution) {
            precondition(!args.contains("--flex-display"), "Decoupled high-DPI free resize must not use 1× --flex-display")
            precondition(args.contains("--no-window-aspect-ratio-lock"), "Free resize must unlock window aspect ratio")
            precondition(args.filter { $0 == "--new-display" || $0.hasPrefix("--new-display=") } == [display],
                         "Free resize must use \(display), got \(args)")
            precondition(args.contains("--window-width=\(window.width)") && args.contains("--window-height=\(window.height)"),
                         "Free resize must set logical Mac window dimensions \(window.width)x\(window.height)")
        }

        store.setAppDisplayMode(.tablet, profileID: phone.id, package: tabletPackage)
        let savedMode = PhoneStore(defaults: defaults).phone(phone.id)?.appDisplayModes[tabletPackage]
        precondition(savedMode == .tablet && store.phone(other.id)?.appDisplayModes.isEmpty == true)
        let tabletArgs = launch(.app(tabletPackage), "tablet", legacySupport, oldSize, mode: savedMode!)
        precondition(tabletArgs.contains("--new-display=1920x1200/320") && tabletArgs.contains("--window-width=960") &&
                     tabletArgs.contains("--window-height=600") && !tabletArgs.contains("--flex-display"),
                     "HD Tablet fallback must use 1920x1200/320 at 1:1 Android dp to Mac points")
        precondition(!tabletArgs.contains("--render-fit=letterbox"))
        let tabletContext = mirror.appDisplayResets(for: phone.id).first { $0.package == tabletPackage }
        precondition(tabletContext != nil && tabletContext?.resetsAspectRatio == false,
                     "HD Tablet sessions should expose a size-only reset control")
        var tabletResetFinished = false
        precondition(mirror.resetAppDisplay(tabletContext!, onStartupFinished: { tabletResetFinished = true }),
                     "Reset should restart an HD Tablet session at its default size")
        wait("Timed out waiting for tablet app reset") {
            let newArgs = receipt("tablet")
            return tabletResetFinished && !newArgs.isEmpty && newArgs.first != tabletArgs.first && mirror.isRunning(.app(tabletPackage))
        }
        precondition(!mirror.resetAppDisplay(tabletContext!), "A stale tablet reset confirmation must be ignored")
        let tabletResetArgs = receipt("tablet")
        precondition(tabletResetArgs.contains("--new-display=1920x1200/320") && tabletResetArgs.contains("--window-width=960") &&
                     tabletResetArgs.contains("--window-height=600") && tabletResetArgs.contains("--start-app=\(tabletPackage)") &&
                     !tabletResetArgs.contains("--flex-display"),
                     "Resetting HD Tablet must reopen at the default tablet display and window size")
        precondition(changes.isEmpty, "Resetting an HD Tablet session must not clear saved flexible resolutions")
        let modernTablet = launch(.app("com.example.tabletmodern"), "tablet-modern",
                                  .init(help: flexFlags + "  --render-fit=mode\n", exitCode: 0), nil, mode: .tablet)
        precondition(modernTablet.contains("--new-display=1920x1200/320") &&
                     modernTablet.contains("--render-fit=letterbox") && !modernTablet.contains("--flex-display"))
        let bili = launch(.app("tv.danmaku.bili"), "tablet-bilibili", flexSupport, nil,
                          mode: .tablet, phoneMetrics: highDPIPhone)
        precondition(["--new-display=2560x1600/420", "--window-width=960", "--window-height=600",
                      "--render-fit=letterbox"].allSatisfy(bili.contains),
                     "Bilibili in HD Tablet mode must use widescreen high-DPI display without portrait hardcoding")
        precondition(!bili.contains("--flex-display") && !bili.contains("--no-window-aspect-ratio-lock"))
        wait("Timed out waiting for tablet display landscape lock") {
            let log = (try? String(contentsOf: adbLog, encoding: .utf8)) ?? ""
            return log.contains("wm set-ignore-orientation-request -d 71 true; wm user-rotation -d 71 lock 0")
        }
        store.setAppDisplayMode(.flexible, profileID: phone.id, package: tabletPackage)
        precondition(PhoneStore(defaults: defaults).phone(phone.id)?.appDisplayModes[tabletPackage] == .flexible)
        store.setAppDisplayMode(.phone, profileID: phone.id, package: tabletPackage)
        precondition(PhoneStore(defaults: defaults).phone(phone.id)?.appDisplayModes.isEmpty == true)

        var defaultReady = false
        let phonePackage = "com.example.phoneaspect"
        let defaultTarget = ScreenMirror.Target.app(phonePackage)
        let defaultResult = mirror.start(defaultTarget, scrcpy: fake.path, adb: fakeAdb.path, serial: "phone",
                                         title: root.appendingPathComponent("phone-aspect").path,
                                         preferences: MirrorPreferences(audio: false), profileID: phone.id,
                                         appLaunchSupport: flexSupport, appResolution: siblingSize) { defaultReady = true }
        precondition(defaultResult.ok, defaultResult.message)
        wait("Timed out waiting for default phone aspect") { defaultReady && !receipt("phone-aspect").isEmpty }
        let defaultArgs = receipt("phone-aspect")
        precondition(defaultArgs.contains("--new-display") && defaultArgs.contains("--start-app=\(phonePackage)") &&
                     !defaultArgs.contains("--flex-display") &&
                     !defaultArgs.contains { $0.hasPrefix("--new-display=") || $0.hasPrefix("--window-width") || $0.hasPrefix("--window-height") },
                     "The default must use the phone's display even with stale landscape size and flex support")
        let phoneContext = mirror.appDisplayResets(for: phone.id).first { $0.package == phonePackage }
        precondition(phoneContext != nil && phoneContext?.resetsAspectRatio == false,
                     "Follow Phone sessions should expose a size-only reset control")
        var phoneResetFinished = false
        precondition(mirror.resetAppDisplay(phoneContext!, onStartupFinished: { phoneResetFinished = true }),
                     "Reset should restart a Follow Phone session at its default size")
        wait("Timed out waiting for phone-aspect app reset") {
            let newArgs = receipt("phone-aspect")
            return phoneResetFinished && !newArgs.isEmpty && newArgs.first != defaultArgs.first && mirror.isRunning(defaultTarget)
        }
        precondition(!mirror.resetAppDisplay(phoneContext!), "A stale Follow Phone reset confirmation must be ignored")
        let phoneResetArgs = receipt("phone-aspect")
        precondition(phoneResetArgs.contains("--new-display") && phoneResetArgs.contains("--start-app=\(phonePackage)") &&
                     !phoneResetArgs.contains("--flex-display") &&
                     !phoneResetArgs.contains { $0.hasPrefix("--new-display=") || $0.hasPrefix("--window-width") || $0.hasPrefix("--window-height") },
                     "Resetting Follow Phone must reopen at the default phone display size")
        precondition(changes.isEmpty, "Resetting a Follow Phone session must not clear saved flexible resolutions")

        let screenArgs = launch(.screen, "screen", flexSupport, oldSize, mode: .tablet)
        precondition(screenArgs.contains("--window-width=393") && screenArgs.contains("--window-height=824"))
        precondition(!screenArgs.contains("--stay-awake") && screenArgs.contains("--keyboard=uhid") &&
                     screenArgs.contains("--turn-screen-off") && screenArgs.contains("--always-on-top") &&
                     screenArgs.contains { $0.hasPrefix("--record=") })
        precondition(!screenArgs.contains { $0.hasPrefix("--new-display") || $0.hasPrefix("--start-app") || $0.hasPrefix("--verbosity") } &&
                     !screenArgs.contains("--flex-display") && !screenArgs.contains("--no-window-aspect-ratio-lock"),
                     "Full mirroring may restore its window but must not use virtual-display controls")

        let legacyArgs = launch(.app(legacyPackage), "legacy", legacySupport, oldSize)
        precondition(legacyArgs.contains("--start-app=\(legacyPackage)") && legacyArgs.contains("--new-display") &&
                     !legacyArgs.contains("--flex-display") && !legacyArgs.contains("--no-window-aspect-ratio-lock") &&
                     !legacyArgs.contains { $0.hasPrefix("--verbosity") || $0.hasPrefix("--new-display=") },
                     "Older scrcpy versions must continue launching without flex options")

        let siblingArgs = launch(siblingTarget, "sibling", flexWithoutAspectFlag, siblingSize)
        precondition(siblingArgs.contains("--new-display") && !siblingArgs.contains("--no-window-aspect-ratio-lock"),
                     "Without --no-window-aspect-ratio-lock, fall back cleanly to the phone's display")

        let freshFlexArgs = launch(.app("com.example.freshflex"), "fresh-flex", flexSupport, nil,
                                   phoneMetrics: highDPIPhone, defaultFlexWindow: defaultWindow)
        assertFlexArgs(freshFlexArgs, display: "--new-display=1256x2800/516", window: defaultWindow)
        precondition(freshFlexArgs.contains("--render-fit=letterbox"))

        let tiny = AppResolution(width: 230, height: 620)!
        let compactArgs = launch(.app("com.example.compactflex"), "compact-flex", flexSupport, tiny,
                                 phoneMetrics: highDPIPhone, defaultFlexWindow: defaultWindow)
        assertFlexArgs(compactArgs, display: "--new-display=1256x2800/516", window: defaultWindow)

        let appArgs = launch(appTarget, "learn", flexSupport, oldSize,
                             phoneMetrics: highDPIPhone, defaultFlexWindow: defaultWindow)
        assertFlexArgs(appArgs, display: "--new-display=1792x2056/411", window: oldSize)
        precondition(appArgs.contains("--no-vd-system-decorations") && appArgs.contains("--no-power-on") &&
                     appArgs.contains("--start-app=\(package)"))
        precondition(!appArgs.contains { $0.hasPrefix("--record") } && !appArgs.contains("--stay-awake") && !appArgs.contains("--turn-screen-off"),
                     "App projection must not inherit screen-only preferences")
        precondition(changes.isEmpty, "Startup textures and unsupported sessions must not learn a size")

        precondition(mirror.appDisplayResets(for: other.id).isEmpty, "A running app cannot be reset through another phone's context")
        let context = mirror.appDisplayResets(for: phone.id).first { $0.package == package }!
        precondition(context.resetsAspectRatio, "Flexible sessions must report that reset also restores aspect ratio")
        var resetStartupFinished = false
        precondition(mirror.resetAppDisplay(context, onStartupFinished: { resetStartupFinished = true }),
                     "Reset should restart the selected app")
        wait("Timed out waiting for the reset app to relaunch") {
            let newArgs = receipt("learn")
            return resetStartupFinished && !newArgs.isEmpty && newArgs.first != appArgs.first && mirror.isRunning(appTarget)
        }
        precondition(!mirror.resetAppDisplay(context), "A stale confirmation must not restart the replacement session")
        let resetArgs = receipt("learn")
        assertFlexArgs(resetArgs, display: "--new-display=1256x2800/516", window: defaultWindow)
        precondition(resetArgs.contains("--start-app=\(package)"), "Reset must relaunch the selected app")
        precondition(changes.count == 1 && changes[0].0 == phone.id && changes[0].1 == package && changes[0].2 == nil)
        let reopened = PhoneStore(defaults: defaults)
        precondition(reopened.phone(phone.id)?.appResolutions == [sibling: siblingSize] && reopened.phone(other.id)?.appResolutions == [package: siblingSize])
        precondition(reopened.phone(phone.id)?.screenWindowSize == screenSize && mirror.isRunning(.screen) && mirror.isRunning(siblingTarget) &&
                     receipt("screen") == screenArgs && receipt("sibling") == siblingArgs,
                     "Reset must leave full mirroring and other apps untouched")

        let quickPackage = "com.example.quickexit"
        let quickTarget = ScreenMirror.Target.app(quickPackage)
        var quickExited = false
        mirror.onExit = { target, code, _ in
            guard target == quickTarget else { return }
            precondition(code == 0)
            quickExited = true
        }
        let quickArgs = launch(quickTarget, "quick-exit", flexSupport, nil)
        assertFlexArgs(quickArgs, display: "--new-display=1048x2208/420", window: FlexibleDisplayGeometry.fallbackWindow)
        wait("Timed out waiting for quick scrcpy exit") { quickExited }
    }

    private static func testSeamlessFlexResize() {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("paneo-seamless-resize-\(UUID())")
        try! files.createDirectory(at: root, withIntermediateDirectories: false)
        let mirror = ScreenMirror()
        defer {
            mirror.stopAll()
            try? files.removeItem(at: root)
        }
        let logFile = root.appendingPathComponent("launches.log")
        let gateFile = root.appendingPathComponent("gate")
        let failNextFile = root.appendingPathComponent("fail-next")
        let fake = root.appendingPathComponent("fake-scrcpy")
        try! """
        #!/bin/sh
        printf '%s\\t%s\\n' "$$" "$*" >> "\(logFile.path)"
        case " $* " in
            *" --no-video "*)
                printf '[server] INFO: Device: [Test] Phone (Android 15)\\r\\n'
                exec /bin/sleep 30 ;;
        esac
        if [ -f "\(failNextFile.path)" ]; then
            /bin/rm -f "\(failNextFile.path)"
            exit 1
        fi
        while [ -f "\(gateFile.path)" ]; do
            /bin/sleep 0.02
        done
        printf 'INFO: Texture: 1256x2800\\r\\n'
        exec /bin/sleep 30
        """.write(to: fake, atomically: true, encoding: .utf8)
        try! files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fake.path)

        func launchEntries() -> [(pid: pid_t, args: String)] {
            let text = (try? String(contentsOf: logFile, encoding: .utf8)) ?? ""
            return text.split(separator: "\n").compactMap { line in
                let parts = line.split(separator: "\t", maxSplits: 1)
                guard parts.count == 2, let pid = pid_t(parts[0]) else { return nil }
                return (pid, String(parts[1]))
            }
        }

        let profileID = UUID()
        let package = "com.tencent.qqmusicpad"
        let target = ScreenMirror.Target.app(package)
        let help = """
          --new-display[=size]
          --start-app=name
          --no-vd-system-decorations
          -x, --flex-display
          --no-window-aspect-ratio-lock
          --render-fit=mode
          --no-video
          --no-window
          -n, --no-control
        """
        let support = ScreenMirror.AppLaunchSupport(help: help, exitCode: 0)
        let phoneMetrics = PhoneDisplayMetrics(size: AppResolution(width: 1260, height: 2800)!, dpi: 560)
        let defaultWindow = AppResolution(width: 390, height: 868)!
        var exits: [(ScreenMirror.Target, Int32, Bool)] = []
        var launchErrors: [(String, String)] = []
        var savedSizes: [AppResolution?] = []
        mirror.onExit = { exits.append(($0, $1, $2)) }
        mirror.onAppLaunchError = { launchErrors.append(($0, $1)) }
        mirror.onAppResolutionChange = { _, _, size in savedSizes.append(size) }

        var started = false
        let initial = mirror.start(target, scrcpy: fake.path, adb: "/usr/bin/true", serial: "phone",
                                   title: "QQ Music HD", preferences: MirrorPreferences(audio: true),
                                   profileID: profileID, appLaunchSupport: support, appResolution: nil,
                                   appDisplayMode: .flexible, phoneMetrics: phoneMetrics,
                                   defaultFlexWindow: defaultWindow) { started = true }
        precondition(initial.ok, initial.message)
        wait("Timed out waiting for initial flex launch") { started && launchEntries().count == 1 }
        let first = launchEntries()[0]
        precondition(!first.args.contains("--no-audio"), "Initial session must forward audio")

        // Gate the replacement so we can verify the old process stays alive while the new one warms up.
        try! "hold".write(to: gateFile, atomically: true, encoding: .utf8)
        let wideSize = AppResolution(width: 960, height: 600)!
        let placement = ScreenWindowPlacement(windowFrame: CGRect(x: -420, y: -120, width: 960, height: 628), titleBarHeight: 28)!
        mirror.handleFlexWindowResize(target, size: wideSize, placement: placement)
        wait("Timed out waiting for overlapping replacement launch") { launchEntries().count == 2 }
        let second = launchEntries()[1]
        precondition(kill(first.pid, 0) == 0, "Old window must stay running while the replacement prepares")
        precondition(mirror.isRunning(target) && exits.isEmpty, "Seamless resize must not report session exit")
        precondition(second.args.contains("--no-audio") &&
                     second.args.contains("--new-display=2432x1520/405") &&
                     second.args.contains("--window-width=960") && second.args.contains("--window-height=600") &&
                     second.args.contains("--window-x=-420") && second.args.contains("--window-y=-92"),
                     "Replacement must match window geometry and avoid fighting the active audio stream: \(second.args)")

        // Release the gate: replacement becomes active, old session exits, and headless audio relay takes over.
        try! files.removeItem(at: gateFile)
        wait("Timed out waiting for audio relay handoff after replacement") {
            launchEntries().count == 3 && kill(first.pid, 0) != 0
        }
        let relay = launchEntries()[2]
        precondition(relay.args.contains("--no-video") && relay.args.contains("--no-window") && relay.args.contains("--no-control"),
                     "Headless audio relay must run without a window or video: \(relay.args)")
        precondition(mirror.isRunning(target) && kill(second.pid, 0) == 0 && exits.isEmpty && launchErrors.isEmpty,
                     "Replacing the flex display must keep the app running with no exit callback")
        precondition(savedSizes.last == wideSize)

        // A failed replacement must leave the existing window running untouched.
        try! "fail".write(to: failNextFile, atomically: true, encoding: .utf8)
        mirror.handleFlexWindowResize(target, size: AppResolution(width: 420, height: 860)!, placement: placement)
        wait("Timed out waiting for failed replacement attempt") { launchEntries().count == 4 }
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        precondition(mirror.isRunning(target) && kill(second.pid, 0) == 0 && kill(relay.pid, 0) == 0 &&
                     exits.isEmpty && launchErrors.isEmpty,
                     "A failed seamless resize must keep the current window and audio relay alive")

        // A subsequent resize reuses the running audio relay without restarting it.
        mirror.handleFlexWindowResize(target, size: AppResolution(width: 440, height: 880)!, placement: placement)
        wait("Timed out waiting for second seamless replacement") {
            launchEntries().count == 5 && kill(second.pid, 0) != 0
        }
        let third = launchEntries()[4]
        precondition(third.args.contains("--no-audio") && kill(third.pid, 0) == 0 && kill(relay.pid, 0) == 0 &&
                     launchEntries().count == 5 && exits.isEmpty,
                     "Subsequent resizes must reuse the headless audio relay without restarting it")

        // Closing the window stops both the app session and the headless audio relay.
        mirror.stop(target)
        wait("Timed out waiting for session and audio relay shutdown") {
            exits.count == 1 && !mirror.hasActiveSessions && kill(relay.pid, 0) != 0
        }
        precondition(exits[0].0 == target && exits[0].2 == true)
    }

    private static func testBundledHiDPIFlexDisplay() {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("paneo-bundled-scrcpy-\(UUID())")
        let bundle = root.appendingPathComponent("Paneo.app", isDirectory: true)
        let scrcpyDir = bundle.appendingPathComponent("Contents/Helpers/scrcpy", isDirectory: true)
        let scrcpyResourcesDir = bundle.appendingPathComponent("Contents/Resources/scrcpy", isDirectory: true)
        try! files.createDirectory(at: scrcpyDir, withIntermediateDirectories: true)
        try! files.createDirectory(at: scrcpyResourcesDir, withIntermediateDirectories: true)
        let mirror = ScreenMirror()
        defer {
            mirror.stopAll()
            try? files.removeItem(at: root)
        }

        let bundledScrcpy = scrcpyDir.appendingPathComponent("scrcpy")
        let bundledServer = scrcpyResourcesDir.appendingPathComponent("scrcpy-server")
        let metaFile = scrcpyResourcesDir.appendingPathComponent("paneo-scrcpy.json")
        let logFile = root.appendingPathComponent("launches.log")
        let adbLog = root.appendingPathComponent("adb.log")
        let fakeAdb = root.appendingPathComponent("fake-adb")

        try! """
        #!/bin/sh
        printf '%s\\n' "$*" >> "\(adbLog.path)"
        """.write(to: fakeAdb, atomically: true, encoding: .utf8)
        try! files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fakeAdb.path)

        try! """
        #!/bin/sh
        if [ "$1" = "--help" ]; then
            printf '  --new-display[=size]\\n  --start-app=name\\n  --no-vd-system-decorations\\n  -x, --flex-display\\n  --no-window-aspect-ratio-lock\\n  --render-fit=mode\\n  --no-terminal-title\\n  --no-video\\n  --no-window\\n  -n, --no-control\\n'
            exit 0
        fi
        printf '%s\\t%s\\t%s\\n' "$$" "$SCRCPY_SERVER_PATH" "$*" >> "\(logFile.path)"
        printf '[server] INFO: New display: 784x1736/320 (id=42)\\r\\n'
        printf 'INFO: Texture: 784x1736\\r\\n'
        exec /bin/sleep 30
        """.write(to: bundledScrcpy, atomically: true, encoding: .utf8)
        try! files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: bundledScrcpy.path)
        try! "fake-server".write(to: bundledServer, atomically: true, encoding: .utf8)

        #if arch(arm64)
        let hostArch = "arm64"
        let wrongArch = "x86_64"
        #else
        let hostArch = "x86_64"
        let wrongArch = "arm64"
        #endif

        // Wrong architecture bundled binary must not be selected and must not fall back to external system scrcpy.
        try! "{\"hiDPIFlex\": true, \"arch\": \"\(wrongArch)\"}".write(to: metaFile, atomically: true, encoding: .utf8)
        precondition(ScreenMirror.findScrcpy(env: [:], bundleURL: bundle) == nil,
                     "Bundled scrcpy with mismatched architecture must return nil instead of falling back to system scrcpy")

        // Matching architecture bundled binary must be preferred over system scrcpy unless SCRCPY overrides it.
        try! "{\"hiDPIFlex\": true, \"arch\": \"\(hostArch)\"}".write(to: metaFile, atomically: true, encoding: .utf8)
        precondition(ScreenMirror.findScrcpy(env: [:], bundleURL: bundle) == bundledScrcpy.path,
                     "Matching bundled scrcpy must be preferred")
        precondition(ScreenMirror.findScrcpy(env: ["SCRCPY": fakeAdb.path], bundleURL: bundle) == fakeAdb.path,
                     "Explicit SCRCPY override must take precedence")

        let env = ScreenMirror.scrcpyEnvironment(for: bundledScrcpy.path, adb: fakeAdb.path, base: [:])
        precondition(env["SCRCPY_SERVER_PATH"] == bundledServer.path)
        precondition(ScreenMirror.scrcpyEnvironment(for: fakeAdb.path, adb: fakeAdb.path, base: [:])["SCRCPY_SERVER_PATH"] == nil)

        let support = ScreenMirror.appLaunchSupport(bundledScrcpy.path)
        precondition(support.supportsFlexDisplay && support.supportsHiDPIFlex,
                     "Bundled metadata must enable native HiDPI --flex-display")

        let metrics = PhoneDisplayMetrics(size: AppResolution(width: 1260, height: 2800)!, dpi: 560)
        precondition(metrics.hiDPIFlexDisplay(forWindow: AppResolution(width: 390, height: 868)!, backingScale: 2)
                     == VirtualDisplaySpec(size: AppResolution(width: 784, height: 1736)!, dpi: 320))
        precondition(metrics.hiDPIFlexDisplay(forWindow: AppResolution(width: 960, height: 600)!, backingScale: 1)
                     == VirtualDisplaySpec(size: AppResolution(width: 960, height: 600)!, dpi: 160))

        func entries() -> [(pid: pid_t, server: String, args: String)] {
            let text = (try? String(contentsOf: logFile, encoding: .utf8)) ?? ""
            return text.split(separator: "\n").compactMap { line in
                let parts = line.split(separator: "\t", maxSplits: 2)
                guard parts.count == 3, let pid = pid_t(parts[0]) else { return nil }
                return (pid, String(parts[1]), String(parts[2]))
            }
        }

        let profileID = UUID()
        let package = "com.tencent.qqmusicpad"
        let target = ScreenMirror.Target.app(package)
        var exits = 0
        var savedSizes: [AppResolution?] = []
        mirror.onExit = { _, _, _ in exits += 1 }
        mirror.onAppResolutionChange = { _, _, size in savedSizes.append(size) }

        var started = false
        let launch = mirror.start(target, scrcpy: bundledScrcpy.path, adb: fakeAdb.path, serial: "phone",
                                  title: "QQ Music HD", preferences: MirrorPreferences(audio: true),
                                  profileID: profileID, appLaunchSupport: support, appResolution: nil,
                                  appDisplayMode: .flexible, phoneMetrics: metrics,
                                  defaultFlexWindow: AppResolution(width: 390, height: 868)!,
                                  backingScale: 2) { started = true }
        precondition(launch.ok, launch.message)
        wait("Timed out waiting for bundled HiDPI flex launch") { started && entries().count == 1 }
        let first = entries()[0]
        precondition(first.server == bundledServer.path, "Bundled launch must pass SCRCPY_SERVER_PATH")
        precondition(first.args.contains("--flex-display") && first.args.contains("--new-display=784x1736/320") &&
                     !first.args.contains("--window-width=") && !first.args.contains("--window-height="),
                     "Native HiDPI flex must use --flex-display with Retina physical pixels: \(first.args)")

        // Resizing to landscape must NOT restart scrcpy; it remembers the size and updates display orientation live.
        mirror.handleFlexWindowResize(target, size: AppResolution(width: 960, height: 600)!)
        wait("Timed out waiting for live landscape lock") {
            let log = (try? String(contentsOf: adbLog, encoding: .utf8)) ?? ""
            return log.contains("wm set-ignore-orientation-request -d 42 true; wm user-rotation -d 42 lock 0")
        }
        precondition(entries().count == 1 && kill(first.pid, 0) == 0 && exits == 0 &&
                     savedSizes.last == AppResolution(width: 960, height: 600)!,
                     "Native HiDPI --flex-display must resize in-place without restarting scrcpy")

        // Resizing back to portrait unlocks landscape orientation live without restarting scrcpy.
        mirror.handleFlexWindowResize(target, size: AppResolution(width: 400, height: 840)!)
        wait("Timed out waiting for live portrait unlock") {
            let log = (try? String(contentsOf: adbLog, encoding: .utf8)) ?? ""
            return log.contains("wm set-ignore-orientation-request -d 42 false; wm user-rotation -d 42 free")
        }
        precondition(entries().count == 1 && kill(first.pid, 0) == 0 && exits == 0)

        // Tablet and screen mirroring must scale logical Mac window dimensions to physical pixels for HiDPI scrcpy.
        var tabletStarted = false
        _ = mirror.start(.app("tv.danmaku.bili"), scrcpy: bundledScrcpy.path, adb: fakeAdb.path, serial: "phone",
                         title: "Bilibili", preferences: MirrorPreferences(audio: false), profileID: profileID,
                         appLaunchSupport: support, appDisplayMode: .tablet, phoneMetrics: metrics,
                         backingScale: 2) { tabletStarted = true }
        wait("Timed out waiting for HiDPI tablet launch") { tabletStarted && entries().count == 2 }
        precondition(entries()[1].args.contains("--window-width=1920") && entries()[1].args.contains("--window-height=1200"),
                     "HiDPI tablet mode must pass physical pixel window dimensions: \(entries()[1].args)")
        let hiDPITabletReset = mirror.appDisplayResets(for: profileID).first { $0.package == "tv.danmaku.bili" }
        precondition(hiDPITabletReset != nil && hiDPITabletReset?.resetsAspectRatio == false)
        var hiDPITabletResetDone = false
        precondition(mirror.resetAppDisplay(hiDPITabletReset!, onStartupFinished: { hiDPITabletResetDone = true }))
        wait("Timed out waiting for HiDPI tablet reset") { hiDPITabletResetDone && entries().count == 3 }
        precondition(entries()[2].args.contains("--new-display=2560x1600/420") &&
                     entries()[2].args.contains("--window-width=1920") && entries()[2].args.contains("--window-height=1200") &&
                     !entries()[2].args.contains("--flex-display"),
                     "HiDPI tablet reset must preserve physical pixel tablet window dimensions: \(entries()[2].args)")

        var screenStarted = false
        _ = mirror.start(.screen, scrcpy: bundledScrcpy.path, adb: fakeAdb.path, serial: "phone",
                         title: "Phone", preferences: MirrorPreferences(audio: false),
                         appLaunchSupport: support, backingScale: 2,
                         screenWindowSize: ScreenWindowSize(width: 393, height: 824)!) { screenStarted = true }
        wait("Timed out waiting for HiDPI screen launch") { screenStarted && entries().count == 4 }
        precondition(entries()[3].args.contains("--window-width=786") && entries()[3].args.contains("--window-height=1648"),
                     "HiDPI screen mode must pass physical pixel window dimensions: \(entries()[3].args)")
    }

    private static func testProjectionStartupTimeout() {
        let mirror = ScreenMirror(appStartupTimeout: 0.6)
        let profile = UUID()
        let package = "com.example.startup"
        let target = ScreenMirror.Target.app(package)
        var events: [String] = []
        mirror.onExit = { ended, _, stopped in
            precondition(ended == target && stopped)
            events.append("exit")
        }
        mirror.onAppStartupTimeout = { id, app in
            precondition(id == profile && app == package && !mirror.hasActiveSessions && !mirror.focus(target))
            events.append("timeout")
        }
        let files = FileManager.default
        let fake = files.temporaryDirectory.appendingPathComponent("paneo-startup-test-\(UUID())")
        defer { mirror.stopAll(); try? files.removeItem(at: fake) }
        try! """
        #!/bin/sh
        # A real scrcpy process emits a timely texture line only on a terminal.
        case "$*" in *--window-title=ready*) [ -t 1 ] || exit 2; printf 'INFO: Texture (VideoToolbox): 400x840\\n' ;; esac
        exec /bin/sleep 30
        """.write(to: fake, atomically: true, encoding: .utf8)
        try! files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fake.path)

        func launch(_ title: String) {
            let result = mirror.start(target, scrcpy: fake.path, adb: "/usr/bin/false", serial: "test",
                                      title: title, preferences: MirrorPreferences(), profileID: profile) {
                events.append("finished")
            }
            precondition(result.ok, result.message)
        }
        launch("waiting")
        wait("The app must time out if no video texture arrives") { events.count >= 3 }
        precondition(events == ["exit", "timeout", "finished"], "Retry must be offered only after cleanup")

        events.removeAll()
        launch("ready")
        wait("A video texture must complete app startup") { !events.isEmpty }
        RunLoop.main.run(until: Date().addingTimeInterval(0.7))
        precondition(events == ["finished"] && mirror.isRunning(target), "A ready app must not time out")
        mirror.stop(target)
        wait("Timed out waiting for normal projection stop") { events.count >= 2 }
        precondition(events == ["finished", "exit"])
    }

    private static func testSharedWindowSampling() {
        let started = DispatchSemaphore(value: 0)
        let resume = DispatchSemaphore(value: 0)
        var sequence: CGWindowID = 0 // only accessed by the serial reader
        let monitor = ProjectionWindowMonitor { windowID in
            precondition(!Thread.isMainThread)
            sequence += 1
            if sequence == 1 {
                precondition(windowID == 17, "A lone size tracker should query its known window")
                started.signal()
                precondition(resume.wait(timeout: .now() + 3) == .success)
            } else {
                precondition(windowID == nil)
            }
            return [ProjectionWindow(id: sequence, pid: 1, layer: 0, bounds: .zero, isVisible: true, isOnscreen: true)]
        }
        let old = monitor.observe(interval: 0.02, windowID: { 17 }) { _ in
            preconditionFailure("Detached observer received an outstanding sample")
        }
        precondition(started.wait(timeout: .now() + 3) == .success)
        monitor.remove(old)
        var left: [CGWindowID] = [], right: [CGWindowID] = []
        let a = monitor.observe(interval: 0.02) { snapshot in
            precondition(Thread.isMainThread)
            left.append(snapshot.windows[0].id!)
        }
        let b = monitor.observe(interval: 0.02) { right.append($0.windows[0].id!) }
        // Let several ticks pass with the original read blocked, then allow delivery.
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        resume.signal()
        wait("Missing shared window updates") { left.count >= 3 && right.count >= 3 }
        monitor.remove(a)
        monitor.remove(b)
        precondition(left == right && left.prefix(3) == [2, 3, 4], "Each tick must deliver the same fresh sample")
        let delivered = left.count
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))
        precondition(left.count == delivered && right.count == delivered)
    }

    private static func testScreenWindowObservation() {
        let frame = CGRect(x: -250, y: 110, width: 393, height: 852)
        let initial = ScreenWindowSize(windowFrame: frame, titleBarHeight: 28)
        precondition(initial == ScreenWindowSize(width: 393, height: 824),
                     "Use SDL content size in logical points, excluding the title bar")
        let placement = ScreenWindowPlacement(windowFrame: frame, titleBarHeight: 28)
        precondition(placement?.x == -250 && placement?.y == 138 &&
                     placement?.scrcpyArguments == ["--window-x=-250", "--window-y=138"],
                     "Negative multi-monitor coordinates must be preserved for window placement")
        precondition(ScreenWindowSize(windowFrame: frame, titleBarHeight: frame.height) == nil)
        precondition(ScreenWindowSize(width: 1, height: 2) == nil && ScreenWindowSize(width: 23, height: 33) == nil &&
                     ScreenWindowSize(width: ScreenWindowSize.minimumDimension - 1, height: 400) == nil,
                     "ScreenWindowSize must reject collapsed/unusable dimensions")
        precondition(ScreenWindowSize(width: ScreenWindowSize.minimumDimension, height: ScreenWindowSize.minimumDimension) != nil,
                     "ScreenWindowSize must accept minimumDimension")
        precondition(ScreenWindowSize(windowFrame: CGRect(x: 959, y: 479, width: 1, height: 34), titleBarHeight: 32) == nil,
                     "Collapsed WindowServer frames must be rejected")
        let resized = ScreenWindowSize(width: 440, height: 900)!
        let final = ScreenWindowSize(width: 430, height: 875)!
        var observation = ScreenWindowSizeObservation(settleDelay: 0.25)
        precondition(observation.observe(nil, at: 0) == nil)
        precondition(observation.observe(initial, at: 1) == nil && observation.observe(initial, at: 2) == nil,
                     "Never persist the auto-sized baseline")
        precondition(observation.observe(resized, at: 3, isInteracting: true) == nil)
        precondition(observation.observe(resized, at: 3.50, isInteracting: true) == nil,
                     "Never settle while the user is still holding the mouse button")
        precondition(observation.observe(resized, at: 3.60, isInteracting: false) == nil,
                     "Wait for the full settle delay after mouse release")
        precondition(observation.observe(resized, at: 3.80, isInteracting: false) == resized)
        precondition(observation.observe(resized, at: 4) == nil, "Report a settled size only once")
        precondition(observation.observe(final, at: 5) == nil && observation.observe(nil, at: 5.1) == nil)
        precondition(observation.finish() == final && observation.finish() == nil,
                     "Closing during a resize must save the last observed content size once")
        var midDrag = ScreenWindowSizeObservation(settleDelay: 0.25)
        precondition(midDrag.observe(initial, at: 1) == nil)
        precondition(midDrag.observe(resized, at: 2, isInteracting: true) == nil)
        precondition(midDrag.finish() == nil, "Must not persist an unsettled mid-drag size on exit")
    }

    private static func testCastAvailability() {
        let model = PanelModel(mirror: ScreenMirror())
        precondition(!model.canCast, "Connecting must not allow casting")
        model.activeID = UUID() // A saved phone does not imply a live connection.
        model.link = .disconnected
        precondition(!model.canCast, "Disconnected must not allow casting")
        model.link = .connected
        precondition(model.canCast)
        model.busy = true
        precondition(!model.canCast)
        model.busy = false
        model.paused = true
        precondition(!model.canCast)
        model.link = .disconnected
        model.mirroring = true
        precondition(model.canCast, "Stop casting should remain available for a running session")
    }

    private static func testLatencyProbe() {
        precondition(MenuLatencyProbe.endpoint("192.0.2.1:10000")?.host == "192.0.2.1")
        precondition(MenuLatencyProbe.endpoint("[fe80::1%en0]:10000")?.host == "fe80::1%en0")
        precondition(MenuLatencyProbe.endpoint("example.com:443") == nil)
        precondition(MenuLatencyProbe.endpoint("127.0.0.1:0") == nil)
        precondition(MenuLatencyProbe.endpoint("127.0.0.1:65536") == nil)

        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try! NWListener(using: params)
        let queue = DispatchQueue(label: "menu-latency.test")
        listener.newConnectionHandler = { connection in
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + 0.5) { connection.cancel() }
        }
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { state in
            if case .ready = state { ready.signal() }
        }
        listener.start(queue: queue)
        defer { listener.cancel() }
        precondition(ready.wait(timeout: .now() + 3) == .success)
        let address = "127.0.0.1:\(listener.port!.rawValue)"
        let probe = MenuLatencyProbe()
        var samples: [Int?] = []
        probe.start(address: address) { samples.append($0) }
        wait { !samples.isEmpty }
        precondition(samples.count == 1 && (samples[0] ?? 0) > 0)
        probe.start(address: address) { _ in preconditionFailure("Closed menu received a latency result") }
        probe.cancel()
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
    }

    private static func testPhoneNotifications() {
        // Legacy profile JSON without `notifications` field must decode with defaults.
        let legacyJSON = """
        {
          "id": "11111111-2222-3333-4444-555555555555",
          "name": "Pixel",
          "model": "Pixel 8",
          "mirror": {
            "audio": true,
            "alwaysOnTop": false,
            "turnScreenOff": false,
            "record": false
          },
          "apps": []
        }
        """
        let decoded = try! JSONDecoder().decode(PhoneProfile.self, from: Data(legacyJSON.utf8))
        precondition(!decoded.notifications.enabled && decoded.notifications.muteWhileMirroring)

        let suite = "PaneoNotifTests.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = PhoneStore(defaults: defaults)
        let phone = PhoneProfile(name: "TestPhone", model: "Model")
        store.add(phone)
        store.update(phone.id) {
            $0.notifications.enabled = true
            $0.notifications.muteWhileMirroring = false
        }
        let reloaded = PhoneStore(defaults: defaults).phone(phone.id)!
        precondition(reloaded.notifications == PhoneNotificationPreferences(enabled: true, muteWhileMirroring: false))

        // Verify streaming dumpsys stops right after `Notification List:` before large archive/channel data.
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("paneo-notif-adb-\(UUID().uuidString)")
        try! files.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        let fakeADB = root.appendingPathComponent("adb")
        let script = """
        #!/bin/bash
        cat <<'EOF'
        Current Notification Manager state:
          Notification List:
            NotificationRecord(0x1: pkg=com.tencent.mm user=UserHandle{0} id=1 tag=null importance=4 key=0|com.tencent.mm|1|null|1000: Notification(flags=0x10))
              postTime=1700000100000
              extras={
                android.title=String (Alice)
                android.text=String (Ping)
              }
          mArchive:
            NotificationRecord(0x2: pkg=com.example.old user=UserHandle{0} id=2 tag=null importance=4 key=0|com.example.old|2|null|1000: Notification(flags=0x10))
              extras={
                android.title=String (Old)
                android.text=String (ShouldStopBeforeHere)
              }
        EOF
        """
        try! script.write(to: fakeADB, atomically: true, encoding: .utf8)
        try! files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeADB.path)

        let target = PhoneNotificationMonitor.Target(
            profileID: phone.id,
            serial: "TEST123",
            adbPath: fakeADB.path,
            socket: "tcp:5038",
            environment: [:]
        )
        let snippet = PhoneNotificationMonitor.fetchNotificationList(target: target, timeout: 5)
        precondition(snippet != nil)
        precondition(!(snippet?.contains("ShouldStopBeforeHere") ?? true))
        let records = AndroidNotificationDumpParser.parse(snippet!)
        precondition(records.count == 1 && records[0].package == "com.tencent.mm" && records[0].displayBody == "Ping")
    }

    private static func testPhoneSms() {
        // Legacy profile JSON without `sms` field must decode with defaults (enabled + autoCopy).
        let legacyJSON = """
        {
          "id": "11111111-2222-3333-4444-555555555555",
          "name": "Pixel",
          "model": "Pixel 8",
          "mirror": {
            "audio": true,
            "alwaysOnTop": false,
            "turnScreenOff": false,
            "record": false
          },
          "apps": []
        }
        """
        let decoded = try! JSONDecoder().decode(PhoneProfile.self, from: Data(legacyJSON.utf8))
        precondition(decoded.sms.enabled && decoded.sms.autoCopy)

        let suite = "PaneoSmsTests.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = PhoneStore(defaults: defaults)
        let phone = PhoneProfile(name: "SmsPhone", model: "Model")
        store.add(phone)
        store.update(phone.id) {
            $0.sms.enabled = false
            $0.sms.autoCopy = false
        }
        let reloaded = PhoneStore(defaults: defaults).phone(phone.id)!
        precondition(reloaded.sms == PhoneSmsPreferences(enabled: false, autoCopy: false))

        // Verify PhoneSmsMonitor query helpers with a fake adb script (both inbox and READ_SMS denial).
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("paneo-sms-adb-\(UUID().uuidString)")
        try! files.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }

        let inboxADB = root.appendingPathComponent("adb-inbox")
        let inboxScript = """
        #!/bin/bash
        cat <<'EOF'
        PANEO_NOW=1700000500000
        Row: 0 _id=77, address=10690000, date=1700000499000, body=【阿里云】您的验证码为：246810，5分钟内有效。
        EOF
        """
        try! inboxScript.write(to: inboxADB, atomically: true, encoding: .utf8)
        try! files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: inboxADB.path)

        let inboxTarget = PhoneSmsMonitor.Target(
            profileID: phone.id,
            serial: "SMS123",
            adbPath: inboxADB.path,
            socket: "tcp:5038",
            environment: [:],
            helperURL: nil
        )
        let queryResult = PhoneSmsMonitor.queryInbox(target: inboxTarget, sinceMs: 1700000490000, timeout: 5)
        guard case .messages(let nowMs, let msgs) = queryResult else {
            preconditionFailure("Expected inbox SMS messages, got \(queryResult)")
        }
        precondition(nowMs == 1700000500000 && msgs.count == 1)
        let capture = AndroidSmsCodeExtractor.extract(from: msgs[0])
        precondition(capture.code == "246810" && capture.copiedText == "246810")

        let deniedADB = root.appendingPathComponent("adb-denied")
        let deniedScript = """
        #!/bin/bash
        echo "PANEO_NOW=1700000500000"
        echo "Error while accessing provider:sms" >&2
        echo "java.lang.SecurityException: Permission Denial: reading SmsProvider requires android.permission.READ_SMS" >&2
        exit 1
        """
        try! deniedScript.write(to: deniedADB, atomically: true, encoding: .utf8)
        try! files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: deniedADB.path)

        let deniedTarget = PhoneSmsMonitor.Target(
            profileID: phone.id,
            serial: "SMSOLD",
            adbPath: deniedADB.path,
            socket: "tcp:5038",
            environment: [:],
            helperURL: nil
        )
        let deniedResult = PhoneSmsMonitor.queryInboxBaseline(target: deniedTarget, timeout: 5)
        guard case .permissionDenied = deniedResult else {
            preconditionFailure("Expected permissionDenied on Android <= 9 mock, got \(deniedResult)")
        }
    }

    private static func testMenuBarBattery() {
        let suite = "PaneoMenuBarBatteryTests.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        precondition(!MenuBarPreferences.showBattery(defaults), "Menu bar battery should default to off")
        defaults.set(true, forKey: MenuBarPreferences.showBatteryKey)
        precondition(MenuBarPreferences.showBattery(defaults))

        let plain = statusImage(.connected)
        precondition(plain.size == NSSize(width: 14, height: 18))

        let discharging = AndroidBattery(level: 85, state: .discharging, isPlugged: false)
        let withBattery = statusImage(.connected, battery: discharging)
        precondition(withBattery.size.height == 18 && withBattery.size.width > plain.size.width)
        precondition(withBattery.accessibilityDescription?.contains("85%") == true)

        let charging = AndroidBattery(level: 60, state: .charging, isPlugged: true)
        let withCharging = statusImage(.connected, battery: charging)
        precondition(withCharging.size.height == 18 && withCharging.size.width > withBattery.size.width)
    }

    private static func testGlobalSettingsAndMigration() {
        let suite = "PaneoGlobalMigrationTests.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let initialAlerts = AlertSettings.load(defaults)
        precondition(!initialAlerts.notificationsEnabled)
        precondition(initialAlerts.muteNotificationsWhileMirroring)
        precondition(initialAlerts.callsEnabled && initialAlerts.showActiveCallBar)
        precondition(initialAlerts.smsEnabled && initialAlerts.smsAutoCopy)
        precondition(initialAlerts.lowBatteryEnabled && initialAlerts.lowBatteryThreshold == 20)
        precondition(AlertSettings.clampedThreshold(0) == 5)
        precondition(AlertSettings.clampedThreshold(23) == 25)
        precondition(AlertSettings.clampedThreshold(88) == 50)

        let initialMirror = MirrorPreferences.loadGlobal(defaults)
        precondition(initialMirror.audio && !initialMirror.alwaysOnTop && !initialMirror.turnScreenOff && !initialMirror.preventAutoLock && !initialMirror.record)

        let store = PhoneStore(defaults: defaults)
        var legacy = PhoneProfile(name: "Main", model: "Pixel")
        legacy.mirror = MirrorPreferences(
            quality: .high, audio: false, alwaysOnTop: true, turnScreenOff: true,
            record: true, preventAutoLock: true, frameRate: .fps60, resolution: .fullHD
        )
        legacy.notifications = PhoneNotificationPreferences(enabled: true, muteWhileMirroring: false)
        legacy.calls = PhoneCallPreferences(enabled: false, showActiveCallBar: false)
        legacy.sms = PhoneSmsPreferences(enabled: false, autoCopy: false)
        store.add(legacy)
        store.select(legacy.id)

        GlobalSettingsMigration.migrateIfNeeded(store: store, defaults: defaults)
        let migratedMirror = MirrorPreferences.loadGlobal(defaults)
        precondition(!migratedMirror.audio && migratedMirror.alwaysOnTop && migratedMirror.turnScreenOff && migratedMirror.preventAutoLock)
        precondition(!migratedMirror.record, "Deprecated auto-record must never be migrated to active global mirroring")
        let migratedVideo = VideoSettings.load(defaults)
        precondition(migratedVideo.quality == .high && migratedVideo.frameRate == .fps60 && migratedVideo.resolution == .fullHD)
        let migratedAlerts = AlertSettings.load(defaults)
        precondition(migratedAlerts.notificationsEnabled && !migratedAlerts.muteNotificationsWhileMirroring)
        precondition(!migratedAlerts.callsEnabled && !migratedAlerts.showActiveCallBar)
        precondition(!migratedAlerts.smsEnabled && !migratedAlerts.smsAutoCopy)
        precondition(migratedAlerts.lowBatteryEnabled && migratedAlerts.lowBatteryThreshold == 20)

        // Ensure migration runs only once and does not clobber subsequent global edits.
        defaults.set(true, forKey: MirrorPreferences.audioKey)
        GlobalSettingsMigration.migrateIfNeeded(store: store, defaults: defaults)
        precondition(MirrorPreferences.loadGlobal(defaults).audio)
    }

    private static func testNotificationAppManagement() {
        let suite = "PaneoNotifAppsTests.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = PhoneStore(defaults: defaults)
        let phone = PhoneProfile(name: "V2339A", model: "V2339A")
        store.add(phone)

        let t1 = Date(timeIntervalSince1970: 1_700_000_000)
        let t2 = Date(timeIntervalSince1970: 1_700_000_100)
        let t3 = Date(timeIntervalSince1970: 1_700_000_200)
        store.recordNotificationApp(profileID: phone.id, package: "com.taobao.taobao", name: "淘宝", at: t1)
        store.recordNotificationApp(profileID: phone.id, package: "com.tencent.mm", name: "微信", at: t2)
        store.recordNotificationApp(profileID: phone.id, package: "com.ss.android.lark", name: "飞书", at: t3)
        store.recordNotificationApp(profileID: phone.id, package: "invalid;pkg", name: "Bad", at: t3)

        precondition(store.phone(phone.id)?.notificationApps.count == 3)
        precondition(store.isNotificationAppEnabled(profileID: phone.id, package: "com.tencent.mm"))
        precondition(store.isNotificationAppEnabled(profileID: phone.id, package: "com.unseen.app"))

        // Mute the most recent app (飞书) and verify muted apps always sort below enabled apps.
        store.setNotificationAppEnabled(false, profileID: phone.id, package: "com.ss.android.lark")
        precondition(!store.isNotificationAppEnabled(profileID: phone.id, package: "com.ss.android.lark"))

        // Receiving another notification from a muted app updates timestamp without re-enabling it.
        let t4 = Date(timeIntervalSince1970: 1_700_000_500)
        store.recordNotificationApp(profileID: phone.id, package: "com.ss.android.lark", name: "飞书", at: t4)
        precondition(!store.isNotificationAppEnabled(profileID: phone.id, package: "com.ss.android.lark"))

        let sorted = NotificationAppRecord.sortedForDisplay(store.phone(phone.id)!.notificationApps)
        precondition(sorted.map(\.package) == ["com.tencent.mm", "com.taobao.taobao", "com.ss.android.lark"])
        precondition(sorted.last?.lastNotifiedAt == t4)

        // Verify persistence across reload.
        let reopened = PhoneStore(defaults: defaults)
        let reloaded = NotificationAppRecord.sortedForDisplay(reopened.phone(phone.id)!.notificationApps)
        precondition(reloaded.map(\.package) == ["com.tencent.mm", "com.taobao.taobao", "com.ss.android.lark"])
        precondition(!reopened.isNotificationAppEnabled(profileID: phone.id, package: "com.ss.android.lark"))
    }

    private static func testLowBatteryReminder() {
        var tracker = LowBatteryAlertTracker()
        let phoneA = UUID()
        let phoneB = UUID()

        // Above threshold -> no alert.
        let healthy = AndroidBattery(level: 35, state: .discharging, isPlugged: false)
        precondition(tracker.evaluate(profileID: phoneA, battery: healthy, enabled: true, threshold: 20) == .none)

        // Drops to threshold while unplugged -> triggers once.
        let low20 = AndroidBattery(level: 20, state: .discharging, isPlugged: false)
        precondition(tracker.evaluate(profileID: phoneA, battery: low20, enabled: true, threshold: 20) == .show(level: 20))

        // Repeated poll at same/lower level in same discharge cycle -> suppressed.
        let low18 = AndroidBattery(level: 18, state: .discharging, isPlugged: false)
        precondition(tracker.evaluate(profileID: phoneA, battery: low18, enabled: true, threshold: 20) == .none)

        // Plugged in -> dismisses active alert and resets latch.
        let charging18 = AndroidBattery(level: 18, state: .charging, isPlugged: true)
        precondition(tracker.evaluate(profileID: phoneA, battery: charging18, enabled: true, threshold: 20) == .dismiss)
        precondition(tracker.evaluate(profileID: phoneA, battery: charging18, enabled: true, threshold: 20) == .none)

        // Unplugged again while still <= threshold -> triggers on new discharge cycle.
        precondition(tracker.evaluate(profileID: phoneA, battery: low18, enabled: true, threshold: 20) == .show(level: 18))

        // Disabled -> dismisses and does not trigger.
        precondition(tracker.evaluate(profileID: phoneA, battery: low18, enabled: false, threshold: 20) == .dismiss)
        precondition(tracker.evaluate(profileID: phoneA, battery: low18, enabled: false, threshold: 20) == .none)

        // Custom higher threshold triggers at 30%.
        let level30 = AndroidBattery(level: 30, state: .discharging, isPlugged: false)
        precondition(tracker.evaluate(profileID: phoneA, battery: level30, enabled: true, threshold: 30) == .show(level: 30))

        // Switching to another phone resets cycle state.
        precondition(tracker.evaluate(profileID: phoneB, battery: low20, enabled: true, threshold: 20) == .show(level: 20))
    }

    private static func testBridgeDisconnectNoSigpipe() {
        // Without SIGPIPE ignored in this test binary, writing to a broken bridge stdin pipe
        // when ADB disconnects would kill the process with signal 13.
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("paneo-bridge-disconnect-\(UUID().uuidString)")
        try! files.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }

        let helperJar = root.appendingPathComponent("fake-helper.jar")
        try! Data("jar".utf8).write(to: helperJar)
        let callGate = root.appendingPathComponent("call.hold")
        let smsGate = root.appendingPathComponent("sms.hold")
        try! Data().write(to: callGate)
        try! Data().write(to: smsGate)

        let fakeADB = root.appendingPathComponent("adb")
        let script = """
        #!/bin/bash
        args="$*"
        if [[ "$args" == *"push "* ]] || [[ "$args" == *"chmod "* ]] || [[ "$args" == *"rm -f "* ]]; then
            exit 0
        fi
        if [[ "$args" == *"com.lichen.paneo.CallBridge"* ]]; then
            printf 'READY\tpush\n'
            while [[ -f "\(callGate.path)" ]]; do sleep 0.02; done
            exit 1
        fi
        if [[ "$args" == *"com.lichen.paneo.SmsBridge"* ]]; then
            printf 'READY\tpush\n'
            while [[ -f "\(smsGate.path)" ]]; do sleep 0.02; done
            exit 1
        fi
        if [[ "$args" == *"content query"* ]]; then
            echo "PANEO_NOW=1700000500000"
            exit 0
        fi
        exit 0
        """
        try! script.write(to: fakeADB, atomically: true, encoding: .utf8)
        try! files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeADB.path)

        let profileID = UUID()

        // 1. PhoneCallMonitor: CallBridge becomes ready, then abruptly exits as on ADB disconnect.
        let callMonitor = PhoneCallMonitor()
        var callStatus: PhoneCallMonitorStatus = .off
        callMonitor.onStatusChange = { callStatus = $0 }
        callMonitor.start(PhoneCallMonitor.Target(
            profileID: profileID,
            serial: "DISCONNECT1",
            adbPath: fakeADB.path,
            socket: "tcp:5038",
            environment: [:],
            helperURL: helperJar
        ))
        wait("CallBridge should reach listening state") { callStatus == .listening }
        try? files.removeItem(at: callGate)
        // Give terminationHandler + handleBridgeExitLocked time to run terminateBridgeLocked().
        RunLoop.main.run(until: Date().addingTimeInterval(0.35))
        callMonitor.stop()
        wait("Call monitor should stop cleanly after bridge disconnect") { callStatus == .off }

        // 2. PhoneSmsMonitor: SmsBridge becomes ready, then abruptly exits as on ADB disconnect.
        let smsMonitor = PhoneSmsMonitor()
        var smsStatus: PhoneSmsMonitorStatus = .off
        smsMonitor.onStatusChange = { smsStatus = $0 }
        smsMonitor.start(PhoneSmsMonitor.Target(
            profileID: profileID,
            serial: "DISCONNECT2",
            adbPath: fakeADB.path,
            socket: "tcp:5038",
            environment: [:],
            helperURL: helperJar
        ))
        wait("SmsBridge should reach listening state") { smsStatus == .listening }
        try? files.removeItem(at: smsGate)
        RunLoop.main.run(until: Date().addingTimeInterval(0.35))
        smsMonitor.stop()
        wait("SMS monitor should stop cleanly after bridge disconnect") { smsStatus == .off }
    }

    private static func wait(_ message: String = "Timed out waiting for loopback latency test", _ condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(3)
        while !condition() && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        precondition(condition(), message)
    }
}
