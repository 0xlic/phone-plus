// 메뉴 막대 카드형 패널 (아이콘 왼쪽 클릭) — 현재 기기·앱 실행 / 기기 전환 / 설정·진단
// 행 오른쪽 끝 기호로 동작을 알린다: › 안에서 펼침, ↗ 다른 창 열기, ↻ 다시 연결
// 오른쪽 클릭(또는 control-클릭)은 예전 메뉴 그대로 (⌘R ⌘M 단축키, 로그인할 때 자동 실행 등)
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
}

enum PanelAction {
    case mirror, reconnect, copyAddress, pair, diagnostics, permission, settings, quit, mirrorLog
    case switchPhone(UUID), disconnect, launchApp(String), retryPrevious(UUID)
}

final class PanelModel: ObservableObject {
    @Published var link: LinkState = .working
    /// 다시 붙이는 중일 때 보여 줄 문구 (연결하는 중… / 미러링 준비 중…)
    @Published var status = ""
    @Published var phone: PhoneInfo?
    @Published var lastName: String?
    @Published var phones: [PhoneProfile] = []
    @Published var activeID: UUID?
    @Published var failedPreviousID: UUID?
    @Published var paused = false
    @Published var busy = false
    @Published var mirroring = false
    @Published var needsPermission = false
    @Published var now = Date()
    @Published var adbVersion: String?

    // Published so the native menu refits when either disclosure changes.
    @Published fileprivate var deviceExpanded = false
    @Published fileprivate var switcherExpanded = false

    // Compatibility with the existing snapshot fixtures; expands the device card now.
    var showOptions: Bool {
        get { deviceExpanded }
        set { deviceExpanded = newValue }
    }

    var act: (PanelAction) -> Void = { _ in }

    init(mirror: ScreenMirror) {} // Retained for the app and snapshot callers for now.
}

// MARK: - 모양

/// 행: 마우스를 올리면 배경을 옅게 칠한다
struct RowButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { RowBody(configuration: configuration) }

    struct RowBody: View {
        let configuration: ButtonStyleConfiguration
        @State var hover = false
        var body: some View {
            configuration.label
                .padding(.horizontal, 8).padding(.vertical, 5)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(configuration.isPressed ? 0.1 : hover ? 0.06 : 0)))
                .onHover { hover = $0 }
        }
    }
}

/// 바닥의 작은 테두리 버튼 (설정·종료)
struct SmallBorderButton: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12))
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(configuration.isPressed ? 0.1 : 0)))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.primary.opacity(0.2), lineWidth: 1))
            .contentShape(Rectangle())
    }
}

/// 둥근 아이콘 자리 (옅은 회색 원 안에 기호)
struct RowIcon: View {
    var symbol: String? = nil
    var image: NSImage? = nil
    var tint: Color = .primary
    var body: some View {
        ZStack {
            Circle().fill(Color.primary.opacity(0.07))
            if let image {
                Image(nsImage: image).renderingMode(.template).resizable().interpolation(.high).frame(width: 16, height: 16)
            } else if let symbol {
                Image(systemName: symbol).font(.system(size: 12, weight: .medium))
            }
        }
        .foregroundColor(tint)
        .frame(width: 28, height: 28)
    }
}

/// 제목 / 회색 보조 줄 / 오른쪽 끝 기호
struct PanelRow<Trailing: View>: View {
    let icon: RowIcon
    let title: String
    var detail: String? = nil
    @ViewBuilder var trailing: Trailing
    var body: some View {
        HStack(spacing: 10) {
            icon
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.system(size: 13, weight: .medium)).lineLimit(1)
                if let detail {
                    Text(detail).font(.system(size: 11)).foregroundColor(.secondary).lineLimit(1)
                }
            }
            Spacer(minLength: 4)
            trailing.font(.system(size: 11, weight: .semibold)).foregroundColor(.secondary.opacity(0.8))
        }
    }
}

struct SectionTitle: View {
    let text: String
    var body: some View {
        Text(text).font(.system(size: 11)).foregroundColor(.secondary)
            .padding(.horizontal, 8).padding(.top, 2).padding(.bottom, 1)
    }
}

/// 구역 사이 가는 선
struct PanelDivider: View {
    var body: some View { Rectangle().fill(Color.primary.opacity(0.1)).frame(height: 1).padding(.horizontal, 8).padding(.vertical, 5) }
}

// MARK: - 패널 화면

struct PanelView: View {
    @ObservedObject var m: PanelModel
    /// 스냅샷: 반투명 재질 대신 단색 바탕
    var solid: Color? = nil

    static let phoneGlyph: NSImage? = {
        guard let img = statusMasks.body?.copy() as? NSImage else { return nil }
        img.isTemplate = true
        return img
    }()

    private var currentPhone: PhoneProfile? { m.phones.first { $0.id == m.activeID } }
    private var legacyPhone: PhoneInfo? { m.phones.isEmpty && !m.paused && m.link == .connected ? m.phone : nil }
    private var working: Bool { m.busy || (!m.paused && m.link == .working) }
    private var connected: Bool { !m.paused && m.link == .connected && (currentPhone != nil || legacyPhone != nil) }

