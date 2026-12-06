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

/// Title-bar capture (screenshot + live recording with pause/resume/stop/timer) and optional
/// reset-size controls for an external, normally decorated scrcpy window.
/// Tracks the target window purely via WindowServer metadata (no Accessibility / Screen Recording permissions).
final class ProjectionTitleBarControls: NSObject {
    struct Handlers {
        var onScreenshot: () -> Void
        var onStartRecording: () -> Void
        var onPauseRecording: () -> Void
        var onResumeRecording: () -> Void
        var onStopRecording: () -> Void
        var onReset: (() -> Void)?
    }

    private struct Target: Equatable {
        let id: CGWindowID
        let pid: pid_t
    }

    private struct Placement {
        let frame: NSRect
        let level: NSWindow.Level
        let isImmediatelyAboveTarget: Bool
        let layout: ProjectionTitleBarLayout
    }

    private final class ControlPanel: NSPanel {
        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }
    }

    private final class TitleBarButton: NSButton {
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    }

    private final class RecordingPillView: NSView {
        let dotView = NSView()
        let timerLabel = NSTextField(labelWithString: "00:00")
        let divider = NSView()
        let pauseResumeButton = TitleBarButton()
        let stopButton = TitleBarButton()
        private let stack = NSStackView()
        private var pulsing = false

        var onPauseResume: () -> Void = {}
        var onStop: () -> Void = {}

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            wantsLayer = true
            layer?.cornerRadius = ProjectionTitleBarLayout.buttonSize / 2
            layer?.masksToBounds = true
            layer?.borderWidth = 0.5

            dotView.wantsLayer = true
            dotView.layer?.cornerRadius = 3
            dotView.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                dotView.widthAnchor.constraint(equalToConstant: 6),
                dotView.heightAnchor.constraint(equalToConstant: 6),
            ])

            timerLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)
            timerLabel.textColor = .labelColor
            timerLabel.lineBreakMode = .byClipping
            timerLabel.setContentHuggingPriority(.required, for: .horizontal)
            timerLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

            divider.wantsLayer = true
            divider.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                divider.widthAnchor.constraint(equalToConstant: 1),
                divider.heightAnchor.constraint(equalToConstant: 10),
            ])

            configurePillButton(pauseResumeButton, symbol: "pause.fill", pointSize: 9.5, tint: .labelColor)
            pauseResumeButton.target = self
            pauseResumeButton.action = #selector(pauseResumeClicked)

            configurePillButton(stopButton, symbol: "stop.fill", pointSize: 9.5, tint: .systemRed)
            stopButton.target = self
            stopButton.action = #selector(stopClicked)

            stack.orientation = .horizontal
            stack.alignment = .centerY
            stack.spacing = 4
            stack.edgeInsets = NSEdgeInsets(top: 0, left: 7, bottom: 0, right: 5)
            stack.translatesAutoresizingMaskIntoConstraints = false
            stack.addArrangedSubview(dotView)
            stack.addArrangedSubview(timerLabel)
            stack.addArrangedSubview(divider)
            stack.addArrangedSubview(pauseResumeButton)
            stack.addArrangedSubview(stopButton)

            addSubview(stack)
            NSLayoutConstraint.activate([
                stack.leadingAnchor.constraint(equalTo: leadingAnchor),
                stack.trailingAnchor.constraint(equalTo: trailingAnchor),
                stack.topAnchor.constraint(equalTo: topAnchor),
                stack.bottomAnchor.constraint(equalTo: bottomAnchor),
                heightAnchor.constraint(equalToConstant: ProjectionTitleBarLayout.buttonSize),
            ])

            updateColors()
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        private func configurePillButton(_ button: NSButton, symbol: String, pointSize: CGFloat, tint: NSColor) {
            button.title = ""
            button.isBordered = false
            button.bezelStyle = .regularSquare
            button.imagePosition = .imageOnly
            button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: pointSize, weight: .semibold))
            button.contentTintColor = tint
            button.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                button.widthAnchor.constraint(equalToConstant: 16),
                button.heightAnchor.constraint(equalToConstant: 18),
            ])
        }

        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            updateColors()
        }

        private func updateColors() {
            let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            layer?.backgroundColor = (dark
                ? NSColor.white.withAlphaComponent(0.11)
                : NSColor.black.withAlphaComponent(0.07)).cgColor
            layer?.borderColor = (dark
                ? NSColor.white.withAlphaComponent(0.16)
                : NSColor.black.withAlphaComponent(0.12)).cgColor
            divider.layer?.backgroundColor = NSColor.separatorColor.cgColor
        }

        func apply(state: ProjectionRecordingUIState, showTimer: Bool) {
            let formatted = ProjectionRecordingTimer.format(state.elapsed)
            if timerLabel.stringValue != formatted {
                timerLabel.stringValue = formatted
            }
            timerLabel.isHidden = !showTimer

            switch state {
            case .recording:
                dotView.layer?.backgroundColor = NSColor.systemRed.cgColor
                setPulsing(true)
                pauseResumeButton.image = NSImage(systemSymbolName: "pause.fill", accessibilityDescription: nil)?
                    .withSymbolConfiguration(.init(pointSize: 9.5, weight: .semibold))
                pauseResumeButton.toolTip = L("Pause Recording")
                pauseResumeButton.setAccessibilityLabel(L("Pause Recording"))
                pauseResumeButton.isEnabled = true
                stopButton.toolTip = L("Stop Recording")
                stopButton.setAccessibilityLabel(L("Stop Recording"))
                stopButton.isEnabled = true
            case .paused:
                dotView.layer?.backgroundColor = NSColor.systemOrange.cgColor
                setPulsing(false)
                pauseResumeButton.image = NSImage(systemSymbolName: "play.fill", accessibilityDescription: nil)?
                    .withSymbolConfiguration(.init(pointSize: 9.5, weight: .semibold))
                pauseResumeButton.toolTip = L("Resume Recording")
                pauseResumeButton.setAccessibilityLabel(L("Resume Recording"))
                pauseResumeButton.isEnabled = true
                stopButton.toolTip = L("Stop Recording")
                stopButton.setAccessibilityLabel(L("Stop Recording"))
                stopButton.isEnabled = true
            case .starting, .stopping:
                dotView.layer?.backgroundColor = NSColor.secondaryLabelColor.cgColor
                setPulsing(false)
                pauseResumeButton.isEnabled = false
                stopButton.isEnabled = false
            case .idle:
                setPulsing(false)
            }
        }

        private func setPulsing(_ active: Bool) {
            guard pulsing != active else { return }
            pulsing = active
            dotView.layer?.removeAnimation(forKey: "pulse")
            dotView.layer?.opacity = 1
            guard active, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
            let anim = CABasicAnimation(keyPath: "opacity")
            anim.fromValue = 1.0
            anim.toValue = 0.28
            anim.duration = 0.75
            anim.autoreverses = true
            anim.repeatCount = .infinity
            dotView.layer?.add(anim, forKey: "pulse")
        }

        func measuredWidth(showTimer: Bool) -> CGFloat {
            let previous = timerLabel.isHidden
            timerLabel.isHidden = !showTimer
            layoutSubtreeIfNeeded()
            let width = ceil(fittingSize.width)
            timerLabel.isHidden = previous
            return max(width, showTimer ? 94 : 56)
        }

        @objc private func pauseResumeClicked() { onPauseResume() }
        @objc private func stopClicked() { onStop() }
    }

    private static let titleBarHeight = NSWindow.frameRect(
        forContentRect: .zero, styleMask: [.titled, .closable, .miniaturizable, .resizable]
    ).height

    private let panel: ControlPanel
    private let stack: NSStackView
    private let screenshotButton: TitleBarButton
    private let recordButton: TitleBarButton
    private let recordingPill: RecordingPillView
    private let resetButton: TitleBarButton?
    private let handlers: Handlers
    private let canScreenshot: Bool
    private let canRecord: Bool

    private var target: Target?
    private var observation: UUID?
    private var lastSnapshot: ProjectionWindowSnapshot?
    private var recordingState: ProjectionRecordingUIState = .idle
    private var screenshotBusy = false
    private var screenshotFlashToken = 0

    init(canScreenshot: Bool, canRecord: Bool, handlers: Handlers) {
        self.canScreenshot = canScreenshot
        self.canRecord = canRecord
        self.handlers = handlers

        let initialRect = NSRect(x: 0, y: 0, width: 74, height: ProjectionTitleBarLayout.buttonSize)
        panel = ControlPanel(contentRect: initialRect, styleMask: [.borderless, .nonactivatingPanel],
                             backing: .buffered, defer: false)
        stack = NSStackView()
        screenshotButton = TitleBarButton()
        recordButton = TitleBarButton()
        recordingPill = RecordingPillView()
        resetButton = handlers.onReset != nil ? TitleBarButton() : nil
        super.init()

        panel.animationBehavior = .none
        panel.collectionBehavior = [.canJoinAllSpaces, .transient, .ignoresCycle, .fullScreenNone]
        panel.isExcludedFromWindowsMenu = true
        panel.hidesOnDeactivate = false
        panel.isFloatingPanel = false
        panel.isMovable = false
        panel.hasShadow = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.ignoresMouseEvents = true

        configureIconButton(screenshotButton, symbol: "camera", label: L("Take Screenshot"))
        screenshotButton.isEnabled = canScreenshot
        if !canScreenshot {
            screenshotButton.toolTip = L("Screenshots from the title bar require Paneo’s built-in scrcpy.")
        }
        screenshotButton.target = self
        screenshotButton.action = #selector(screenshotPressed)

        configureIconButton(recordButton, symbol: "record.circle", label: L("Start Recording"))
        recordButton.isEnabled = canRecord
        if !canRecord {
            recordButton.toolTip = L("Recording from the title bar requires Paneo’s built-in scrcpy.")
        }
        recordButton.target = self
        recordButton.action = #selector(recordPressed)

        recordingPill.isHidden = true
        recordingPill.onPauseResume = { [weak self] in self?.pauseResumePressed() }
        recordingPill.onStop = { [weak self] in self?.stopPressed() }

        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = ProjectionTitleBarLayout.controlSpacing
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(screenshotButton)
        stack.addArrangedSubview(recordButton)
        stack.addArrangedSubview(recordingPill)

        if let resetButton {
            configureIconButton(resetButton, symbol: "arrow.counterclockwise", label: L("Reset to Default Size"))
            resetButton.target = self
            resetButton.action = #selector(resetPressed)
            stack.addArrangedSubview(resetButton)
        }

        if let contentView = panel.contentView {
            contentView.addSubview(stack)
            NSLayoutConstraint.activate([
                stack.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
                stack.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
                stack.heightAnchor.constraint(equalToConstant: ProjectionTitleBarLayout.buttonSize),
            ])
        }
    }

    private func configureIconButton(_ button: NSButton, symbol: String, label: String) {
        button.title = ""
        button.bezelStyle = .accessoryBarAction
        button.imagePosition = .imageOnly
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 13, weight: .medium))
        button.toolTip = label
        button.setAccessibilityLabel(label)
        button.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            button.widthAnchor.constraint(equalToConstant: ProjectionTitleBarLayout.buttonSize),
            button.heightAnchor.constraint(equalToConstant: ProjectionTitleBarLayout.buttonSize),
        ])
    }

    /// Follow this exact WindowServer window and its owner; another scrcpy window cannot take its place.
    func attach(to windowID: CGWindowID, ownerPID: pid_t) {
        let newTarget = Target(id: windowID, pid: ownerPID)
        guard newTarget != target else { return }
        detach()
        guard windowID != kCGNullWindowID, ownerPID > 0 else { return }
        target = newTarget
        observation = ProjectionWindowMonitor.shared.observe(interval: 0.05) { [weak self] snapshot in
            self?.refresh(snapshot)
        }
    }

    func detach() {
        if let observation { ProjectionWindowMonitor.shared.remove(observation) }
        observation = nil
        target = nil
        lastSnapshot = nil
        hide()
    }

    deinit {
        if let observation { ProjectionWindowMonitor.shared.remove(observation) }
        panel.orderOut(nil)
    }

    var attachedWindowID: CGWindowID? { target?.id }

    func setRecordingState(_ state: ProjectionRecordingUIState) {
        guard recordingState != state else { return }
        recordingState = state
        updateResetEnabledState()
        if let lastSnapshot {
            refresh(lastSnapshot)
        }
    }

    func setScreenshotBusy(_ busy: Bool) {
        screenshotBusy = busy
        screenshotButton.isEnabled = canScreenshot && !busy
    }

    func flashScreenshotSuccess() {
        screenshotFlashToken += 1
        let token = screenshotFlashToken
        screenshotButton.image = NSImage(systemSymbolName: "checkmark", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 12.5, weight: .semibold))
        screenshotButton.contentTintColor = .systemGreen
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.85) { [weak self] in
            guard let self, self.screenshotFlashToken == token else { return }
            self.screenshotButton.image = NSImage(systemSymbolName: "camera", accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 13, weight: .medium))
            self.screenshotButton.contentTintColor = nil
        }
    }

    private func updateResetEnabledState() {
        guard let resetButton else { return }
        let blocked = recordingState.isActive
        resetButton.isEnabled = !blocked
        resetButton.toolTip = blocked
            ? L("Stop recording before resetting window size")
            : L("Reset to Default Size")
    }

    private func hide() {
        panel.ignoresMouseEvents = true
        if panel.isVisible { panel.orderOut(nil) }
    }

    private func applyLayout(_ layout: ProjectionTitleBarLayout) {
        screenshotButton.isHidden = !layout.showScreenshot
        recordButton.isHidden = recordingState.isActive
        recordingPill.isHidden = !recordingState.isActive
        if recordingState.isActive {
            recordingPill.apply(state: recordingState, showTimer: layout.showTimer)
        }
        resetButton?.isHidden = !layout.showReset
    }

    private func refresh(_ snapshot: ProjectionWindowSnapshot) {
        lastSnapshot = snapshot
        guard let target, let placement = placement(for: target, in: snapshot) else {
            hide()
            return
        }
        applyLayout(placement.layout)
        if panel.frame != placement.frame { panel.setFrame(placement.frame, display: true) }
        if panel.level != placement.level { panel.level = placement.level }
        if !panel.isVisible || !placement.isImmediatelyAboveTarget {
            panel.order(.above, relativeTo: Int(target.id))
        }
        panel.ignoresMouseEvents = false
    }

    private func verifyClickable() -> Bool {
        let snapshot = ProjectionWindowSnapshot(windows: ProjectionWindow.read(nil))
        guard panel.isVisible, let target, let placement = placement(for: target, in: snapshot),
              panel.frame == placement.frame else {
            refresh(snapshot)
            return false
        }
        return true
    }

    @objc private func screenshotPressed() {
        guard canScreenshot, !screenshotBusy, verifyClickable() else { return }
        handlers.onScreenshot()
    }

    @objc private func recordPressed() {
        guard canRecord, recordingState == .idle, verifyClickable() else { return }
        handlers.onStartRecording()
    }

    private func pauseResumePressed() {
        guard verifyClickable() else { return }
        switch recordingState {
        case .recording: handlers.onPauseRecording()
        case .paused: handlers.onResumeRecording()
        default: break
        }
    }

    private func stopPressed() {
        guard recordingState.isActive, verifyClickable() else { return }
        handlers.onStopRecording()
    }

    @objc private func resetPressed() {
        guard !recordingState.isActive, verifyClickable() else { return }
        handlers.onReset?()
    }

    private func placement(for target: Target, in snapshot: ProjectionWindowSnapshot) -> Placement? {
        let windows = snapshot.windows
        guard let targetIndex = windows.firstIndex(where: { $0.id == target.id }) else { return nil }
        let window = windows[targetIndex]
        guard window.pid == target.pid, window.isVisible, window.isProjectionLayer,
              let layer = window.layer, let targetBounds = window.bounds, targetBounds.width >= 96,
              targetBounds.height > Self.titleBarHeight else { return nil }

        let pillWithTimer: CGFloat
        let pillCompact: CGFloat
        if recordingState.isActive {
            recordingPill.apply(state: recordingState, showTimer: true)
            pillWithTimer = recordingPill.measuredWidth(showTimer: true)
            pillCompact = recordingPill.measuredWidth(showTimer: false)
        } else {
            pillWithTimer = 0
            pillCompact = 0
        }

        guard let layout = ProjectionTitleBarLayout.fit(
            targetWidth: targetBounds.width,
            isRecordingActive: recordingState.isActive,
            hasReset: resetButton != nil,
            pillWidthWithTimer: pillWithTimer,
            pillWidthCompact: pillCompact
        ) else { return nil }

        let controlBounds = CGRect(
            x: (targetBounds.maxX - ProjectionTitleBarLayout.rightInset - layout.totalWidth).rounded(),
            y: (targetBounds.minY + (Self.titleBarHeight - ProjectionTitleBarLayout.buttonSize) / 2).rounded(),
            width: layout.totalWidth,
            height: ProjectionTitleBarLayout.buttonSize
        )
        let displays = snapshot.displays
        // Native and SDL fullscreen windows have no title bar.
        guard !displays.contains(where: { $0.bounds == targetBounds }),
              let frame = Self.appKitFrame(for: controlBounds, on: displays) else { return nil }

        let panelID = CGWindowID(exactly: panel.windowNumber)
        let aboveTarget = windows[..<targetIndex]
        guard !aboveTarget.contains(where: { candidate in
            guard candidate.id != panelID, candidate.isVisible,
                  let bounds = candidate.bounds, bounds.intersects(controlBounds) else { return false }
            if candidate.layer == CGWindowLevelForKey(.dockWindow),
               displays.contains(where: { $0.bounds == bounds }),
               let pid = candidate.pid,
               NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == "com.apple.dock" { return false }
            return true
        }) else { return nil }

        return Placement(
            frame: frame,
            level: NSWindow.Level(rawValue: Int(layer)),
            isImmediatelyAboveTarget: aboveTarget.last?.id == panelID && panelID != nil,
            layout: layout
        )
    }

    private static func appKitFrame(for bounds: CGRect, on displays: [ProjectionWindowSnapshot.Display]) -> NSRect? {
        for screen in displays where screen.bounds.contains(bounds) {
            let displayBounds = screen.bounds
            let frame = NSRect(x: screen.frame.minX + bounds.minX - displayBounds.minX,
                               y: screen.frame.maxY - (bounds.maxY - displayBounds.minY),
                               width: bounds.width, height: bounds.height)
            if screen.visibleFrame.contains(frame) { return frame }
        }
        return nil
    }
}
