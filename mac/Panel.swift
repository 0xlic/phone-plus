// Menu bar card panel (left/right/Control-click) — mirroring / device switching / settings & diagnostics
import AppKit
import Combine
import SwiftUI

/// Phone info shown in the panel (queried once upon connection)
struct PhoneInfo: Equatable {
    var serial: String
    var name: String
    var android: String?
    var addr: String?
    var since: Date
    var transport: PhoneTransport = .wireless
}

enum PhoneLog: CaseIterable {
    case app, server, mirror

    var title: String {
        switch self {
        case .app: return L("Application log")
        case .server: return L("ADB server log")
        case .mirror: return L("Mirroring log")
        }
    }

    var url: URL {
        switch self {
        case .app: return logURL
        case .server: return serverLogURL
        case .mirror: return mirrorLogURL
        }
    }

    static var menuTitle: String { L("Logs") }
}

enum DeviceProjectionAction: CaseIterable {
    case mirror, screenOff, lockPhone

    func title(mirroring: Bool) -> String {
        switch self {
        case .mirror: return mirroring ? L("Stop casting") : L("Cast screen")
        case .screenOff: return L("Screen off")
        case .lockPhone: return L("Lock screen")
        }
    }

    func symbol(mirroring: Bool) -> String {
        switch self {
        case .mirror: return mirroring ? "stop.fill" : "display"
        case .screenOff: return "moon"
        case .lockPhone: return "lock"
        }
    }
}

enum PanelAction {
    case projection(DeviceProjectionAction)
    case copyAddress, pair, permission, settings, quit
    case openLog(PhoneLog)
    case switchPhone(UUID), launchApp(String), retryPrevious(UUID)
    case toggleLink(UUID), deviceSettings(UUID), moreDevices
    case answerCall, endCall, showCallHUD
    case toggleFileMount
}

enum PanelLatency: Equatable {
    case hidden, measuring, measured(Int), unavailable
}

extension AndroidBattery {
    var tintColor: Color {
        if isCharging || (state == .full && isPlugged) { return .green }
        if isLow { return level <= 10 ? .red : .orange }
        return .secondary
    }

    var percentageText: String {
        L("{0}%", level)
    }

    var stateLabel: String? {
        switch state {
        case .charging: return L("Charging")
        case .full: return isPlugged ? L("Fully charged") : nil
        case .notCharging: return isPlugged ? L("Not charging") : nil
        case .discharging: return nil
        }
    }

    var statusDescription: String {
        if let stateLabel {
            return L("Battery {0}% · {1}", level, stateLabel)
        }
        return L("Battery {0}%", level)
    }

    var accessibilityDescription: String {
        statusDescription
    }
}

final class PanelModel: ObservableObject {
    @Published var link: LinkState = .working
    @Published var status = ""
    @Published var phone: PhoneInfo?
    @Published var battery: AndroidBattery?
    @Published var lastName: String?
    @Published var phones: [PhoneProfile] = []
    @Published var activeID: UUID?
    @Published var failedPreviousID: UUID?
    @Published var failedID: UUID?
    @Published var paused = false
    @Published var busy = false
    @Published var mirroring = false
    @Published var hasAppProjection = false
    @Published var latency: PanelLatency = .hidden
    @Published var needsPermission = false
    @Published var now = Date()
    @Published var adbVersion: String?
    @Published var activeCall: AndroidCallSnapshot?
    @Published var filesMounted = false
    @Published var filesMounting = false

    var working: Bool { busy || (!paused && link == .working) }
    var canCast: Bool { mirroring || (!working && !paused && link == .connected) }
    var canToggleFileMount: Bool { !filesMounting && (filesMounted || (!working && !paused && link == .connected)) }

    // Retained for old snapshot callers; there is no longer any in-menu disclosure.
    var showOptions = false
    var act: (PanelAction) -> Void = { _ in }

    init(mirror: ScreenMirror) {}
}

private struct RowButtonStyle: ButtonStyle {
    var padding = EdgeInsets(top: 5, leading: 8, bottom: 5, trailing: 8)
    var fillsWidth = true

    func makeBody(configuration: Configuration) -> some View {
        RowBody(configuration: configuration, padding: padding, fillsWidth: fillsWidth)
    }

