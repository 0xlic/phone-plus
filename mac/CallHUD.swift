import AppKit
import SwiftUI

private final class CallHUDModel: ObservableObject {
    @Published var snapshot: AndroidCallSnapshot?
    @Published var phoneName: String = ""
    @Published var pendingAction: PhoneCallControlAction?
    @Published var silenced: Bool = false

    var onAnswer: () -> Void = {}
    var onEnd: () -> Void = {}
    var onSilence: () -> Void = {}
    var onMirror: () -> Void = {}
    var onDismiss: () -> Void = {}
}

private struct CallBackdropView: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .hudWindow
        view.blendingMode = .behindWindow
        view.state = .active
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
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
        .onAppear {
            withAnimation(.easeInOut(duration: 1.0).repeatForever(autoreverses: true)) {
                pulse = true
            }
        }
    }

    private func incomingCard(_ call: AndroidCallSnapshot) -> some View {
        let title = call.displayName ?? L("Unknown caller")
        let detail = incomingDetail(call)
        let busy = model.pendingAction != nil

        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 11) {
                ZStack {
                    Circle()
                        .fill(Color.green.opacity(pulse ? 0.24 : 0.12))
                        .frame(width: 40, height: 40)
                    Circle()
                        .fill(Color.green)
                        .frame(width: 30, height: 30)
                    Image(systemName: "phone.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white)
                }
                .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 14, weight: .semibold))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Text(detail)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }

                Spacer(minLength: 4)

                Button(action: model.onDismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 22, height: 22)
                        .background(Circle().fill(Color.primary.opacity(0.08)))
                }
                .buttonStyle(.plain)
                .help(L("Hide banner without ending the call"))
                .accessibilityLabel(Text(L("Hide")))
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

                Button(action: model.onSilence) {
                    Image(systemName: model.silenced ? "bell.slash.fill" : "bell.slash")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(model.silenced ? .orange : .primary)
                        .frame(width: 30, height: 30)
                        .background(Circle().fill(Color.primary.opacity(0.09)))
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .disabled(busy)
                .help(L("Silence ringer"))
                .accessibilityLabel(Text(L("Silence ringer")))

                Button(action: model.onMirror) {
                    Image(systemName: "display")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.primary)
                        .frame(width: 30, height: 30)
                        .background(Circle().fill(Color.primary.opacity(0.09)))
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help(L("Cast screen"))
                .accessibilityLabel(Text(L("Cast screen")))
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(width: 336)
        .background(
            CallBackdropView()
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.75)
        )
    }

    private func activeCapsule(_ call: AndroidCallSnapshot) -> some View {
        let isDialing = call.phase == .dialing
        let title = call.displayName ?? L("Phone Call")
        let badgeColor: Color = isDialing ? .orange : .green
        let busy = model.pendingAction != nil

        return HStack(spacing: 10) {
            ZStack {
                Circle()
                    .fill(badgeColor.opacity(isDialing && pulse ? 0.24 : 0.16))
                    .frame(width: 32, height: 32)
                Image(systemName: isDialing ? "phone.arrow.up.right.fill" : "phone.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(badgeColor)
            }
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.tail)
                if let connectedAt = call.connectedAt, call.phase == .active {
                    TimelineView(.periodic(from: connectedAt, by: 1.0)) { context in
                        let elapsed = AndroidCallFormatting.formatDuration(context.date.timeIntervalSince(connectedAt))
                        Text(activeDetail(elapsed: elapsed, subtitle: call.subtitle))
                            .font(.system(size: 11.5).monospacedDigit())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                } else {
                    Text(dialingDetail(subtitle: call.subtitle))
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 4)

            Button(action: model.onMirror) {
                Image(systemName: "display")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.primary)
                    .frame(width: 28, height: 28)
                    .background(Circle().fill(Color.primary.opacity(0.09)))
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .help(L("Cast screen"))
            .accessibilityLabel(Text(L("Cast screen")))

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
                .frame(width: 30, height: 30)
                .background(Circle().fill(Color.red))
                .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .disabled(busy)
            .help(L("End call"))
            .accessibilityLabel(Text(L("End call")))

            Button(action: model.onDismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 20, height: 20)
                    .background(Circle().fill(Color.primary.opacity(0.07)))
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .help(L("Hide banner without ending the call"))
            .accessibilityLabel(Text(L("Hide")))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(width: 320)
        .background(
            CallBackdropView()
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.75)
        )
    }

    private func incomingDetail(_ call: AndroidCallSnapshot) -> String {
        var parts: [String] = []
        if let sub = call.subtitle, !sub.isEmpty {
            parts.append(sub)
        } else {
            parts.append(L("Incoming call"))
        }
        if !model.phoneName.isEmpty {
            parts.append(model.phoneName)
        }
        return parts.joined(separator: " · ")
    }

    private func dialingDetail(subtitle: String?) -> String {
        if let subtitle, !subtitle.isEmpty {
            return "\(L("Calling…")) · \(subtitle)"
        }
        return L("Calling…")
    }

    private func activeDetail(elapsed: String, subtitle: String?) -> String {
        if let subtitle, !subtitle.isEmpty, subtitle.count <= 22 {
            return "\(elapsed) · \(subtitle)"
        }
        return elapsed
    }
}

