import AppKit
import Combine
import SwiftUI
import UniformTypeIdentifiers

// Shared styling for the settings window and its setup flow.
enum PhoneWindowLayout {
    static let detailPadding: CGFloat = 26
    static let sidebarWidth: CGFloat = 205
}

struct PhoneWindowIcon: View {
    let symbol: String
    var color: Color = .accentColor

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 12).fill(color.opacity(0.10))
            Image(systemName: symbol).font(.system(size: 26, weight: .medium)).foregroundStyle(color)
        }
        .frame(width: 48, height: 48)
        .accessibilityHidden(true)
    }
}

func settingsCard<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
    content()
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
}

struct SettingsInfoButton: View {
    let text: String
    @State private var showing = false
    @State private var hovered = false

    var body: some View {
        Button {
            showing.toggle()
        } label: {
            Image(systemName: "info.circle")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(showing || hovered ? Color.accentColor : Color.secondary)
                .frame(width: 20, height: 20)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .help(L("More information"))
        .accessibilityLabel(L("More information"))
        .popover(isPresented: $showing, arrowEdge: .bottom) {
            Text(text)
                .font(.callout)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(width: 280, alignment: .leading)
                .padding(12)
        }
    }
}

struct SettingsResetButton: View {
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: "arrow.uturn.backward.circle.fill")
                .font(.system(size: 14))
                .foregroundStyle(hovered ? Color.primary : Color.secondary)
                .frame(width: 18, height: 18)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .help(L("Restore Default"))
        .accessibilityLabel(L("Restore Default"))
    }
}

final class SettingsModel: ObservableObject {
    let store: PhoneStore
    @Published var connectedID: UUID? {
        didSet { if oldValue != connectedID { connectionGeneration = UUID() } }
    }
    private(set) var connectionGeneration = UUID()
    @Published var liveAddress: String?
    @Published var liveTransport: PhoneTransport?
    @Published var liveBattery: AndroidBattery?
    @Published var working = false
    @Published var projectionTargets: [ScreenMirror.Target] = []
    @Published var connectingID: UUID?
    @Published var readingCatalog = false
    @Published var failedID: UUID?
    @Published var previousID: UUID?
    @Published var failure: String?
    @Published var needsRepair = false
    @Published var requestedSelection: UUID?
    @Published var devicesRequest = UUID()
    @Published private(set) var appIcons: [UUID: [String: NSImage]] = [:]

    func setAppIcon(_ data: Data?, profileID: UUID, package: String) {
        let image = data.flatMap { NSImage(data: $0) }
        if let image, image.isValid {
            appIcons[profileID, default: [:]][package] = image
        } else if var icons = appIcons[profileID], icons.removeValue(forKey: package) != nil {
            appIcons[profileID] = icons.isEmpty ? nil : icons
        }
    }

    var add: () -> Void = {}
    var connect: (UUID) -> Void = { _ in }
    var disconnect: () -> Void = {}
    var remove: (UUID) -> Void = { _ in }
    var repair: (UUID) -> Void = { _ in }
    var catalog: (UUID, Bool, @escaping (Result<[ProjectionApp], Error>) -> Void) -> Void = { _, _, done in
        done(.failure(CocoaError(.featureUnsupported)))
    }
    var performProjectionAction: (DeviceProjectionAction, UUID) -> Void = { _, _ in }
    var launch: (UUID, String) -> Void = { _, _ in }
    var revealShortcuts: (UUID) -> Void = { _ in }
    var testNotification: () -> Void = {}
    var testCall: () -> Void = {}
    var testSms: () -> Void = {}
    var testLowBattery: () -> Void = {}
    var diagnostics: () -> Void = {}
    var refreshBattery: () -> Void = {}
    var onMenuBarDisplayChanged: () -> Void = {}
    var onAlertSettingsChanged: () -> Void = {}
    var onFileMountSettingsChanged: () -> Void = {}
    var loadNotificationAppIcons: (UUID) -> Void = { _ in }

    init(store: PhoneStore) { self.store = store }
}

private enum PhoneSettingsSheet: Identifiable {
    case renamePhone(PhoneProfile)
    case appPicker(UUID)

    var id: String {
        switch self {
        case .renamePhone(let phone): return "rename-phone-\(phone.id)"
        case .appPicker(let id): return "app-picker-\(id)"
        }
    }
}

// Application appearance is stored independently of any phone profile.
enum PaneoAppearance: String, CaseIterable {
    case system, light, dark

    static let defaultsKey = "paneo.appearance"
    static var saved: Self {
        UserDefaults.standard.string(forKey: defaultsKey).flatMap(Self.init(rawValue:)) ?? .system
    }

    var title: String {
        switch self {
        case .system: return L("Follow System")
        case .light: return L("Light")
        case .dark: return L("Dark")
        }
    }

    @MainActor static func applySaved() {
        switch saved {
        case .system: NSApp.appearance = nil
        case .light: NSApp.appearance = NSAppearance(named: .aqua)
        case .dark: NSApp.appearance = NSAppearance(named: .darkAqua)
        }
    }
}

/// A miniature Paneo window keeps the three appearances distinguishable even
/// when the surrounding app is using a different color scheme.
struct AppearanceChoices: View {
    @Binding var selection: PaneoAppearance

    private func miniature(dark: Bool) -> some View {
        let ink = dark ? Color.white : Color.black
        return ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 5).fill(Color(white: dark ? 0.15 : 0.98))
            HStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 1.5) {
                        ForEach([Color.red, .yellow, .green].indices, id: \.self) { i in
                            Circle().fill([Color.red, .yellow, .green][i]).frame(width: 3, height: 3)
                        }
                    }
                    Capsule().fill(Color.blue.opacity(0.65)).frame(height: 4)
                    Capsule().fill(ink.opacity(0.2)).frame(height: 3)
                    Spacer(minLength: 0)
                }.padding(4).frame(width: 24).background(ink.opacity(0.07))
                VStack(alignment: .leading, spacing: 4) {
                    Capsule().fill(ink.opacity(0.48)).frame(width: 17, height: 3)
                    RoundedRectangle(cornerRadius: 2).fill(ink.opacity(0.12)).frame(height: 8)
                    RoundedRectangle(cornerRadius: 2).fill(ink.opacity(0.09)).frame(height: 6)
                }.padding(5)
            }
        }.frame(width: 72, height: 42).clipShape(RoundedRectangle(cornerRadius: 5))
    }

    var body: some View {
        HStack(spacing: 12) {
            ForEach(PaneoAppearance.allCases, id: \.self) { mode in
                Button {
                    selection = mode
                } label: {
                    VStack(spacing: 6) {
                        ZStack {
                            RoundedRectangle(cornerRadius: 9).fill(LinearGradient(colors: [.cyan, .blue, .indigo], startPoint: .topLeading, endPoint: .bottomTrailing))
                            miniature(dark: mode == .dark)
                                .overlay {
                                    if mode == .system {
                                        miniature(dark: true).mask(Path { p in
                                            p.move(to: CGPoint(x: 42, y: 0)); p.addLine(to: CGPoint(x: 72, y: 0))
                                            p.addLine(to: CGPoint(x: 72, y: 42)); p.addLine(to: CGPoint(x: 30, y: 42)); p.closeSubpath()
                                        })
                                    }
                                }
                        }
                        .frame(width: 96, height: 64)
                        .padding(3)
                        .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(selection == mode ? Color.accentColor : .clear, lineWidth: 2.5) }
                        Text(mode.title).font(.callout.weight(selection == mode ? .semibold : .regular))
                    }.contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(mode.title)
                .accessibilityAddTraits(selection == mode ? .isSelected : [])
            }
        }
    }
}

private enum PhoneSettingsPage: String, Hashable, CaseIterable {
    case devices, apps, notificationApps, general, mirror, alerts, capture, shortcuts, logs, about

    var title: String {
        switch self {
        case .devices: return L("Devices")
        case .apps: return L("App Projection")
        case .notificationApps: return L("Notification Management")
        case .general: return L("General")
        case .mirror: return L("Screen mirroring")
        case .alerts: return L("Alerts & Continuity")
        case .capture: return L("Recording & Screenshots")
        case .shortcuts: return L("Keyboard Shortcuts")
        case .logs: return PhoneLog.menuTitle
        case .about: return L("About")
        }
    }

    var symbol: String {
        switch self {
        case .devices: return "iphone"
        case .apps: return "square.stack.3d.up.fill"
        case .notificationApps: return "bell.badge"
        case .general: return "slider.horizontal.3"
        case .mirror: return "rectangle.on.rectangle"
        case .alerts: return "bell.and.waves.left.and.right"
        case .capture: return "film"
        case .shortcuts: return "command"
        case .logs: return "text.alignleft"
        case .about: return "info.circle"
        }
    }

    var artworkName: String? {
        switch self {
        case .apps: return "sidebar-apps"
        case .notificationApps: return "sidebar-notifications"
        case .general: return "sidebar-general"
        case .mirror: return "sidebar-mirror"
        case .alerts: return "sidebar-alerts"
        case .capture: return "sidebar-video"
        case .shortcuts: return "sidebar-shortcuts"
        case .logs: return "sidebar-logs"
        case .about: return "sidebar-about"
        case .devices: return nil
        }
    }
}

private final class PhoneSettingsNavigation: ObservableObject {
    struct Location: Equatable {
        var page: PhoneSettingsPage
        var phoneID: UUID?
    }

    @Published private var index = 0
    private var history: [Location]
    var location: Location { history[index] }
    var canGoBack: Bool { index > 0 }
    var canGoForward: Bool { index + 1 < history.count }

    init(phoneID: UUID?) { history = [Location(page: .devices, phoneID: phoneID)] }

    func show(_ page: PhoneSettingsPage, phoneID: UUID? = nil) {
        let next = Location(page: page, phoneID: phoneID ?? location.phoneID)
        guard next != location else { return }
        history.replaceSubrange((index + 1)..., with: [next])
        index += 1
    }

