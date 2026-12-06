import AppKit

enum ProjectionRecordingUIState: Equatable {
    case idle
    case starting
    case recording(elapsed: TimeInterval)
    case paused(elapsed: TimeInterval)
    case stopping

    var isActive: Bool {
        self != .idle
    }

    var isPaused: Bool {
        if case .paused = self { return true }
        return false
    }

    var elapsed: TimeInterval {
        switch self {
        case .recording(let seconds), .paused(let seconds): return max(0, seconds)
        case .idle, .starting, .stopping: return 0
        }
    }
}

/// Pure elapsed-time tracker that excludes paused intervals.
struct ProjectionRecordingTimer: Equatable {
    private(set) var accumulated: TimeInterval = 0
    private var segmentStart: TimeInterval?

    var isRunning: Bool { segmentStart != nil }

    mutating func start(at now: TimeInterval) {
        accumulated = 0
        segmentStart = now
    }

    mutating func pause(at now: TimeInterval) {
        guard let start = segmentStart else { return }
        accumulated += max(0, now - start)
        segmentStart = nil
    }

    mutating func resume(at now: TimeInterval) {
        guard segmentStart == nil else { return }
        segmentStart = now
    }

    mutating func reset() {
        accumulated = 0
        segmentStart = nil
    }

    func elapsed(at now: TimeInterval) -> TimeInterval {
        guard let start = segmentStart else { return accumulated }
        return accumulated + max(0, now - start)
    }

    static func format(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded(.down)))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        }
        return String(format: "%02d:%02d", minutes, secs)
    }
}

/// Pure layout computation for fitting title-bar controls to the left of the reset button
/// without encroaching on the standard macOS traffic-light buttons.
struct ProjectionTitleBarLayout: Equatable {
    static let buttonSize: CGFloat = 22
    static let controlSpacing: CGFloat = 4
    static let rightInset: CGFloat = 8
    static let trafficLightClearance: CGFloat = 76

    let showScreenshot: Bool
    let showTimer: Bool
    let showReset: Bool
    let totalWidth: CGFloat

    static func fit(targetWidth: CGFloat, isRecordingActive: Bool, hasReset: Bool,
                    pillWidthWithTimer: CGFloat, pillWidthCompact: CGFloat) -> Self? {
        let available = targetWidth - rightInset - trafficLightClearance
        guard available >= buttonSize else { return nil }

        let resetExtra: CGFloat = hasReset ? (controlSpacing + buttonSize) : 0

        if !isRecordingActive {
            let fullWidth = buttonSize + controlSpacing + buttonSize + resetExtra
            if fullWidth <= available {
                return Self(showScreenshot: true, showTimer: false, showReset: hasReset, totalWidth: fullWidth)
            }
            let recordAndReset = buttonSize + resetExtra
            if recordAndReset <= available {
                return Self(showScreenshot: false, showTimer: false, showReset: hasReset, totalWidth: recordAndReset)
            }
            if hasReset && buttonSize <= available {
                return Self(showScreenshot: false, showTimer: false, showReset: true, totalWidth: buttonSize)
            }
            return nil
        }

        // Priority while recording: keep Pause/Resume + Stop reachable first, then Timer, then Screenshot.
        let withAll = buttonSize + controlSpacing + pillWidthWithTimer + resetExtra
        if withAll <= available {
            return Self(showScreenshot: true, showTimer: true, showReset: hasReset, totalWidth: withAll)
        }
        let withoutScreenshot = pillWidthWithTimer + resetExtra
        if withoutScreenshot <= available {
            return Self(showScreenshot: false, showTimer: true, showReset: hasReset, totalWidth: withoutScreenshot)
        }
        let compactWithReset = pillWidthCompact + resetExtra
        if compactWithReset <= available {
            return Self(showScreenshot: false, showTimer: false, showReset: hasReset, totalWidth: compactWithReset)
        }
        if pillWidthCompact <= available {
            return Self(showScreenshot: false, showTimer: false, showReset: false, totalWidth: pillWidthCompact)
        }
        return nil
    }
}
