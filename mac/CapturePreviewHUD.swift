import AppKit
import SwiftUI

enum CaptureResult {
    case screenshot(url: URL, image: NSImage, pixelSize: CGSize, copiedToClipboard: Bool)
    case recording(url: URL, thumbnail: NSImage?, duration: TimeInterval, fileSizeBytes: Int64)

    var url: URL {
        switch self {
        case .screenshot(let url, _, _, _): return url
        case .recording(let url, _, _, _): return url
        }
    }

    var title: String {
        switch self {
        case .screenshot(_, _, _, let copied):
            return copied ? L("Screenshot Saved & Copied") : L("Screenshot Saved")
        case .recording:
            return L("Recording Saved")
        }
    }

    var subtitle: String {
        switch self {
        case .screenshot(_, _, let size, _):
            let w = max(1, Int(size.width.rounded()))
            let h = max(1, Int(size.height.rounded()))
            return "\(w) × \(h) · PNG"
        case .recording(_, _, let duration, let bytes):
            let formattedSize = ByteCountFormatter.string(fromByteCount: max(0, bytes), countStyle: .file)
            return "\(ProjectionRecordingTimer.format(duration)) · \(formattedSize)"
        }
    }

    var isRecording: Bool {
        if case .recording = self { return true }
        return false
    }

    var durationBadge: String? {
        guard case .recording(_, _, let duration, _) = self else { return nil }
        return ProjectionRecordingTimer.format(duration)
    }

    var previewImage: NSImage? {
        switch self {
        case .screenshot(_, let image, _, _): return image
        case .recording(_, let thumbnail, _, _): return thumbnail
        }
    }
}

enum CaptureClipboard {
    static func copyScreenshot(image: NSImage, pngData: Data?) {
        let pb = NSPasteboard.general
        pb.clearContents()
        if let pngData {
            pb.setData(pngData, forType: .png)
        }
        if let tiff = image.tiffRepresentation {
            pb.setData(tiff, forType: .tiff)
        }
    }

    static func copyFile(_ url: URL) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.writeObjects([url as NSURL])
    }
}

private final class CapturePreviewModel: ObservableObject {
    @Published var result: CaptureResult?
    @Published var copiedFeedback = false
    @Published var hovering = false

    var onOpen: () -> Void = {}
    var onCopy: () -> Void = {}
    var onReveal: () -> Void = {}
    var onTrash: () -> Void = {}
    var onDismiss: () -> Void = {}
    var onHoverChanged: (Bool) -> Void = { _ in }
    var onDragStateChanged: (Bool) -> Void = { _ in }
}

private final class DraggablePreviewNSView: NSView, NSDraggingSource {
    var fileURL: URL?
    var previewImage: NSImage? { didSet { needsDisplay = true } }
    var onClick: () -> Void = {}
    var onDragStateChanged: (Bool) -> Void = { _ in }