    func back() { if canGoBack { index -= 1 } }
    func forward() { if canGoForward { index += 1 } }

    // Browsing a saved phone doesn't change the active connection. If a device was
    // removed while this window was open, old history entries fall back safely.
    static func preferredPhone(model: SettingsModel, store: PhoneStore) -> PhoneProfile? {
        [model.requestedSelection, model.failedID, model.connectedID, store.activeID]
            .compactMap { store.phone($0) }.first ?? store.phones.first
    }

    func selectedPhone(model: SettingsModel, store: PhoneStore) -> PhoneProfile? {
        store.phone(location.phoneID) ?? Self.preferredPhone(model: model, store: store)
    }
}

private struct DeviceAvatar: View {
    static let image = Bundle.main.image(forResource: "interface-phone")
    let height: CGFloat

    var body: some View {
        Group {
            if let image = Self.image {
                Image(nsImage: image).resizable().scaledToFit()
            } else {
                Image(systemName: "iphone").font(.system(size: height * 0.7, weight: .light))
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: height * 0.54, height: height)
        .accessibilityHidden(true)
    }
}

private struct PhoneSettingsStatus: View {
    let phone: PhoneProfile
    let connected: Bool
    let failed: Bool
    var liveTransport: PhoneTransport? = nil
    var compact = false

    private var text: String {
        if connected {
            return (liveTransport ?? phone.transport) == .usb ? L("USB connected") : L("Wi-Fi connected")
        }
        return failed ? L("Connection failed") : L("Offline")
    }

    var body: some View {
        HStack(spacing: 5) {
            Circle().fill(connected ? Color.green : failed ? Color.orange : Color.secondary.opacity(0.5))
                .frame(width: 6, height: 6)
                .accessibilityHidden(true)
            Text(text).lineLimit(1).minimumScaleFactor(compact ? 0.8 : 1)
        }
        .font(compact ? .caption : .callout)
        .foregroundStyle(.secondary)
    }
}

private struct PhoneSettingsSidebar: View {
    @ObservedObject var model: SettingsModel
    @ObservedObject var store: PhoneStore
    @ObservedObject var navigation: PhoneSettingsNavigation
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private var selection: PhoneProfile? { navigation.selectedPhone(model: model, store: store) }
    private var listSelection: Binding<PhoneSettingsPage?> {
        Binding(get: { navigation.location.page == .devices ? nil : navigation.location.page },
                set: { if let page = $0 { navigation.show(page, phoneID: selection?.id) } })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Button { navigation.show(.devices, phoneID: selection?.id) } label: {
                HStack(spacing: 10) {
                    DeviceAvatar(height: 45)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(selection?.name ?? PhoneSettingsPage.devices.title)
                            .font(.headline).lineLimit(1)
                        if let phone = selection {
                            PhoneSettingsStatus(phone: phone, connected: model.connectedID == phone.id,
                                                failed: model.failedID == phone.id,
                                                liveTransport: model.connectedID == phone.id ? model.liveTransport : nil,
                                                compact: true)
                        } else {
                            Text(L("No saved devices"))
                                .font(.callout).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                    Spacer(minLength: 2)
                    Image(systemName: "chevron.forward").font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary).accessibilityHidden(true)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(RoundedRectangle(cornerRadius: 13))
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(navigation.location.page == .devices ? .isSelected : [])
            .accessibilityIdentifier("paneo-settings-devices")
            .help(PhoneSettingsPage.devices.title)
            .modifier(DeviceSidebarSurface(reduceTransparency: reduceTransparency,
                                            selected: navigation.location.page == .devices))
            .padding(.horizontal, 10)
            .padding(.top, 8)

            List(selection: listSelection) {
                Section(L("This Device")) {
                    row(.apps)
                    row(.notificationApps)
                }
                Section(L("Application")) {
                    row(.general)
                    row(.mirror)
                    row(.alerts)
                    row(.capture)
                    row(.shortcuts)
                    row(.logs)
                    row(.about)
                }
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func row(_ page: PhoneSettingsPage) -> some View {
        Label {
            Text(page.title)
        } icon: {
            Group {
                if let artworkName = page.artworkName,
                   let artwork = Bundle.main.image(forResource: artworkName) {
                    Image(nsImage: artwork).renderingMode(.original).resizable()
                        .interpolation(.high).scaledToFit()
                } else {
                    Image(systemName: page.symbol)
                }
            }
            .frame(width: 21, height: 21)
            .accessibilityHidden(true)
        }
        .tag(page)
    }
}

private struct DeviceSidebarSurface: ViewModifier {
    let reduceTransparency: Bool
    let selected: Bool

    func body(content: Content) -> some View {
#if compiler(>=6.2)
        if #available(macOS 26, *), !reduceTransparency {
            content.glassEffect(.regular.interactive(), in: RoundedRectangle(cornerRadius: 13))
        } else {
            fallback(content)
        }
#else
        fallback(content)
#endif
    }

    private func fallback(_ content: Content) -> some View {
        content
            .background(selected ? Color.accentColor.opacity(0.12) : Color(nsColor: .controlBackgroundColor),
                        in: RoundedRectangle(cornerRadius: 13))
            .overlay {
                RoundedRectangle(cornerRadius: 13).strokeBorder(Color(nsColor: .separatorColor))
                    .allowsHitTesting(false)
            }
    }
}

private struct AddDeviceButtonStyle: ViewModifier {
    func body(content: Content) -> some View {
#if compiler(>=6.2)
        if #available(macOS 26, *) {
            content.buttonStyle(.glassProminent)
        } else {
            content.buttonStyle(.borderedProminent)
        }
#else
        content.buttonStyle(.borderedProminent)
#endif
    }
}

private struct PhoneSettingsView: View {
    @ObservedObject var model: SettingsModel
    @ObservedObject var store: PhoneStore
    @ObservedObject var navigation: PhoneSettingsNavigation
    @AppStorage(PaneoAppearance.defaultsKey) private var appearance = PaneoAppearance.system
    @AppStorage(MirrorPreferences.audioKey) private var mirrorAudio = true
    @AppStorage(MirrorPreferences.alwaysOnTopKey) private var mirrorAlwaysOnTop = false
    @AppStorage(MirrorPreferences.turnScreenOffKey) private var mirrorTurnScreenOff = false
    @AppStorage(MirrorPreferences.preventAutoLockKey) private var mirrorPreventAutoLock = false
    @AppStorage(VideoSettings.qualityKey) private var videoQuality = MirrorQuality.normal
    @AppStorage(VideoSettings.frameRateKey) private var videoFrameRate = VideoFrameRate.device
    @AppStorage(VideoSettings.resolutionKey) private var videoResolution = VideoResolution.original
    @AppStorage(VideoSettings.customBitRateKey) private var useCustomBitRate = false
    @AppStorage(VideoSettings.bitRateKey) private var videoBitRate = VideoSettings.defaultBitRate
    @AppStorage(VideoSettings.recordingsFolderKey) private var recordingsFolderPath = ""
    @AppStorage(VideoSettings.recordAudioKey) private var recordAudio = true
    @AppStorage(VideoSettings.revealRecordingKey) private var revealRecording = false
    @AppStorage(VideoSettings.screenshotsFolderKey) private var screenshotsFolderPath = ""
    @AppStorage(VideoSettings.copyScreenshotToClipboardKey) private var copyScreenshotToClipboard = true
    @AppStorage(AlertSettings.notificationsEnabledKey) private var notificationsEnabled = false
    @AppStorage(AlertSettings.notificationsMuteWhileMirroringKey) private var muteNotificationsWhileMirroring = true
    @AppStorage(AlertSettings.callsEnabledKey) private var callsEnabled = true
    @AppStorage(AlertSettings.callsShowActiveBarKey) private var showActiveCallBar = true
    @AppStorage(AlertSettings.smsEnabledKey) private var smsEnabled = true
    @AppStorage(AlertSettings.smsAutoCopyKey) private var smsAutoCopy = true
    @AppStorage(AlertSettings.lowBatteryEnabledKey) private var lowBatteryEnabled = true
    @AppStorage(AlertSettings.lowBatteryThresholdKey) private var lowBatteryThreshold = AlertSettings.defaultLowBatteryThreshold
    @State private var sheet: PhoneSettingsSheet?
    @State private var removal: PhoneProfile?
    @AppStorage("mirrorOnStartup") private var mirrorOnStartup = false
    @AppStorage(MenuBarPreferences.showBatteryKey) private var showMenuBarBattery = false
    @AppStorage(FileMountPreferences.autoMountKey) private var autoMountInFinder = true
    @State private var launchAtLogin = AppInstall.loginItemEnabled
    @State private var query = ""
    @State private var notificationAppQuery = ""
    @State private var probe = MenuLatencyProbe()
    @State private var measurement: (target: LatencyTarget, ms: Int)?

    private var selection: PhoneProfile? { navigation.selectedPhone(model: model, store: store) }
    private var page: PhoneSettingsPage { navigation.location.page }

    private struct LatencyTarget: Equatable {
        let id: UUID
        let generation: UUID
        let address: String
    }

    private var latencyTarget: LatencyTarget? {
        guard page == .devices, let phone = selection, model.connectedID == phone.id,
              (model.liveTransport ?? phone.transport) == .wireless,
              let address = model.liveAddress, MenuLatencyProbe.endpoint(address) != nil else { return nil }
        return LatencyTarget(id: phone.id, generation: model.connectionGeneration, address: address)
    }

    private var filteredPhones: [PhoneProfile] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return store.phones }
        return store.phones.filter { $0.name.localizedStandardContains(term) || $0.model.localizedStandardContains(term) }
    }

