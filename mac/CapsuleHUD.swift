import AppKit
import SwiftUI

/// Shared visual tokens for all top-center floating capsule notifications
/// (`CallHUD`, `SmsHUD`, `BatteryHUD`) so shape, material, border, shadow,
/// spacing, and controls stay completely consistent.
enum CapsuleHUDStyle {
    static let cornerRadius: CGFloat = 16
    static let borderOpacity: Double = 0.14
    static let borderWidth: CGFloat = 0.75
    static let horizontalPadding: CGFloat = 13
    static let verticalPadding: CGFloat = 10
    static let contentSpacing: CGFloat = 11
    static let iconBadgeSize: CGFloat = 34
    static let actionButtonSize: CGFloat = 28
    static let dismissButtonSize: CGFloat = 20
    static let topMargin: CGFloat = 10
    static let stackSpacing: CGFloat = 10
}

struct CapsuleHUDBackdropView: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .hudWindow
        view.blendingMode = .behindWindow
        view.state = .active
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}

struct CapsuleHUDSurfaceModifier: ViewModifier {
    let width: CGFloat
    let horizontalPadding: CGFloat
    let verticalPadding: CGFloat

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: CapsuleHUDStyle.cornerRadius, style: .continuous)
        content
            .padding(.horizontal, horizontalPadding)
            .padding(.vertical, verticalPadding)
            .frame(width: width)
            .background(
                CapsuleHUDBackdropView()
                    .clipShape(shape)
            )
            .overlay(
                shape.strokeBorder(
                    Color.primary.opacity(CapsuleHUDStyle.borderOpacity),
                    lineWidth: CapsuleHUDStyle.borderWidth
                )
            )
    }
}

extension View {
    func capsuleHUDSurface(
        width: CGFloat,
        horizontalPadding: CGFloat = CapsuleHUDStyle.horizontalPadding,
        verticalPadding: CGFloat = CapsuleHUDStyle.verticalPadding
    ) -> some View {
        modifier(CapsuleHUDSurfaceModifier(
            width: width,
            horizontalPadding: horizontalPadding,
            verticalPadding: verticalPadding
        ))
    }
}

struct CapsuleHUDIconBadge: View {
    let symbol: String
    let tint: Color
    var symbolSize: CGFloat = 13
    var pulsing: Bool = false

    var body: some View {
        ZStack {
            Circle()
                .fill(tint.opacity(pulsing ? 0.24 : 0.16))
                .frame(width: CapsuleHUDStyle.iconBadgeSize, height: CapsuleHUDStyle.iconBadgeSize)
            Image(systemName: symbol)
                .font(.system(size: symbolSize, weight: .semibold))
                .foregroundStyle(tint)
        }
        .accessibilityHidden(true)
    }
}

struct CapsuleHUDStatusPill: View {
    let text: String
    var symbol: String? = nil
    let tint: Color
    var monospacedDigits: Bool = false

    var body: some View {
        HStack(spacing: 3) {
            if let symbol {
                Image(systemName: symbol)
                    .font(.system(size: 9, weight: .bold))
            }
            Text(text)
                .font(
                    monospacedDigits
                        ? .system(size: 10.5, weight: .semibold).monospacedDigit()
                        : .system(size: 10.5, weight: .semibold)
                )
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 6.5)
        .padding(.vertical, 2)
        .background(Capsule().fill(tint.opacity(0.14)))
        .lineLimit(1)
        .fixedSize(horizontal: true, vertical: false)
    }
}

struct CapsuleHUDActionCircleButton: View {
    let title: String
    let symbol: String
    var tint: Color = .primary
    var size: CGFloat = CapsuleHUDStyle.actionButtonSize
    var symbolSize: CGFloat = 11.5
    var disabled: Bool = false
    let action: () -> Void

    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: symbolSize, weight: .medium))
                .foregroundStyle(tint)
                .frame(width: size, height: size)
                .background(
                    Circle().fill(Color.primary.opacity(hovered && !disabled ? 0.14 : 0.08))
                )
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .help(title)
        .accessibilityLabel(Text(title))
        .onHover { hovered = $0 }
    }
}

