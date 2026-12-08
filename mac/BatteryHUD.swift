import AppKit
import SwiftUI

/// Tracks per-device discharge cycles so a low-battery reminder fires once
/// when an unplugged phone drops to or below the configured threshold, and
/// resets automatically once the phone is plugged in or charges above the threshold.
struct LowBatteryAlertTracker {
    enum Action: Equatable {
        case none
        case show(level: Int)
        case dismiss
    }

    private(set) var trackedProfileID: UUID?
    private(set) var alertedInCurrentCycle = false

    mutating func reset() {
        trackedProfileID = nil
        alertedInCurrentCycle = false
    }

    mutating func evaluate(
        profileID: UUID?,
        battery: AndroidBattery?,
        enabled: Bool,
        threshold: Int
    ) -> Action {
        let clamped = AlertSettings.clampedThreshold(threshold)
        guard enabled, let profileID else {
            let hadState = trackedProfileID != nil || alertedInCurrentCycle
            reset()
            return hadState ? .dismiss : .none
        }

        if trackedProfileID != profileID {
            trackedProfileID = profileID
            alertedInCurrentCycle = false
        }

        guard let battery else {
            return .none
        }

        if battery.isCharging || battery.isPlugged {
            let wasAlerted = alertedInCurrentCycle
            alertedInCurrentCycle = false
            return wasAlerted ? .dismiss : .none
        }

        if battery.level > clamped {
            let wasAlerted = alertedInCurrentCycle
            alertedInCurrentCycle = false
            return wasAlerted ? .dismiss : .none
        }

        guard !alertedInCurrentCycle else {
            return .none
        }
        alertedInCurrentCycle = true
        return .show(level: battery.level)
    }
}

private final class BatteryHUDModel: ObservableObject {
    @Published var level: Int = 20
    @Published var phoneName: String = ""
    @Published var hovering: Bool = false

    var onDismiss: () -> Void = {}
    var onHoverChanged: (Bool) -> Void = { _ in }
}

private struct BatteryBackdropView: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .hudWindow
        view.blendingMode = .behindWindow
        view.state = .active
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}

private struct BatteryDismissButton: View {
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 28, height: 28)
                .background(
                    Circle().fill(Color.primary.opacity(hovered ? 0.14 : 0.08))
                )
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(L("Dismiss"))
        .accessibilityLabel(Text(L("Dismiss")))
        .onHover { hovered = $0 }
    }
}

private struct BatteryCardView: View {
    @ObservedObject var model: BatteryHUDModel

    private var isCritical: Bool { model.level <= 10 }
    private var accent: Color { isCritical ? .red : .orange }
    private var iconSymbol: String { isCritical ? "battery.0" : "battery.25" }
    private var badgeText: String { isCritical ? L("Critically Low") : L("Low Battery") }
    private var subtitleText: String {
        model.phoneName.isEmpty ? L("Plug in to charge") : L("{0} · Plug in to charge", model.phoneName)
    }

    var body: some View {
        HStack(spacing: 11) {
            ZStack {
                Circle()
                    .fill(accent.opacity(0.16))
                    .frame(width: 34, height: 34)
                Image(systemName: iconSymbol)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(accent)
            }
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 7) {
                    Text(L("{0}%", model.level))
                        .font(.system(size: 17, weight: .bold).monospacedDigit())
                        .foregroundStyle(.primary)
                        .lineLimit(1)

                    Text(badgeText)
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(accent)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(accent.opacity(0.14)))
                }

                Text(subtitleText)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .frame(maxWidth: 230, alignment: .leading)

            Spacer(minLength: 4)

            BatteryDismissButton(action: model.onDismiss)
        }
        .padding(.leading, 11)
        .padding(.trailing, 10)
        .padding(.vertical, 9)
        .background {
            BatteryBackdropView()
                .clipShape(Capsule())
        }
        .overlay {
            Capsule()
                .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.5)
        }
        .shadow(color: Color.black.opacity(0.22), radius: 14, x: 0, y: 6)
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .onHover { inside in
            model.hovering = inside
            model.onHoverChanged(inside)
        }
    }
}

