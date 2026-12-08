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
        HStack(spacing: CapsuleHUDStyle.contentSpacing) {
            CapsuleHUDIconBadge(
                symbol: iconSymbol,
                tint: accent,
                symbolSize: 14
            )

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 7) {
                    Text(L("{0}%", model.level))
                        .font(.system(size: 18, weight: .bold).monospacedDigit())
                        .foregroundStyle(.primary)
                        .lineLimit(1)

                    CapsuleHUDStatusPill(text: badgeText, tint: accent)
                }

                Text(subtitleText)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            CapsuleHUDDismissButton(action: model.onDismiss)
        }
        .capsuleHUDSurface(width: 336)
        .onHover { inside in
            model.hovering = inside
            model.onHoverChanged(inside)
        }
    }
}

/// Non-activating top-center floating capsule (matching `CallHUD` and `SmsHUD`)
/// that alerts the user when the connected phone's battery drops to or below
/// the configured threshold.
final class BatteryHUD {
    private let model = BatteryHUDModel()
    private var panel: CapsuleFloatingPanel?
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
        avoidingFrames: [NSRect] = []
    ) {
        dismissTimer?.invalidate()
        dismissTimer = nil
        model.level = level
        model.phoneName = phoneName

        present(avoidingFrames: avoidingFrames)
        scheduleAutoDismiss(after: 8.0)
    }

    func dismiss(animated: Bool = true) {
        dismissTimer?.invalidate()
        dismissTimer = nil
        guard let panel, panel.isVisible else { return }
        CapsuleHUDLayout.dismiss(panel: panel, animated: animated)
    }

    private func present(avoidingFrames: [NSRect]) {
        let panel = ensurePanel()
        guard let host else { return }
        host.layoutSubtreeIfNeeded()
        let fitting = host.fittingSize
        let size = NSSize(width: max(336, ceil(fitting.width)), height: max(56, ceil(fitting.height)))
        let wasVisible = panel.isVisible && panel.alphaValue > 0.05
        let frame = CapsuleHUDLayout.targetFrame(
            size: size,
            wasVisible: wasVisible,
            currentFrame: panel.frame,
            avoidingFrames: avoidingFrames
        )
        CapsuleHUDLayout.present(panel: panel, frame: frame, wasVisible: wasVisible)
    }

    private func ensurePanel() -> CapsuleFloatingPanel {
        if let panel { return panel }
        let view = NSHostingView(rootView: BatteryCardView(model: model))
        let panel = CapsuleFloatingPanel.make(
            contentRect: NSRect(x: 0, y: 0, width: 336, height: 60),
            contentView: view
        )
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
