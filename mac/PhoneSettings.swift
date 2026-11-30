import AppKit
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
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 9))
        .overlay {
            RoundedRectangle(cornerRadius: 9).strokeBorder(Color(nsColor: .separatorColor), lineWidth: 1)
                .allowsHitTesting(false)
        }
}

final class SettingsModel: ObservableObject {
    let store: PhoneStore
    @Published var connectedID: UUID? {
        didSet { if oldValue != connectedID { connectionGeneration = UUID() } }
    }
    private(set) var connectionGeneration = UUID()
    @Published var working = false
    @Published var readingCatalog = false
    @Published var failedID: UUID?
    @Published var previousID: UUID?
    @Published var failure: String?
    @Published var needsRepair = false
    @Published var requestedSelection: UUID?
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
    var launch: (UUID, String) -> Void = { _, _ in }
    var revealShortcuts: () -> Void = {}
    var diagnostics: () -> Void = {}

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

private struct PhoneSettingsView: View {
    @ObservedObject var model: SettingsModel
    @ObservedObject var store: PhoneStore
    // Selection only controls the pane. All connection changes require an explicit action.
    @State private var selectedID: UUID?
    @State private var tab: DetailTab = .mirror
    private enum DetailTab: Hashable { case mirror, apps }
    @State private var sheet: PhoneSettingsSheet?
    @State private var removal: PhoneProfile?
    @State private var launchAtLogin = AppInstall.loginItemEnabled

    private var selection: PhoneProfile? { store.phones.first { $0.id == selectedID } }
    private var sidebarSelection: Binding<UUID?> {
        Binding(get: { selectedID }, set: { if let id = $0 { selectedID = id } })
    }

