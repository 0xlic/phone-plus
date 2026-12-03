import AppKit
import Darwin

// Each generated .app carries its launch target in its Info.plist.
private let hostBundleID = "io.github.0xlic.phone-plus"
private let launchScheme = "paneo"

private enum LaunchError: LocalizedError {
    case invalidPackage, invalidDevice, hostUnavailable

    var errorDescription: String? {
        switch self {
        case .invalidPackage:
            return "This launcher has an invalid Android package. Reinstall its icon with the Paneo installer."
        case .invalidDevice:
            return "This launcher has an invalid Paneo phone profile."
        case .hostUnavailable:
            return "macOS could not find a compatible Paneo installation. Install or update Paneo, open it once, and try this icon again."
        }
    }
}

private final class Launcher: NSObject, NSApplicationDelegate {
    private var isDeviceLauncher: Bool {
        Bundle.main.object(forInfoDictionaryKey: "PhonePlusDeviceLauncher") as? Bool == true
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        do {
            let url = try launchURL()
            let workspace = NSWorkspace.shared
            guard let host = hostApplication(in: workspace, for: url) else {
                throw LaunchError.hostUnavailable
            }

            // Target Paneo explicitly instead of trusting the default
            // handler for the scheme. Launch Services can deliver to a running
            // instance or start the app and deliver the URL as it opens.
            let configuration = NSWorkspace.OpenConfiguration()
            // Deliver the request without bringing the settings window forward.
            // The projection window takes focus when it is ready.
            configuration.activates = false
            configuration.createsNewApplicationInstance = false
            configuration.promptsUserIfNeeded = false
            workspace.open([url], withApplicationAt: host, configuration: configuration) { _, error in
                DispatchQueue.main.async {
                    if let error = error {
                        self.showFailure(error)
                    } else {
                        NSApp.terminate(nil)
                    }
                }
            }
        } catch {
            showFailure(error)
        }
    }

    private func hostApplication(in workspace: NSWorkspace, for url: URL) -> URL? {
        func acceptsLaunchURL(_ candidate: URL) -> Bool {
            guard let bundle = Bundle(url: candidate), bundle.bundleIdentifier == hostBundleID,
                  let types = bundle.object(forInfoDictionaryKey: "CFBundleURLTypes") as? [[String: Any]] else {
                return false
            }
            if isDeviceLauncher, bundle.object(forInfoDictionaryKey: "PhonePlusSupportsDeviceLaunch") as? Bool != true {
                return false
            }
            return types.contains {
                ($0["CFBundleURLSchemes"] as? [String])?.contains {
                    $0.lowercased() == launchScheme
                } == true
            }
        }

        // Prefer the installed copy over a running build from dist/ or another
        // checkout. An older installed copy without the URL route cannot help.
        let installed = URL(fileURLWithPath: "/Applications/Paneo.app", isDirectory: true)
        if acceptsLaunchURL(installed) { return installed }
        if let running = NSRunningApplication.runningApplications(withBundleIdentifier: hostBundleID)
            .filter({ !$0.isTerminated }).compactMap(\.bundleURL).first(where: acceptsLaunchURL) {
            return running
        }
        if let registered = workspace.urlForApplication(withBundleIdentifier: hostBundleID),
           acceptsLaunchURL(registered) { return registered }
        return workspace.urlsForApplications(toOpen: url).first(where: acceptsLaunchURL)
    }

    private func launchURL() throws -> URL {
        let packageValue = Bundle.main.object(forInfoDictionaryKey: "PhonePlusAndroidPackage")
        let profileValue = Bundle.main.object(forInfoDictionaryKey: "PhonePlusProfileID")
        let invalid = isDeviceLauncher ? LaunchError.invalidDevice : .invalidPackage
        var profile: UUID?
        if let profileValue {
            guard let raw = profileValue as? String, let id = UUID(uuidString: raw),
                  raw.lowercased() == id.uuidString.lowercased() else { throw invalid }
            profile = id
        }

        var components = URLComponents()
        components.scheme = launchScheme
        var items: [URLQueryItem] = []
        if isDeviceLauncher {
            guard profile != nil, packageValue == nil else { throw invalid }
            components.host = "mirror"
        } else {
            guard let package = packageValue as? String, package.utf8.count <= 255,
                  package.range(of: #"\A[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z][A-Za-z0-9_]*)+\z"#,
                                options: .regularExpression) != nil else { throw invalid }
            components.host = "launch"
            items.append(URLQueryItem(name: "package", value: package))
        }
        if let profile {
            items.append(URLQueryItem(name: "profile", value: profile.uuidString.lowercased()))
        }
        components.queryItems = items
        guard let url = components.url else { throw invalid }
        return url
    }

    private func showFailure(_ error: Error) {
        let detail = error.localizedDescription
        fputs("Paneo launcher: \(detail)\n", stderr)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = isDeviceLauncher ? "Could not open phone mirroring" : "Could not open the Android app"
        alert.informativeText = detail
        alert.addButton(withTitle: "OK")
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
        exit(EXIT_FAILURE)
    }
}

let app = NSApplication.shared
private let launcher = Launcher()
app.delegate = launcher
app.setActivationPolicy(.accessory)
withExtendedLifetime(launcher) { app.run() }