    private var mouseDownPoint: NSPoint?
    private var dragging = false

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .pointingHand)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let image = previewImage, image.size.width > 0, image.size.height > 0 else { return }
        let scale = min(bounds.width / image.size.width, bounds.height / image.size.height)
        let drawSize = NSSize(width: image.size.width * scale, height: image.size.height * scale)
        let drawRect = NSRect(
            x: (bounds.width - drawSize.width) / 2,
            y: (bounds.height - drawSize.height) / 2,
            width: drawSize.width,
            height: drawSize.height
        )
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(roundedRect: drawRect, xRadius: 6, yRadius: 6).addClip()
        image.draw(in: drawRect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        NSGraphicsContext.restoreGraphicsState()
    }

    override func mouseDown(with event: NSEvent) {
        mouseDownPoint = convert(event.locationInWindow, from: nil)
        dragging = false
    }

    override func mouseDragged(with event: NSEvent) {
        guard !dragging, let start = mouseDownPoint, let fileURL else { return }
        let current = convert(event.locationInWindow, from: nil)
        guard hypot(current.x - start.x, current.y - start.y) >= 4 else { return }
        dragging = true
        onDragStateChanged(true)

        let item = NSDraggingItem(pasteboardWriter: fileURL as NSURL)
        let dragImage = previewImage ?? NSWorkspace.shared.icon(forFile: fileURL.path)
        let aspect = dragImage.size.height > 0 ? dragImage.size.width / dragImage.size.height : 1
        let maxSide: CGFloat = 96
        let size = aspect >= 1
            ? NSSize(width: maxSide, height: max(32, maxSide / aspect))
            : NSSize(width: max(32, maxSide * aspect), height: maxSide)
        let origin = NSPoint(x: current.x - size.width / 2, y: current.y - size.height / 2)
        item.setDraggingFrame(NSRect(origin: origin, size: size), contents: dragImage)
        beginDraggingSession(with: [item], event: event, source: self)
    }

    override func mouseUp(with event: NSEvent) {
        let wasDragging = dragging
        mouseDownPoint = nil
        dragging = false
        if !wasDragging {
            let point = convert(event.locationInWindow, from: nil)
            if bounds.contains(point) {
                onClick()
            }
        }
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .outsideApplication ? .copy : .generic
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        dragging = false
        onDragStateChanged(false)
    }
}

private struct DraggableThumbnailView: NSViewRepresentable {
    let url: URL
    let image: NSImage?
    let onClick: () -> Void
    let onDragStateChanged: (Bool) -> Void

    func makeNSView(context: Context) -> DraggablePreviewNSView {
        let view = DraggablePreviewNSView()
        view.fileURL = url
        view.previewImage = image
        view.onClick = onClick
        view.onDragStateChanged = onDragStateChanged
        return view
    }

    func updateNSView(_ view: DraggablePreviewNSView, context: Context) {
        view.fileURL = url
        view.previewImage = image
        view.onClick = onClick
        view.onDragStateChanged = onDragStateChanged
    }
}

private struct HUDVisualEffectBackground: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .hudWindow
        view.blendingMode = .behindWindow
        view.state = .active
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}

private struct HUDActionButton: View {
    let title: String
    let symbol: String
    var tint: Color = .primary
    var destructive = false
    let action: () -> Void

    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(destructive && hovered ? Color.red : tint)
                .frame(width: 28, height: 26)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(hovered ? Color.primary.opacity(0.11) : Color.primary.opacity(0.05))
                )
        }
        .buttonStyle(.plain)
        .help(title)
        .accessibilityLabel(Text(title))
        .onHover { hovered = $0 }
    }
}

private struct CapturePreviewCardView: View {
    @ObservedObject var model: CapturePreviewModel

    var body: some View {
        if let result = model.result {
            VStack(alignment: .leading, spacing: 10) {
                ZStack(alignment: .topTrailing) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Color.primary.opacity(0.06))
                        if result.previewImage != nil {
                            DraggableThumbnailView(
                                url: result.url,
                                image: result.previewImage,
                                onClick: model.onOpen,
                                onDragStateChanged: model.onDragStateChanged
                            )
                            .padding(6)
                        } else {
                            Image(systemName: result.isRecording ? "video.fill" : "photo")
                                .font(.system(size: 28, weight: .regular))
                                .foregroundStyle(.secondary)
                                .onTapGesture(perform: model.onOpen)
                        }

                        if result.isRecording {
                            Image(systemName: "play.fill")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(.white)
                                .frame(width: 34, height: 34)
                                .background(Circle().fill(Color.black.opacity(0.55)))
                                .allowsHitTesting(false)
                        }

                        if let badge = result.durationBadge {
                            VStack {
                                Spacer()
                                HStack {
                                    Spacer()
                                    Text(badge)
                                        .font(.system(size: 10, weight: .semibold).monospacedDigit())
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(Capsule().fill(Color.black.opacity(0.65)))
                                        .padding(8)
                                }
                            }
                            .allowsHitTesting(false)
                        }
                    }
                    .frame(height: 144)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
                    )
                    .help(L("Click to open or drag to another app"))

