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

        return HStack(spacing: CapsuleHUDStyle.contentSpacing) {
            CapsuleHUDIconBadge(symbol: "message.fill", tint: .green)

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
                        CapsuleHUDStatusPill(text: copiedText, symbol: "checkmark", tint: pillTint)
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
                CapsuleHUDActionCircleButton(
                    title: L("Copy verification code"),
                    symbol: model.copyFeedback == .code ? "checkmark" : "doc.on.doc",
                    tint: model.copyFeedback == .code ? .green : .primary,
                    action: model.onCopyCode
                )

                CapsuleHUDActionCircleButton(
                    title: L("Copy full SMS"),
                    symbol: model.copyFeedback == .fullText ? "checkmark" : "doc.plaintext",
                    tint: model.copyFeedback == .fullText ? .blue : .primary,
                    action: model.onCopyFullText
                )

                CapsuleHUDDismissButton(action: model.onDismiss)
            }
        }
        .capsuleHUDSurface(width: 376)
    }

    private func fallbackCapsule(capture: AndroidSmsCapture) -> some View {
        let isCopied = model.autoCopied || model.copyFeedback == .fullText
        let headline = isCopied ? L("SMS text copied") : L("SMS received")

        return HStack(alignment: .center, spacing: CapsuleHUDStyle.contentSpacing) {
            CapsuleHUDIconBadge(symbol: "message.fill", tint: .orange)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 7) {
                    Text(headline)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)

                    CapsuleHUDStatusPill(text: L("Code not recognized"), tint: .orange)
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
                CapsuleHUDActionCircleButton(
                    title: L("Copy full SMS"),
                    symbol: model.copyFeedback == .fullText ? "checkmark" : "doc.on.doc",
                    tint: model.copyFeedback == .fullText ? .green : .primary,
                    action: model.onCopyFullText
                )

                CapsuleHUDDismissButton(action: model.onDismiss)
            }
        }
        .capsuleHUDSurface(width: 376)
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

/// Non-activating top-center floating capsule (matching `CallHUD` and `BatteryHUD`) that displays
/// extracted SMS verification codes or fallback notifications when full SMS text is copied.
final class SmsHUD {
    private let model = SmsHUDModel()
    private var panel: CapsuleFloatingPanel?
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
        avoidingFrames: [NSRect] = []
    ) {
        dismissTimer?.invalidate()
        dismissTimer = nil
        feedbackToken += 1
        model.phoneName = phoneName
        model.autoCopied = autoCopied
        model.copyFeedback = .none
        model.capture = capture

        present(avoidingFrames: avoidingFrames)
        scheduleAutoDismiss(after: capture.hasCode ? 9.0 : 8.0)
    }

    func dismiss(animated: Bool = true) {
        dismissTimer?.invalidate()
        dismissTimer = nil
        guard let panel, panel.isVisible else {
            model.capture = nil
            return
        }
        CapsuleHUDLayout.dismiss(panel: panel, animated: animated) { [weak self] in
            self?.model.capture = nil
        }
    }

    private func present(avoidingFrames: [NSRect]) {
        let panel = ensurePanel()
        guard let host else { return }
        host.layoutSubtreeIfNeeded()
        let fitting = host.fittingSize
        let size = NSSize(width: max(376, ceil(fitting.width)), height: max(56, ceil(fitting.height)))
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
        let view = NSHostingView(rootView: SmsCardView(model: model))
        let panel = CapsuleFloatingPanel.make(
            contentRect: NSRect(x: 0, y: 0, width: 376, height: 60),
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