    var body: some View {
        ScrollView {
            pageContent
                .frame(maxWidth: 720, alignment: .leading)
                .padding(PhoneWindowLayout.detailPadding)
                .frame(maxWidth: .infinity, alignment: .top)
        }
        .id(page)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityIdentifier("phone-settings-detail")
        .onAppear {
            takeRequestedSelection()
            measureLatency(for: latencyTarget)
            if page == .devices { model.refreshBattery() }
            if page == .notificationApps, let id = selection?.id { model.loadNotificationAppIcons(id) }
        }
        .onDisappear { probe.cancel(); measurement = nil }
        .onChange(of: page) { next in
            if next == .devices { model.refreshBattery() }
            if next == .notificationApps, let id = selection?.id { model.loadNotificationAppIcons(id) }
        }
        .onChange(of: latencyTarget, perform: measureLatency)
        .onChange(of: store.phones.map(\.id)) { _ in takeRequestedSelection() }
        .onChange(of: model.requestedSelection) { _ in takeRequestedSelection() }
        .onChange(of: model.devicesRequest) { _ in navigation.show(.devices, phoneID: selection?.id) }
        .onChange(of: appearance) { _ in PaneoAppearance.applySaved() }
        .onChange(of: showMenuBarBattery) { _ in model.onMenuBarDisplayChanged() }
        .onChange(of: autoMountInFinder) { _ in model.onFileMountSettingsChanged() }
        .onChange(of: notificationsEnabled) { _ in model.onAlertSettingsChanged() }
        .onChange(of: muteNotificationsWhileMirroring) { _ in model.onAlertSettingsChanged() }
        .onChange(of: callsEnabled) { _ in model.onAlertSettingsChanged() }
        .onChange(of: showActiveCallBar) { _ in model.onAlertSettingsChanged() }
        .onChange(of: smsEnabled) { _ in model.onAlertSettingsChanged() }
        .onChange(of: smsAutoCopy) { _ in model.onAlertSettingsChanged() }
        .onChange(of: lowBatteryEnabled) { _ in model.onAlertSettingsChanged() }
        .onChange(of: lowBatteryThreshold) { _ in model.onAlertSettingsChanged() }
        .sheet(item: $sheet, content: sheetContent)
        .alert(L("Remove this phone?"), isPresented: Binding(
            get: { removal != nil }, set: { if !$0 { removal = nil } }
        ), presenting: removal) { phone in
            Button(L("Cancel"), role: .cancel) {}
            Button(L("Remove Phone"), role: .destructive) {
                guard !model.working else { return }
                model.remove(phone.id)
            }
        } message: { phone in
            Text(L("This removes the settings and projection app shortcuts for “{0}” from this Mac. Apps on the phone are not uninstalled.", phone.name))
        }
    }

    @ViewBuilder private var pageContent: some View {
        switch page {
        case .devices: devicesPage
        case .apps:
            if let phone = selection { appsSection(phone) } else { noDeviceSettings }
        case .notificationApps:
            if let phone = selection { notificationAppsSection(phone) } else { noDeviceSettings }
        case .general: generalPage
        case .mirror: mirrorPage
        case .alerts: alertsPage
        case .capture: capturePage
        case .shortcuts: ProjectionShortcutsPage()
        case .logs: logsPage
        case .about: aboutPage
        }
    }

    private var devicesPage: some View {
        VStack(alignment: .leading, spacing: 14) {
            deviceCard(selection)
            if let phone = selection, model.failedID == phone.id { failureCard(phone) }
            HStack(spacing: 8) {
                addDeviceButton
                Spacer()
                if let phone = selection {
                    if model.failedID != phone.id { connectionButton(phone) }
                    phoneActions(phone)
                }
            }
            HStack {
                sectionTitle(L("Saved Devices"))
                Spacer()
                SettingsDeviceSearch(text: $query).frame(width: 200, height: 24)
            }
            .padding(.top, 4)
            savedDevices
        }
    }

    private var addDeviceButton: some View {
        Button(action: model.add) {
            Label(L("Add Device"), systemImage: "plus")
                .padding(.horizontal, 6)
        }
        .modifier(AddDeviceButtonStyle())
        .disabled(model.working)
    }

