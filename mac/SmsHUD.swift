import AppKit
import SwiftUI

enum SmsClipboard {
    static func copy(_ text: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
    }
}

private enum SmsCopyFeedback {
    case none
    case code
    case fullText
}

private final class SmsHUDModel: ObservableObject {
    @Published var capture: AndroidSmsCapture?
    @Published var phoneName: String = ""
    @Published var autoCopied: Bool = true
    @Published var copyFeedback: SmsCopyFeedback = .none
    @Published var hovering: Bool = false

    var onCopyCode: () -> Void = {}
    var onCopyFullText: () -> Void = {}
    var onDismiss: () -> Void = {}
    var onHoverChanged: (Bool) -> Void = { _ in }
}

private struct SmsBackdropView: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .hudWindow
        view.blendingMode = .behindWindow
        view.state = .active
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}

private struct SmsActionCircleButton: View {
    let title: String
    let symbol: String
    var tint: Color = .primary
    let action: () -> Void

    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(tint)
                .frame(width: 28, height: 28)
                .background(
                    Circle().fill(Color.primary.opacity(hovered ? 0.14 : 0.08))
                )
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(title)
        .accessibilityLabel(Text(title))
        .onHover { hovered = $0 }
    }
}

private struct SmsCardView: View {
    @ObservedObject var model: SmsHUDModel

    var body: some View {
        Group {
            if let capture = model.capture {
                if let code = capture.code {
                    codeCapsule(capture: capture, code: code)
                } else {
                    fallbackCapsule(capture: capture)
                }
            }
        }
        .onHover { inside in
            model.hovering = inside
            model.onHoverChanged(inside)
        }
    }

    private func codeCapsule(capture: AndroidSmsCapture, code: String) -> some View {
        let showCopiedPill = model.autoCopied || model.copyFeedback == .code
        let copiedText = model.copyFeedback == .fullText ? L("Full SMS copied") : L("Copied")
        let pillTint: Color = model.copyFeedback == .fullText ? .blue : .green

        return HStack(spacing: 11) {
            ZStack {
                Circle()
                    .fill(Color.green.opacity(0.16))
                    .frame(width: 34, height: 34)
                Image(systemName: "message.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.green)
            }
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 7) {
                    Button(action: model.onCopyCode) {
                        Text(code)
                            .font(.system(size: 18, weight: .bold, design: .monospaced))
                            .tracking(1.2)
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                    }
                    .buttonStyle(.plain)
                    .help(L("Copy verification code"))

                    if showCopiedPill || model.copyFeedback == .fullText {
                        HStack(spacing: 3) {
                            Image(systemName: "checkmark")
                                .font(.system(size: 9, weight: .bold))
                            Text(copiedText)
                                .font(.system(size: 10.5, weight: .semibold))
                        }
                        .foregroundStyle(pillTint)
                        .padding(.horizontal, 6.5)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(pillTint.opacity(0.14)))
                        .lineLimit(1)
                    }
                }

                Text(codeSubtitle(capture))
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 6) {
                SmsActionCircleButton(
                    title: L("Copy verification code"),
                    symbol: model.copyFeedback == .code ? "checkmark" : "doc.on.doc",
                    tint: model.copyFeedback == .code ? .green : .primary,
                    action: model.onCopyCode
                )

                SmsActionCircleButton(
                    title: L("Copy full SMS"),
                    symbol: model.copyFeedback == .fullText ? "checkmark" : "doc.plaintext",
                    tint: model.copyFeedback == .fullText ? .blue : .primary,
                    action: model.onCopyFullText
                )

                dismissButton
            }
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 10)
        .frame(width: 376)
        .background(
            SmsBackdropView()
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.75)
        )
    }

    private func fallbackCapsule(capture: AndroidSmsCapture) -> some View {
        let isCopied = model.autoCopied || model.copyFeedback == .fullText
        let headline = isCopied ? L("SMS text copied") : L("SMS received")

        return HStack(alignment: .center, spacing: 11) {
            ZStack {
                Circle()
                    .fill(Color.orange.opacity(0.16))
                    .frame(width: 34, height: 34)
                Image(systemName: "message.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.orange)
            }
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(headline)
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)

                    Text(L("Code not recognized"))
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.orange)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(Capsule().fill(Color.orange.opacity(0.14)))
                        .lineLimit(1)
                }

                Text(fallbackPreview(capture))
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .truncationMode(.tail)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 6) {
                SmsActionCircleButton(
                    title: L("Copy full SMS"),
                    symbol: model.copyFeedback == .fullText ? "checkmark" : "doc.on.doc",
                    tint: model.copyFeedback == .fullText ? .green : .primary,
                    action: model.onCopyFullText
                )

                dismissButton
            }
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 10)
        .frame(width: 384)
        .background(
            SmsBackdropView()
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.75)
        )
    }

    private var dismissButton: some View {
        Button(action: model.onDismiss) {
            Image(systemName: "xmark")
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 20, height: 20)
                .background(Circle().fill(Color.primary.opacity(0.07)))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(L("Dismiss"))
        .accessibilityLabel(Text(L("Dismiss")))
    }

    private func codeSubtitle(_ capture: AndroidSmsCapture) -> String {
        let preview = inlinePreview(capture.message.body)
        if let sender = capture.displaySender, !sender.isEmpty {
            return "\(sender) · \(preview)"
        }
        if !model.phoneName.isEmpty {
            return "\(model.phoneName) · \(preview)"
        }
        return preview
    }

    private func fallbackPreview(_ capture: AndroidSmsCapture) -> String {
        let preview = inlinePreview(capture.message.body)
        if let sender = capture.displaySender, !sender.isEmpty, !preview.contains(sender) {
            return "\(sender): \(preview)"
        }
        return preview
    }

    private func inlinePreview(_ body: String) -> String {
        body.components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }
}

