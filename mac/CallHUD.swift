import AppKit
import SwiftUI

private final class CallHUDModel: ObservableObject {
    @Published var snapshot: AndroidCallSnapshot?
    @Published var phoneName: String = ""
    @Published var pendingAction: PhoneCallControlAction?
    @Published var silenced: Bool = false
    @Published var hovering: Bool = false

    var onAnswer: () -> Void = {}
    var onEnd: () -> Void = {}
    var onSilence: () -> Void = {}
    var onMirror: () -> Void = {}
    var onDismiss: () -> Void = {}
    var onHoverChanged: (Bool) -> Void = { _ in }
}

private struct CallCardView: View {
    @ObservedObject var model: CallHUDModel
    @State private var pulse = false

    var body: some View {
        Group {
            if let call = model.snapshot {
                switch call.phase {
                case .incoming:
                    incomingCard(call)
                case .dialing, .active:
                    activeCapsule(call)
                case .idle:
                    EmptyView()
                }
            }
        }
        .onHover { inside in
            model.hovering = inside
            model.onHoverChanged(inside)
        }
        .onAppear {
            withAnimation(.easeInOut(duration: 1.0).repeatForever(autoreverses: true)) {
                pulse = true
            }
        }
    }

    private func incomingCard(_ call: AndroidCallSnapshot) -> some View {
        let title = call.displayName ?? L("Unknown caller")
        let detail = callDetail(call)
        let busy = model.pendingAction != nil

        return VStack(alignment: .leading, spacing: 11) {
            HStack(alignment: .center, spacing: CapsuleHUDStyle.contentSpacing) {
                ZStack {
                    Circle()
                        .fill(Color.green.opacity(pulse ? 0.24 : 0.14))
                        .frame(width: CapsuleHUDStyle.iconBadgeSize, height: CapsuleHUDStyle.iconBadgeSize)
                        .scaleEffect(pulse ? 1.12 : 1.0)
                    Circle()
                        .fill(Color.green)
                        .frame(width: 28, height: 28)
                    Image(systemName: "phone.fill")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(.white)
                }
                .frame(width: CapsuleHUDStyle.iconBadgeSize, height: CapsuleHUDStyle.iconBadgeSize)
                .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 7) {
                        Text(title)
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .truncationMode(.tail)

                        CapsuleHUDStatusPill(text: L("Incoming call"), tint: .green)
                    }

                    Text(detail)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                CapsuleHUDDismissButton(
                    helpText: L("Hide banner without ending the call"),
                    accessibilityLabel: L("Hide"),
                    action: model.onDismiss
                )
            }

            HStack(spacing: 8) {
                Button(action: model.onEnd) {
                    HStack(spacing: 5) {
                        if model.pendingAction == .end {
                            ProgressView().controlSize(.mini).tint(.white)
                        } else {
                            Image(systemName: "phone.down.fill")
                                .font(.system(size: 11.5, weight: .semibold))
                        }
                        Text(L("Decline"))
                            .font(.system(size: 12.5, weight: .semibold))
                    }
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity, minHeight: 30)
                    .background(Capsule().fill(Color.red))
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .disabled(busy)

                Button(action: model.onAnswer) {
                    HStack(spacing: 5) {
                        if model.pendingAction == .accept {
                            ProgressView().controlSize(.mini).tint(.white)
                        } else {
                            Image(systemName: "phone.fill")
                                .font(.system(size: 11.5, weight: .semibold))
                        }
                        Text(L("Answer"))
                            .font(.system(size: 12.5, weight: .semibold))
                    }
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity, minHeight: 30)
                    .background(Capsule().fill(Color.green))
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .disabled(busy)

                CapsuleHUDActionCircleButton(
                    title: L("Silence ringer"),
                    symbol: model.silenced ? "bell.slash.fill" : "bell.slash",
                    tint: model.silenced ? .orange : .primary,
                    size: 30,
                    symbolSize: 12,
                    disabled: busy,
                    action: model.onSilence
                )

                CapsuleHUDActionCircleButton(
                    title: L("Cast screen"),
                    symbol: "display",
                    size: 30,
                    symbolSize: 12,
                    action: model.onMirror
                )
            }
        }
        .capsuleHUDSurface(
            width: 336,
            horizontalPadding: CapsuleHUDStyle.horizontalPadding,
            verticalPadding: 11
        )
    }

    private func activeCapsule(_ call: AndroidCallSnapshot) -> some View {
        let isDialing = call.phase == .dialing
        let title = call.displayName ?? L("Phone Call")
        let badgeColor: Color = isDialing ? .orange : .green
        let busy = model.pendingAction != nil

        return HStack(spacing: CapsuleHUDStyle.contentSpacing) {
            CapsuleHUDIconBadge(
                symbol: isDialing ? "phone.arrow.up.right.fill" : "phone.fill",
                tint: badgeColor,
                symbolSize: 13,
                pulsing: isDialing && pulse
            )

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 7) {
                    Text(title)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    if let connectedAt = call.connectedAt, call.phase == .active {
                        TimelineView(.periodic(from: connectedAt, by: 1.0)) { context in
                            let elapsed = AndroidCallFormatting.formatDuration(context.date.timeIntervalSince(connectedAt))
                            CapsuleHUDStatusPill(text: elapsed, tint: .green, monospacedDigits: true)
                        }
                    } else {
                        CapsuleHUDStatusPill(text: L("Calling…"), tint: .orange)
                    }
                }

                Text(callDetail(call))
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 6) {
                CapsuleHUDActionCircleButton(
                    title: L("Cast screen"),
                    symbol: "display",
                    action: model.onMirror
                )

                Button(action: model.onEnd) {
                    Group {
                        if model.pendingAction == .end {
                            ProgressView().controlSize(.mini).tint(.white)
                        } else {
                            Image(systemName: "phone.down.fill")
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(.white)
                        }
                    }
                    .frame(width: CapsuleHUDStyle.actionButtonSize, height: CapsuleHUDStyle.actionButtonSize)
                    .background(Circle().fill(Color.red))
                    .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .disabled(busy)
                .help(L("End call"))
                .accessibilityLabel(Text(L("End call")))

                CapsuleHUDDismissButton(
                    helpText: L("Hide banner without ending the call"),
                    accessibilityLabel: L("Hide"),
                    action: model.onDismiss
                )
            }
        }
        .capsuleHUDSurface(width: 336)
    }

    private func callDetail(_ call: AndroidCallSnapshot) -> String {
        var parts: [String] = []
        if let sub = call.subtitle, !sub.isEmpty {
            parts.append(sub)
        }
        if !model.phoneName.isEmpty, !parts.contains(model.phoneName) {
            parts.append(model.phoneName)
        }
        if parts.isEmpty {
            return L("Phone Call")
        }
        return parts.joined(separator: " · ")
    }
}