    private func deviceCard(_ phone: PhoneProfile?) -> some View {
        let endpoint = latencyTarget.flatMap { MenuLatencyProbe.endpoint($0.address) }
        let latency = measurement.flatMap { $0.target == latencyTarget ? $0.ms : nil }
        let battery = (phone != nil && model.connectedID == phone?.id) ? model.liveBattery : nil
        return settingsCard {
            VStack(spacing: 12) {
                if let phone {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 16) {
                            deviceIdentity(phone)
                            Spacer(minLength: 0)
                            projectionActions(phone)
                        }
                        VStack(alignment: .leading, spacing: 10) {
                            deviceIdentity(phone)
                            projectionActions(phone).frame(maxWidth: .infinity, alignment: .trailing)
                        }
                    }
                } else {
                    deviceIdentity(nil).frame(maxWidth: .infinity)
                }
                Divider()
                HStack(spacing: 12) {
                    metric(L("IP Address"), value: endpoint?.host)
                    Divider().frame(height: 25)
                    metric(L("Connection Port"), value: endpoint.map { String($0.port) })
                    Divider().frame(height: 25)
                    metric(L("Network Latency"),
                           value: latency.map { L("{0} ms", $0) })
                    .help(L("TCP connection time to the current Wi-Fi debugging port."))
                    Divider().frame(height: 25)
                    batteryMetric(battery)
                }
            }
            .padding(14)
        }
    }

    private func deviceIdentity(_ phone: PhoneProfile?) -> some View {
        HStack(spacing: 13) {
            DeviceAvatar(height: 53)
            VStack(alignment: .leading, spacing: 4) {
                Text(phone?.name ?? L("No saved devices"))
                    .font(.title2.weight(.semibold)).lineLimit(2)
                if let phone {
                    PhoneSettingsStatus(phone: phone, connected: model.connectedID == phone.id,
                                        failed: model.failedID == phone.id,
                                        liveTransport: model.connectedID == phone.id ? model.liveTransport : nil)
                }
            }
        }
    }

    private func projectionActions(_ phone: PhoneProfile) -> some View {
        let connected = model.connectedID == phone.id && store.activeID == phone.id
        let mirroring = connected && model.projectionTargets.contains(.screen)
        let ready = connected && !model.working && !store.paused
        let canCast = mirroring || ready
        let canControlPower = ready && !model.projectionTargets.isEmpty
        return HStack(spacing: 6) {
            ForEach(DeviceProjectionAction.allCases, id: \.self) { action in
                Button {
                    model.performProjectionAction(action, phone.id)
                } label: {
                    Label(action.title(mirroring: mirroring), systemImage: action.symbol(mirroring: mirroring))
                        .labelStyle(.titleAndIcon)
                }
                .disabled(!(action == .mirror ? canCast : canControlPower))
            }
        }
        .buttonStyle(.bordered)
        .controlSize(.regular)
        .fixedSize()
    }

    private func metric(_ title: String, value: String?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value ?? "—").font(.body.monospacedDigit())
                .textSelection(.enabled)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private func batteryMetric(_ battery: AndroidBattery?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(L("Battery")).font(.caption).foregroundStyle(.secondary)
            if let battery {
                HStack(spacing: 5) {
                    Image(systemName: battery.symbolName)
                        .foregroundStyle(battery.tintColor)
                        .accessibilityHidden(true)
                    Text(battery.percentageText)
                        .font(.body.monospacedDigit())
                        .textSelection(.enabled)
                    if let stateLabel = battery.stateLabel {
                        Text(stateLabel)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                .lineLimit(1)
                .help(battery.statusDescription)
            } else {
                Text("—").font(.body.monospacedDigit())
                    .textSelection(.enabled)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(battery.map { Text($0.accessibilityDescription) } ?? Text(L("Battery")))
    }

    private var savedDevices: some View {
        settingsCard {
            if filteredPhones.isEmpty {
                Text(store.phones.isEmpty
                     ? L("Add a device to set up screen mirroring and projection apps.")
                     : L("No matching devices."))
                    .foregroundStyle(.secondary).padding(14)
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(filteredPhones.enumerated()), id: \.element.id) { index, phone in
                        if index > 0 { Divider().padding(.horizontal, 10) }
                        savedDeviceRow(phone)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 9))
            }
        }
    }

    private func savedDeviceRow(_ phone: PhoneProfile) -> some View {
        let selected = selection?.id == phone.id
        let connected = model.connectedID == phone.id
        return Button { navigation.show(.devices, phoneID: phone.id) } label: {
            HStack(spacing: 12) {
                DeviceAvatar(height: 35)
                VStack(alignment: .leading, spacing: 3) {
                    Text(phone.name).font(.body.weight(.medium)).lineLimit(1)
                    PhoneSettingsStatus(phone: phone, connected: connected, failed: model.failedID == phone.id,
                                        liveTransport: connected ? model.liveTransport : nil)
                }
                Spacer()
                if connected {
                    Text(L("Current"))
                        .font(.caption.weight(.medium))
                        .foregroundStyle(Color.accentColor)
                        .padding(.horizontal, 7).padding(.vertical, 3)
                        .background(Color.accentColor.opacity(0.12), in: Capsule())
                }
                if selected {
                    Image(systemName: "checkmark").fontWeight(.semibold).foregroundStyle(Color.accentColor)
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 14).padding(.vertical, 7)
            .background(selected ? Color.accentColor.opacity(0.12) : Color.clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func phoneActions(_ phone: PhoneProfile) -> some View {
        Menu {
            Button(L("Rename Phone…")) { sheet = .renamePhone(phone) }
            if model.connectedID == phone.id {
                Button(L("Reconnect")) { model.connect(phone.id) }.disabled(model.working)
            }
            Button(!phone.hasWireless ? L("Set Up USB Again…") : L("Pair Again…")) {
                model.repair(phone.id)
            }.disabled(model.working)
            Divider()
            Button(L("Remove Phone…"), role: .destructive) { removal = phone }.disabled(model.working)
        } label: {
            Image(systemName: "ellipsis.circle")
        }
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel(L("Phone Actions"))
        .help(L("Phone Actions"))
    }

    private var noDeviceSettings: some View {
        settingsCard {
            VStack(alignment: .leading, spacing: 10) {
                Text(L("Add a device to use these settings."))
                    .foregroundStyle(.secondary)
                addDeviceButton
            }
            .padding(14)
        }
    }

    private var generalPage: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                sectionTitle(L("Appearance"))
                if appearance != .system {
                    SettingsResetButton { appearance = .system }
                }
            }
            settingsCard { AppearanceChoices(selection: $appearance).padding(14) }
            sectionHeader(
                L("Startup"),
                info: L("On the next Paneo launch, connect to the last used device and open its screen mirror unless auto-reconnect is paused.")
            )
            .padding(.top, 12)
            settingsCard {
                VStack(spacing: 0) {
                    HStack {
                        Text(L("Launch at login"))
                        Spacer()
                        Toggle(L("Launch at login"), isOn: Binding(
                            get: { launchAtLogin },
                            set: { enabled in
                                AppInstall.setLoginItem(enabled)
                                launchAtLogin = AppInstall.loginItemEnabled
                            }
                        ))
                        .labelsHidden().toggleStyle(.switch).controlSize(.small)
                    }
                    .padding(.vertical, 9)
                    Divider()
                    settingsToggle(L("Automatically open screen mirroring on startup"), isOn: $mirrorOnStartup)
                }
                .padding(.horizontal, 14)
            }
            .onAppear { launchAtLogin = AppInstall.loginItemEnabled }

            sectionHeader(
                L("Menu Bar"),
                info: L("Display the connected phone’s battery percentage to the right of the Paneo icon in the menu bar.")
            )
            .padding(.top, 12)
            settingsCard {
                VStack(spacing: 0) {
                    settingsToggle(L("Show phone battery next to menu bar icon"), isOn: $showMenuBarBattery)
                }
                .padding(.horizontal, 14)
            }

            sectionHeader(
                L("File Mounting"),
                info: L("Mount the connected phone’s internal storage under Paneo in Finder’s Locations sidebar for native copy, paste, rename, move, and delete. macOS metadata files such as .DS_Store and ._* are intercepted locally and never written to your phone.")
            )
            .padding(.top, 12)
            settingsCard {
                VStack(spacing: 0) {
                    settingsToggle(L("Automatically mount connected phone in Finder"), isOn: $autoMountInFinder)
                }
                .padding(.horizontal, 14)
            }
        }
    }

    private var mirrorPage: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionHeader(
                L("Sound and Behavior"),
                info: L("Options apply to the next mirroring session. Preventing auto-lock requires scrcpy 4.0 or later and applies to screen and app mirroring.")
            )
            settingsCard {
                VStack(spacing: 0) {
                    settingsToggle(L("Forward audio"), isOn: $mirrorAudio)
                    Divider()
                    settingsToggle(L("Window always on top"), isOn: $mirrorAlwaysOnTop)
                    Divider()
                    settingsToggle(L("Turn phone screen off"), isOn: $mirrorTurnScreenOff)
                    Divider()
                    settingsToggle(L("Prevent phone auto-lock while mirroring"), isOn: $mirrorPreventAutoLock)
                }
                .padding(.horizontal, 14)
            }

            sectionHeader(
                L("Picture Parameters"),
                info: L("Applies to all new projection sessions. 720p and 1080p limit the video’s long edge to 1280 and 1920 pixels, respectively.")
            )
            .padding(.top, 12)
            settingsCard {
                VStack(spacing: 0) {
                    videoPicker(L("Quality"), selection: $videoQuality, defaultValue: .normal) {
                        ForEach(MirrorQuality.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    .disabled(useCustomBitRate)
                    Divider()
                    HStack(spacing: 12) {
                        HStack(spacing: 6) {
                            Text(L("Use custom video bitrate"))
                            if useCustomBitRate && videoBitRate != VideoSettings.defaultBitRate {
                                SettingsResetButton { videoBitRate = VideoSettings.defaultBitRate }
                            }
                        }
                        Spacer()
                        if useCustomBitRate {
                            BitRateInputField(value: $videoBitRate, range: VideoSettings.bitRateRange)
                        }
                        Toggle(L("Use custom video bitrate"), isOn: $useCustomBitRate)
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.small)
                    }
                    .padding(.vertical, 7)
                    Divider()
                    videoPicker(L("Frame rate limit"), selection: $videoFrameRate, defaultValue: .device) {
                        ForEach(VideoFrameRate.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    Divider()
                    videoPicker(L("Maximum resolution"), selection: $videoResolution, defaultValue: .original) {
                        ForEach(VideoResolution.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                }
                .padding(.horizontal, 14)
            }
        }
    }

    private var alertsPage: some View {
        let thresholdBinding = Binding<Int>(
            get: { AlertSettings.clampedThreshold(lowBatteryThreshold) },
            set: { lowBatteryThreshold = AlertSettings.clampedThreshold($0) }
        )
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                sectionHeader(
                    L("Phone Notifications"),
                    info: L("Forwards Android notifications over USB or Wi-Fi ADB without installing an app on your phone or opening screen mirroring. Clicking a notification opens the app in Paneo.\n\nSensitive lock-screen notifications may be hidden by Android privacy settings, and wireless ADB may pause while the phone sleeps.")
                )
                Spacer()
                if let phone = selection {
                    Button(L("Manage App Notifications")) {
                        navigation.show(.notificationApps, phoneID: phone.id)
                    }
                    .buttonStyle(.link)
                    .controlSize(.small)
                }
            }
            settingsCard {
                VStack(spacing: 0) {
                    settingsToggle(L("Receive phone notifications on this Mac"), isOn: $notificationsEnabled)
                    Divider()
                    settingsToggle(L("Mute notifications while mirroring"), isOn: $muteNotificationsWhileMirroring)
                        .disabled(!notificationsEnabled)
                    Divider()
                    HStack(spacing: 8) {
                        Spacer()
                        Button(L("Send Test Notification"), action: model.testNotification)
                            .disabled(!notificationsEnabled || (model.connectedID == nil && selection == nil))
                        Button(L("Diagnostics"), action: model.diagnostics)
                    }
                    .controlSize(.small)
                    .padding(.vertical, 8)
                }
                .padding(.horizontal, 14)
            }

            sectionHeader(
                L("Phone Calls"),
                info: L("Detects incoming, outgoing, and active calls over ADB without installing an app on your phone. Voice audio stays on the phone or your Bluetooth headset.")
            )
            .padding(.top, 12)
            settingsCard {
                VStack(spacing: 0) {
                    settingsToggle(L("Answer or decline phone calls on this Mac"), isOn: $callsEnabled)
                    Divider()
                    settingsToggle(L("Show floating bar while calling or in a call"), isOn: $showActiveCallBar)
                        .disabled(!callsEnabled)
                    Divider()
                    HStack {
                        Spacer()
                        Button(L("Preview Call Capsule"), action: model.testCall)
                            .disabled(!callsEnabled)
                    }
                    .controlSize(.small)
                    .padding(.vertical, 8)
                }
                .padding(.horizontal, 14)
            }

            sectionHeader(
                L("SMS Verification Codes"),
                info: L("Reads incoming SMS locally over ADB without cloud services or installing a phone app. Extracted verification codes appear in a floating capsule and are copied to the clipboard; if no code is detected, the full SMS text is copied instead.\n\nOn Android 9 or devices where direct SMS reading is restricted, Paneo automatically falls back to SMS notifications.")
            )
            .padding(.top, 12)
            settingsCard {
                VStack(spacing: 0) {
                    settingsToggle(L("Extract SMS verification codes on this Mac"), isOn: $smsEnabled)
                    Divider()
                    settingsToggle(L("Copy code or SMS text to clipboard automatically"), isOn: $smsAutoCopy)
                        .disabled(!smsEnabled)
                    Divider()
                    HStack {
                        Spacer()
                        Button(L("Preview SMS Capsule"), action: model.testSms)
                            .disabled(!smsEnabled)
                    }
                    .controlSize(.small)
                    .padding(.vertical, 8)
                }
                .padding(.horizontal, 14)
            }

            sectionHeader(
                L("Low Battery Reminder"),
                info: L("Shows a floating capsule when the connected phone is unplugged and its battery drops to or below the threshold. Reminds once per discharge cycle and resets when plugged in or charged above the threshold.")
            )
            .padding(.top, 12)
            settingsCard {
                VStack(spacing: 0) {
                    settingsToggle(L("Show floating capsule when battery is low"), isOn: $lowBatteryEnabled)
                    Divider()
                    HStack(spacing: 6) {
                        Text(L("Low battery threshold"))
                        if thresholdBinding.wrappedValue != AlertSettings.defaultLowBatteryThreshold {
                            SettingsResetButton { lowBatteryThreshold = AlertSettings.defaultLowBatteryThreshold }
                        }
                        Spacer()
                        Stepper(value: thresholdBinding,
                                in: AlertSettings.lowBatteryThresholdRange,
                                step: AlertSettings.lowBatteryThresholdStep) {
                            Text(L("{0}%", thresholdBinding.wrappedValue))
                                .font(.body.monospacedDigit().weight(.medium))
                                .frame(minWidth: 38, alignment: .trailing)
                        }
                        .fixedSize()
                    }
                    .padding(.vertical, 7)
                    .disabled(!lowBatteryEnabled)
                    Divider()
                    HStack {
                        Spacer()
                        Button(L("Preview Low Battery Capsule"), action: model.testLowBattery)
                            .disabled(!lowBatteryEnabled)
                    }
                    .controlSize(.small)
                    .padding(.vertical, 8)
                }
                .padding(.horizontal, 14)
            }
        }
    }

    private var capturePage: some View {
        let folder = VideoSettings.recordingsFolder(for: recordingsFolderPath)
        let screenshotsFolder = VideoSettings.screenshotsFolder(for: screenshotsFolderPath)
        return VStack(alignment: .leading, spacing: 8) {
            sectionHeader(
                L("Recording"),
                info: L("Start, pause, or stop recording directly from any projection window title bar.")
            )
            settingsCard {
                VStack(alignment: .leading, spacing: 0) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(L("Recordings folder"))
                        Text(folder.path(percentEncoded: false))
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                        HStack {
                            Button(L("Choose Folder…"), action: chooseRecordingsFolder)
                            Button(L("Open Recordings Folder")) {
                                if folder == VideoSettings.defaultRecordingsFolder {
                                    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                                }
                                NSWorkspace.shared.open(folder)
                            }
                            if !recordingsFolderPath.isEmpty {
                                Button(L("Restore Default")) { recordingsFolderPath = "" }
                            }
                        }
                    }
                    .padding(.vertical, 9)
                    Divider()
                    settingsToggle(L("Include phone audio in recordings"), isOn: $recordAudio)
                    Divider()
                    settingsToggle(L("Show recording in Finder when finished"), isOn: $revealRecording)
                }
                .padding(.horizontal, 14)
            }

            sectionTitle(L("Screenshots")).padding(.top, 12)
            settingsCard {
                VStack(alignment: .leading, spacing: 0) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(L("Screenshots folder"))
                        Text(screenshotsFolder.path(percentEncoded: false))
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                        HStack {
                            Button(L("Choose Folder…"), action: chooseScreenshotsFolder)
                            Button(L("Open Screenshots Folder")) {
                                if screenshotsFolder == VideoSettings.defaultScreenshotsFolder {
                                    try? FileManager.default.createDirectory(at: screenshotsFolder, withIntermediateDirectories: true)
                                }
                                NSWorkspace.shared.open(screenshotsFolder)
                            }
                            if !screenshotsFolderPath.isEmpty {
                                Button(L("Restore Default")) { screenshotsFolderPath = "" }
                            }
                        }
                    }
                    .padding(.vertical, 9)
                    Divider()
                    settingsToggle(L("Copy screenshots to clipboard automatically"), isOn: $copyScreenshotToClipboard)
                }
                .padding(.horizontal, 14)
            }
        }
    }

    private func chooseScreenshotsFolder() {
        let panel = NSOpenPanel()
        panel.prompt = L("Choose")
        panel.directoryURL = VideoSettings.screenshotsFolder(for: screenshotsFolderPath)
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let folder = panel.url {
            screenshotsFolderPath = folder.path
        }
    }

    private func chooseRecordingsFolder() {
        let panel = NSOpenPanel()
        panel.prompt = L("Choose")
        panel.directoryURL = VideoSettings.recordingsFolder(for: recordingsFolderPath)
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let folder = panel.url {
            recordingsFolderPath = folder.path
        }
    }

    private func videoPicker<Value: Hashable, Content: View>(
        _ title: String,
        selection: Binding<Value>,
        defaultValue: Value? = nil,
        @ViewBuilder content: () -> Content
    ) -> some View {
        HStack(spacing: 6) {
            Text(title)
            if let defaultValue, selection.wrappedValue != defaultValue {
                SettingsResetButton { selection.wrappedValue = defaultValue }
            }
            Spacer()
            Picker(title, selection: selection, content: content).labelsHidden().fixedSize()
        }
        .padding(.vertical, 7)
    }

    private var logsPage: some View {
        settingsCard {
            VStack(spacing: 0) {
                ForEach(Array(PhoneLog.allCases.enumerated()), id: \.offset) { index, entry in
                    if index > 0 { Divider() }
                    HStack {
                        Text(entry.title)
                        Spacer()
                        if FileManager.default.isReadableFile(atPath: entry.url.path) {
                            Button(L("Open")) {
                                if entry == .app { model.diagnostics() }
                                else { NSWorkspace.shared.open(entry.url) }
                            }
                        } else {
                            Text("—").foregroundStyle(.secondary)
                                .accessibilityLabel(L("Unavailable"))
                        }
                    }
                    .padding(.vertical, 9)
                }
            }
            .padding(.horizontal, 14)
        }
    }

    private var aboutPage: some View {
        settingsCard {
            VStack(spacing: 10) {
                Image(nsImage: NSApp.applicationIconImage).resizable().scaledToFit()
                    .frame(width: 70, height: 70).accessibilityHidden(true)
                Text(appName).font(.title2.weight(.semibold))
                if let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String {
                    Text(L("Version {0}", version)).foregroundStyle(.secondary)
                }
                Link("GitHub", destination: URL(string: "https://github.com/0xlic/phone-plus")!)
            }
            .frame(maxWidth: .infinity)
            .padding(18)
        }
    }

    private func measureLatency(for target: LatencyTarget?) {
        probe.cancel()
        measurement = nil
        guard let target else { return }
        // Only the visible current Wi-Fi device is probed once per endpoint.
        probe.start(address: target.address) { ms in
            if let ms { measurement = (target, ms) }
        }
    }

    @ViewBuilder private func connectionButton(_ phone: PhoneProfile) -> some View {
        if model.connectingID == phone.id {
            Button {} label: {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini).accessibilityHidden(true)
                    Text(L("Connecting…"))
                }
            }
            .buttonStyle(.borderedProminent)
            .disabled(true)
        } else if model.connectedID == phone.id {
            Button(L("Disconnect"), action: model.disconnect)
                .disabled(model.working)
        } else {
            Button(connectTitle(phone.id)) { model.connect(phone.id) }
                .buttonStyle(.borderedProminent)
                .disabled(model.working)
        }
    }

    private func failureCard(_ phone: PhoneProfile) -> some View {
        settingsCard {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "exclamationmark.circle.fill").foregroundColor(.orange)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 7) {
                    Text(L("Couldn’t Connect")).font(.headline)
                    if let failure = model.failure, !failure.isEmpty {
                        Text(failure)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                    }
                    HStack(spacing: 8) {
                        Button(L("Try again")) { model.connect(phone.id) }.disabled(model.working)
                        if let previous = store.phone(model.previousID) {
                            Button(L("Reconnect to {0}", previous.name), action: backFromFailure)
                                .disabled(model.working)
                        }
                        if model.needsRepair {
                            Button(L("Pair Again…")) { model.repair(phone.id) }.disabled(model.working)
                        }
                        Button(L("Diagnostics"), action: model.diagnostics)
                    }
                }
            }
            .padding(12)
        }
    }

    private func settingsToggle(_ title: String, isOn: Binding<Bool>) -> some View {
        HStack {
            Text(title)
            Spacer()
            Toggle(title, isOn: isOn).labelsHidden().toggleStyle(.switch).controlSize(.small)
        }
        .padding(.vertical, 7)
    }

    private func notificationAppsSection(_ phone: PhoneProfile) -> some View {
        let current = store.phone(phone.id) ?? phone
        let sorted = NotificationAppRecord.sortedForDisplay(current.notificationApps)
        let term = notificationAppQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let filtered = term.isEmpty ? sorted : sorted.filter {
            $0.name.localizedStandardContains(term) || $0.package.localizedStandardContains(term)
        }
        let enabledApps = filtered.filter(\.enabled)
        let disabledApps = filtered.filter { !$0.enabled }

        return VStack(alignment: .leading, spacing: 10) {
            if !notificationsEnabled {
                HStack(spacing: 10) {
                    Image(systemName: "bell.slash")
                        .foregroundStyle(.orange)
                        .accessibilityHidden(true)
                    Text(L("Global phone notifications are off."))
                        .font(.callout)
                    Spacer()
                    Button(L("Turn On")) {
                        navigation.show(.alerts, phoneID: phone.id)
                    }
                    .controlSize(.small)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }

            HStack {
                HStack(spacing: 6) {
                    sectionTitle(L("Allowed Notifications"))
                    if !enabledApps.isEmpty {
                        Text("\(enabledApps.count)")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    SettingsInfoButton(text: L("Apps that have sent notifications from this phone appear here automatically. Turn off an app to mute its notifications on this Mac; muted apps move to the section below."))
                }
                Spacer()
                if !current.notificationApps.isEmpty {
                    SettingsDeviceSearch(text: $notificationAppQuery, placeholder: L("Search Apps"))
                        .frame(width: 185, height: 24)
                }
            }

            settingsCard {
                if current.notificationApps.isEmpty {
                    Text(L("Apps appear here automatically after sending a notification from this phone."))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(14)
                } else if filtered.isEmpty {
                    Text(L("No matching apps."))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(14)
                } else if enabledApps.isEmpty {
                    Text(L("All apps are muted."))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(14)
                } else {
                    VStack(spacing: 0) {
                        ForEach(Array(enabledApps.enumerated()), id: \.element.package) { index, record in
                            if index > 0 { Divider() }
                            notificationAppRow(record, phoneID: phone.id)
                        }
                    }
                    .padding(.horizontal, 14)
                }
            }

            if !disabledApps.isEmpty {
                HStack(spacing: 6) {
                    sectionTitle(L("Muted Notifications"))
                        .foregroundStyle(.secondary)
                    Text("\(disabledApps.count)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                .padding(.top, 8)
                settingsCard {
                    VStack(spacing: 0) {
                        ForEach(Array(disabledApps.enumerated()), id: \.element.package) { index, record in
                            if index > 0 { Divider() }
                            notificationAppRow(record, phoneID: phone.id)
                        }
                    }
                    .padding(.horizontal, 14)
                }
            }
        }
    }

    private func notificationAppRow(_ record: NotificationAppRecord, phoneID: UUID) -> some View {
        let icon = model.appIcons[phoneID]?[record.package]
        let binding = Binding<Bool>(
            get: { store.isNotificationAppEnabled(profileID: phoneID, package: record.package) },
            set: { enabled in
                withAnimation(.easeInOut(duration: 0.16)) {
                    store.setNotificationAppEnabled(enabled, profileID: phoneID, package: record.package)
                }
            }
        )
        let subtitle: String = {
            let relative = Self.relativeTimeFormatter.localizedString(for: record.lastNotifiedAt, relativeTo: Date())
            if record.name != record.package {
                return "\(record.package) · \(relative)"
            }
            return relative
        }()

        return HStack(spacing: 10) {
            Group {
                if let icon {
                    Image(nsImage: icon).resizable().scaledToFit()
                } else {
                    Image(systemName: "app.fill").font(.system(size: 21)).foregroundColor(.accentColor)
                }
            }
            .frame(width: 24, height: 24)
            .saturation(record.enabled ? 1 : 0.15)
            .opacity(record.enabled ? 1 : 0.6)
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: record.name)
                    .font(.body.weight(.medium))
                    .foregroundStyle(record.enabled ? .primary : .secondary)
                    .lineLimit(1)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            Toggle(record.name, isOn: binding)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
        }
        .padding(.vertical, 8)
    }

    private static let relativeTimeFormatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .short
        return formatter
    }()

    private func appsSection(_ phone: PhoneProfile) -> some View {
        let connected = model.connectedID == phone.id
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                sectionHeader(
                    L("Added Apps"),
                    info: L("Shortcuts are stored separately for each phone. Double-click a name to rename, or drag to reorder.\n\n") + ProjectionAppRow.displayModeHint
                )
                Spacer()
                if !phone.apps.isEmpty {
                    Button(L("Show in Finder")) { model.revealShortcuts(phone.id) }
                        .controlSize(.small)
                }
                Button {
                    sheet = .appPicker(phone.id)
                } label: {
                    Label(L("Add Apps…"), systemImage: "plus")
                }
                .fixedSize()
                .disabled(!connected || (model.working && !model.readingCatalog))
            }
            if let connectedID = model.connectedID, connectedID != phone.id {
                Text(L("Switch to this phone to add projection apps."))
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            settingsCard {
                if phone.apps.isEmpty {
                    Text(L("No apps added yet."))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                } else {
                    VStack(spacing: 0) {
                        ForEach(Array(phone.apps.enumerated()), id: \.element.package) { index, app in
                            if index > 0 { Divider() }
                            ProjectionAppRow(
                                app: app, phoneID: phone.id, store: store,
                                displayMode: appDisplayModeBinding(phone, package: app.package),
                                icon: model.appIcons[phone.id]?[app.package],
                                canMoveUp: index > 0, canMoveDown: index < phone.apps.count - 1,
                                canOpen: !model.working, open: { model.launch(phone.id, app.package) }
                            )
                        }
                    }
                    .padding(.horizontal, 12)
                }
            }
        }
    }

    private func appDisplayModeBinding(_ phone: PhoneProfile, package: String) -> Binding<AppDisplayMode> {
        Binding(get: { (store.phone(phone.id) ?? phone).appDisplayModes[package] ?? .phone },
                set: { store.setAppDisplayMode($0, profileID: phone.id, package: package) })
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(title).font(.headline).accessibilityAddTraits(.isHeader)
    }

    private func sectionHeader(_ title: String, info: String) -> some View {
        HStack(spacing: 5) {
            sectionTitle(title)
            SettingsInfoButton(text: info)
        }
    }

    @ViewBuilder private func sheetContent(_ sheet: PhoneSettingsSheet) -> some View {
        switch sheet {
        case .renamePhone(let phone):
            SettingsRenameSheet(title: L("Rename Phone"), name: phone.name) { name in
                store.update(phone.id) { $0.name = name }
            }
        case .appPicker(let id):
            ProjectionAppPicker(model: model, store: store, phoneID: id)
        }
    }

    private func takeRequestedSelection() {
        guard let id = model.requestedSelection, store.phone(id) != nil else { return }
        navigation.show(.devices, phoneID: id)
        model.requestedSelection = nil
    }

    private func backFromFailure() {
        guard !model.working else { return }
        if let previous = model.previousID, previous != model.failedID,
           store.phones.contains(where: { $0.id == previous }) {
            navigation.show(.devices, phoneID: previous)
            if model.connectedID != previous {
                model.connect(previous)
                return
            }
        }
        model.failedID = nil
        model.previousID = nil
        model.failure = nil
    }

    private func connectTitle(_ id: UUID) -> String {
        if model.connectedID != nil { return L("Switch") }
        if store.activeID == id { return L("Reconnect") }
        return L("Connect")
    }

}