    private struct RowBody: View {
        let configuration: ButtonStyleConfiguration
        let padding: EdgeInsets
        let fillsWidth: Bool
        @Environment(\.isEnabled) private var enabled
        @State private var hover = false

        var body: some View {
            configuration.label
                .padding(padding)
                .frame(maxWidth: fillsWidth ? .infinity : nil, alignment: .leading)
                .contentShape(Rectangle())
                .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(configuration.isPressed ? 0.1 : enabled && hover ? 0.06 : 0)))
                .onHover { hover = $0 }
        }
    }
}

private struct IconDisk<Glyph: View>: View {
    var tint: Color = .primary
    var size: CGFloat = 28
    var solid = false
    @ViewBuilder var glyph: Glyph

    var body: some View {
        ZStack {
            Circle().fill(solid ? tint : tint.opacity(0.08))
            glyph
                .font(.system(size: solid ? 14 : 12, weight: solid ? .semibold : .medium))
        }
        .foregroundStyle(solid ? Color.white : tint)
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

private struct PanelDivider: View {
    var body: some View { Rectangle().fill(Color.primary.opacity(0.1)).frame(height: 1).padding(.horizontal, 8).padding(.vertical, 5) }
}

private struct ProjectionActionButton: View {
    let title: String
    let symbol: String
    let action: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 0) {
                Image(systemName: symbol)
                    .frame(width: 24, height: 24)
                if hovered {
                    Text(title)
                        .fixedSize()
                        .padding(.trailing, 6)
                        .transition(.opacity)
                }
            }
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(.primary)
            .background(Capsule().fill(Color.primary.opacity(hovered ? 0.12 : 0.08)))
            .overlay(Capsule().strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(title))
        .onHover { inside in
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) { hovered = inside }
        }
        .onDisappear { hovered = false }
    }
}

struct PanelView: View {
    @ObservedObject var m: PanelModel
    static let width: CGFloat = 320

