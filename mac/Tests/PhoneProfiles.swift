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
        let launch = "paneo://launch?package=com.example.app"
        precondition(AndroidAppLaunch.parse(URL(string: launch)!) == .init(package: app.package, profileID: nil))
        let profileField = "&profile=" + backup.id.uuidString.lowercased()
        let bound = launch + profileField
        precondition(AndroidAppLaunch.parse(URL(string: bound)!) == .init(package: app.package, profileID: backup.id))
        let oldLaunch = "phoneplus://launch?package=com.example.app"
        for invalid in [launch + "&extra=1", launch + "&profile=no", bound + "&extra=1", bound + "#foo",
                        bound + "&profile=" + primary.id.uuidString, oldLaunch, oldLaunch + profileField,
                        "other://launch?package=com.example.app"] {
            precondition(AndroidAppLaunch.parse(URL(string: invalid)!) == nil, invalid)
        }
        testUSBTransport()
        testSetupRoutes()
        testAndroidAppIcons()
        testMirrorAudio()
        testProjectionLaunchSizes()
        testScreenWindowObservation()
        testCastAvailability()
        testLatencyProbe()
        print("Phone profiles, projection sizing and reset, migration, USB, wizard, catalog, routing, icons, and menu tests passed")
    }

    private static func testSavedTransport() {
        let suite = "PaneoTests.USB.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let legacy = PhoneProfile(name: "Wireless phone", model: "Pixel", hardwareSerial: "H123", address: "192.0.2.2:35845")
        let encoded = try! JSONEncoder().encode(legacy)
        var oldProfile = (try! JSONSerialization.jsonObject(with: encoded)) as! [String: Any]
        oldProfile.removeValue(forKey: "transport")
        defaults.set(try! JSONSerialization.data(withJSONObject: ["activeID": legacy.id.uuidString, "paused": false, "phones": [oldProfile]]), forKey: "phoneProfiles.v1")
        let store = PhoneStore(defaults: defaults)
        precondition(store.phone(legacy.id)?.transport == .wireless && store.phone(legacy.id)?.address == legacy.address)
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
        let flex = metrics.flexibleDefaults(available: CGSize(width: 1600, height: 1000), backingScale: 2)!
        precondition(metrics.size == AppResolution(width: 1080, height: 2400) && metrics.dpi == 480)
        precondition(flex.size == AppResolution(width: 404, height: 900) && flex.dpi == 180)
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
            */modern-*|*/legacy|*/screen)
                contents=${0%/MacOS/scrcpy}
                /usr/bin/plutil -lint "$contents/Info.plist" > /dev/null || exit 1
                [ -f "$contents/../$(printf 'Icon\r')" ] || exit 1 ;;
        esac
        case "$receipt" in
            */screen)
                id=$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$contents/Info.plist")
                [ "$id" = io.github.0xlic.phone-plus.projection.screen ] || exit 1 ;;
        esac
        case "$receipt" in
            */modern-*|*/screen)
                [ -z "$SCRCPY_ICON_PATH" ] || exit 1
                /bin/cp "$SCRCPY_ICON_DIR/scrcpy.png" "$receipt.png" &&
                /usr/bin/cmp -s "$SCRCPY_ICON_DIR/scrcpy.png" "$SCRCPY_ICON_DIR/disconnected.png" ;;
            */legacy)
                /bin/cp "$SCRCPY_ICON_PATH" "$receipt.png" ;;
        esac
        """#.write(to: fake, atomically: true, encoding: .utf8)
        try! files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fake.path)

        let mirror = ScreenMirror()
        var exits: [ScreenMirror.Target: Int32] = [:]
        mirror.onExit = { target, code, _ in exits[target] = code }
        let cases: [(ScreenMirror.Target, String, URL, ScreenMirror.IconOption)] = [
            (.app("com.example.first"), "modern-first", icns, .directory),
            (.app("com.example.second"), "modern-second", icns, .directory),
            (.app(paddedPackage), "modern-padded", paddedICNS, .directory),
            (.app("com.example.legacy"), "legacy", icns, .file),
            (.app("com.example.missing"), "missing", root.appendingPathComponent("missing.icns"), .directory),
            (.screen, "screen", paneoIcon, .directory),
        ]
        for (target, receipt, url, option) in cases {
            let result = mirror.start(target, scrcpy: fake.path, adb: "/usr/bin/false", serial: "test",
                                      title: root.appendingPathComponent(receipt).path, preferences: MirrorPreferences(),
                                      appIcon: (url, option)) {}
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
            if name == "missing" {
                precondition(receipt[0] == (env["SCRCPY_ICON_DIR"] ?? "") && receipt[1] == (env["SCRCPY_ICON_PATH"] ?? ""))
                precondition(receipt[2] == fake.path, "\(name): launch scrcpy directly when there is no app icon")
                continue
            }
            let path = option == .directory ? receipt[0] : receipt[1]
            precondition(!path.isEmpty)
            let directory = option == .directory ? URL(fileURLWithPath: path) : URL(fileURLWithPath: path).deletingLastPathComponent()
            precondition(directories.insert(directory).inserted && !files.fileExists(atPath: directory.path))
            let pngURL = url.appendingPathExtension("png")
            let source = CGImageSourceCreateWithURL(pngURL as CFURL, nil)!
            precondition(CGImageSourceGetType(source) == UTType.png.identifier as CFString)
            let image = CGImageSourceCreateImageAtIndex(source, 0, nil)!
            precondition(image.width == size && image.height == size, "\(name): expected a 256 × 256 macOS icon raster")
            let received = pixelSampler(in: image)
            precondition(received(canvasCorners).allSatisfy { $0[3] == 0 }, "\(name): scrcpy PNG canvas corners must be transparent")
            if name == "screen" {
                precondition(received(samplePoints) == paneoPixels, "Full-screen projection must preserve the Paneo icon and its native padding")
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
        try! #"""
        #!/bin/sh
        saved=0
        for arg do
            case "$arg" in
                --window-title=*) receipt=${arg#*=} ;;
                --new-display=960x1440/176) saved=1 ;;
            esac
        done
        printf '%s\n' "$$" "$@" > "$receipt.tmp"
        /bin/mv "$receipt.tmp" "$receipt"
        printf 'INFO: Texture: 960x1440\r\n'
        case "$receipt" in
            */learn)
                if [ "$saved" = 1 ]; then
                    attempts=0
                    while [ ! -f "$receipt.resize" ]; do
                        attempts=$((attempts + 1))
                        [ "$attempts" -lt 200 ] || exit 1
                        /bin/sleep 0.02
                    done
                    # An ordinary rotation texture is not a user resize.
                    printf 'INFO: Texture (VideoToolbox): 1440x960\r\n'
                    # A resize request can arrive across multiple reads, and the accepted size can differ.
                    printf 'VERBOSE: resize_dis'
                    /bin/sleep 0.03
                    printf 'play(901, 721)\r\n' >&2
                    printf 'INFO: Texture (VideoToolbox): 900x720\r\n'
                fi ;;
            */screen|*/legacy)
                printf 'VERBOSE: resize_display(701, 501)\r\nINFO: Texture: 700x500\r\n' ;;
            */quick-exit)
                printf 'VERBOSE: resize_display(1001, 801)\nINFO: Texture: 1000x800'
                exit 0 ;;
        esac
        exec /bin/sleep 15
        """#.write(to: fake, atomically: true, encoding: .utf8)
        try! files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fake.path)

        let package = "com.example.learn"
        let sibling = "com.example.sibling"
        let legacyPackage = "com.example.legacy"
        let appTarget = ScreenMirror.Target.app(package)
        let siblingTarget = ScreenMirror.Target.app(sibling)
        let oldSize = AppResolution(width: 960, height: 1440)!
        let learned = AppResolution(width: 900, height: 720)!
        let siblingSize = AppResolution(width: 1200, height: 720)!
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
        let flexSupport = ScreenMirror.AppLaunchSupport(help: flexFlags + "  --no-window-aspect-ratio-lock\n", exitCode: 0)
        let flexWithoutAspectFlag = ScreenMirror.AppLaunchSupport(help: flexFlags, exitCode: 0)

        func receipt(_ name: String) -> [String] {
            let text = try? String(contentsOf: root.appendingPathComponent(name), encoding: .utf8)
            return text?.split(separator: "\n").map(String.init) ?? []
        }
        func launch(_ target: ScreenMirror.Target, _ name: String, _ support: ScreenMirror.AppLaunchSupport,
                    _ size: AppResolution?, mode: AppDisplayMode = .flexible,
                    defaults: (size: AppResolution, dpi: Int)? = nil) -> [String] {
            var startupFinished = false
            let result = mirror.start(target, scrcpy: fake.path, adb: "/usr/bin/false", serial: "phone",
                                      title: root.appendingPathComponent(name).path,
                                      preferences: MirrorPreferences(audio: false, alwaysOnTop: true, turnScreenOff: true, record: true),
                                      profileID: phone.id, appLaunchSupport: support, appResolution: size,
                                      appDisplayMode: mode, flexDefaults: defaults, screenWindowSize: screenSize) { startupFinished = true }
            precondition(result.ok, result.message)
            wait("Timed out waiting for \(name) scrcpy startup") { startupFinished && !receipt(name).isEmpty }
            return receipt(name)
        }
        func assertFlexArgs(_ args: [String], display: String) {
            precondition(args.contains("--flex-display") &&
                         args.filter { $0 == "--new-display" || $0.hasPrefix("--new-display=") } == [display],
                         "Flexible projection must use \(display) for its initial display")
            precondition(!args.contains { $0.hasPrefix("--window-width") || $0.hasPrefix("--window-height") },
                         "scrcpy 5.0.1 rejects explicit window dimensions with --flex-display (\(display))")
        }

        store.setAppDisplayMode(.tablet, profileID: phone.id, package: tabletPackage)
        let savedMode = PhoneStore(defaults: defaults).phone(phone.id)?.appDisplayModes[tabletPackage]
        precondition(savedMode == .tablet && store.phone(other.id)?.appDisplayModes.isEmpty == true)
        let tabletArgs = launch(.app(tabletPackage), "tablet", legacySupport, oldSize, mode: savedMode!)
        precondition(tabletArgs.contains("--new-display=1920x1200/240") && tabletArgs.contains("--window-width=960") &&
                     tabletArgs.contains("--window-height=600") && !tabletArgs.contains("--flex-display") &&
                     !tabletArgs.contains("--new-display=960x1440"), "HD Tablet must keep a fixed high-resolution virtual display")
        precondition(!tabletArgs.contains("--render-fit=letterbox") &&
                     !mirror.appDisplayResets(for: phone.id).contains { $0.package == tabletPackage })
        let modernTablet = launch(.app("com.example.tabletmodern"), "tablet-modern",
                                  .init(help: flexFlags + "  --render-fit=mode\n", exitCode: 0), nil, mode: .tablet)
        precondition(modernTablet.contains("--render-fit=letterbox") && !modernTablet.contains("--flex-display"))
        store.setAppDisplayMode(.flexible, profileID: phone.id, package: tabletPackage)
        precondition(PhoneStore(defaults: defaults).phone(phone.id)?.appDisplayModes[tabletPackage] == .flexible)
        store.setAppDisplayMode(.phone, profileID: phone.id, package: tabletPackage)
        precondition(PhoneStore(defaults: defaults).phone(phone.id)?.appDisplayModes.isEmpty == true)

        var defaultReady = false
        let phonePackage = "com.example.phoneaspect"
        let defaultTarget = ScreenMirror.Target.app(phonePackage)
        let defaultResult = mirror.start(defaultTarget, scrcpy: fake.path, adb: "/usr/bin/false", serial: "phone",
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

        let screenArgs = launch(.screen, "screen", flexSupport, oldSize, mode: .tablet)
        precondition(screenArgs.contains("--window-width=393") && screenArgs.contains("--window-height=824"))
        precondition(screenArgs.contains("--stay-awake") && screenArgs.contains("--keyboard=uhid") &&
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
        assertFlexArgs(siblingArgs, display: "--new-display=1200x720")
        precondition(!siblingArgs.contains("--no-window-aspect-ratio-lock"), "Use only the aspect-ratio options supported by this build")
        let calibrated = (size: AppResolution(width: 400, height: 880)!, dpi: 176)
        let freshFlexArgs = launch(.app("com.example.freshflex"), "fresh-flex", flexSupport, nil, defaults: calibrated)
        assertFlexArgs(freshFlexArgs, display: "--new-display=400x880/176")
        let appArgs = launch(appTarget, "learn", flexSupport, oldSize, defaults: calibrated)
        assertFlexArgs(appArgs, display: "--new-display=960x1440/176")
        precondition(appArgs.contains("--no-window-aspect-ratio-lock") && appArgs.contains("--verbosity=verbose") &&
                     appArgs.contains("--no-vd-system-decorations") && appArgs.contains("--no-power-on") &&
                     appArgs.contains("--start-app=\(package)"))
        precondition(!appArgs.contains { $0.hasPrefix("--record") } && !appArgs.contains("--stay-awake") && !appArgs.contains("--turn-screen-off"),
                     "App projection must not inherit screen-only preferences")
        precondition(changes.isEmpty, "Startup textures and unsupported sessions must not learn a size")

        try! Data().write(to: root.appendingPathComponent("learn.resize"))
        wait("Timed out waiting for the accepted app resolution") { store.phone(phone.id)?.appResolutions[package] == learned }
        precondition(changes.count == 1 && changes[0].0 == phone.id && changes[0].1 == package && changes[0].2 == learned,
                     "Only a confirmed resize, not the rotation, baseline, or unaccepted request, should be saved")
        precondition(PhoneStore(defaults: defaults).phone(phone.id)?.appResolutions[package] == learned)

        precondition(mirror.appDisplayResets(for: other.id).isEmpty, "A running app cannot be reset through another phone's context")
        let context = mirror.appDisplayResets(for: phone.id).first { $0.package == package }!
        var resetStartupFinished = false
        precondition(mirror.resetAppDisplay(context, onStartupFinished: { resetStartupFinished = true }),
                     "Reset should restart the selected app")
        wait("Timed out waiting for the reset app to relaunch") {
            let newArgs = receipt("learn")
            return resetStartupFinished && !newArgs.isEmpty && newArgs.first != appArgs.first && mirror.isRunning(appTarget)
        }
        precondition(!mirror.resetAppDisplay(context), "A stale confirmation must not restart the replacement session")
        let resetArgs = receipt("learn")
        assertFlexArgs(resetArgs, display: "--new-display=400x880/176")
        precondition(resetArgs.contains("--start-app=\(package)"), "Reset must relaunch the selected app")
        precondition(changes.count == 2 && changes[1].0 == phone.id && changes[1].1 == package && changes[1].2 == nil)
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
            precondition(code == 0 && store.phone(phone.id)?.appResolutions[quickPackage] == AppResolution(width: 1000, height: 800),
                         "Final scrcpy output must be handled before the exit callback, even without a final newline")
            quickExited = true
        }
        let quickArgs = launch(quickTarget, "quick-exit", flexSupport, nil)
        assertFlexArgs(quickArgs, display: "--new-display")
        wait("Timed out waiting for quick scrcpy exit") { quickExited }
    }

    private static func testScreenWindowObservation() {
        let frame = CGRect(x: -250, y: 110, width: 393, height: 852)
        let initial = ScreenWindowSize(windowFrame: frame, titleBarHeight: 28)
        precondition(initial == ScreenWindowSize(width: 393, height: 824),
                     "Use SDL content size in logical points, excluding the title bar")
        precondition(ScreenWindowSize(windowFrame: frame, titleBarHeight: frame.height) == nil)
        let resized = ScreenWindowSize(width: 440, height: 900)!
        let final = ScreenWindowSize(width: 430, height: 875)!
        var observation = ScreenWindowSizeObservation(settleDelay: 0.25)
        precondition(observation.observe(nil, at: 0) == nil)
        precondition(observation.observe(initial, at: 1) == nil && observation.observe(initial, at: 2) == nil,
                     "Never persist the auto-sized baseline")
        precondition(observation.observe(resized, at: 3) == nil)
        precondition(observation.observe(resized, at: 3.20) == nil, "Wait for resizing to settle")
        precondition(observation.observe(resized, at: 3.30) == resized)
        precondition(observation.observe(resized, at: 4) == nil, "Report a settled size only once")
        precondition(observation.observe(final, at: 5) == nil && observation.observe(nil, at: 5.1) == nil)
        precondition(observation.finish() == final && observation.finish() == nil,
                     "Closing during a resize must save the last observed content size once")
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

    private static func wait(_ message: String = "Timed out waiting for loopback latency test", _ condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(3)
        while !condition() && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        precondition(condition(), message)
    }
}