private struct BitRateInputField: View {
    @Binding var value: Int
    let range: ClosedRange<Int>

    @State private var text: String
    @FocusState private var focused: Bool

    init(value: Binding<Int>, range: ClosedRange<Int>) {
        _value = value
        self.range = range
        let initial = min(max(value.wrappedValue, range.lowerBound), range.upperBound)
        _text = State(initialValue: String(initial))
    }

    private func clamp(_ v: Int) -> Int {
        min(max(v, range.lowerBound), range.upperBound)
    }

    private func commit() {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let target = Int(trimmed).map(clamp) ?? clamp(value)
        if value != target { value = target }
        let formatted = String(target)
        if text != formatted { text = formatted }
    }

    var body: some View {
        let clampedBinding = Binding<Int>(
            get: { clamp(value) },
            set: { newValue in
                let clamped = clamp(newValue)
                value = clamped
                text = String(clamped)
            }
        )
        HStack(spacing: 4) {
            TextField("", text: $text)
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .controlSize(.small)
                .multilineTextAlignment(.trailing)
                .monospacedDigit()
                .frame(width: 48)
                .focused($focused)
                .onSubmit(commit)
                .onChange(of: text) { newText in
                    let digits = newText.filter(\.isNumber)
                    if digits != newText {
                        text = digits
                        return
                    }
                    if let parsed = Int(digits), range.contains(parsed) {
                        if value != parsed { value = parsed }
                    }
                }
                .onChange(of: focused) { isFocused in
                    if !isFocused { commit() }
                }
                .onChange(of: value) { newValue in
                    let clamped = clamp(newValue)
                    if Int(text) != clamped {
                        text = String(clamped)
                    }
                }
                .onDisappear(perform: commit)
            Text("Mbps")
                .font(.callout)
                .foregroundStyle(.secondary)
            Stepper("", value: clampedBinding, in: range)
                .labelsHidden()
                .controlSize(.small)
        }
        .fixedSize()
    }
}