                    Button(action: model.onDismiss) {
                        Image(systemName: "xmark")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(.secondary)
                            .frame(width: 20, height: 20)
                            .background(.regularMaterial, in: Circle())
                            .overlay(Circle().strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5))
                    }
                    .buttonStyle(.plain)
                    .padding(6)
                    .help(L("Dismiss"))
                    .accessibilityLabel(Text(L("Dismiss")))
                }

                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(result.title)
                            .font(.system(size: 12.5, weight: .semibold))
                            .lineLimit(1)
                        Text(result.subtitle)
                            .font(.system(size: 11).monospacedDigit())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                }

                HStack(spacing: 6) {
                    Button(action: model.onCopy) {
                        HStack(spacing: 5) {
                            Image(systemName: model.copiedFeedback ? "checkmark" : "doc.on.doc")
                                .font(.system(size: 11, weight: .semibold))
                            Text(model.copiedFeedback ? L("Copied") : L("Copy"))
                                .font(.system(size: 11.5, weight: .medium))
                        }
                        .foregroundStyle(model.copiedFeedback ? Color.green : Color.primary)
                        .padding(.horizontal, 10)
                        .frame(height: 26)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(Color.primary.opacity(0.08))
                        )
                    }
                    .buttonStyle(.plain)
                    .help(result.isRecording ? L("Copy recording file") : L("Copy screenshot image"))

                    Spacer(minLength: 0)

                    HUDActionButton(title: L("Show in Finder"), symbol: "folder", action: model.onReveal)
                    HUDActionButton(
                        title: result.isRecording ? L("Play Recording") : L("Open Screenshot"),
                        symbol: result.isRecording ? "play.rectangle" : "arrow.up.right.square",
                        action: model.onOpen
                    )
                    HUDActionButton(title: L("Move to Trash"), symbol: "trash", destructive: true, action: model.onTrash)
                }
            }
            .padding(12)
            .frame(width: 276)
            .background(HUDVisualEffectBackground())
            .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 13, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.75)
            )
            .onHover { inside in
                model.hovering = inside
                model.onHoverChanged(inside)
            }
        }
    }
}

