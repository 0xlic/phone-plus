import AppKit

/// scrcpy's initial window size in macOS logical points, excluding the title bar.
/// This is independent of the phone's display and of the video frame size.
struct ScreenWindowSize: Codable, Equatable {
    /// Reject collapsed or transient WindowServer frames (e.g. 1×2 pt) so a projection window
    /// can never be persisted or reopened as an unusable dot.
    static let minimumDimension = 160

    let width: Int
    let height: Int

    init?(width: Int, height: Int) {
        // scrcpy parses each window dimension as an unsigned 16-bit integer.
        guard (Self.minimumDimension...Int(UInt16.max)).contains(width),
              (Self.minimumDimension...Int(UInt16.max)).contains(height) else { return nil }
        self.width = width
        self.height = height
    }

    init?(windowFrame: CGRect, titleBarHeight: CGFloat) {
        // Both WindowServer bounds and SDL's window arguments use points, not Retina pixels.
        let width = windowFrame.width.rounded()
        let height = (windowFrame.height - titleBarHeight).rounded()
        guard titleBarHeight.isFinite, titleBarHeight >= 0,
              width >= CGFloat(Self.minimumDimension), width <= CGFloat(UInt16.max),
              height >= CGFloat(Self.minimumDimension), height <= CGFloat(UInt16.max) else { return nil }
        self.init(width: Int(width), height: Int(height))
    }

    private enum CodingKeys: String, CodingKey { case width, height }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let width = try values.decode(Int.self, forKey: .width)
        let height = try values.decode(Int.self, forKey: .height)
        guard let size = Self(width: width, height: height) else {
            throw DecodingError.dataCorrupted(.init(codingPath: values.codingPath, debugDescription: "Invalid screen window size"))
        }
        self = size
    }

    var scrcpyArguments: [String] { ["--window-width=\(width)", "--window-height=\(height)"] }
}

struct ScreenWindowPlacement: Equatable {
    let x: Int
    let y: Int

    init?(windowFrame: CGRect, titleBarHeight: CGFloat) {
        let x = windowFrame.minX.rounded()
        let y = (windowFrame.minY + titleBarHeight).rounded()
        let limit = CGFloat(Int16.max)
        guard titleBarHeight.isFinite, titleBarHeight >= 0,
              x.isFinite, y.isFinite,
              x >= -limit, y >= -limit,
              x <= limit, y <= limit else { return nil }
        self.x = Int(x)
        self.y = Int(y)
    }

    var scrcpyArguments: [String] { ["--window-x=\(x)", "--window-y=\(y)"] }
}

/// A missing window (minimized, switching spaces, or closed) must not discard a pending resize.
struct ScreenWindowSizeObservation {
    let settleDelay: TimeInterval
    private var latest: ScreenWindowSize?
    private var latestWasInteracting = false
    private var reported: ScreenWindowSize?
    private var lastChangeAt: TimeInterval = 0

    init(settleDelay: TimeInterval) {
        self.settleDelay = settleDelay
    }

    mutating func observe(_ size: ScreenWindowSize?, at time: TimeInterval,
                          isInteracting: Bool = false) -> ScreenWindowSize? {
        guard let size else { return nil }
        // The first visible size may be scrcpy's automatic default; don't persist it as a resize.
        if reported == nil { reported = size }
        latestWasInteracting = isInteracting
        if latest != size {
            latest = size
            lastChangeAt = time
        } else if isInteracting {
            // Do not settle while the user is still holding the mouse button mid-drag.
            lastChangeAt = time
        }
        guard !isInteracting else { return nil }
        return time - lastChangeAt >= settleDelay ? finish() : nil
    }

    mutating func finish() -> ScreenWindowSize? {
        guard let latest, !latestWasInteracting, latest != reported else { return nil }
        reported = latest
        return latest
    }
}