private struct SettingsDeviceSearch: NSViewRepresentable {
    @Binding var text: String
    var placeholder: String = L("Search Devices")

    func makeNSView(context: Context) -> NSSearchField {
        let field = NSSearchField()
        field.placeholderString = placeholder
        field.setAccessibilityLabel(placeholder)
        field.sendsSearchStringImmediately = true
        field.delegate = context.coordinator
        field.target = context.coordinator
        field.action = #selector(Coordinator.searchChanged(_:))
        return field
    }

    func updateNSView(_ field: NSSearchField, context: Context) {
        context.coordinator.text = $text
        if field.placeholderString != placeholder {
            field.placeholderString = placeholder
            field.setAccessibilityLabel(placeholder)
        }
        if field.stringValue != text { field.stringValue = text }
    }

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

    final class Coordinator: NSObject, NSSearchFieldDelegate {
        var text: Binding<String>
        init(text: Binding<String>) { self.text = text }

        @objc func searchChanged(_ field: NSSearchField) {
            if text.wrappedValue != field.stringValue { text.wrappedValue = field.stringValue }
        }

        func controlTextDidChange(_ obj: Notification) {
            if let field = obj.object as? NSSearchField { searchChanged(field) }
        }
    }
}

private struct ProjectionAppDrag: Codable {
    static let type = UTType(exportedAs: "io.github.0xlic.phone-plus.projection-app", conformingTo: .data)
    let phoneID: UUID
    let package: String

    func itemProvider() -> NSItemProvider {
        let provider = NSItemProvider()
        provider.registerDataRepresentation(forTypeIdentifier: Self.type.identifier, visibility: .ownProcess) { done in
            do { done(try JSONEncoder().encode(self), nil) }
            catch { done(nil, error) }
            return nil
        }
        return provider
    }
}

private struct ProjectionAppDrop: DropDelegate {
    @Binding var targeted: Bool
    let receive: (ProjectionAppDrag) -> Void

    func dropEntered(info: DropInfo) { targeted = true }
    func dropExited(info: DropInfo) { targeted = false }
    func dropUpdated(info: DropInfo) -> DropProposal? { DropProposal(operation: .move) }

    func performDrop(info: DropInfo) -> Bool {
        targeted = false
        guard let provider = info.itemProviders(for: [ProjectionAppDrag.type]).first else { return false }
        provider.loadDataRepresentation(forTypeIdentifier: ProjectionAppDrag.type.identifier) { data, _ in
            guard let data, let source = try? JSONDecoder().decode(ProjectionAppDrag.self, from: data) else { return }
            DispatchQueue.main.async { receive(source) }
        }
        return true
    }
}

private struct ProjectionAppRow: View {
    private static var followPhoneTitle: String { L("Follow Phone (Default)") }

    static var displayModeHint: String {
        L("HD Tablet requests a wide virtual display, but apps may stay in portrait. To switch back, choose “{0}”. Changes apply on the next app launch.",
          followPhoneTitle)
    }

    let app: ProjectionApp
    let phoneID: UUID
    let store: PhoneStore
    @Binding var displayMode: AppDisplayMode
    let icon: NSImage?
    let canMoveUp: Bool
    let canMoveDown: Bool
    let canOpen: Bool
    let open: () -> Void

    @State private var editing = false
    @State private var draft = ""
    @FocusState private var nameFocused: Bool
    @State private var targeted = false