    private var working: Bool { m.working }
    private var visiblePhones: [PhoneProfile] {
        guard let active = m.phones.first(where: { $0.id == m.activeID }) else { return Array(m.phones.prefix(3)) }
        return [active] + m.phones.lazy.filter { $0.id != active.id }.prefix(2)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let call = m.activeCall, call.isActiveSession {
                activeCallBanner(call)
                PanelDivider()
            }
            mirrorRow
            PanelDivider()
            ForEach(visiblePhones) { phone in deviceRow(phone) }
            if m.phones.count > 3 {
                actionRow(L("More devices"), icon: "ellipsis", trailing: "chevron.right", action: .moreDevices)
                PanelDivider()
            }
            if m.needsPermission {
                actionRow(L("Open Local Network settings"), icon: "network", trailing: "arrow.up.right", action: .permission)
            }
            actionRow(L("Add phone"), icon: "plus", trailing: "arrow.up.right", action: .pair)
                .disabled(working)
        }
        .padding(.horizontal, 6).padding(.top, 8)
        .frame(width: Self.width)
    }

    private var showsPowerControls: Bool { m.mirroring || m.hasAppProjection }

    private func activeCallBanner(_ call: AndroidCallSnapshot) -> some View {
        let isIncoming = call.phase == .incoming
        let isDialing = call.phase == .dialing
        let tint: Color = isDialing ? .orange : .green
        let title = call.displayName ?? (isIncoming ? L("Unknown caller") : L("Phone Call"))

        return HStack(spacing: 8) {
            Button { m.act(.showCallHUD) } label: {
                HStack(spacing: 10) {
                    IconDisk(tint: tint, size: 26) {
                        Image(systemName: isDialing ? "phone.arrow.up.right.fill" : "phone.fill")
                    }
                    VStack(alignment: .leading, spacing: 1) {
                        Text(title)
                            .font(.system(size: 13, weight: .semibold))
                            .lineLimit(1)
                        if let connectedAt = call.connectedAt, call.phase == .active {
                            TimelineView(.periodic(from: connectedAt, by: 1.0)) { context in
                                Text(AndroidCallFormatting.formatDuration(context.date.timeIntervalSince(connectedAt)))
                                    .font(.system(size: 11).monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                        } else {
                            Text(isIncoming ? L("Incoming call") : L("Calling…"))
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                }
            }
            .buttonStyle(RowButtonStyle(padding: EdgeInsets(top: 4, leading: 8, bottom: 4, trailing: 6), fillsWidth: true))

            if isIncoming {
                Button { m.act(.answerCall) } label: {
                    Image(systemName: "phone.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 26, height: 26)
                        .background(Circle().fill(Color.green))
                }
                .buttonStyle(.plain)
                .help(L("Answer"))
                .accessibilityLabel(Text(L("Answer")))
            }

            Button { m.act(.endCall) } label: {
                Image(systemName: "phone.down.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 26, height: 26)
                    .background(Circle().fill(Color.red))
            }
            .buttonStyle(.plain)
            .help(isIncoming ? L("Decline") : L("End call"))
            .accessibilityLabel(Text(isIncoming ? L("Decline") : L("End call")))
        }
        .padding(.trailing, 8)
    }

    private var mirrorRow: some View {
        let castTint: Color = m.canCast ? .primary : .secondary
        let mountTint: Color = m.canToggleFileMount ? .primary : .secondary
        return HStack(spacing: 0) {
            HStack(spacing: 2) {
                Button { m.act(.projection(.mirror)) } label: {
                    HStack(spacing: 6) {
                        IconDisk(tint: castTint, size: 24) {
                            Image(systemName: DeviceProjectionAction.mirror.symbol(mirroring: m.mirroring))
                        }
                        VStack(alignment: .leading, spacing: 1) {
                            Text(DeviceProjectionAction.mirror.title(mirroring: m.mirroring))
                                .font(.system(size: 13, weight: .medium)).lineLimit(1)
                                .foregroundStyle(castTint)
                            if showsPowerControls { latencyView }
                        }
                    }
                }
                .buttonStyle(RowButtonStyle(padding: EdgeInsets(top: 4, leading: 6, bottom: 4, trailing: 6), fillsWidth: false))
                .disabled(!m.canCast)

                Button { m.act(.toggleFileMount) } label: {
                    HStack(spacing: 6) {
                        IconDisk(tint: mountTint, size: 24) {
                            if m.filesMounting {
                                ProgressView().controlSize(.small).scaleEffect(0.65)
                            } else {
                                Image(systemName: m.filesMounted ? "eject.fill" : "folder")
                            }
                        }
                        Text(m.filesMounted ? L("Unmount") : L("Mount files"))
                            .font(.system(size: 13, weight: .medium)).lineLimit(1)
                            .foregroundStyle(mountTint)
                    }
                }
                .buttonStyle(RowButtonStyle(padding: EdgeInsets(top: 4, leading: 6, bottom: 4, trailing: 6), fillsWidth: false))
                .disabled(!m.canToggleFileMount)
            }

            Spacer(minLength: 2)
            if showsPowerControls {
                HStack(spacing: 3) {
                    ForEach([DeviceProjectionAction.screenOff, .lockPhone], id: \.self) { action in
                        ProjectionActionButton(title: action.title(mirroring: m.mirroring),
                                               symbol: action.symbol(mirroring: m.mirroring)) {
                            m.act(.projection(action))
                        }
                    }
                }
                .disabled(m.working || m.paused || m.link != .connected)
            } else {
                latencyView
            }
        }
        .padding(.trailing, showsPowerControls || m.latency != .hidden ? 4 : 0)
    }

    private var latencyView: some View {
        latencyLabel
            .font(.system(size: 11).monospacedDigit())
            .foregroundStyle(.secondary)
            .lineLimit(1)
    }

    @ViewBuilder private var latencyLabel: some View {
        switch m.latency {
        case .hidden:
            EmptyView()
        case .measuring:
            Text(L("Measuring latency…"))
        case .measured(let ms):
            Text(L("Latency: {0} ms", ms))
        case .unavailable:
            Text(L("Latency —"))
                .accessibilityLabel(Text(L("Latency unavailable")))
        }
    }

    private func deviceRow(_ phone: PhoneProfile) -> some View {
        let selected = phone.id == m.activeID
        let linked = selected && !m.paused && m.link == .connected
        let settingsLabel = L("Settings for {0}", phone.name)
        return HStack(spacing: 0) {
            linkControl(phone, selected: selected, linked: linked)

            Button { m.act(.switchPhone(phone.id)) } label: {
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 6) {
                        Text(phone.name)
                            .font(.system(size: 13, weight: selected ? .semibold : .medium))
                            .lineLimit(1)
                        if linked, let battery = m.battery {
                            Spacer(minLength: 4)
                            batteryBadge(battery)
                        }
                    }
                    if selected {
                        Text(connectionDetail(phone, linked: linked))
                            .font(.system(size: 11)).foregroundStyle(.secondary)
                            .lineLimit(1).truncationMode(.middle)
                    }
                }
                .frame(height: 38, alignment: .leading)
            }
            .buttonStyle(RowButtonStyle(padding: EdgeInsets(top: 0, leading: 2, bottom: 0, trailing: 2)))
            .disabled(selected || working)
            .accessibilityAddTraits(selected ? .isSelected : [])

            Button { m.act(.deviceSettings(phone.id)) } label: {
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                    .frame(width: 36, height: 38)
            }
            .buttonStyle(RowButtonStyle(padding: EdgeInsets(), fillsWidth: false))
            .help(settingsLabel)
            .accessibilityLabel(Text(settingsLabel))
        }
        .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(selected ? 0.045 : 0)))
    }

    private func linkControl(_ phone: PhoneProfile, selected: Bool, linked: Bool) -> some View {
        let inProgress = selected && working
        let failed = m.failedID == phone.id
        let symbol: String
        let tint: Color
        let label: String
        if inProgress {
            symbol = "" // The progress view takes the place of the glyph.
            tint = .secondary
            label = m.link == .working && !m.status.isEmpty ? m.status : L("Connecting…")
        } else if linked {
            symbol = "link"
            tint = Color(red: 0.10, green: 0.65, blue: 0.30)
            label = L("Disconnect from {0}", phone.name)
        } else if failed {
            symbol = "arrow.clockwise"
            tint = .orange
            label = L("Retry connection to {0}", phone.name)
        } else {
            symbol = "bolt.slash"
            tint = .secondary
            label = L("Connect to {0}", phone.name)
        }
        return Button {
            m.act(.toggleLink(phone.id))
        } label: {
            IconDisk(tint: tint, solid: linked && !inProgress) {
                if inProgress {
                    ProgressView().controlSize(.small).scaleEffect(0.7)
                } else {
                    Image(systemName: symbol)
                }
            }
            .frame(width: 44, height: 38)
        }
        .buttonStyle(RowButtonStyle(padding: EdgeInsets(), fillsWidth: false))
        .disabled(working)
        .help(label)
        .accessibilityLabel(Text(label))
    }

    private func batteryBadge(_ battery: AndroidBattery) -> some View {
        HStack(spacing: 3) {
            Image(systemName: battery.symbolName)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(battery.tintColor)
                .accessibilityHidden(true)
            Text(battery.percentageText)
                .font(.system(size: 11, weight: .medium).monospacedDigit())
                .foregroundStyle(.secondary)
        }
        .fixedSize()
        .help(battery.statusDescription)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text(battery.accessibilityDescription))
    }

    private func connectionDetail(_ phone: PhoneProfile, linked: Bool) -> String {
        let activeTransport = linked ? (m.phone?.transport ?? phone.transport) : phone.transport
        if activeTransport == .usb { return L("USB") }
        let info = linked ? m.phone : nil
        let serial = info?.serial ?? ""
        let device = Device(serial: serial, state: "")
        let method = L("Wireless")
        let liveEndpoint = device.isWireless ? serial : nil
        let endpoint = [info?.addr, liveEndpoint, phone.address, phone.service]
            .compactMap { $0 }.first { !$0.isEmpty }
        return endpoint.map { "\(method) · \($0)" } ?? method
    }

    private func actionRow(_ title: String, icon: String, trailing: String, action: PanelAction) -> some View {
        Button { m.act(action) } label: {
            HStack(spacing: 10) {
                IconDisk { Image(systemName: icon) }
                Text(title).font(.system(size: 13, weight: .medium)).lineLimit(1)
                Spacer(minLength: 4)
                Image(systemName: trailing)
                    .font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                    .padding(.trailing, 4)
            }
        }
        .buttonStyle(RowButtonStyle())
    }

}