/// Lives on the main queue with a scrcpy session. Only WindowServer
/// metadata (PID, layer and bounds) is used; no Screen Recording or Accessibility permission.
final class ScreenWindowSizeTracker {
    private let pid: pid_t
    private let onChange: (ScreenWindowSize, ScreenWindowPlacement?) -> Void
    private var subscription: UUID?
    private var windowID: CGWindowID?
    private var latestPlacement: ScreenWindowPlacement?
    private var observation: ScreenWindowSizeObservation
    private var stopped = false

    private static let titleBarHeight: CGFloat = {
        // SDL's normal Cocoa window is a standard titled, resizable NSWindow.
        let style: NSWindow.StyleMask = [.titled, .closable, .miniaturizable, .resizable]
        return NSWindow.frameRect(forContentRect: .zero, styleMask: style).height
    }()

    convenience init(pid: pid_t, settleDelay: TimeInterval = 0.25, onChange: @escaping (ScreenWindowSize) -> Void) {
        self.init(pid: pid, settleDelay: settleDelay) { size, _ in onChange(size) }
    }

    init(pid: pid_t, settleDelay: TimeInterval = 0.25,
         onChange: @escaping (ScreenWindowSize, ScreenWindowPlacement?) -> Void) {
        self.pid = pid
        self.observation = ScreenWindowSizeObservation(settleDelay: settleDelay)
        self.onChange = onChange
        subscription = ProjectionWindowMonitor.shared.observe(interval: 0.08, windowID: { [weak self] in
            self?.windowID
        }) { [weak self] snapshot in self?.sample(snapshot) }
    }

    deinit {
        if let subscription { ProjectionWindowMonitor.shared.remove(subscription) }
    }

    private func sample(_ snapshot: ProjectionWindowSnapshot) {
        guard !stopped else { return }
        let current = windowGeometry(in: snapshot)
        if let placement = current?.placement { latestPlacement = placement }
        let interacting = NSEvent.pressedMouseButtons != 0
        if let size = observation.observe(current?.size, at: ProcessInfo.processInfo.systemUptime,
                                          isInteracting: interacting) {
            onChange(size, latestPlacement)
        }
    }

    func finish(commitPending: Bool = true) {
        guard !stopped else { return }
        stopped = true
        if let subscription { ProjectionWindowMonitor.shared.remove(subscription) }
        subscription = nil
        guard commitPending else { return }
        // On an explicit stop the window may still be present. When the user has
        // already closed it, the last sampled geometry still includes the pending drag.
        let current = windowGeometry(in: ProjectionWindowSnapshot(windows: ProjectionWindow.read(windowID)))
        if let placement = current?.placement { latestPlacement = placement }
        let interacting = NSEvent.pressedMouseButtons != 0
        let settled = observation.observe(current?.size, at: ProcessInfo.processInfo.systemUptime,
                                          isInteracting: interacting)
        if let size = settled ?? observation.finish() { onChange(size, latestPlacement) }
    }

    private func windowGeometry(in snapshot: ProjectionWindowSnapshot) -> (size: ScreenWindowSize, placement: ScreenWindowPlacement?)? {
        var largest: CGRect?
        var selectedID: CGWindowID?
        let minSide = CGFloat(ScreenWindowSize.minimumDimension)
        for window in snapshot.windows where window.pid == pid && window.isOnscreen && window.isVisible && window.isProjectionLayer {
            guard let id = window.id, windowID == nil || windowID == id, let bounds = window.bounds else { continue }
            guard windowID != nil || (bounds.width >= minSide && bounds.height >= minSide) else { continue }
            if let largest, largest.width * largest.height >= bounds.width * bounds.height { continue }
            largest = bounds
            selectedID = id
        }
        guard let frame = largest else { return nil }
        windowID = selectedID
        let fillsDisplay = snapshot.displays.contains { $0.bounds == frame }
        guard !fillsDisplay, let size = ScreenWindowSize(windowFrame: frame, titleBarHeight: Self.titleBarHeight) else { return nil }
        return (size, ScreenWindowPlacement(windowFrame: frame, titleBarHeight: Self.titleBarHeight))
    }
}