private final class SmsFloatingPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Non-activating top-center floating capsule (matching `CallHUD`) that displays extracted
/// SMS verification codes or fallback notifications when full SMS text is copied.
final class SmsHUD {
    private let model = SmsHUDModel()
    private var panel: SmsFloatingPanel?
    private var host: NSHostingView<SmsCardView>?
    private var dismissTimer: Timer?
    private var feedbackToken = 0

    var visibleFrame: NSRect? {
        guard let panel, panel.isVisible, panel.alphaValue > 0.05 else { return nil }
        return panel.frame
    }

    init() {
        model.onCopyCode = { [weak self] in self?.copyCode() }
        model.onCopyFullText = { [weak self] in self?.copyFullText() }
        model.onDismiss = { [weak self] in self?.dismiss(animated: true) }
        model.onHoverChanged = { [weak self] inside in self?.handleHover(inside) }
    }

    func show(
        _ capture: AndroidSmsCapture,
        phoneName: String,
        autoCopied: Bool,
        avoidingTopFrame: NSRect? = nil
    ) {
        dismissTimer?.invalidate()
        dismissTimer = nil
        feedbackToken += 1
        model.phoneName = phoneName
        model.autoCopied = autoCopied
        model.copyFeedback = .none
        model.capture = capture

        present(avoidingTopFrame: avoidingTopFrame)
        scheduleAutoDismiss(after: capture.hasCode ? 9.0 : 8.0)
    }

    func dismiss(animated: Bool = true) {
        dismissTimer?.invalidate()
        dismissTimer = nil
        guard let panel, panel.isVisible else {
            model.capture = nil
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
                self?.model.capture = nil
            })
        } else {
            panel.orderOut(nil)
            model.capture = nil
        }
    }

    private func present(avoidingTopFrame: NSRect?) {
        let panel = ensurePanel()
        guard let host else { return }
        host.layoutSubtreeIfNeeded()
        let size = host.fittingSize
        let width = max(340, ceil(size.width))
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

    private func ensurePanel() -> SmsFloatingPanel {
        if let panel { return panel }
        let view = NSHostingView(rootView: SmsCardView(model: model))
        let panel = SmsFloatingPanel(
            contentRect: NSRect(x: 0, y: 0, width: 376, height: 64),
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

    private func copyCode() {
        guard let code = model.capture?.code else { return }
        SmsClipboard.copy(code)
        showFeedback(.code)
    }

    private func copyFullText() {
        guard let body = model.capture?.message.body else { return }
        SmsClipboard.copy(body)
        showFeedback(.fullText)
    }

    private func showFeedback(_ kind: SmsCopyFeedback) {
        feedbackToken += 1
        let token = feedbackToken
        model.copyFeedback = kind
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self, self.feedbackToken == token else { return }
            self.model.copyFeedback = .none
        }
    }
}