    private var connectionStatus: String {
        if working {
            if m.link == .working && !m.status.isEmpty { return m.status }
            return L("연결하는 중…", "Connecting…")
        }
        if m.paused { return L("자동 재연결 일시 중지됨", "Auto-reconnect paused") }
        if !connected, currentPhone != nil, !m.status.isEmpty { return m.status }
        return connected ? L("무선으로 연결됨", "Connected wirelessly") : L("연결 끊김", "Disconnected")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            deviceSection
            if !connected && !working && currentPhone != nil { reconnectButton }
            if !m.paused, let id = m.failedPreviousID { previousFailure(id) }
            PanelDivider()
            if m.phones.count < 2 && m.activeID != nil || m.phones.isEmpty { addPhone }
            else { switcher }
            if m.needsPermission {
                PanelDivider()
                permissionNotice
            }
            PanelDivider()
            footer
        }
        .padding(.horizontal, 6).padding(.top, 8).padding(.bottom, 8)
        .frame(width: 320)
        .background(solid ?? .clear)
    }

    @ViewBuilder private var deviceSection: some View {
        if currentPhone != nil || legacyPhone != nil {
            Button { m.deviceExpanded.toggle() } label: { currentDeviceRow }
                .buttonStyle(RowButtonStyle())
            if m.deviceExpanded {
                deviceActions
            }
        } else {
            PanelRow(icon: phoneIcon(tint: .secondary),
                     title: (m.phones.isEmpty ? m.lastName : nil) ?? L("연결된 휴대폰 없음", "No phone connected"),
                     detail: connectionStatus) { statusIndicator }
                .padding(.horizontal, 8).padding(.vertical, 5)
        }
    }

    private var currentDeviceRow: some View {
        let model = currentPhone?.model ?? legacyPhone?.android.map { "Android \($0)" }
        let status = m.mirroring && connected && !working ? L("미러링 중", "Mirroring") : connectionStatus
        let detail = [model, status].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
        return PanelRow(icon: phoneIcon(), title: currentPhone?.name ?? legacyPhone?.name ?? L("휴대폰", "Phone"), detail: detail) {
            HStack(spacing: 8) {
                statusIndicator
                chevron(expanded: m.deviceExpanded)
            }
        }
    }

    private var deviceActions: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let phone = currentPhone {
                SectionTitle(text: L("앱", "Apps"))
                if phone.apps.isEmpty {
                    Text(L("실행할 수 있는 앱이 없어요", "No apps available"))
                        .font(.system(size: 11)).foregroundColor(.secondary)
                        .padding(.horizontal, 8).padding(.vertical, 5)
                } else {
                    boundedRows(count: phone.apps.count) {
                        ForEach(phone.apps) { app in
                            actionRow(app.name.isEmpty ? app.package : app.name, icon: "app", trailing: "arrow.up.right",
                                      action: .launchApp(app.package))
                        }
                    }
                    .disabled(working)
                }
            }
            actionRow(m.mirroring ? L("미러링 중지", "Stop mirroring") : L("화면 미러링", "Screen mirroring"),
                      icon: "macwindow", trailing: m.mirroring ? "stop.fill" : "arrow.up.right", action: .mirror)
                .disabled(working && !m.mirroring)
            if !m.paused {
                actionRow(L("연결 끊기", "Disconnect"), icon: "link.badge.minus", action: .disconnect)
                    .disabled(working)
            }
        }
        .padding(.leading, 12)
    }

    private var switcher: some View {
        VStack(spacing: 0) {
            Button { m.switcherExpanded.toggle() } label: {
                PanelRow(icon: RowIcon(symbol: "arrow.left.arrow.right"), title: L("휴대폰 전환", "Switch phone")) {
                    chevron(expanded: m.switcherExpanded)
                }
            }
            .buttonStyle(RowButtonStyle())
            if m.switcherExpanded {
                VStack(spacing: 0) {
                    boundedRows(count: m.phones.count) {
                        ForEach(m.phones) { phone in
                            let isActive = phone.id == m.activeID
                            Button {
                                m.deviceExpanded = false
                                m.switcherExpanded = false
                                m.act(.switchPhone(phone.id))
                            } label: {
                                PanelRow(icon: phoneIcon(), title: phone.name, detail: phone.model.isEmpty ? nil : phone.model) {
                                    if isActive { Image(systemName: "checkmark") }
                                }
                            }
                            .buttonStyle(RowButtonStyle())
                            .disabled(working || (isActive && connected))
                            .accessibilityAddTraits(isActive ? .isSelected : [])
                        }
                    }
                    addPhone
                }
                .padding(.leading, 12)
            }
        }
    }

    private var addPhone: some View {
        actionRow(L("휴대폰 추가", "Add phone"), icon: "plus", trailing: "arrow.up.right", action: .pair)
            .disabled(working)
    }

    private var reconnectButton: some View {
        actionRow(L("다시 연결", "Reconnect"), icon: "arrow.clockwise", action: .reconnect)
    }

    private func previousFailure(_ id: UUID) -> some View {
        let name = m.phones.first { $0.id == id }?.name
        let title = name.map { L("{0}(으)로 돌아가기", "Reconnect to {0}", $0) } ?? L("이전 휴대폰으로 돌아가기", "Reconnect to the previous phone")
        return actionRow(title, icon: "arrow.uturn.backward", action: .retryPrevious(id))
            .disabled(working)
    }

    private func actionRow(_ title: String, detail: String? = nil, icon: String, trailing: String? = nil, action: PanelAction) -> some View {
        Button { m.act(action) } label: {
            PanelRow(icon: RowIcon(symbol: icon), title: title, detail: detail) {
                if let trailing { Image(systemName: trailing) }
            }
        }
        .buttonStyle(RowButtonStyle())
    }

    // Long lists scroll without pushing the menu's other actions off-screen.
    @ViewBuilder private func boundedRows<Rows: View>(count: Int, @ViewBuilder rows: () -> Rows) -> some View {
        if count > 4 {
            ScrollView { LazyVStack(spacing: 0, content: rows) }
                .frame(height: 152)
        } else {
            VStack(spacing: 0, content: rows)
        }
    }

    private func phoneIcon(tint: Color = .primary) -> RowIcon {
        RowIcon(symbol: "iphone", image: Self.phoneGlyph, tint: tint)
    }

    private func chevron(expanded: Bool) -> some View {
        Image(systemName: "chevron.right").rotationEffect(.degrees(expanded ? 90 : 0))
    }

    @ViewBuilder private var statusIndicator: some View {
        if working {
            ProgressView().controlSize(.small).scaleEffect(0.6).frame(width: 14, height: 14)
        } else {
            Circle().fill(connected ? Color(hex: 0x30C25B) : Color(hex: 0xE5484D)).frame(width: 7, height: 7)
        }
    }

    var permissionNotice: some View {
        Button { m.act(.permission) } label: {
            PanelRow(icon: RowIcon(symbol: "exclamationmark.triangle.fill", tint: Color(hex: 0xE8890C)), title: L("로컬 네트워크 권한이 필요해요", "Local Network permission needed"),
                     detail: L("시스템 설정에서 이 앱을 허용", "Allow this app in System Settings")) { Image(systemName: "arrow.up.right") }
        }.buttonStyle(RowButtonStyle())
    }

    // 버전 · adb 버전 / 진단 · 설정 · 종료
    private var footer: some View {
        HStack(spacing: 6) {
            Text("v\(appVersion)" + (m.adbVersion.map { " · adb \($0)" } ?? ""))
                .font(.system(size: 11).monospacedDigit()).foregroundColor(.secondary).lineLimit(1)
            Spacer(minLength: 0)
            Button(L("진단 보기", "Diagnostics")) { m.act(.diagnostics) }.buttonStyle(SmallBorderButton())
            Button(L("설정", "Settings")) { m.act(.settings) }.buttonStyle(SmallBorderButton())
            Button(L("종료", "Quit")) { m.act(.quit) }.buttonStyle(SmallBorderButton())
                .help(L("종료 (adb 서버도 종료)", "Quit (stops adb server)"))
        }
        .padding(.horizontal, 8).padding(.top, 1)
    }
}