struct CapsuleHUDDismissButton: View {
    var helpText: String = L("Dismiss")
    var accessibilityLabel: String = L("Dismiss")
    let action: () -> Void

    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark")
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: CapsuleHUDStyle.dismissButtonSize, height: CapsuleHUDStyle.dismissButtonSize)
                .background(Circle().fill(Color.primary.opacity(hovered ? 0.14 : 0.07)))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(helpText)
        .accessibilityLabel(Text(accessibilityLabel))
        .onHover { hovered = $0 }
    }
}

final class CapsuleFloatingPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    static func make(contentRect: NSRect, contentView: NSView) -> CapsuleFloatingPanel {
        let panel = CapsuleFloatingPanel(
            contentRect: contentRect,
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
        panel.contentView = contentView
        return panel
    }
}

enum CapsuleHUDLayout {
    static func targetFrame(
        size: NSSize,
        wasVisible: Bool,
        currentFrame: NSRect,
        avoidingFrames: [NSRect] = []
    ) -> NSRect {
        let width = ceil(size.width)
        let height = ceil(size.height)

        let origin: NSPoint
        if wasVisible {
            // Preserve the user's dragged position while resizing around the panel's top-center.
            origin = NSPoint(
                x: floor(currentFrame.midX - width / 2),
                y: floor(currentFrame.maxY - height)
            )
        } else {
            let screen = NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) }
                ?? NSScreen.main ?? NSScreen.screens.first
            let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
            let x = floor(visible.midX - width / 2)
            let topY = floor(visible.maxY - height - CapsuleHUDStyle.topMargin)
            let sameScreenFrames = avoidingFrames
                .filter { visible.intersects($0) }
                .sorted { $0.maxY > $1.maxY }

            var y = topY
            for existing in sameScreenFrames {
                let candidate = NSRect(x: x, y: y, width: width, height: height)
                let paddedExisting = existing.insetBy(dx: 0, dy: -(CapsuleHUDStyle.stackSpacing - 1))
                if candidate.intersects(paddedExisting) {
                    y = floor(existing.minY - height - CapsuleHUDStyle.stackSpacing)
                }
            }
            if y < visible.minY + 16 {
                y = topY
            }
            origin = NSPoint(x: x, y: y)
        }
        return NSRect(origin: origin, size: NSSize(width: width, height: height))
    }

    static func present(panel: NSPanel, frame: NSRect, wasVisible: Bool) {
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if wasVisible {
            if reduceMotion {
                panel.setFrame(frame, display: true)
                panel.invalidateShadow()
            } else {
                NSAnimationContext.runAnimationGroup({ ctx in
                    ctx.duration = 0.18
                    ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                    panel.animator().setFrame(frame, display: true)
                }, completionHandler: { [weak panel] in
                    panel?.invalidateShadow()
                })
            }
            panel.orderFrontRegardless()
        } else if !reduceMotion {
            let startFrame = frame.offsetBy(dx: 0, dy: 10)
            panel.setFrame(startFrame, display: false)
            panel.alphaValue = 0
            panel.orderFrontRegardless()
            panel.invalidateShadow()
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.22
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                panel.animator().alphaValue = 1
                panel.animator().setFrame(frame, display: true)
            }, completionHandler: { [weak panel] in
                panel?.invalidateShadow()
            })
        } else {
            panel.setFrame(frame, display: true)
            panel.alphaValue = 1
            panel.orderFrontRegardless()
            panel.invalidateShadow()
        }
    }

    static func dismiss(panel: NSPanel, animated: Bool, onOrderOut: @escaping () -> Void = {}) {
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if animated && !reduceMotion {
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.16
                ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
                panel.animator().alphaValue = 0
            }, completionHandler: { [weak panel] in
                guard let panel, panel.alphaValue <= 0.01 else { return }
                panel.orderOut(nil)
                onOrderOut()
            })
        } else {
            panel.orderOut(nil)
            onOrderOut()
        }
    }
}
