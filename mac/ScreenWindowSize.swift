import AppKit

/// scrcpy's initial window size in macOS logical points, excluding the title bar.
/// This is independent of the phone's display and of the video frame size.
struct ScreenWindowSize: Codable, Equatable {
    let width: Int
    let height: Int

    init?(width: Int, height: Int) {
        // scrcpy parses each window dimension as an unsigned 16-bit integer.
        guard (1...Int(UInt16.max)).contains(width), (1...Int(UInt16.max)).contains(height) else { return nil }
        self.width = width
        self.height = height
    }

    init?(windowFrame: CGRect, titleBarHeight: CGFloat) {
        // Both WindowServer bounds and SDL's window arguments use points, not Retina pixels.
        let width = windowFrame.width.rounded()
        let height = (windowFrame.height - titleBarHeight).rounded()
        guard titleBarHeight.isFinite, titleBarHeight >= 0,
              width > 0, width <= CGFloat(UInt16.max), height > 0, height <= CGFloat(UInt16.max) else { return nil }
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

/// A missing window (minimized, switching spaces, or closed) must not discard a pending resize.
struct ScreenWindowSizeObservation {
    let settleDelay: TimeInterval
    private var latest: ScreenWindowSize?
    private var reported: ScreenWindowSize?
    private var lastChangeAt: TimeInterval = 0

    init(settleDelay: TimeInterval) {
        self.settleDelay = settleDelay
    }

    mutating func observe(_ size: ScreenWindowSize?, at time: TimeInterval) -> ScreenWindowSize? {
        guard let size else { return nil }
        // The first visible size may be scrcpy's automatic default; don't persist it as a resize.
        if reported == nil { reported = size }
        if latest != size {
            latest = size
            lastChangeAt = time
        }
        return time - lastChangeAt >= settleDelay ? finish() : nil
    }

    mutating func finish() -> ScreenWindowSize? {
        guard let latest, latest != reported else { return nil }
        reported = latest
        return latest
    }
}

/// Lives on the main queue with the full-phone scrcpy session. Only WindowServer
/// metadata (PID, layer and bounds) is used; no Screen Recording or Accessibility permission.
final class ScreenWindowSizeTracker {
    private let pid: pid_t
    private let onChange: (ScreenWindowSize) -> Void
    private let timer = DispatchSource.makeTimerSource(queue: .main)
    private var windowID: CGWindowID?
    private var observation = ScreenWindowSizeObservation(settleDelay: 0.25)
    private var stopped = false

    private static let titleBarHeight: CGFloat = {
        // SDL's normal Cocoa window is a standard titled, resizable NSWindow.
        let style: NSWindow.StyleMask = [.titled, .closable, .miniaturizable, .resizable]
        return NSWindow.frameRect(forContentRect: .zero, styleMask: style).height
    }()

    init(pid: pid_t, onChange: @escaping (ScreenWindowSize) -> Void) {
        self.pid = pid
        self.onChange = onChange
        timer.setEventHandler { [weak self] in self?.sample() }
        timer.schedule(deadline: .now(), repeating: .milliseconds(80), leeway: .milliseconds(15))
        timer.resume()
    }

    private func sample() {
        guard !stopped else { return }
        if let size = observation.observe(windowSize(), at: ProcessInfo.processInfo.systemUptime) { onChange(size) }
    }

    func finish() {
        guard !stopped else { return }
        stopped = true
        timer.cancel()
        // On an explicit stop the window may still be present. When the user has
        // already closed it, the last sampled geometry still includes the pending drag.
        let settled = observation.observe(windowSize(), at: ProcessInfo.processInfo.systemUptime)
        if let size = settled ?? observation.finish() { onChange(size) }
    }

    private func windowSize() -> ScreenWindowSize? {
        let options: CGWindowListOption = windowID == nil ? [.optionOnScreenOnly, .excludeDesktopElements] : .optionIncludingWindow
        guard let windows = CGWindowListCopyWindowInfo(options, windowID ?? kCGNullWindowID) as? [[String: Any]] else { return nil }
        let candidates = windows.compactMap { window -> (CGWindowID, CGRect)? in
            guard window[kCGWindowOwnerPID as String] as? pid_t == pid,
                  window[kCGWindowIsOnscreen as String] as? Bool == true,
                  let id = window[kCGWindowNumber as String] as? CGWindowID,
                  let layer = window[kCGWindowLayer as String] as? CGWindowLevel,
                  layer == CGWindowLevelForKey(.normalWindow) || layer == CGWindowLevelForKey(.floatingWindow),
                  let bounds = window[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: bounds),
                  !frame.isEmpty else { return nil }
            return (id, frame)
        }
        // A normal scrcpy process owns one projection window. Keep following that ID
        // once found, rather than mistaking a later transient window for the projection.
        guard let (id, frame) = candidates.max(by: { $0.1.width * $0.1.height < $1.1.width * $1.1.height }) else { return nil }
        windowID = id
        // Native full-screen has no title bar and is not a useful windowed launch size.
        let fillsDisplay = NSScreen.screens.contains { screen in
            guard let displayID = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID else { return false }
            return frame == CGDisplayBounds(displayID)
        }
        guard !fillsDisplay else { return nil }
        return ScreenWindowSize(windowFrame: frame, titleBarHeight: Self.titleBarHeight)
    }
}
