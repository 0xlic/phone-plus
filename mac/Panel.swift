// 메뉴 막대 카드형 패널 (왼쪽·오른쪽·Control 클릭 공통) — 미러링 / 기기 전환 / 설정·진단
import AppKit
import Combine
import SwiftUI

/// 패널에 보여 줄 휴대폰 정보 (연결될 때 한 번 휴대폰에 물어본다)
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
        case .app: return L("앱 로그", "Application log")
        case .server: return L("ADB 서버 로그", "ADB server log")
        case .mirror: return L("미러링 로그", "Mirroring log")
        }
    }

    var url: URL {
        switch self {
        case .app: return logURL
        case .server: return serverLogURL
        case .mirror: return mirrorLogURL
        }
    }

    static var menuTitle: String { L("로그", "Logs") }
}

enum PanelAction {
    case mirror, copyAddress, pair, permission, settings, quit
    case openLog(PhoneLog)
    case switchPhone(UUID), launchApp(String), retryPrevious(UUID)
    case toggleLink(UUID), deviceSettings(UUID), moreDevices
}

enum PanelLatency: Equatable {
    case hidden, measuring, measured(Int), unavailable
}

final class PanelModel: ObservableObject {
    @Published var link: LinkState = .working
    @Published var status = ""
    @Published var phone: PhoneInfo?
    @Published var lastName: String?
    @Published var phones: [PhoneProfile] = []
    @Published var activeID: UUID?
    @Published var failedPreviousID: UUID?
    @Published var failedID: UUID?
    @Published var paused = false
    @Published var busy = false
    @Published var mirroring = false
    @Published var latency: PanelLatency = .hidden
    @Published var needsPermission = false
    @Published var now = Date()
    @Published var adbVersion: String?

    var working: Bool { busy || (!paused && link == .working) }
    var canCast: Bool { mirroring || (!working && !paused && link == .connected) }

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
    @ViewBuilder var glyph: Glyph

    var body: some View {
        ZStack {
            Circle().fill(tint.opacity(0.08))
            glyph.font(.system(size: 12, weight: .medium))
        }
        .foregroundStyle(tint)
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

private struct PanelDivider: View {
    var body: some View { Rectangle().fill(Color.primary.opacity(0.1)).frame(height: 1).padding(.horizontal, 8).padding(.vertical, 5) }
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
            mirrorRow
            PanelDivider()
            ForEach(visiblePhones) { phone in deviceRow(phone) }
            if m.phones.count > 3 {
                actionRow(L("기기 더 보기", "More devices"), icon: "ellipsis", trailing: "chevron.right", action: .moreDevices)
                PanelDivider()
            }
            if m.needsPermission {
                actionRow(L("로컬 네트워크 권한 열기", "Open Local Network settings"), icon: "network", trailing: "arrow.up.right", action: .permission)
            }
            actionRow(L("휴대폰 추가", "Add phone"), icon: "plus", trailing: "arrow.up.right", action: .pair)
                .disabled(working)
        }
        .padding(.horizontal, 6).padding(.top, 8)
        .frame(width: Self.width)
    }

    private var mirrorRow: some View {
        let tint: Color = m.canCast ? .primary : .secondary
        return HStack(spacing: 4) {
            Button { m.act(.mirror) } label: {
                HStack(spacing: 12) {
                    IconDisk(tint: tint, size: 24) { Image(systemName: m.mirroring ? "stop.fill" : "display") }
                    Text(m.mirroring ? L("미러링 중지", "Stop casting") : L("화면 미러링", "Cast screen"))
                        .font(.system(size: 13, weight: .medium)).lineLimit(1)
                        .foregroundStyle(tint)
                }
            }
            .buttonStyle(RowButtonStyle(padding: EdgeInsets(top: 4, leading: 10, bottom: 4, trailing: 10), fillsWidth: false))
            .disabled(!m.canCast)

            Spacer(minLength: 0)
            latencyView
                .font(.system(size: 11).monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(.trailing, m.latency == .hidden ? 0 : 8)
    }

    @ViewBuilder private var latencyView: some View {
        switch m.latency {
        case .hidden:
            EmptyView()
        case .measuring:
            Text(L("지연 시간 측정 중…", "Measuring latency…"))
        case .measured(let ms):
            Text(L("지연 시간: {0} ms", "Latency: {0} ms", ms))
        case .unavailable:
            Text(L("지연 시간 —", "Latency —"))
                .accessibilityLabel(Text(L("지연 시간 측정 불가", "Latency unavailable")))
        }
    }

    private func deviceRow(_ phone: PhoneProfile) -> some View {
        let selected = phone.id == m.activeID
        let linked = selected && !m.paused && m.link == .connected
        let settingsLabel = L("{0} 설정", "Settings for {0}", phone.name)
        return HStack(spacing: 0) {
            linkControl(phone, selected: selected, linked: linked)

            Button { m.act(.switchPhone(phone.id)) } label: {
                VStack(alignment: .leading, spacing: 1) {
                    Text(phone.name).font(.system(size: 13, weight: selected ? .semibold : .medium)).lineLimit(1)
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
            label = m.link == .working && !m.status.isEmpty ? m.status : L("연결하는 중…", "Connecting…")
        } else if linked {
            symbol = "link"
            tint = .green
            label = L("{0} 연결 끊기", "Disconnect from {0}", phone.name)
        } else if failed {
            symbol = "arrow.clockwise"
            tint = .orange
            label = L("{0} 연결 다시 시도", "Retry connection to {0}", phone.name)
        } else {
            symbol = "bolt.slash"
            tint = .secondary
            label = L("{0}에 연결", "Connect to {0}", phone.name)
        }
        return Button {
            m.act(.toggleLink(phone.id))
        } label: {
            IconDisk(tint: tint) {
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

    private func connectionDetail(_ phone: PhoneProfile, linked: Bool) -> String {
        let activeTransport = linked ? (m.phone?.transport ?? phone.transport) : phone.transport
        if activeTransport == .usb { return L("USB", "USB") }
        let info = linked ? m.phone : nil
        let serial = info?.serial ?? ""
        let device = Device(serial: serial, state: "")
        let method = L("무선", "Wireless")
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
            Text(L("설정", "Settings")).modifier(PreviewMenuItem())
            HStack {
                Text(PhoneLog.menuTitle)
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .modifier(PreviewMenuItem())
            Text(L("종료", "Quit")).modifier(PreviewMenuItem())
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

        addActionItem(L("설정", "Settings"), action: #selector(selectSettings(_:)))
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
        addActionItem(L("종료", "Quit"), action: #selector(selectQuit(_:)))
            .toolTip = L("종료 (adb 서버도 종료)", "Quit (stops adb server)")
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