private final class BatteryFloatingPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Non-activating top-center floating capsule (matching `CallHUD` and `SmsHUD`)
/// that alerts the user when the connected phone's battery drops to or below
/// the configured threshold.
final class BatteryHUD {
    private let model = BatteryHUDModel()
    private var panel: BatteryFloatingPanel?
    private var host: NSHostingView<BatteryCardView>?
    private var dismissTimer: Timer?

    var visibleFrame: NSRect? {
        guard let panel, panel.isVisible, panel.alphaValue > 0.05 else { return nil }
        return panel.frame
    }

    init() {
        model.onDismiss = { [weak self] in self?.dismiss(animated: true) }
        model.onHoverChanged = { [weak self] inside in self?.handleHover(inside) }
    }

    func show(
        level: Int,
        phoneName: String,
        avoidingTopFrame: NSRect? = nil
    ) {
        dismissTimer?.invalidate()
        dismissTimer = nil
        model.level = level
        model.phoneName = phoneName

        present(avoidingTopFrame: avoidingTopFrame)
        scheduleAutoDismiss(after: 8.0)
    }

    func dismiss(animated: Bool = true) {
        dismissTimer?.invalidate()
        dismissTimer = nil
        guard let panel, panel.isVisible else { return }
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if animated && !reduceMotion {
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.16
                ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
                panel.animator().alphaValue = 0
            }, completionHandler: { [weak panel] in
                guard let panel, panel.alphaValue <= 0.01 else { return }
                panel.orderOut(nil)
            })
        } else {
            panel.orderOut(nil)
        }
    }

    private func present(avoidingTopFrame: NSRect?) {
        let panel = ensurePanel()
        guard let host else { return }
        host.layoutSubtreeIfNeeded()
        let size = host.fittingSize
        let width = max(310, ceil(size.width))
        let height = max(56, ceil(size.height))

        let wasVisible = panel.isVisible && panel.alphaValue > 0.05
        let origin: NSPoint
        if wasVisible {
            let current = panel.frame
            origin = NSPoint(
                x: floor(current.midX - width / 2),
                y: floor(current.maxY - height)
            )
        } else {
            let screen = NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) }
                ?? NSScreen.main ?? NSScreen.screens.first
            let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
            var y = floor(visible.maxY - height - 10)
            if let avoiding = avoidingTopFrame, visible.intersects(avoiding) {
                let candidateY = floor(avoiding.minY - height - 10)
                if candidateY >= visible.minY + 16 {
                    y = candidateY
                }
            }
            origin = NSPoint(
                x: floor(visible.midX - width / 2),
                y: y
            )
        }
        let frame = NSRect(origin: origin, size: NSSize(width: width, height: height))

        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if wasVisible {
            if reduceMotion {
                panel.setFrame(frame, display: true)
            } else {
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.18
                    ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                    panel.animator().setFrame(frame, display: true)
                }
            }
            panel.orderFrontRegardless()
        } else if !reduceMotion {
            let startFrame = frame.offsetBy(dx: 0, dy: 10)
            panel.setFrame(startFrame, display: false)
            panel.alphaValue = 0
            panel.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.22
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                panel.animator().alphaValue = 1
                panel.animator().setFrame(frame, display: true)
            }
        } else {
            panel.setFrame(frame, display: true)
            panel.alphaValue = 1
            panel.orderFrontRegardless()
        }
    }

    private func ensurePanel() -> BatteryFloatingPanel {
        if let panel { return panel }
        let view = NSHostingView(rootView: BatteryCardView(model: model))
        let panel = BatteryFloatingPanel(
            contentRect: NSRect(x: 0, y: 0, width: 330, height: 64),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .transient, .ignoresCycle, .fullScreenAuxiliary]
        panel.isExcludedFromWindowsMenu = true
        panel.hidesOnDeactivate = false
        panel.isFloatingPanel = true
        panel.isMovable = true
        panel.isMovableByWindowBackground = true
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.contentView = view
        self.host = view
        self.panel = panel
        return panel
    }

    private func scheduleAutoDismiss(after delay: TimeInterval) {
        dismissTimer?.invalidate()
        guard !model.hovering else { return }
        dismissTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            self?.dismiss(animated: true)
        }
    }

    private func handleHover(_ inside: Bool) {
        if inside {
            dismissTimer?.invalidate()
            dismissTimer = nil
        } else {
            scheduleAutoDismiss(after: 2.5)
        }
    }
}
