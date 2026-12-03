import AppKit

/// WindowServer returns windows front-to-back. Keep that order for occlusion checks.
struct ProjectionWindow {
    let id: CGWindowID?
    let pid: pid_t?
    let layer: CGWindowLevel?
    let bounds: CGRect?
    let isVisible: Bool
    let isOnscreen: Bool

    var isProjectionLayer: Bool {
        layer == CGWindowLevelForKey(.normalWindow) || layer == CGWindowLevelForKey(.floatingWindow)
    }

    private static func bounds(of row: [String: Any]) -> CGRect? {
        guard let dictionary = row[kCGWindowBounds as String] as? NSDictionary,
              let rect = CGRect(dictionaryRepresentation: dictionary), !rect.isEmpty, !rect.isInfinite,
              rect.origin.x.isFinite, rect.origin.y.isFinite, rect.width.isFinite, rect.height.isFinite else { return nil }
        return rect
    }

    static func read(_ windowID: CGWindowID?) -> [Self] {
        let options: CGWindowListOption = windowID == nil ? [.optionOnScreenOnly, .excludeDesktopElements] : .optionIncludingWindow
        guard let rows = CGWindowListCopyWindowInfo(options, windowID ?? kCGNullWindowID) as? [[String: Any]] else { return [] }
        return rows.map { row in
            Self(id: row[kCGWindowNumber as String] as? CGWindowID,
                 pid: row[kCGWindowOwnerPID as String] as? pid_t,
                 layer: row[kCGWindowLayer as String] as? CGWindowLevel,
                 bounds: bounds(of: row),
                 isVisible: (row[kCGWindowAlpha as String] as? Double ?? 1) > 0,
                 isOnscreen: row[kCGWindowIsOnscreen as String] as? Bool == true)
        }
    }
}

struct ProjectionWindowSnapshot {
    struct Display {
        let bounds: CGRect
        let frame: CGRect
        let visibleFrame: CGRect
    }

    let windows: [ProjectionWindow]
    let displays: [Display]

    init(windows: [ProjectionWindow]) {
        self.windows = windows
        displays = NSScreen.screens.compactMap { screen in
            guard let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID else { return nil }
            return Display(bounds: CGDisplayBounds(id), frame: screen.frame, visibleFrame: screen.visibleFrame)
        }
    }
}

/// Registration, timer and delivery belong to the main thread. Only the WindowServer read
/// runs on the worker. A slow read or a busy main run loop can never accumulate pending frames.
final class ProjectionWindowMonitor {
    static let shared = ProjectionWindowMonitor()
    private struct Observer {
        let interval: TimeInterval
        let windowID: () -> CGWindowID?
        let update: (ProjectionWindowSnapshot) -> Void
    }
    private let worker = DispatchQueue(label: "paneo.projection-window-info", qos: .userInitiated)
    private let read: (CGWindowID?) -> [ProjectionWindow]
    private var observers: [UUID: Observer] = [:]
    private var timer: Timer?
    private var sampling = false

    init(read: @escaping (CGWindowID?) -> [ProjectionWindow] = ProjectionWindow.read) {
        self.read = read
    }

    func observe(interval: TimeInterval, windowID: @escaping () -> CGWindowID? = { nil },
                 update: @escaping (ProjectionWindowSnapshot) -> Void) -> UUID {
        let id = UUID()
        observers[id] = Observer(interval: interval, windowID: windowID, update: update)
        schedule()
        return id
    }

    func remove(_ id: UUID) {
        observers.removeValue(forKey: id)
        schedule()
    }

    private func schedule() {
        let interval = observers.values.map(\.interval).min()
        guard timer?.timeInterval != interval else { return }
        timer?.invalidate()
        timer = nil
        guard let interval else { return }
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in self?.sample() }
        timer.tolerance = 0.01
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        sample()
    }

    private func sample() {
        guard !sampling, !observers.isEmpty else { return }
        sampling = true
        let ids = Array(observers.keys)
        // With only one size tracker, keep the cheaper single-window query after discovery.
        let windowID = observers.count == 1 ? observers.values.first?.windowID() : nil
        worker.async {
            let windows = self.read(windowID)
            DispatchQueue.main.async {
                self.sampling = false
                guard !self.observers.isEmpty else { return }
                let snapshot = ProjectionWindowSnapshot(windows: windows)
                // Removing or reattaching a control also invalidates an outstanding sample for it.
                for id in ids { self.observers[id]?.update(snapshot) }
            }
        }
    }
}