private struct PanelFooter: View {
    @ObservedObject var m: PanelModel

    var body: some View {
        Text("v\(appVersion)" + (m.adbVersion.map { " · adb \($0)" } ?? ""))
            .font(.system(size: 10).monospacedDigit()).foregroundStyle(.secondary).lineLimit(1)
            .padding(.leading, 14).padding(.trailing, 8).padding(.bottom, 4)
            .fixedSize()
    }
}

/// Static approximation of the native menu for offscreen screenshots.
struct PanelPreview: View {
    var m: PanelModel
    var solid: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            PanelView(m: m)
            PanelDivider()
            Text(L("Settings")).modifier(PreviewMenuItem())
            HStack {
                Text(PhoneLog.menuTitle)
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .modifier(PreviewMenuItem())
            Text(L("Quit")).modifier(PreviewMenuItem())
            PanelDivider()
            PanelFooter(m: m)
        }
        .frame(width: PanelView.width)
        .background(solid)
    }

    private struct PreviewMenuItem: ViewModifier {
        func body(content: Content) -> some View {
            content.font(.system(size: 13)).padding(.horizontal, 14).padding(.vertical, 3)
        }
    }
}

// MARK: - Native menu host

/// AppKit draws the background, outline and shadow; SwiftUI only draws the card contents.
final class MenuPanel: NSObject, NSMenuDelegate {
    private let menu = NSMenu()
    private let model: PanelModel
    private let host: NSHostingView<PanelView>
    private let footer: NSHostingView<PanelFooter>
    private var sub: AnyCancellable?
    private var afterDismiss: (() -> Void)?
    private var presenting = false
    private(set) var isShown = false
    var didOpen: () -> Void = {}
    var didClose: () -> Void = {}