private final class CallFloatingPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Non-activating top-right floating banner for incoming, outgoing, and active phone calls.
final class CallHUD {
    private let model = CallHUDModel()
    private var panel: CallFloatingPanel?
    private var host: NSHostingView<CallCardView>?
    private var dismissedCallStartedAt: Date?

    var onAnswer: () -> Void = {}
    var onEnd: () -> Void = {}
    var onSilence: () -> Void = {}
    var onMirror: () -> Void = {}

    init() {
        model.onAnswer = { [weak self] in self?.onAnswer() }
        model.onEnd = { [weak self] in self?.onEnd() }
        model.onSilence = { [weak self] in
            self?.model.silenced = true
            self?.onSilence()
        }
        model.onMirror = { [weak self] in self?.onMirror() }
        model.onDismiss = { [weak self] in self?.dismissForCurrentCall() }
    }

    func update(snapshot: AndroidCallSnapshot?, phoneName: String, showActiveBar: Bool) {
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
        present()
    }

    var visibleFrame: NSRect? {
        guard let panel, panel.isVisible, panel.alphaValue > 0.05 else { return nil }
        return panel.frame
    }

    func revealCurrentCall() {
        dismissedCallStartedAt = nil
        guard let snapshot = model.snapshot, snapshot.isActiveSession else { return }
        present()
    }

    func setPendingAction(_ action: PhoneCallControlAction?) {
        model.pendingAction = action
    }

    func dismiss(animated: Bool = true) {
        dismissedCallStartedAt = nil
        model.pendingAction = nil
        model.silenced = false
        hide(animated: animated)
    }

    private func dismissForCurrentCall() {
        dismissedCallStartedAt = model.snapshot?.startedAt
        hide(animated: true)
    }

    private func present() {
        let panel = ensurePanel()
        guard let host else { return }
        host.layoutSubtreeIfNeeded()
        let size = host.fittingSize
        let width = max(310, ceil(size.width))
        let height = max(54, ceil(size.height))

        let wasVisible = panel.isVisible && panel.alphaValue > 0.05
        let origin: NSPoint
        if wasVisible {
            // Preserve the user's dragged position while resizing around the panel's top-center.
            let current = panel.frame
            origin = NSPoint(
                x: floor(current.midX - width / 2),
                y: floor(current.maxY - height)
            )
        } else {
            let screen = NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) }
                ?? NSScreen.main ?? NSScreen.screens.first
            let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
            // Anchor top-center below the menu bar so macOS Notification Center banners (top-right)
            // and CapturePreviewHUD (bottom-right) never cover the call controls.
            origin = NSPoint(
                x: floor(visible.midX - width / 2),
                y: floor(visible.maxY - height - 10)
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

    private func hide(animated: Bool) {
        guard let panel, panel.isVisible else {
            model.snapshot = nil
            return
        }
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if animated && !reduceMotion {
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.16
                ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
                panel.animator().alphaValue = 0
            }, completionHandler: { [weak self, weak panel] in
                guard let panel, panel.alphaValue <= 0.01 else { return }
                panel.orderOut(nil)
                if self?.dismissedCallStartedAt == nil {
                    self?.model.snapshot = nil
                }
            })
        } else {
            panel.orderOut(nil)
            if dismissedCallStartedAt == nil {
                model.snapshot = nil
            }
        }
    }

    private func ensurePanel() -> CallFloatingPanel {
        if let panel { return panel }
        let view = NSHostingView(rootView: CallCardView(model: model))
        let panel = CallFloatingPanel(
            contentRect: NSRect(x: 0, y: 0, width: 336, height: 104),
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
}
