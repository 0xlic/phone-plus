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
        let launch = "phoneplus://launch?package=com.example.app"
        precondition(AndroidAppLaunch.parse(URL(string: launch)!) == .init(package: app.package, profileID: nil))
        let bound = launch + "&profile=" + backup.id.uuidString.lowercased()
        precondition(AndroidAppLaunch.parse(URL(string: bound)!) == .init(package: app.package, profileID: backup.id))
        for invalid in [launch + "&extra=1", launch + "&profile=no", bound + "&extra=1", bound + "#foo", bound + "&profile=" + primary.id.uuidString] {
            precondition(AndroidAppLaunch.parse(URL(string: invalid)!) == nil, invalid)
        }
        testAndroidAppIcons()
        testCastAvailability()
        testLatencyProbe()
        print("Phone profiles, migration, catalog, app routing, icon transfer and menu tests passed")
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

    private static func wait(_ condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(3)
        while !condition() && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        precondition(condition(), "Timed out waiting for loopback latency test")
    }
}
