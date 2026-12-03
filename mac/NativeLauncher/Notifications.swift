import AppKit
import UserNotifications

// The sender's bundle supplies the icon in Notification Center. Its own identity
// avoids the legacy Phone Plus icon cached against Paneo's main bundle ID.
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

@main
private struct Notifications {
    static func main() {
        let args = CommandLine.arguments
        guard args.count == 3, UUID(uuidString: args[1]) != nil, !args[2].isEmpty else { exit(64) }
        let app = NSApplication.shared
        let notification = ProjectionNotification(id: args[1], message: args[2])
        app.delegate = notification
        app.setActivationPolicy(.accessory)
        withExtendedLifetime(notification) { app.run() }
    }
}