/// Non-activating top-center floating capsule (matching `SmsHUD` and `BatteryHUD`)
/// for incoming, outgoing, and active phone calls.
final class CallHUD {
    private let model = CallHUDModel()
    private var panel: CapsuleFloatingPanel?
    private var host: NSHostingView<CallCardView>?
    private var dismissedCallStartedAt: Date?
    private var isPreview = false
    private var previewDismissTimer: Timer?

    var onAnswer: () -> Void = {}
    var onEnd: () -> Void = {}
    var onSilence: () -> Void = {}
    var onMirror: () -> Void = {}

    init() {
        model.onAnswer = { [weak self] in self?.handleAnswer() }
        model.onEnd = { [weak self] in self?.handleEnd() }
        model.onSilence = { [weak self] in self?.handleSilence() }
        model.onMirror = { [weak self] in self?.handleMirror() }
        model.onDismiss = { [weak self] in self?.handleDismiss() }
        model.onHoverChanged = { [weak self] inside in self?.handleHover(inside) }
    }

    func update(
        snapshot: AndroidCallSnapshot?,
        phoneName: String,
        showActiveBar: Bool,
        avoidingFrames: [NSRect] = []
    ) {
        // Keep an active preview visible when an idle monitor update arrives.
        if isPreview && snapshot?.isActiveSession != true {
            return
        }

        if snapshot?.isActiveSession == true {
            isPreview = false
            previewDismissTimer?.invalidate()
            previewDismissTimer = nil
        }

        model.phoneName = phoneName

        guard let snapshot, snapshot.isActiveSession else {
            dismissedCallStartedAt = nil
            model.pendingAction = nil
            model.silenced = false
            hide(animated: true)
            return
        }

        // If the user toggled off active/outgoing bars, only display incoming calls.
        if snapshot.phase != .incoming && !showActiveBar {
            hide(animated: true)
            return
        }

        // Reset silenced/dismissed flags when a brand new call starts.
        if model.snapshot?.startedAt != snapshot.startedAt {
            model.silenced = false
            if dismissedCallStartedAt != snapshot.startedAt {
                dismissedCallStartedAt = nil
            }
        }
        if model.snapshot?.phase != snapshot.phase {
            model.pendingAction = nil
        }
        model.snapshot = snapshot

        if dismissedCallStartedAt == snapshot.startedAt {
            return
        }
        present(avoidingFrames: avoidingFrames)
    }