    init(model: PanelModel) {
        self.model = model
        host = NSHostingView(rootView: PanelView(m: model))
        footer = NSHostingView(rootView: PanelFooter(m: model))
        super.init()
        fit()
        menu.delegate = self
        menu.autoenablesItems = false
        addHostedItem(host)
        menu.addItem(.separator())

        addActionItem(L("Settings"), action: #selector(selectSettings(_:)))
        let logs = NSMenuItem(title: PhoneLog.menuTitle, action: nil, keyEquivalent: "")
        let submenu = NSMenu(title: logs.title)
        for log in PhoneLog.allCases {
            let item = NSMenuItem(title: log.title, action: #selector(selectLog(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = log
            submenu.addItem(item)
        }
        logs.submenu = submenu
        menu.addItem(logs)
        addActionItem(L("Quit"), action: #selector(selectQuit(_:)))
            .toolTip = L("Quit (stops adb server)")
        menu.addItem(.separator())
        addHostedItem(footer)
        sub = model.objectWillChange.sink { [weak self] _ in
            // Menu tracking uses its own run loop mode. AppKit resizes the menu when the item view's frame changes.
            RunLoop.main.perform(inModes: [.default, .eventTracking]) { [weak self] in
                guard let self, self.isShown else { return }
                self.fit()
            }
        }
    }

    func show(from statusItem: NSStatusItem) {
        guard let button = statusItem.button, !presenting else { return }
        fit()
        presenting = true
        statusItem.menu = menu
        button.performClick(nil)
        statusItem.menu = nil
        presenting = false
        let action = afterDismiss
        afterDismiss = nil
        action?()
    }

    func menuWillOpen(_ menu: NSMenu) {
        isShown = true
        didOpen()
    }

    func menuDidClose(_ menu: NSMenu) {
        isShown = false
        didClose()
    }

    func dismiss(perform action: (() -> Void)? = nil) {
        // Native items may send their action after menuDidClose but before performClick returns.
        guard presenting else { action?(); return }
        afterDismiss = action
        if isShown { menu.cancelTracking() }
    }

    @objc private func selectSettings(_ item: NSMenuItem) { model.act(.settings) }
    @objc private func selectQuit(_ item: NSMenuItem) { model.act(.quit) }

    @objc private func selectLog(_ item: NSMenuItem) {
        guard let log = item.representedObject as? PhoneLog else { return }
        model.act(.openLog(log))
    }

    @discardableResult
    private func addActionItem(_ title: String, action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        menu.addItem(item)
        return item
    }

    private func addHostedItem(_ view: NSView) {
        let item = NSMenuItem()
        item.isEnabled = true
        item.view = view
        menu.addItem(item)
    }

    private func fit() {
        for view in [host as NSView, footer as NSView] {
            view.layoutSubtreeIfNeeded()
            let size = view.fittingSize
            view.setFrameSize(NSSize(width: ceil(size.width), height: ceil(size.height)))
        }
    }
}