    init(model: SettingsModel, store: PhoneStore) {
        self.model = model
        self.store = store
        let preferred = [model.requestedSelection, model.failedID, model.connectedID, store.activeID]
        _selectedID = State(initialValue: Self.preferredPhone(in: store.phones, among: preferred))
    }

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Divider()
            if let phone = selection {
                VStack(alignment: .leading, spacing: 14) {
                    phoneHeader(phone)
                    if model.failedID == phone.id { failureCard(phone) }
                    Picker(L("휴대폰 설정", "Phone settings"), selection: $tab) {
                        Text(L("화면 미러링", "Screen mirroring")).tag(DetailTab.mirror)
                        Text(L("프로젝션 앱", "Projection Apps")).tag(DetailTab.apps)
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    ScrollView {
                        Group {
                            if tab == .mirror { mirrorSection(phone) }
                            else { appsSection(phone) }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.bottom, 8)
                    }
                    .id(phone.id)
                }
                .frame(maxWidth: 720)
                .padding(PhoneWindowLayout.detailPadding)
                .frame(maxWidth: .infinity)
                .accessibilityIdentifier("phone-settings-detail")
            } else {
                emptyPane
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear(perform: reconcileSelection)
        .onChange(of: store.phones.map(\.id)) { _ in reconcileSelection() }
        .onChange(of: model.requestedSelection) { _ in reconcileSelection() }
        .sheet(item: $sheet, content: sheetContent)
        .alert(L("휴대폰을 삭제할까요?", "Remove this phone?"), isPresented: Binding(
            get: { removal != nil }, set: { if !$0 { removal = nil } }
        ), presenting: removal) { phone in
            Button(L("취소", "Cancel"), role: .cancel) {}
            Button(L("휴대폰 삭제", "Remove Phone"), role: .destructive) {
                guard !model.working else { return }
                model.remove(phone.id)
            }
        } message: { phone in
            Text(L("이 Mac에서 ‘{0}’의 설정과 프로젝션 앱 목록을 삭제합니다.", "This removes the saved settings and projection app list for “{0}” from this Mac.", phone.name))
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L("저장된 휴대폰", "Saved Phones"))
                .font(.subheadline.weight(.semibold))
                .foregroundColor(.secondary)
                .accessibilityAddTraits(.isHeader)
                .padding(.horizontal, 16)
                .padding(.top, 17)
            List(selection: sidebarSelection) {
                ForEach(store.phones) { phone in
                    HStack(spacing: 9) {
                        Image(systemName: "iphone")
                            .font(.system(size: 18))
                            .frame(width: 20)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(phone.name).font(.body.weight(.medium)).lineLimit(1)
                            Text(statusText(phone.id)).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                        if model.connectedID == phone.id {
                            Circle().fill(Color.green).frame(width: 7, height: 7).accessibilityHidden(true)
                        }
                    }
                    .padding(.vertical, 4)
                    .tag(phone.id)
                    .accessibilityElement(children: .combine)
                }
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)
            .accessibilityLabel(L("저장된 휴대폰", "Saved Phones"))

            if model.working && !model.readingCatalog {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(L("연결하는 중…", "Connecting…")).foregroundStyle(.secondary)
                }
                .font(.callout)
                .padding(.horizontal, 16)
            }
            Divider()
            Toggle(L("로그인할 때 자동 실행", "Launch at login"), isOn: Binding(
                get: { launchAtLogin },
                set: { enabled in
                    AppInstall.setLoginItem(enabled)
                    launchAtLogin = AppInstall.loginItemEnabled
                }
            ))
            .font(.callout)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12)
            Button(action: model.add) {
                Label(L("휴대폰 추가…", "Add Phone…"), systemImage: "plus")
            }
            .disabled(model.working)
            .padding(.horizontal, 12)
            .padding(.bottom, 12)
        }
        .frame(width: PhoneWindowLayout.sidebarWidth)
        .background(.regularMaterial)
    }

    private var emptyPane: some View {
        VStack(spacing: 12) {
            Image(systemName: "iphone")
                .font(.system(size: 40, weight: .light))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text(L("저장된 휴대폰이 없어요", "No Saved Phones"))
                .font(.title2.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
            Text(L("휴대폰을 추가하면 미러링과 프로젝션 앱을 설정할 수 있어요.", "Add a phone to set up mirroring and projection apps."))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button(L("휴대폰 추가…", "Add Phone…"), action: model.add)
                .buttonStyle(.borderedProminent)
                .disabled(model.working)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func phoneHeader(_ phone: PhoneProfile) -> some View {
        HStack(spacing: 14) {
            PhoneWindowIcon(symbol: "iphone")

            VStack(alignment: .leading, spacing: 4) {
                Text(phone.name).font(.title2.weight(.semibold)).lineLimit(2)
                    .accessibilityAddTraits(.isHeader)
                HStack(spacing: 7) {
                    if !phone.model.isEmpty, phone.model != phone.name {
                        Text(phone.model).lineLimit(1)
                        Text("·").accessibilityHidden(true)
                    }
                    Text(phone.transport == .usb ? L("USB", "USB") : L("무선", "Wireless")).fixedSize()
                    Text("·").accessibilityHidden(true)
                    Circle().fill(statusColor(phone.id)).frame(width: 6, height: 6).accessibilityHidden(true)
                    Text(statusText(phone.id)).fixedSize()
                }
                .font(.callout)
                .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)

            connectionButton(phone)
            Menu {
                Button(L("휴대폰 이름 변경…", "Rename Phone…")) { sheet = .renamePhone(phone) }
                if model.connectedID == phone.id {
                    Button(L("다시 연결", "Reconnect")) { model.connect(phone.id) }.disabled(model.working)
                }
                Button(phone.transport == .usb ? L("USB 다시 설정…", "Set Up USB Again…") : L("다시 페어링…", "Pair Again…")) {
                    model.repair(phone.id)
                }.disabled(model.working)
                Divider()
                Button(L("휴대폰 삭제…", "Remove Phone…"), role: .destructive) { removal = phone }.disabled(model.working)
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuIndicator(.hidden)
            .accessibilityLabel(L("휴대폰 메뉴", "Phone Actions"))
            .help(L("휴대폰 메뉴", "Phone Actions"))
        }
    }

    @ViewBuilder private func connectionButton(_ phone: PhoneProfile) -> some View {
        if model.connectedID == phone.id {
            Button(L("연결 끊기", "Disconnect"), action: model.disconnect)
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
                    Text(L("연결하지 못했어요", "Couldn’t Connect")).font(.headline)
                    if let failure = model.failure, !failure.isEmpty {
                        Text(failure)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                    }
                    HStack(spacing: 8) {
                        Button(L("다시 시도", "Try again")) { model.connect(phone.id) }.disabled(model.working)
                        if let previous = store.phone(model.previousID) {
                            Button(L("{0}(으)로 돌아가기", "Reconnect to {0}", previous.name), action: backFromFailure)
                                .disabled(model.working)
                        }
                        if model.needsRepair {
                            Button(L("다시 페어링…", "Pair Again…")) { model.repair(phone.id) }.disabled(model.working)
                        }
                        Spacer(minLength: 0)
                        Button(L("진단 보기", "Diagnostics"), action: model.diagnostics)
                    }
                }
            }
            .padding(12)
        }
    }

    private func mirrorSection(_ phone: PhoneProfile) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            settingsCard {
                VStack(spacing: 0) {
                    HStack {
                        Text(L("화질", "Quality"))
                        Spacer()
                        Picker(L("화질", "Quality"), selection: mirrorBinding(phone, \.quality)) {
                            ForEach(MirrorQuality.allCases, id: \.self) { quality in
                                Text(quality.title).tag(quality)
                            }
                        }
                        .labelsHidden()
                        .fixedSize()
                    }
                    .padding(.vertical, 7)
                    Divider()
                    mirrorToggle(L("소리도 전송", "Forward audio"), phone, \.audio)
                    Divider()
                    mirrorToggle(L("창을 항상 위에", "Window always on top"), phone, \.alwaysOnTop)
                    Divider()
                    mirrorToggle(L("미러링 중 폰 화면 끄기", "Turn phone screen off"), phone, \.turnScreenOff)
                    Divider()
                    mirrorToggle(L("동영상으로 녹화 (Movies 폴더)", "Record to Movies folder"), phone, \.record)
                }
                .padding(.horizontal, 12)
            }
            Text(L("옵션은 다음 미러링부터 적용돼요", "Options apply to the next mirroring session"))
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }

    private func mirrorToggle(_ title: String, _ phone: PhoneProfile, _ path: WritableKeyPath<MirrorPreferences, Bool>) -> some View {
        HStack {
            Text(title)
            Spacer()
            Toggle(title, isOn: mirrorBinding(phone, path)).labelsHidden().toggleStyle(.switch).controlSize(.small)
        }
        .padding(.vertical, 7)
    }

    private func mirrorBinding<Value>(_ phone: PhoneProfile, _ path: WritableKeyPath<MirrorPreferences, Value>) -> Binding<Value> {
        let id = phone.id
        return Binding(get: { (store.phones.first { $0.id == id } ?? phone).mirror[keyPath: path] },
                       set: { value in store.update(id) { $0.mirror[keyPath: path] = value } })
    }

    private func appsSection(_ phone: PhoneProfile) -> some View {
        let connected = model.connectedID == phone.id
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                sectionTitle(L("추가한 앱", "Added Apps"))
                    .fixedSize()
                Spacer()
                if !connected {
                    Text(model.connectedID == nil
                         ? L("프로젝션 앱을 추가하려면 이 휴대폰을 연결하세요.", "Connect this phone to add projection apps.")
                         : L("프로젝션 앱을 추가하려면 이 휴대폰으로 전환하세요.", "Switch to this phone to add projection apps."))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.trailing)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Button {
                    sheet = .appPicker(phone.id)
                } label: {
                    Label(L("앱 추가…", "Add Apps…"), systemImage: "plus")
                }
                .fixedSize()
                .disabled(!connected || (model.working && !model.readingCatalog))
            }
            if !phone.apps.isEmpty {
                HStack {
                    Text(L("앱 바로가기는 ~/Applications/Phone Plus에 저장돼요.", "App shortcuts are saved in ~/Applications/Phone Plus."))
                        .font(.callout).foregroundStyle(.secondary)
                    Spacer()
                    Button(L("Finder에서 보기", "Show in Finder"), action: model.revealShortcuts)
                }
            }
            settingsCard {
                if phone.apps.isEmpty {
                    Text(L("추가한 앱이 없어요.", "No apps added yet."))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                } else {
                    VStack(spacing: 0) {
                        ForEach(Array(phone.apps.enumerated()), id: \.element.package) { index, app in
                            if index > 0 { Divider() }
                            ProjectionAppRow(
                                app: app, phoneID: phone.id, store: store,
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

    private func sectionTitle(_ title: String) -> some View {
        Text(title).font(.headline).accessibilityAddTraits(.isHeader)
    }

    @ViewBuilder private func sheetContent(_ sheet: PhoneSettingsSheet) -> some View {
        switch sheet {
        case .renamePhone(let phone):
            SettingsRenameSheet(title: L("휴대폰 이름 변경", "Rename Phone"), name: phone.name) { name in
                store.update(phone.id) { $0.name = name }
            }
        case .appPicker(let id):
            ProjectionAppPicker(model: model, store: store, phoneID: id)
        }
    }

    private func reconcileSelection() {
        let ids = Set(store.phones.map(\.id))
        if let request = model.requestedSelection, ids.contains(request) {
            selectedID = request
            model.requestedSelection = nil
            return
        }
        if let selectedID, ids.contains(selectedID) { return }
        selectedID = Self.preferredPhone(in: store.phones, among: [model.failedID, model.connectedID, store.activeID])
    }

    private static func preferredPhone(in phones: [PhoneProfile], among preferred: [UUID?]) -> UUID? {
        preferred.compactMap { $0 }.first { id in phones.contains { $0.id == id } } ?? phones.first?.id
    }

    private func backFromFailure() {
        guard !model.working else { return }
        if let previous = model.previousID, previous != model.failedID,
           store.phones.contains(where: { $0.id == previous }) {
            selectedID = previous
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
        if model.connectedID != nil { return L("전환", "Switch") }
        if store.activeID == id { return L("다시 연결", "Reconnect") }
        return L("연결", "Connect")
    }

    private func statusText(_ id: UUID) -> String {
        if model.connectedID == id { return L("연결됨", "Connected") }
        if model.failedID == id { return L("연결 실패", "Connection failed") }
        return L("연결 끊김", "Disconnected")
    }

    private func statusColor(_ id: UUID) -> Color {
        if model.connectedID == id { return .green }
        if model.failedID == id { return .orange }
        return .secondary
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
    let app: ProjectionApp
    let phoneID: UUID
    let store: PhoneStore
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
            Button(L("열기", "Open"), action: open).disabled(!canOpen)
            Button(role: .destructive) {
                editing = false
                store.update(phoneID) { $0.apps.removeAll { $0.package == app.package } }
            } label: {
                Image(systemName: "trash")
            }
            .help(L("목록에서 삭제", "Remove from List"))
            .accessibilityLabel(L("목록에서 ‘{0}’ 삭제", "Remove “{0}” from List", app.name))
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

    private var dragHandle: some View {
        let label = L("드래그하여 순서 변경", "Drag to Reorder")
        return Image(systemName: "line.3.horizontal")
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(.secondary)
            .frame(width: 18, height: 26)
            .contentShape(Rectangle())
            .onDrag { ProjectionAppDrag(phoneID: phoneID, package: app.package).itemProvider() }
            .help(label)
            .accessibilityLabel(label)
            .accessibilityActions {
                if canMoveUp { Button(L("위로 이동", "Move Up")) { moveBy(-1) } }
                if canMoveDown { Button(L("아래로 이동", "Move Down")) { moveBy(1) } }
            }
    }

    @ViewBuilder private var appName: some View {
        if editing {
            TextField(L("이름", "Name"), text: $draft)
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
                .help(L("두 번 클릭하여 이름 변경", "Double-click to rename"))
                .accessibilityAction(named: Text(L("앱 이름 변경", "Rename App")), beginRename)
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
            TextField(L("이름", "Name"), text: $name).focused($nameFocused)
            HStack {
                Spacer()
                Button(L("취소", "Cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(L("저장", "Save")) { save(trimmed); dismiss() }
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
            Text(L("프로젝션 앱 추가", "Add Projection Apps"))
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            HStack {
                TextField(L("앱 검색", "Search Apps"), text: $query)
                    .focused($searchFocused)
                    .disabled(availability.generation == nil)
                Button { load(refresh: true) } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .help(L("앱 새로고침", "Refresh Apps"))
                .accessibilityLabel(L("앱 새로고침", "Refresh Apps"))
                .disabled(!availability.ready)
            }
            filterBar(visibleApps, saved: savedPackages)
            listContent(visibleApps, saved: savedPackages)
                .frame(maxWidth: .infinity, minHeight: 235)
            HStack {
                Text(L("선택: {0}개", "Selected: {0}", selectedCount)).foregroundStyle(.secondary)
                Spacer()
                Button(L("취소", "Cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(L("변경 사항 저장", "Save Changes"), action: saveChanges)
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
            Picker(L("선택 상태", "Selection"), selection: $selectionFilter) {
                Text(L("전체", "All")).tag(SelectionFilter.all)
                Text(L("선택됨", "Selected")).tag(SelectionFilter.selected)
                Text(L("선택 안 됨", "Not Selected")).tag(SelectionFilter.unselected)
            }
            .fixedSize()
            Picker(L("앱 유형", "App Type"), selection: $appTypeFilter) {
                Text(L("전체", "All")).tag(AppTypeFilter.all)
                Text(L("사용자 앱", "User Apps")).tag(AppTypeFilter.user)
                Text(L("시스템 앱", "System Apps")).tag(AppTypeFilter.system)
            }
            .fixedSize()
            Spacer()
            Button(L("선택 반전", "Invert Selection")) {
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
            .help(L("현재 표시된 앱의 선택만 반전합니다.", "Invert selection only for the apps currently shown."))
            .disabled(visibleApps.isEmpty)
        }
        .pickerStyle(.menu)
    }

    @ViewBuilder private func listContent(_ visibleApps: [ProjectionApp], saved: Set<String>) -> some View {
        if availability.generation == nil {
            message(L("설치된 앱을 보려면 이 휴대폰을 연결하세요.", "Connect this phone to browse its installed apps."))
        } else {
            switch currentCatalog {
            case .waiting, .loading:
                ProgressView(L("앱을 불러오는 중…", "Loading apps…"))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .failed(let error):
                VStack(spacing: 8) {
                    Text(L("앱을 불러오지 못했어요", "Couldn’t Load Apps")).font(.headline)
                    Text(error).font(.callout).foregroundStyle(.secondary).textSelection(.enabled).lineLimit(3)
                    Button(L("다시 시도", "Try again")) { load(refresh: true) }.disabled(!availability.ready)
                }
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .loaded(let apps):
                if apps.isEmpty {
                    message(L("실행할 수 있는 앱이 없어요.", "No launchable apps found."))
                } else if visibleApps.isEmpty {
                    message(L("검색 결과가 없어요.", "No matching apps."))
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
                                 ? L("추가됨", "Added")
                                 : L("제거 예정", "Will Be Removed"))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                .toggleStyle(.checkbox)
            }
        }
        .listStyle(.plain)
        .clipShape(RoundedRectangle(cornerRadius: 7))
        .overlay { RoundedRectangle(cornerRadius: 7).strokeBorder(Color(nsColor: .separatorColor)).allowsHitTesting(false) }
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

func makePhoneSettingsWindow(model: SettingsModel, onClose: @escaping () -> Void) -> NSWindow {
    let window = PhoneUtilityWindow(contentRect: NSRect(x: 0, y: 0, width: 820, height: 590),
                                     styleMask: [.titled, .closable, .miniaturizable, .resizable],
                                     backing: .buffered, defer: false)
    window.title = appName + L(" 설정", " Settings")
    window.isReleasedWhenClosed = false
    window.onClose = onClose
    window.delegate = window
    window.contentView = NSHostingView(rootView: PhoneSettingsView(model: model, store: model.store))
    window.contentMinSize = NSSize(width: 700, height: 460)
    window.center()
    return window
}
