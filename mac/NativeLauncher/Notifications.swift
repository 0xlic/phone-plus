import AppKit
import ImageIO
import UniformTypeIdentifiers
import UserNotifications

// The sender's bundle supplies the icon in Notification Center. Its own identity
// avoids the legacy Phone Plus icon cached against Paneo's main bundle ID.

private struct PhoneNotificationPayload: Decodable {
    let id: String
    let title: String
    let subtitle: String?
    let body: String
    let launchURL: String?
    let iconPath: String?
}

private enum LaunchURLValidator {
    static func validated(_ raw: String?) -> URL? {
        guard let raw, let url = URL(string: raw) else { return nil }
        for appPrefix in ["paneo://launch?package=", "paneo://notification?package="] {
            if raw.hasPrefix(appPrefix) {
                let fields = raw.dropFirst(appPrefix.count).components(separatedBy: "&profile=")
                guard fields.count <= 2, isValidPackage(fields[0]) else { return nil }
                if fields.count == 2 {
                    guard let id = UUID(uuidString: fields[1]), id.uuidString.lowercased() == fields[1].lowercased() else {
                        return nil
                    }
                }
                return url
            }
        }
        let mirrorPrefix = "paneo://mirror?profile="
        if raw.hasPrefix(mirrorPrefix) {
            let value = String(raw.dropFirst(mirrorPrefix.count))
            guard let id = UUID(uuidString: value), id.uuidString.lowercased() == value.lowercased() else { return nil }
            return url
        }
        return nil
    }

    private static func isValidPackage(_ package: String) -> Bool {
        package.utf8.count <= 255 && package.range(of: #"\A[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z][A-Za-z0-9_]*)+\z"#,
                                                   options: .regularExpression) != nil
    }
}

private enum AttachmentBuilder {
    static func makeIconAttachment(from path: String?, identifier: String) -> UNNotificationAttachment? {
        guard let path, !path.isEmpty, FileManager.default.isReadableFile(atPath: path) else { return nil }
        let sourceURL = URL(fileURLWithPath: path)
        guard let source = CGImageSourceCreateWithURL(sourceURL as CFURL, nil),
              let cgImage = bestImage(from: source) else { return nil }
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("paneo-notif-\(UUID().uuidString.lowercased()).png")
        guard let dest = CGImageDestinationCreateWithURL(tempURL as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(dest, cgImage, nil)
        guard CGImageDestinationFinalize(dest) else {
            try? FileManager.default.removeItem(at: tempURL)
            return nil
        }
        do {
            return try UNNotificationAttachment(identifier: identifier, url: tempURL, options: [
                UNNotificationAttachmentOptionsTypeHintKey: UTType.png.identifier,
            ])
        } catch {
            try? FileManager.default.removeItem(at: tempURL)
            return nil
        }
    }

    private static func bestImage(from source: CGImageSource) -> CGImage? {
        let count = CGImageSourceGetCount(source)
        guard count > 0 else { return nil }
        var best: CGImage?
        var bestArea = 0
        for index in 0..<count {
            guard let image = CGImageSourceCreateImageAtIndex(source, index, nil) else { continue }
            let area = image.width * image.height
            if area > bestArea {
                best = image
                bestArea = area
            }
        }
        return best
    }
}

@MainActor
private final class ProjectionNotification: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    private let id: String
    private let message: String
    private let center = UNUserNotificationCenter.current()
    private let lifetime = DispatchSource.makeReadSource(fileDescriptor: STDIN_FILENO, queue: .main)
    private var cancelled = false
    private var adding = false
    private var posted = false

    init(id: String, message: String) {
        self.id = id
        self.message = message
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        center.delegate = self
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        lifetime.setEventHandler { [weak self] in
            guard let self, FileHandle.standardInput.availableData.isEmpty else { return }
            self.lifetime.cancel()
            self.cancelled = true
            if !self.adding { self.finish() }
        }
        lifetime.resume()

        Task {
            do {
                guard try await center.requestAuthorization(options: [.alert]), !cancelled else {
                    finish()
                    return
                }
                let content = UNMutableNotificationContent()
                content.title = message
                adding = true
                try await center.add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
                adding = false
                posted = true
                if cancelled { finish() }
            } catch {
                fputs("Paneo startup notification: \(error)\n", stderr)
                finish()
            }
        }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        cancelled ? [] : [.banner]
    }