    func showPreview(
        _ snapshot: AndroidCallSnapshot,
        phoneName: String,
        avoidingFrames: [NSRect] = []
    ) {
        previewDismissTimer?.invalidate()
        previewDismissTimer = nil
        isPreview = true
        dismissedCallStartedAt = nil
        model.pendingAction = nil
        model.silenced = false
        model.phoneName = phoneName
        model.snapshot = snapshot

        present(avoidingFrames: avoidingFrames)
        schedulePreviewAutoDismiss(after: 10.0)
    }

    var visibleFrame: NSRect? {
        guard let panel, panel.isVisible, panel.alphaValue > 0.05 else { return nil }
        return panel.frame
    }

    func revealCurrentCall(avoidingFrames: [NSRect] = []) {
        dismissedCallStartedAt = nil
        guard let snapshot = model.snapshot, snapshot.isActiveSession else { return }
        present(avoidingFrames: avoidingFrames)
    }

    func setPendingAction(_ action: PhoneCallControlAction?) {
        model.pendingAction = action
    }

    func dismiss(animated: Bool = true) {
        previewDismissTimer?.invalidate()
        previewDismissTimer = nil
        isPreview = false
        dismissedCallStartedAt = nil
        model.pendingAction = nil
        model.silenced = false
        hide(animated: animated)
    }

    private func handleAnswer() {
        if isPreview {
            guard let current = model.snapshot else { return }
            let now = Date()
            model.silenced = false
            model.snapshot = AndroidCallSnapshot(
                phase: .active,
                displayName: current.displayName,
                subtitle: current.subtitle,
                number: current.number,
                startedAt: current.startedAt,
                connectedAt: now
            )
            present(avoidingFrames: [])
            schedulePreviewAutoDismiss(after: 8.0)
            return
        }
        onAnswer()
    }

    private func handleEnd() {
        if isPreview {
            dismiss(animated: true)
            return
        }
        onEnd()
    }

    private func handleSilence() {
        if isPreview {
            model.silenced.toggle()
            return
        }
        model.silenced = true
        onSilence()
    }

    private func handleMirror() {
        guard !isPreview else { return }
        onMirror()
    }

    private func handleDismiss() {
        if isPreview {
            dismiss(animated: true)
            return
        }
        dismissForCurrentCall()
    }

    private func dismissForCurrentCall() {
        dismissedCallStartedAt = model.snapshot?.startedAt
        hide(animated: true)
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

    private func hide(animated: Bool) {
        guard let panel, panel.isVisible else {
            if dismissedCallStartedAt == nil {
                model.snapshot = nil
            }
            return
        }
        CapsuleHUDLayout.dismiss(panel: panel, animated: animated) { [weak self] in
            if self?.dismissedCallStartedAt == nil {
                self?.model.snapshot = nil
            }
        }
    }

    private func ensurePanel() -> CapsuleFloatingPanel {
        if let panel { return panel }
        let view = NSHostingView(rootView: CallCardView(model: model))
        let panel = CapsuleFloatingPanel.make(
            contentRect: NSRect(x: 0, y: 0, width: 336, height: 100),
            contentView: view
        )
        self.host = view
        self.panel = panel
        return panel
    }

    private func schedulePreviewAutoDismiss(after delay: TimeInterval) {
        previewDismissTimer?.invalidate()
        guard isPreview, !model.hovering else { return }
        previewDismissTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            guard let self, self.isPreview else { return }
            self.dismiss(animated: true)
        }
    }

    private func handleHover(_ inside: Bool) {
        guard isPreview else { return }
        if inside {
            previewDismissTimer?.invalidate()
            previewDismissTimer = nil
        } else {
            schedulePreviewAutoDismiss(after: 2.5)
        }
    }
}
