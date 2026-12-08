// Local Network permission — status check and guidance to enable it.
// - macOS has no direct status API, so we probe with Bonjour browsing: ready = allowed, kDNSServiceErr_PolicyDenied = denied (or prompt still open).
// - On first run, starting the browser triggers macOS's "Allow / Don't Allow" prompt.
// - The permission list groups by signing identity (bundle ID), but running from another path creates a separate entry,
//   so Local Network is only used when running from /Applications (AppDelegate.installedOrSetup).
// - The Local Network list has no "+" button, so we open System Settings and show a floating helper window beside it.
// - macOS 27 has no direct URL to the Local Network pane (opens Privacy & Security root), so the helper instructs clicking "Local Network".
import AppKit
import Network
import SwiftUI

enum LocalNetwork {
    enum Status { case unknown, allowed, denied }

    /// Last observed status (read and written on the main thread).
    static var last: Status = .unknown

    /// Briefly starts browsing and delivers the result on the main thread.
    static func check(timeout: TimeInterval = 3, done: @escaping (Status) -> Void = { _ in }) {
        let q = DispatchQueue(label: "localnetwork")
        let browser = NWBrowser(for: .bonjour(type: "_adb-tls-connect._tcp", domain: "local."), using: NWParameters())
        var result: Status?
        func finish(_ s: Status) {   // Call only on queue q
            guard result == nil else { return }
            result = s
            browser.cancel()
            DispatchQueue.main.async { last = s; done(s) }
        }
        browser.stateUpdateHandler = { st in
            switch st {
            // A denial can arrive right after .ready, so wait briefly before treating it as allowed.
            case .ready: q.asyncAfter(deadline: .now() + 0.7) { finish(.allowed) }
            case .waiting(let e), .failed(let e):
                if case .dns(let code) = e, code == -65570 { finish(.denied) }
            default: break
            }
        }
        browser.start(queue: q)
        q.asyncAfter(deadline: .now() + timeout) { finish(.unknown) }
    }

    static func openSettings() { NSWorkspace.shared.open(localNetworkSettings) }
}

// MARK: - Helper Window (beside System Settings)

final class NetworkHelpModel: ObservableObject {
    @Published var allowed = false
    var openSettings: () -> Void = {}
    var close: () -> Void = {}
}