    private func finish() {
        if posted {
            center.removePendingNotificationRequests(withIdentifiers: [id])
            center.removeDeliveredNotifications(withIdentifiers: [id])
            // Give the notification service a round trip before the sender exits.
            Task {
                _ = await center.deliveredNotifications()
                NSApp.terminate(nil)
            }
        } else {
            NSApp.terminate(nil)
        }
    }
}

@MainActor
private final class PhoneRelayNotificationDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    enum Mode {
        case post(PhoneNotificationPayload)
        case remove([String])
        case handleResponse
    }

    private let mode: Mode
    private let center = UNUserNotificationCenter.current()
    private var handledResponse = false

    init(mode: Mode) {
        self.mode = mode
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        center.delegate = self
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        switch mode {
        case .post(let payload):
            Task {
                await post(payload)
                // Brief round trip so Notification Center commits the banner before exit.
                _ = await center.deliveredNotifications()
                NSApp.terminate(nil)
            }
        case .remove(let ids):
            if !ids.isEmpty {
                center.removePendingNotificationRequests(withIdentifiers: ids)
                center.removeDeliveredNotifications(withIdentifiers: ids)
            }
            Task {
                _ = await center.deliveredNotifications()
                NSApp.terminate(nil)
            }
        case .handleResponse:
            // macOS launches the helper with no CLI arguments when a user clicks a delivered banner.
            // Exit automatically if no response callback arrives within a few seconds.
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
                guard self?.handledResponse == false else { return }
                NSApp.terminate(nil)
            }
        }
    }

    private func post(_ payload: PhoneNotificationPayload) async {
        do {
            guard try await center.requestAuthorization(options: [.alert, .sound]) else { return }
            let content = UNMutableNotificationContent()
            content.title = payload.title
            if let subtitle = payload.subtitle, !subtitle.isEmpty {
                content.subtitle = subtitle
            }
            content.body = payload.body
            content.sound = .default
            if let launchURL = LaunchURLValidator.validated(payload.launchURL) {
                content.userInfo["launchURL"] = launchURL.absoluteString
            }
            if let attachment = AttachmentBuilder.makeIconAttachment(from: payload.iconPath, identifier: payload.id) {
                content.attachments = [attachment]
            }
            let request = UNNotificationRequest(identifier: payload.id, content: content, trigger: nil)
            try await center.add(request)
        } catch {
            fputs("Paneo phone notification: \(error)\n", stderr)
        }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        handledResponse = true
        if response.actionIdentifier == UNNotificationDefaultActionIdentifier,
           let raw = response.notification.request.content.userInfo["launchURL"] as? String,
           let url = LaunchURLValidator.validated(raw) {
            NSWorkspace.shared.open(url)
        }
        if case .handleResponse = mode {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                NSApp.terminate(nil)
            }
        }
    }
}

@main
private struct Notifications {
    static func main() {
        let args = CommandLine.arguments
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)

        if args.count == 3, UUID(uuidString: args[1]) != nil, !args[2].isEmpty {
            let delegate = ProjectionNotification(id: args[1], message: args[2])
            app.delegate = delegate
            app.run()
            return
        }

        if args.count == 2, args[1] == "--post" {
            let data = FileHandle.standardInput.readDataToEndOfFile()
            guard let payload = try? JSONDecoder().decode(PhoneNotificationPayload.self, from: data),
                  !payload.id.isEmpty, !payload.title.isEmpty else { exit(64) }
            let delegate = PhoneRelayNotificationDelegate(mode: .post(payload))
            app.delegate = delegate
            app.run()
            return
        }

        if args.count == 2, args[1] == "--remove" {
            let data = FileHandle.standardInput.readDataToEndOfFile()
            guard let ids = try? JSONDecoder().decode([String].self, from: data) else { exit(64) }
            let delegate = PhoneRelayNotificationDelegate(mode: .remove(ids))
            app.delegate = delegate
            app.run()
            return
        }

        if args.count == 1 {
            let delegate = PhoneRelayNotificationDelegate(mode: .handleResponse)
            app.delegate = delegate
            app.run()
            return
        }

        exit(64)
    }
}