// MARK: - Native menu host

/// AppKit draws the background, outline and shadow; SwiftUI only draws the card contents.
final class MenuPanel {
    private let menu = NSMenu()
    private let cardItem = NSMenuItem()
    private let host: NSHostingView<PanelView>
    private var sub: AnyCancellable?
    private var afterDismiss: (() -> Void)?
    private(set) var isShown = false

    init(model: PanelModel) {
        host = NSHostingView(rootView: PanelView(m: model))
        fit()
        menu.autoenablesItems = false
        cardItem.isEnabled = true
        cardItem.view = host
        menu.addItem(cardItem)
        sub = model.objectWillChange.sink { [weak self] _ in
            // Menu tracking uses its own run loop mode. AppKit resizes the menu when the item view's frame changes.
            RunLoop.main.perform(inModes: [.default, .eventTracking]) { [weak self] in
                guard let self, self.isShown else { return }
                self.fit()
            }
        }
    }

    func show(from statusItem: NSStatusItem) {
        guard let button = statusItem.button, !isShown else { return }
        fit()
        isShown = true
        statusItem.menu = menu
        button.performClick(nil)
        statusItem.menu = nil
        isShown = false
        let action = afterDismiss
        afterDismiss = nil
        action?()
    }

    func dismiss(perform action: (() -> Void)? = nil) {
        guard isShown else { action?(); return }
        afterDismiss = action
        menu.cancelTracking()
    }

    private func fit() {
        host.layoutSubtreeIfNeeded()
        let size = host.fittingSize
        host.setFrameSize(NSSize(width: ceil(size.width), height: ceil(size.height)))
    }
}