struct NetworkHelpView: View {
    @ObservedObject var m: NetworkHelpModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 40, height: 40)
                VStack(alignment: .leading, spacing: 2) {
                    Text(L("Allow Local Network access")).font(.system(size: 14, weight: .semibold))
                    Text(L("Needed to find your phone on Wi‑Fi")).font(.system(size: 12)).foregroundColor(.secondary)
                }
            }
            VStack(alignment: .leading, spacing: 10) {
                step(1, L("In System Settings › Privacy & Security, click 'Local Network'"))
                step(2, L("Turn on the switch for this app"))
                // Visual preview of the toggle row to enable
                HStack(spacing: 8) {
                    Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 20, height: 20)
                    Text(appName).font(.system(size: 12))
                    Spacer(minLength: 8)
                    ZStack(alignment: .trailing) {
                        Capsule().fill(Color.accentColor).frame(width: 30, height: 18)
                        Circle().fill(Color.white).frame(width: 14, height: 14).shadow(radius: 0.5).padding(.trailing, 2)
                    }
                }
                .padding(.horizontal, 10).padding(.vertical, 7)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.05)))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.accentColor, lineWidth: 1.5))
                .padding(.leading, 26)
            }
            HStack(spacing: 8) {
                if m.allowed {
                    Image(systemName: "checkmark.circle.fill").foregroundColor(Color(hex: 0x30C25B))
                    Text(L("Allowed — reconnecting")).font(.system(size: 12, weight: .semibold))
                } else {
                    ProgressView().controlSize(.small).scaleEffect(0.7).frame(width: 16, height: 16)
                    Text(L("Reconnects as soon as you turn it on")).font(.system(size: 12)).foregroundColor(.secondary)
                }
                Spacer(minLength: 0)
            }
            .frame(height: 18)
            HStack {
                Button(L("Open Settings again")) { m.openSettings() }.disabled(m.allowed)
                Spacer()
                Button(L("Close")) { m.close() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(18)
        .frame(width: 320)
    }

    func step(_ n: Int, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text("\(n)").font(.system(size: 11, weight: .bold)).foregroundColor(.white)
                .frame(width: 18, height: 18).background(Circle().fill(Color.accentColor))
            Text(text).font(.system(size: 12)).fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// Opens System Settings with a floating helper window beside it and polls until allowed.
final class NetworkHelp {
    static let shared = NetworkHelp()
    private var window: NSPanel?
    private let model = NetworkHelpModel()
    private var timer: Timer?
    private var onAllowed: () -> Void = {}

    func show(onAllowed: @escaping () -> Void) {
        self.onAllowed = onAllowed
        model.allowed = false
        model.openSettings = { [weak self] in self?.openSettings() }
        model.close = { [weak self] in self?.close() }
        if window == nil {
            let w = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 320, height: 300), styleMask: [.titled, .closable, .utilityWindow, .nonactivatingPanel],
                            backing: .buffered, defer: true)
            w.title = appName
            w.isFloatingPanel = true
            w.level = .floating
            w.hidesOnDeactivate = false
            w.isReleasedWhenClosed = false
            w.contentView = NSHostingView(rootView: NetworkHelpView(m: model))
            w.setContentSize(w.contentView!.fittingSize)
            NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: w, queue: .main) { [weak self] _ in self?.stop() }
            window = w
        }
        openSettings()
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.poll() }
        log(L("Opened Local Network helper"))
    }

    private func openSettings() {
        LocalNetwork.openSettings()
        window?.orderFrontRegardless()
        // Re-align a few times while System Settings finishes opening.
        for t in [0.0, 0.6, 1.5, 3.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + t) { [weak self] in self?.place() }
        }
    }

    private func poll() {
        LocalNetwork.check(timeout: 1.8) { [weak self] s in
            guard let self, s == .allowed, !self.model.allowed, self.window?.isVisible == true else { return }
            log(L("Local Network allowed"))
            self.model.allowed = true
            self.timer?.invalidate()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                self.close()
                self.onAllowed()
            }
        }
    }

    private func stop() { timer?.invalidate(); timer = nil }

    func close() { stop(); window?.orderOut(nil) }

    /// Places the helper beside System Settings (right side, or left if no room, or bottom-right of screen if not found).
    private func place() {
        guard let w = window, let v = w.contentView else { return }
        // Right after creation the window size hasn't fit its content yet, so size it before positioning.
        v.layoutSubtreeIfNeeded()
        w.setContentSize(v.fittingSize)
        let size = w.frame.size
        let screens = NSScreen.screens
        guard let primary = screens.first else { return }
        if let r = settingsWindowFrame(primaryHeight: primary.frame.height) {
            let screen = (screens.first { $0.frame.intersects(r) } ?? primary).visibleFrame
            var x = r.maxX + 12
            if x + size.width > screen.maxX { x = r.minX - 12 - size.width }
            x = min(max(x, screen.minX + 8), screen.maxX - size.width - 8)
            let y = min(max(r.maxY - size.height, screen.minY + 8), screen.maxY - size.height)
            w.setFrameOrigin(NSPoint(x: x, y: y))
        } else {
            let screen = (NSScreen.main ?? primary).visibleFrame
            w.setFrameOrigin(NSPoint(x: screen.maxX - size.width - 20, y: screen.minY + 20))
        }
        w.orderFrontRegardless()
    }

    /// Finds the visible System Settings window (readable without Screen Recording permission) and converts its bounds to Cocoa coordinates.
    private func settingsWindowFrame(primaryHeight: CGFloat) -> NSRect? {
        guard let pid = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.systempreferences").first?.processIdentifier,
              let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
        else { return nil }
        for info in list where (info[kCGWindowOwnerPID as String] as? pid_t) == pid && (info[kCGWindowLayer as String] as? Int) == 0 {
            guard let d = info[kCGWindowBounds as String] as? NSDictionary, let b = CGRect(dictionaryRepresentation: d), b.width > 200 else { continue }
            return NSRect(x: b.minX, y: primaryHeight - b.maxY, width: b.width, height: b.height)
        }
        return nil
    }
}
