import AppKit
import Foundation
import ImageIO
import Network
import UniformTypeIdentifiers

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
        precondition(primary.transport == .wireless && primary.usbSerial == nil)
        testSavedTransport()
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
        let launch = "phoneplus://launch?package=com.example.app"
        precondition(AndroidAppLaunch.parse(URL(string: launch)!) == .init(package: app.package, profileID: nil))
        let bound = launch + "&profile=" + backup.id.uuidString.lowercased()
        precondition(AndroidAppLaunch.parse(URL(string: bound)!) == .init(package: app.package, profileID: backup.id))
        for invalid in [launch + "&extra=1", launch + "&profile=no", bound + "&extra=1", bound + "#foo", bound + "&profile=" + primary.id.uuidString] {
            precondition(AndroidAppLaunch.parse(URL(string: invalid)!) == nil, invalid)
        }
        testUSBTransport()
        testSetupRoutes()
        testAndroidAppIcons()
        testMirrorAudio()
        testCastAvailability()
        testLatencyProbe()
        print("Phone profiles, migration, USB and wizard routes, catalog, app routing, icon transfer and menu tests passed")
    }

    private static func testSavedTransport() {
        let suite = "PhonePlusTests.USB.\(UUID())"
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
        let helper = URL(fileURLWithPath: "/tmp/phone-plus-test-icon-reader.jar")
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
        precondition(commands[2].contains("CLASSPATH=" + remote) && commands[2].last == package)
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
        let root = files.temporaryDirectory.appendingPathComponent("phone-plus-mirror-tests-\(UUID())")
        try! files.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: root) }
        let size = 256
        let phonePlusIcon = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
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
            (.screen, "screen", phonePlusIcon, .directory),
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

        let phonePlusSource = CGImageSourceCreateWithURL(phonePlusIcon as CFURL, nil)!
        let phonePlusRaster = (0..<CGImageSourceGetCount(phonePlusSource)).lazy
            .compactMap { CGImageSourceCreateImageAtIndex(phonePlusSource, $0, nil) }
            .first { $0.width == size && $0.height == size }!
        let phonePlusPixels = pixelSampler(in: phonePlusRaster)(samplePoints)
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
                precondition(received(samplePoints) == phonePlusPixels, "Full-screen projection must preserve the Phone Plus icon and its native padding")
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
        let root = files.temporaryDirectory.appendingPathComponent("phone-plus-audio-tests-\(UUID())")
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