/// Non-activating bottom-right floating preview card shown after taking a screenshot
/// or finishing a screen recording.
final class CapturePreviewHUD {
    private final class HUDPanel: NSPanel {
        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }
    }

    private let model = CapturePreviewModel()
    private var panel: HUDPanel?
    private var host: NSHostingView<CapturePreviewCardView>?
    private var dismissTimer: Timer?
    private var copyFeedbackToken = 0
    private var isDragging = false

    init() {
        model.onOpen = { [weak self] in self?.openCurrent() }
        model.onCopy = { [weak self] in self?.copyCurrent() }
        model.onReveal = { [weak self] in self?.revealCurrent() }
        model.onTrash = { [weak self] in self?.trashCurrent() }
        model.onDismiss = { [weak self] in self?.dismiss(animated: true) }
        model.onHoverChanged = { [weak self] inside in self?.handleHover(inside) }
        model.onDragStateChanged = { [weak self] dragging in self?.handleDragState(dragging) }
    }

    func show(_ result: CaptureResult, nearWindowID windowID: CGWindowID? = nil) {
        dismissTimer?.invalidate()
        dismissTimer = nil
        copyFeedbackToken += 1
        model.copiedFeedback = false
        model.result = result

        let panel = ensurePanel()
        guard let host else { return }
        host.layoutSubtreeIfNeeded()
        let size = host.fittingSize
        let screen = targetScreen(for: windowID) ?? NSScreen.main ?? NSScreen.screens.first
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
        let targetFrame = NSRect(
            x: (visible.maxX - size.width - 16).rounded(),
            y: (visible.minY + 16).rounded(),
            width: ceil(size.width),
            height: ceil(size.height)
        )

        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if !panel.isVisible && !reduceMotion {
            let startFrame = targetFrame.offsetBy(dx: 0, dy: -14)
            panel.setFrame(startFrame, display: true)
            panel.alphaValue = 0
            panel.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.22
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                panel.animator().setFrame(targetFrame, display: true)
                panel.animator().alphaValue = 1
            }
        } else {
            panel.setFrame(targetFrame, display: true)
            panel.alphaValue = 1
            panel.orderFrontRegardless()
        }

        scheduleAutoDismiss(after: 6.0)
    }

    func dismiss(animated: Bool = true) {
        dismissTimer?.invalidate()
        dismissTimer = nil
        guard let panel, panel.isVisible else { return }
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if animated && !reduceMotion {
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.18
                ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
                panel.animator().alphaValue = 0
            }, completionHandler: { [weak self, weak panel] in
                guard let panel, panel.alphaValue <= 0.01 else { return }
                panel.orderOut(nil)
                self?.model.result = nil
            })
        } else {
            panel.orderOut(nil)
            model.result = nil
        }
    }

    private func ensurePanel() -> HUDPanel {
        if let panel { return panel }
        let view = NSHostingView(rootView: CapturePreviewCardView(model: model))
        let panel = HUDPanel(
            contentRect: NSRect(x: 0, y: 0, width: 276, height: 230),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .transient, .ignoresCycle, .fullScreenAuxiliary]
        panel.isExcludedFromWindowsMenu = true
        panel.hidesOnDeactivate = false
        panel.isFloatingPanel = true
        panel.isMovable = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.contentView = view
        self.host = view
        self.panel = panel
        return panel
    }

    private func targetScreen(for windowID: CGWindowID?) -> NSScreen? {
        guard let windowID,
              let window = ProjectionWindow.read(windowID).first,
              let bounds = window.bounds else { return nil }
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        for screen in NSScreen.screens {
            guard let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID else { continue }
            if CGDisplayBounds(id).contains(center) {
                return screen
            }
        }
        return nil
    }

    private func scheduleAutoDismiss(after delay: TimeInterval) {
        dismissTimer?.invalidate()
        guard !model.hovering, !isDragging else { return }
        dismissTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            self?.dismiss(animated: true)
        }
    }

    private func handleHover(_ inside: Bool) {
        if inside {
            dismissTimer?.invalidate()
            dismissTimer = nil
        } else {
            scheduleAutoDismiss(after: 2.0)
        }
    }

    private func handleDragState(_ dragging: Bool) {
        isDragging = dragging
        if dragging {
            dismissTimer?.invalidate()
            dismissTimer = nil
        } else {
            scheduleAutoDismiss(after: 2.0)
        }
    }

    private func openCurrent() {
        guard let url = model.result?.url else { return }
        NSWorkspace.shared.open(url)
        dismiss(animated: true)
    }

    private func revealCurrent() {
        guard let url = model.result?.url else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
        dismiss(animated: true)
    }

    private func copyCurrent() {
        guard let result = model.result else { return }
        switch result {
        case .screenshot(let url, let image, _, _):
            let png = try? Data(contentsOf: url)
            CaptureClipboard.copyScreenshot(image: image, pngData: png)
        case .recording(let url, _, _, _):
            CaptureClipboard.copyFile(url)
        }
        copyFeedbackToken += 1
        let token = copyFeedbackToken
        model.copiedFeedback = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self, self.copyFeedbackToken == token else { return }
            self.model.copiedFeedback = false
        }
    }

    private func trashCurrent() {
        guard let url = model.result?.url else { return }
        do {
            try FileManager.default.trashItem(at: url, resultingItemURL: nil)
        } catch {
            log("Couldn't move capture to Trash: \(error)")
        }
        dismiss(animated: true)
    }
}