    var body: some View {
        HStack(spacing: 9) {
            if canMoveUp || canMoveDown { dragHandle }
            Group {
                if let icon {
                    Image(nsImage: icon).resizable().scaledToFit()
                } else {
                    Image(systemName: "app.fill").font(.system(size: 21)).foregroundColor(.accentColor)
                }
            }
            .frame(width: 24, height: 24)
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                appName
                if app.package != app.name {
                    Text(app.package).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer(minLength: 4)
            displayModePicker
            Button(L("Open"), action: open).disabled(!canOpen)
            Button(role: .destructive) {
                editing = false
                store.update(phoneID) { $0.apps.removeAll { $0.package == app.package } }
            } label: {
                Image(systemName: "trash")
            }
            .help(L("Remove from List"))
            .accessibilityLabel(L("Remove “{0}” from List", app.name))
        }
        .controlSize(.small)
        .padding(.vertical, 7)
        .background {
            if targeted { RoundedRectangle(cornerRadius: 4).fill(Color.accentColor.opacity(0.14)) }
        }
        .contentShape(Rectangle())
        .onDrop(of: [ProjectionAppDrag.type], delegate: ProjectionAppDrop(targeted: $targeted) { source in
            guard source.phoneID == phoneID, source.package != app.package else { return }
            move(source.package, to: app.package)
        })
    }

    private var displayModePicker: some View {
        Picker(L("Projection Mode for “{0}”", app.name), selection: $displayMode) {
            Text(Self.followPhoneTitle).tag(AppDisplayMode.phone)
            Text(L("Free Resize")).tag(AppDisplayMode.flexible)
            Text(L("HD Tablet (Wide)")).tag(AppDisplayMode.tablet)
        }
        .pickerStyle(.menu)
        .labelsHidden()
        .fixedSize()
        .help(Self.displayModeHint)
    }

    private var dragHandle: some View {
        let label = L("Drag to Reorder")
        return Image(systemName: "line.3.horizontal")
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(.secondary)
            .frame(width: 18, height: 26)
            .contentShape(Rectangle())
            .onDrag { ProjectionAppDrag(phoneID: phoneID, package: app.package).itemProvider() }
            .help(label)
            .accessibilityLabel(label)
            .accessibilityActions {
                if canMoveUp { Button(L("Move Up")) { moveBy(-1) } }
                if canMoveDown { Button(L("Move Down")) { moveBy(1) } }
            }
    }

    @ViewBuilder private var appName: some View {
        if editing {
            TextField(L("Name"), text: $draft)
                .font(.body.weight(.medium))
                .focused($nameFocused)
                .onAppear { nameFocused = true }
                .onSubmit { finishRename() }
                .onExitCommand { editing = false; nameFocused = false }
                .onChange(of: nameFocused) { if !$0 { finishRename() } }
        } else {
            Text(app.name).font(.body.weight(.medium)).lineLimit(1)
                .contentShape(Rectangle())
                .onTapGesture(count: 2, perform: beginRename)
                .help(L("Double-click to rename"))
                .accessibilityAction(named: Text(L("Rename App")), beginRename)
        }
    }

    private func beginRename() {
        draft = app.name
        editing = true
    }

    private func finishRename() {
        guard editing else { return }
        editing = false
        nameFocused = false
        let name = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != app.name else { return }
        store.update(phoneID) { phone in
            guard let index = phone.apps.firstIndex(where: { $0.package == app.package }) else { return }
            phone.apps[index].name = name
        }
    }

    private func moveBy(_ offset: Int) {
        guard let apps = store.phone(phoneID)?.apps,
              let index = apps.firstIndex(where: { $0.package == app.package }),
              apps.indices.contains(index + offset) else { return }
        move(app.package, to: apps[index + offset].package)
    }

    private func move(_ package: String, to target: String) {
        store.update(phoneID) { phone in
            guard let from = phone.apps.firstIndex(where: { $0.package == package }),
                  let to = phone.apps.firstIndex(where: { $0.package == target }), from != to else { return }
            let moving = phone.apps.remove(at: from)
            phone.apps.insert(moving, at: to)
        }
    }
}

private struct SettingsRenameSheet: View {
    @Environment(\.dismiss) private var dismiss
    @FocusState private var nameFocused: Bool
    @State var name: String
    let title: String
    let save: (String) -> Void

    init(title: String, name: String, save: @escaping (String) -> Void) {
        self.title = title
        self._name = State(initialValue: name)
        self.save = save
    }

