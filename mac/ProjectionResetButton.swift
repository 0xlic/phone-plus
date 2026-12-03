import AppKit

/// A title-bar reset control for an external, normally decorated scrcpy window.
/// This has no access to scrcpy's view hierarchy; all tracking uses WindowServer metadata.
/// Create, attach and detach on the main thread, and retain for the lifetime of the projection.
final class ProjectionResetButton: NSObject {
    private struct Target: Equatable {
        let id: CGWindowID
        let pid: pid_t
    }

    private struct Placement {
        let frame: NSRect
        let level: NSWindow.Level
        let isImmediatelyAboveTarget: Bool
    }

    private final class ResetPanel: NSPanel {
        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }
    }

    private final class ResetControl: NSButton {
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    }

    private static let buttonSize: CGFloat = 22
    private static let rightInset: CGFloat = 8
    private static let titleBarHeight = NSWindow.frameRect(
        forContentRect: .zero, styleMask: [.titled, .closable, .miniaturizable, .resizable]
    ).height

    private let panel: ResetPanel
    private let onReset: () -> Void
    private var target: Target?
    private var observation: UUID?

    init(accessibilityLabel: String = "Reset to Default Size", onReset: @escaping () -> Void) {
        self.onReset = onReset
        let rect = NSRect(x: 0, y: 0, width: Self.buttonSize, height: Self.buttonSize)
        panel = ResetPanel(contentRect: rect, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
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

        let button = ResetControl(frame: rect)
        button.title = ""
        button.bezelStyle = .accessoryBarAction
        button.imagePosition = .imageOnly
        button.image = NSImage(systemSymbolName: "arrow.counterclockwise", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 13, weight: .medium))
        button.toolTip = accessibilityLabel
        button.setAccessibilityLabel(accessibilityLabel)
        button.target = self
        button.action = #selector(resetPressed)
        panel.contentView?.addSubview(button)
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
        hide()
    }

    deinit {
        if let observation { ProjectionWindowMonitor.shared.remove(observation) }
        panel.orderOut(nil)
    }

    private func hide() {
        panel.ignoresMouseEvents = true
        if panel.isVisible { panel.orderOut(nil) }
    }

    private func refresh(_ snapshot: ProjectionWindowSnapshot) {
        guard let target, let placement = placement(for: target, in: snapshot) else {
            hide()
            return
        }
        if panel.frame != placement.frame { panel.setFrame(placement.frame, display: true) }
        if panel.level != placement.level { panel.level = placement.level }
        // Position relative to the external window, not permanently above the whole app stack.
        if !panel.isVisible || !placement.isImmediatelyAboveTarget {
            panel.order(.above, relativeTo: Int(target.id))
        }
        panel.ignoresMouseEvents = false
    }

    @objc private func resetPressed() {
        // The projection may have closed, moved, changed Spaces, or been covered since the last tick.
        let snapshot = ProjectionWindowSnapshot(windows: ProjectionWindow.read(nil))
        guard panel.isVisible, let target, let placement = placement(for: target, in: snapshot),
              panel.frame == placement.frame else {
            refresh(snapshot)
            return
        }
        onReset()
    }

    private func placement(for target: Target, in snapshot: ProjectionWindowSnapshot) -> Placement? {
        let windows = snapshot.windows
        guard let targetIndex = windows.firstIndex(where: { $0.id == target.id }) else { return nil }
        let window = windows[targetIndex]
        guard window.pid == target.pid, window.isVisible, window.isProjectionLayer,
              let layer = window.layer, let targetBounds = window.bounds, targetBounds.width >= 96,
              targetBounds.height > Self.titleBarHeight else { return nil }

        // Core Graphics uses a top-left origin. Keep the control inside the normal title bar,
        // clear of the rounded top-right corner and the title bar's upper resize border.
        let buttonBounds = CGRect(x: (targetBounds.maxX - Self.rightInset - Self.buttonSize).rounded(),
                                  y: (targetBounds.minY + (Self.titleBarHeight - Self.buttonSize) / 2).rounded(),
                                  width: Self.buttonSize, height: Self.buttonSize)
        let displays = snapshot.displays
        // Native and SDL fullscreen windows have no title bar.
        guard !displays.contains(where: { $0.bounds == targetBounds }),
              let frame = Self.appKitFrame(for: buttonBounds, on: displays) else { return nil }

        let panelID = CGWindowID(exactly: panel.windowNumber)
        let aboveTarget = windows[..<targetIndex]
        // The list is front to back. Hide rather than leaving even a partly covered button.
        // WindowServer gives bounds, not per-pixel transparency. The Dock has a transparent
        // display-sized window at alpha 1; don't let it suppress every reset button.
        guard !aboveTarget.contains(where: { candidate in
            guard candidate.id != panelID, candidate.isVisible,
                  let bounds = candidate.bounds, bounds.intersects(buttonBounds) else { return false }
            if candidate.layer == CGWindowLevelForKey(.dockWindow),
               displays.contains(where: { $0.bounds == bounds }),
               let pid = candidate.pid,
               NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == "com.apple.dock" { return false }
            return true
        }) else { return nil }
        return Placement(frame: frame, level: NSWindow.Level(rawValue: Int(layer)),
                         isImmediatelyAboveTarget: aboveTarget.last?.id == panelID && panelID != nil)
    }

    private static func appKitFrame(for buttonBounds: CGRect, on displays: [ProjectionWindowSnapshot.Display]) -> NSRect? {
        for screen in displays where screen.bounds.contains(buttonBounds) {
            let bounds = screen.bounds
            // Convert in the screen that owns the whole button. This also handles displays
            // above or below the primary and mixed Retina/non-Retina layouts (both use points).
            let frame = NSRect(x: screen.frame.minX + buttonBounds.minX - bounds.minX,
                               y: screen.frame.maxY - (buttonBounds.maxY - bounds.minY),
                               width: buttonBounds.width, height: buttonBounds.height)
            if screen.visibleFrame.contains(frame) { return frame }
        }
        // Never leave a partially visible control at a display edge or under the menu bar/Dock.
        return nil
    }
}