    var body: some View {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        VStack(alignment: .leading, spacing: 14) {
            Text(title).font(.headline).accessibilityAddTraits(.isHeader)
            TextField(L("Name"), text: $name).focused($nameFocused)
            HStack {
                Spacer()
                Button(L("Cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(L("Save")) { save(trimmed); dismiss() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(trimmed.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 355)
        .onAppear { nameFocused = true }
    }
}

private struct ProjectionAppPicker: View {
    @Environment(\.dismiss) private var dismiss
    @FocusState private var searchFocused: Bool
    @ObservedObject var model: SettingsModel
    @ObservedObject var store: PhoneStore
    let phoneID: UUID
    @State private var query = ""
    @State private var selectionFilter: SelectionFilter = .all
    @State private var appTypeFilter: AppTypeFilter = .all
    @State private var selectionOverrides: [String: Bool] = [:]
    @State private var catalog: CatalogState = .waiting
    @State private var catalogGeneration: UUID?

    private enum SelectionFilter: Hashable { case all, selected, unselected }
    private enum AppTypeFilter: Hashable { case all, user, system }

    private enum CatalogState {
        case waiting
        case loading(UUID)
        case loaded([ProjectionApp])
        case failed(String)
    }

    private struct Availability: Equatable {
        let generation: UUID?
        let ready: Bool
    }

    private var availability: Availability {
        let connected = model.connectedID == phoneID && store.phone(phoneID) != nil
        return Availability(generation: connected ? model.connectionGeneration : nil,
                            ready: connected && !model.working)
    }
    private var saved: Set<String> { Set(store.phone(phoneID)?.apps.map(\.package) ?? []) }
    private var currentCatalog: CatalogState {
        availability.generation == catalogGeneration ? catalog : .waiting
    }
    private var catalogApps: [ProjectionApp] {
        guard case .loaded(let apps) = currentCatalog else { return [] }
        return apps
    }

    private func isSelected(_ package: String, saved: Set<String>) -> Bool {
        selectionOverrides[package] ?? saved.contains(package)
    }

    private func setSelected(_ checked: Bool, for package: String, saved: Set<String>) {
        selectionOverrides[package] = checked == saved.contains(package) ? nil : checked
    }

    private func filteredApps(_ apps: [ProjectionApp], saved: Set<String>) -> [ProjectionApp] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return apps.filter { app in
            if appTypeFilter != .all && app.isSystem != (appTypeFilter == .system) { return false }
            if selectionFilter != .all && isSelected(app.package, saved: saved) != (selectionFilter == .selected) { return false }
            return term.isEmpty || app.name.localizedStandardContains(term) || app.package.localizedStandardContains(term)
        }
    }

    private func appChanges(_ apps: [ProjectionApp], saved: Set<String>) -> (adding: [ProjectionApp], removing: Set<String>) {
        var adding: [ProjectionApp] = []
        var removing: Set<String> = []
        for app in apps {
            guard let checked = selectionOverrides[app.package] else { continue }
            if checked && !saved.contains(app.package) {
                adding.append(app)
            } else if !checked && saved.contains(app.package) {
                removing.insert(app.package)
            }
        }
        return (adding, removing)
    }

    var body: some View {
        let apps = catalogApps
        let savedPackages = saved
        let visibleApps = filteredApps(apps, saved: savedPackages)
        let changes = appChanges(apps, saved: savedPackages)
        let selectedCount = savedPackages.count + changes.adding.count - changes.removing.count
        let hasChanges = !changes.adding.isEmpty || !changes.removing.isEmpty
        VStack(alignment: .leading, spacing: 12) {
            Text(L("Add Projection Apps"))
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            HStack {
                TextField(L("Search Apps"), text: $query)
                    .focused($searchFocused)
                    .disabled(availability.generation == nil)
                Button { load(refresh: true) } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .help(L("Refresh Apps"))
                .accessibilityLabel(L("Refresh Apps"))
                .disabled(!availability.ready)
            }
            filterBar(visibleApps, saved: savedPackages)
            listContent(visibleApps, saved: savedPackages)
                .frame(maxWidth: .infinity, minHeight: 235)
            HStack {
                Text(L("Selected: {0}", selectedCount)).foregroundStyle(.secondary)
                Spacer()
                Button(L("Cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(L("Save Changes"), action: saveChanges)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!availability.ready || !hasChanges)
            }
        }
        .padding(20)
        .frame(width: 490, height: 425)
        .onAppear {
            searchFocused = availability.generation != nil
            reconcileAvailability(availability)
        }
        .onDisappear {
            catalog = .waiting
            catalogGeneration = nil
            selectionOverrides.removeAll()
        }
        .onChange(of: availability, perform: reconcileAvailability)
    }

    private func filterBar(_ visibleApps: [ProjectionApp], saved: Set<String>) -> some View {
        HStack {
            Picker(L("Selection"), selection: $selectionFilter) {
                Text(L("All")).tag(SelectionFilter.all)
                Text(L("Selected")).tag(SelectionFilter.selected)
                Text(L("Not Selected")).tag(SelectionFilter.unselected)
            }
            .fixedSize()
            Picker(L("App Type"), selection: $appTypeFilter) {
                Text(L("All")).tag(AppTypeFilter.all)
                Text(L("User Apps")).tag(AppTypeFilter.user)
                Text(L("System Apps")).tag(AppTypeFilter.system)
            }
            .fixedSize()
            Spacer()
            Button(L("Invert Selection")) {
                // Invert the displayed set at the time of the click. A selection
                // filter may change which rows are visible after the operation.
                var updated = selectionOverrides
                for app in visibleApps {
                    let package = app.package
                    let wasSaved = saved.contains(package)
                    let checked = !(selectionOverrides[package] ?? wasSaved)
                    updated[package] = checked == wasSaved ? nil : checked
                }
                selectionOverrides = updated
            }
            .fixedSize()
            .help(L("Invert selection only for the apps currently shown."))
            .disabled(visibleApps.isEmpty)
        }
        .pickerStyle(.menu)
    }

    @ViewBuilder private func listContent(_ visibleApps: [ProjectionApp], saved: Set<String>) -> some View {
        if availability.generation == nil {
            message(L("Connect this phone to browse its installed apps."))
        } else {
            switch currentCatalog {
            case .waiting, .loading:
                ProgressView(L("Loading apps…"))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .failed(let error):
                VStack(spacing: 8) {
                    Text(L("Couldn’t Load Apps")).font(.headline)
                    Text(error).font(.callout).foregroundStyle(.secondary).textSelection(.enabled).lineLimit(3)
                    Button(L("Try again")) { load(refresh: true) }.disabled(!availability.ready)
                }
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .loaded(let apps):
                if apps.isEmpty {
                    message(L("No launchable apps found."))
                } else if visibleApps.isEmpty {
                    message(L("No matching apps."))
                } else {
                    appList(visibleApps, saved: saved)
                }
            }
        }
    }

    private func appList(_ apps: [ProjectionApp], saved: Set<String>) -> some View {
        List {
            ForEach(apps, id: \.package) { app in
                let alreadyAdded = saved.contains(app.package)
                let hasName = !app.name.isEmpty && app.name != app.package
                Toggle(isOn: Binding(
                    get: { isSelected(app.package, saved: saved) },
                    set: { setSelected($0, for: app.package, saved: saved) }
                )) {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            if hasName {
                                Text(verbatim: app.name).lineLimit(1)
                                Text(verbatim: app.package).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            } else {
                                Text(verbatim: app.package).lineLimit(1)
                            }
                        }
                        Spacer()
                        if alreadyAdded {
                            Text(isSelected(app.package, saved: saved)
                                 ? L("Added")
                                 : L("Will Be Removed"))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                .toggleStyle(.checkbox)
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(Color.primary.opacity(0.055))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func message(_ text: String) -> some View {
        Text(text).foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func reconcileAvailability(_ availability: Availability) {
        if catalogGeneration != availability.generation {
            catalogGeneration = availability.generation
            catalog = .waiting
            selectionOverrides.removeAll()
        }
        if availability.ready, case .waiting = catalog { load() }
    }

    private func load(refresh: Bool = false) {
        let current = availability
        guard current.ready, let generation = current.generation, catalogGeneration == generation else { return }
        if case .loading = catalog { return }
        let token = UUID()
        catalog = .loading(token)
        model.catalog(phoneID, refresh) { result in
            DispatchQueue.main.async {
                // The catalog request can itself mark the model busy. Only a
                // different connection or a replaced request makes its result stale.
                guard availability.generation == generation, case .loading(token) = catalog else { return }
                switch result {
                case .success(let entries):
                    var seen: Set<String> = []
                    catalog = .loaded(entries.filter { seen.insert($0.package).inserted }.sorted {
                        let order = $0.name.localizedStandardCompare($1.name)
                        return order == .orderedSame ? $0.package < $1.package : order == .orderedAscending
                    })
                case .failure(let failure):
                    catalog = .failed(failure.localizedDescription)
                }
            }
        }
    }

    private func saveChanges() {
        guard availability.ready else { return }
        let changes = appChanges(catalogApps, saved: saved)
        guard !changes.adding.isEmpty || !changes.removing.isEmpty else { return }
        store.update(phoneID) { phone in
            phone.apps.removeAll { changes.removing.contains($0.package) }
            phone.apps.append(contentsOf: changes.adding)
        }
        dismiss()
    }
}

final class PhoneUtilityWindow: NSWindow, NSWindowDelegate {
    var onClose: (() -> Void)?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        // As an accessory app we don't have a File menu to supply Close Window.
        // Scope the shortcut to the front window and leave attached sheets alone.
        let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
        guard isKeyWindow, attachedSheet == nil, event.type == .keyDown, modifiers == .command,
              event.charactersIgnoringModifiers?.lowercased() == "w" else {
            return super.performKeyEquivalent(with: event)
        }
        // Holding Cmd+W should not close the settings window behind the wizard.
        if !event.isARepeat { performClose(nil) }
        return true
    }

    func windowWillClose(_ notification: Notification) {
        let callback = onClose
        onClose = nil
        callback?()
    }
}

private final class PhoneSettingsSplitController: NSSplitViewController, NSToolbarDelegate {
    private static let brand = NSToolbarItem.Identifier("PaneoSettings.Brand")
    private static let navigationItem = NSToolbarItem.Identifier("PaneoSettings.Navigation")
    private static let pageTitle = NSToolbarItem.Identifier("PaneoSettings.PageTitle")

    let navigation: PhoneSettingsNavigation
    private var navigationObserver: AnyCancellable?
    private weak var historyControl: NSSegmentedControl?
    private weak var titleField: NSTextField?

    init(model: SettingsModel) {
        let store = model.store
        navigation = PhoneSettingsNavigation(phoneID: PhoneSettingsNavigation.preferredPhone(model: model, store: store)?.id)
        super.init(nibName: nil, bundle: nil)
        splitView.isVertical = true
        splitView.dividerStyle = .thin

        let sidebarHost = NSHostingController(rootView:
            PhoneSettingsSidebar(model: model, store: store, navigation: navigation))
        sidebarHost.sizingOptions = []
        let sidebar = NSSplitViewItem(sidebarWithViewController: sidebarHost)
        sidebar.minimumThickness = PhoneWindowLayout.sidebarWidth
        sidebar.maximumThickness = 270
        sidebar.preferredThicknessFraction = 0.24
        sidebar.holdingPriority = .defaultHigh
        sidebar.canCollapse = false
        addSplitViewItem(sidebar)

        let detailHost = NSHostingController(rootView:
            PhoneSettingsView(model: model, store: store, navigation: navigation))
        detailHost.sizingOptions = []
        let detail = NSSplitViewItem(viewController: detailHost)
        detail.minimumThickness = 500
        addSplitViewItem(detail)

        navigationObserver = navigation.objectWillChange.sink { [weak self] _ in
            DispatchQueue.main.async { self?.updateToolbar() }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("PhoneSettingsSplitController is programmatic") }

    func attachToolbar(to window: NSWindow) {
        let toolbar = NSToolbar(identifier: "PaneoSettings")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        window.toolbar = toolbar
    }

    private var toolbarItems: [NSToolbarItem.Identifier] {
        [Self.brand, .sidebarTrackingSeparator, Self.navigationItem, Self.pageTitle, .flexibleSpace]
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { toolbarItems }
    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { toolbarItems }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        let item = NSToolbarItem(itemIdentifier: identifier)
        switch identifier {
        case Self.brand:
            // A native title label rather than a toolbar control group: the
            // brand has no action and must not acquire a glass button bezel.
            let brand = NSTextField(labelWithString: appName)
            brand.font = .systemFont(ofSize: 14, weight: .semibold)
            brand.setAccessibilityLabel(appName)
            item.isBordered = false
            item.view = brand
            item.label = appName
        case .sidebarTrackingSeparator:
            return NSTrackingSeparatorToolbarItem(identifier: identifier, splitView: splitView, dividerIndex: 0)
        case Self.navigationItem:
            let back = L("Go Back")
            let forward = L("Go Forward")
            let images = [("chevron.backward", back), ("chevron.forward", forward)].map { symbol, label in
                NSImage(systemSymbolName: symbol, accessibilityDescription: label) ?? NSImage()
            }
            let control = NSSegmentedControl(images: images, trackingMode: .momentary, target: self, action: #selector(navigate))
            control.segmentStyle = .automatic
            control.setWidth(28, forSegment: 0)
            control.setWidth(28, forSegment: 1)
            control.setToolTip(back, forSegment: 0)
            control.setToolTip(forward, forSegment: 1)
            item.view = control
            historyControl = control
        case Self.pageTitle:
            let field = NSTextField(labelWithString: navigation.location.page.title)
            field.font = .systemFont(ofSize: 15, weight: .semibold)
            let titleWidth = PhoneSettingsPage.allCases.map { (page: PhoneSettingsPage) in
                (page.title as NSString).size(withAttributes: [.font: field.font as Any]).width
            }.max() ?? 0
            field.widthAnchor.constraint(equalToConstant: ceil(titleWidth) + 6).isActive = true
            item.view = field
            titleField = field
        default: return nil
        }
        item.visibilityPriority = .high
        updateToolbar()
        return item
    }

    private func updateToolbar() {
        historyControl?.setEnabled(navigation.canGoBack, forSegment: 0)
        historyControl?.setEnabled(navigation.canGoForward, forSegment: 1)
        titleField?.stringValue = navigation.location.page.title
    }

    @objc private func navigate(_ sender: NSSegmentedControl) {
        if sender.selectedSegment == 0 { navigation.back() }
        if sender.selectedSegment == 1 { navigation.forward() }
    }
}

func makePhoneSettingsWindow(model: SettingsModel, onClose: @escaping () -> Void) -> NSWindow {
    let initialSize = NSSize(width: 880, height: 590)
    let window = PhoneUtilityWindow(contentRect: NSRect(origin: .zero, size: initialSize),
                                     styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                                     backing: .buffered, defer: false)
    window.title = appName + L(" Settings")
    window.titleVisibility = .hidden
    window.toolbarStyle = .unified
    window.isReleasedWhenClosed = false
    window.onClose = onClose
    window.delegate = window
    let split = PhoneSettingsSplitController(model: model)
    window.contentViewController = split
    split.attachToolbar(to: window)
    window.contentMinSize = NSSize(width: 735, height: 465)
    window.setContentSize(initialSize)
    split.splitView.setPosition(PhoneWindowLayout.sidebarWidth, ofDividerAt: 0)
    window.center()
    return window
}
