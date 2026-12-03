// 설치 마법사 · 휴대폰 페어링 화면 (SwiftUI)
// 마법사: adb 준비 → 앱 설치 → 연결 방식 선택 → (Wi-Fi만) 로컬 네트워크 → 휴대폰 연결 → 완료
// 이미 된 단계는 건너뛴다. 기기 추가·복구에서는 항상 페어링한다.
// 페어링: QR 내용 WIFI:T:ADB;S:<이름>;P:<비밀번호>;; → 휴대폰이 그 이름으로 _adb-tls-pairing 을 알림 → adb pair
import AppKit
import CoreImage
import ServiceManagement
import SwiftUI

let platformToolsDir = supportDir.appendingPathComponent("platform-tools")
let applicationsAppURL = URL(fileURLWithPath: "/Applications/\(appName).app")

extension Color {
    init(hex: UInt32) {
        self.init(.sRGB, red: Double((hex >> 16) & 0xFF) / 255, green: Double((hex >> 8) & 0xFF) / 255, blue: Double(hex & 0xFF) / 255)
    }
}

// MARK: - 설치 동작

enum AppInstall {
    private enum InstallError: LocalizedError {
        case legacyBundlePresent(String)

        var errorDescription: String? {
            switch self {
            case .legacyBundlePresent(let name):
                return L("이전 버전을 종료하고 Finder에서 {0}을 휴지통으로 옮긴 다음 다시 시도하세요. 설정과 페어링은 유지됩니다.",
                         "Quit the previous version, move {0} to the Trash in Finder, and try again. Settings and pairing are kept.", name)
            }
        }
    }

    static var isInApplications: Bool { Bundle.main.bundleURL.path.hasPrefix("/Applications/") }

    static var loginItemEnabled: Bool { SMAppService.mainApp.status == .enabled }

    static func setLoginItem(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            log(L("로그인 항목 ", "Login item ") + (on ? L("등록", "registered") : L("해제", "unregistered")) + ": \(SMAppService.mainApp.status.rawValue)")
        } catch {
            log(L("로그인 항목 변경 실패: ", "Login item change failed: ") + "\(error)")
        }
        if on, SMAppService.mainApp.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
    }

    /// 제거: 로그인 항목 해제, 설정 초기화, 앱을 휴지통으로 (설치한 adb·기록은 남김)
    static func uninstall() {
        try? SMAppService.mainApp.unregister()
        if let id = Bundle.main.bundleIdentifier { UserDefaults.standard.removePersistentDomain(forName: id) }
        let app = isInApplications ? Bundle.main.bundleURL : applicationsAppURL
        if FileManager.default.fileExists(atPath: app.path) { try? FileManager.default.trashItem(at: app, resultingItemURL: nil) }
        log(L("제거 완료: 로그인 항목 해제, 설정 초기화, 휴지통으로 → ", "Uninstalled: login item removed, settings reset, moved to Trash → ") + app.path)
    }

    /// 응용 프로그램 폴더로 복사한 뒤 그쪽을 실행하고 지금 앱은 끝낸다
    static func moveToApplicationsAndRelaunch() throws {
        let fm = FileManager.default
        for name in ["Phone Plus.app", "phone-plus.app"] where fm.fileExists(atPath: "/Applications/\(name)") {
            throw InstallError.legacyBundlePresent(name)
        }
        if fm.fileExists(atPath: applicationsAppURL.path) { try fm.removeItem(at: applicationsAppURL) }
        try fm.copyItem(at: Bundle.main.bundleURL, to: applicationsAppURL)
        log(L("응용 프로그램 폴더로 복사: ", "Copied to Applications: ") + applicationsAppURL.path)
        // 지금 앱이 끝나야 새 앱이 adb 서버를 가질 수 있으므로, 잠시 뒤에 연다
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "sleep 1; /usr/bin/open -n '\(applicationsAppURL.path)' --args --after-move"]
        try p.run()
        NSApp.terminate(nil)
    }

    /// Google 공식 platform-tools(약 15MB)를 받아 Application Support/<앱>/platform-tools 에 푼다
    static func installPlatformTools(done: @escaping (String?) -> Void) {
        let url = URL(string: "https://dl.google.com/android/repository/platform-tools-latest-darwin.zip")!
        URLSession.shared.downloadTask(with: url) { tmp, _, err in
            guard let tmp, err == nil else { done(L("다운로드 실패: ", "Download failed: ") + (err?.localizedDescription ?? "")); return }
            let zip = supportDir.appendingPathComponent("platform-tools.zip")
            try? FileManager.default.removeItem(at: zip)
            do { try FileManager.default.moveItem(at: tmp, to: zip) } catch { done("\(error)"); return }
            try? FileManager.default.removeItem(at: platformToolsDir)
            let r = run("/usr/bin/ditto", ["-x", "-k", zip.path, supportDir.path], timeout: 60)
            try? FileManager.default.removeItem(at: zip)
            let ok = FileManager.default.isExecutableFile(atPath: platformToolsDir.appendingPathComponent("adb").path)
            log((ok ? L("adb 설치 완료: ", "adb installed: ") : L("adb 설치 실패: ", "adb install failed: ")) + "\(platformToolsDir.path) \(r.out)")
            done(ok ? nil : L("압축 풀기 실패: ", "Unzip failed: ") + r.out)
        }.resume()
    }

    /// Homebrew가 있으면 터미널에서 brew로, 없으면 다운로드 페이지
    static func installAndroidStudio() -> Bool {
        if let brew = ["/opt/homebrew/bin/brew", "/usr/local/bin/brew"].first(where: { FileManager.default.isExecutableFile(atPath: $0) }) {
            let script = "tell application \"Terminal\" to do script \"\(brew) install --cask android-studio\""
            run("/usr/bin/osascript", ["-e", script, "-e", "tell application \"Terminal\" to activate"], timeout: 10)
            return true
        }
        NSWorkspace.shared.open(URL(string: "https://developer.android.com/studio")!)
        return false
    }
}

// MARK: - 페어링 (QR · 코드)

final class PairModel: ObservableObject {
    enum Kind { case waiting, working, success, error }
    @Published var status = L("adb 서버 준비 중…", "Preparing adb server…")
    @Published var kind = Kind.working
    @Published var codeMode = false
    @Published var addr = ""
    @Published var code = ""
    let reviver: Reviver
    let name = "paneo-" + PairModel.random(6)
    let password = PairModel.random(10)
    let qr: NSImage
    var onPaired: (Device, String?) -> Void = { _, _ in }
    @Published private(set) var isPairing = false

    // Keep ADB operations serial even across wizard close/reopen. The session token is
    // shared with that worker; timer, UI state and callback delivery belong to the main queue.
    private static let worker = DispatchQueue(label: "paneo.pair", qos: .userInitiated)
    private let sessionLock = NSLock()
    private var session: UUID?
    private var qrTimer: Timer?
    private var qrDeadline = Date.distantFuture
    private var checkingQR = false
    private var lastTried: String?
    private var serverReady = false
    @Published private(set) var usbPhones: [Device] = []
    @Published var selectedUSBSerial: String?
    var autoConnectUSBProfile: PhoneProfile?
    private var usbTimer: Timer?
    private var checkingUSB = false

    private func pollUSB(_ token: UUID) {
        guard activeSession == token, !checkingUSB, !isPairing, kind != .success else { return }
        checkingUSB = true
        let upgradeProfile = autoConnectUSBProfile
        Self.worker.async {
            guard self.activeSession == token else { return }
            let devices = self.reviver.usbDevices()
            let autoMatch: Device?
            if let upgradeProfile, case .ready(let matched) = self.reviver.matchingUSBDevice(for: upgradeProfile, in: devices) {
                autoMatch = matched
            } else {
                autoMatch = nil
            }
            DispatchQueue.main.async {
                guard self.activeSession == token else { return }
                self.checkingUSB = false
                guard !self.isPairing else { return }
                if let autoMatch {
                    self.usbTimer?.invalidate()
                    self.usbTimer = nil
                    self.set(L("연결됐어요", "Connected"), .success)
                    self.onPaired(autoMatch, nil)
                    return
                }
                self.updateUSBPhones(devices)
            }
        }
    }

    private func updateUSBPhones(_ devices: [Device]) {
        let phones = devices.filter { $0.state == "device" }.sorted { $0.serial < $1.serial }
        if usbPhones.map(\.serial) != phones.map(\.serial) || usbPhones.map(\.model) != phones.map(\.model) {
            usbPhones = phones
        }
        if !phones.contains(where: { $0.serial == selectedUSBSerial }) {
            let fallback = phones.count == 1 ? phones.first?.serial : nil
            if selectedUSBSerial != fallback { selectedUSBSerial = fallback }
        }
        if selectedUSBSerial != nil {
            set(L("USB 휴대폰을 찾았어요. 연결을 눌러 계속하세요.", "USB phone detected. Click Connect to continue."), .waiting)
        } else if !phones.isEmpty {
            set(L("연결할 휴대폰을 선택하세요.", "Choose a phone to connect."), .waiting)
        } else if devices.contains(where: { $0.state == "unauthorized" }) {
            set(L("계속하려면 휴대폰에서 USB 디버깅을 허용하세요.", "Allow USB debugging on your phone to continue."), .waiting)
        } else if !devices.isEmpty {
            set(L("USB 디버깅을 사용할 수 없어요. 케이블과 휴대폰의 개발자 옵션을 확인하세요.", "USB debugging unavailable. Check the cable and the phone’s Developer options."), .error)
        } else {
            set(L("USB 휴대폰을 기다리는 중…", "Waiting for a USB phone…"), .waiting)
        }
    }

    func connectUSB() {
        guard let token = activeSession, let serial = selectedUSBSerial, !isPairing, kind != .success else { return }
        isPairing = true
        set(L("연결하는 중…", "Connecting…"), .working)
        Self.worker.async {
            guard self.activeSession == token else { return }
            let devices = self.reviver.usbDevices()
            DispatchQueue.main.async {
                guard self.activeSession == token else { return }
                self.isPairing = false
                guard let device = devices.first(where: { $0.serial == serial && $0.state == "device" }) else {
                    self.updateUSBPhones(devices)
                    return
                }
                self.usbTimer?.invalidate()
                self.usbTimer = nil
                self.set(L("연결됐어요", "Connected"), .success)
                self.onPaired(device, nil)
            }
        }
    }

    init(reviver: Reviver) {
        self.reviver = reviver
        qr = PairModel.qrImage("WIFI:T:ADB;S:\(name);P:\(password);;")
    }

    private var activeSession: UUID? { sessionLock.withLock { session } }

    func start(usb: Bool = false) {
        guard activeSession == nil else { return }
        let token = UUID()
        sessionLock.withLock { session = token }
        isPairing = true
        serverReady = false
        checkingQR = false
        checkingUSB = false
        usbPhones = []
        selectedUSBSerial = nil
        lastTried = nil
        set(L("adb 서버 준비 중…", "Preparing adb server…"), .working)
        Self.worker.async {
            guard self.activeSession == token else { return }
            let ready = self.reviver.ensureServer(for: usb ? .usb : .wireless)
            DispatchQueue.main.async {
                guard self.activeSession == token else { return }
                self.isPairing = false
                self.serverReady = ready
                guard ready else {
                    self.set(L("adb를 찾을 수 없어요. 설정에서 adb를 설치해 주세요.", "adb not found. Install it from Settings."), .error)
                    return
                }
                if usb {
                    self.updateUSBPhones([])
                    self.usbTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.pollUSB(token) }
                    self.pollUSB(token)
                    return
                }
                self.set(L("휴대폰을 기다리는 중… QR을 찍으면 자동으로 연결돼요", "Waiting for your phone… it connects as soon as you scan the QR"), .waiting)
                self.qrDeadline = Date().addingTimeInterval(300)
                self.qrTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.pollQR(token) }
                self.pollQR(token)
            }
        }
    }

    func stop(whenIdle completion: (() -> Void)? = nil) {
        sessionLock.withLock { session = nil }
        qrTimer?.invalidate()
        qrTimer = nil
        usbTimer?.invalidate()
        usbTimer = nil
        // An already running adb command cannot be rolled back. Don't unblock the app
        // until it returns; queued work observes the invalidated session and skips adb.
        if let completion {
            Self.worker.async { DispatchQueue.main.async { completion() } }
        }
    }

    private func set(_ s: String, _ k: Kind) {
        if status != s { status = s }
        if kind != k { kind = k }
    }

    private func pollQR(_ token: UUID) {
        guard activeSession == token, !codeMode, !isPairing, !checkingQR else { return }
        guard Date() < qrDeadline else {
            qrTimer?.invalidate()
            qrTimer = nil
            set(L("시간이 지났어요. 창을 닫고 다시 열어 주세요.", "Timed out. Close this window and open it again."), .error)
            return
        }
        checkingQR = true
        let previous = lastTried
        Self.worker.async {
            guard self.activeSession == token else { return }
            let addr = self.reviver.mdnsServices().first { $0.name == self.name && $0.type.hasPrefix("_adb-tls-pairing") && $0.addr != previous }?.addr
            guard self.activeSession == token else { return }
            // If the phone changed Wi-Fi, a stale pairing advertisement can still be present.
            var reachable = true
            if let addr {
                let parts = addr.split(separator: ":")
                if parts.count == 2 {
                    reachable = run("/usr/bin/nc", ["-z", "-G", "2", String(parts[0]), String(parts[1])], timeout: 4).code == 0
                }
            }
            let canReach = reachable
            DispatchQueue.main.async {
                guard self.activeSession == token else { return }
                self.checkingQR = false
                guard !self.codeMode, !self.isPairing, self.kind != .success, let addr else { return }
                guard canReach else {
                    self.set(L("휴대폰 주소를 다시 찾는 중… (Wi‑Fi가 바뀌었을 수 있어요)", "Looking for the phone again… (its Wi‑Fi may have changed)"), .working)
                    return
                }
                self.lastTried = addr
                self.pair(addr, self.password, token: token)
            }
        }
    }

    func pairWithCode() {
        guard let token = activeSession, serverReady, !isPairing, kind != .success else { return }
        let a = addr.trimmingCharacters(in: .whitespacesAndNewlines), c = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !a.isEmpty, !c.isEmpty else { set(L("IP 주소:포트와 코드를 입력해 주세요.", "Enter the IP address:port and the code."), .error); return }
        pair(a, c, token: token)
    }

    private func pair(_ addr: String, _ secret: String, token: UUID) {
        isPairing = true
        set(L("페어링 중… ", "Pairing… ") + addr, .working)
        Self.worker.async {
            guard self.activeSession == token else { return }
            let result: (code: Int32, out: String)? = self.reviver.adbCommand(["pair", addr, secret], timeout: 30)
            let out = result?.out ?? ""
            log(L("페어링 ", "Pairing ") + "\(addr): \(out)")
            guard self.activeSession == token else { return }
            guard result?.code == 0, let success = out.split(whereSeparator: \.isNewline).first(where: { $0.hasPrefix("Successfully paired to ") }) else {
                DispatchQueue.main.async {
                    guard self.activeSession == token else { return }
                    self.isPairing = false
                    self.set(L("페어링 실패: ", "Pairing failed: ") + out, .error)
                }
                return
            }
            let service = Self.serviceGUID(from: success)
            DispatchQueue.main.async {
                guard self.activeSession == token else { return }
                self.set(L("페어링 완료! 연결하는 중…", "Paired! Connecting…"), .working)
            }
            guard self.activeSession == token else { return }
            let device = self.reviver.connectPaired(service: service, pairingAddress: addr)
            DispatchQueue.main.async {
                guard self.activeSession == token else { return }
                self.isPairing = false
                guard let device else {
                    self.set(L("페어링은 됐지만 해당 휴대폰에 연결하지 못했어요. 무선 디버깅을 켜 둔 채 다시 페어링해 주세요.", "Paired, but couldn't connect to that phone. Keep Wireless debugging enabled and try pairing again."), .error)
                    return
                }
                self.qrTimer?.invalidate()
                self.qrTimer = nil
                self.set(L("연결됐어요", "Connected"), .success)
                self.onPaired(device, service)
            }
        }
    }

    private static func serviceGUID(from success: Substring) -> String? {
        guard let range = success.range(of: #"\[guid=adb-[A-Za-z0-9_-]+\]$"#, options: .regularExpression) else { return nil }
        return String(success[range].dropFirst("[guid=".count).dropLast())
    }

    static func random(_ n: Int) -> String {
        let chars = Array("abcdefghijkmnpqrstuvwxyz23456789")
        return String((0..<n).map { _ in chars.randomElement()! })
    }

    static func qrImage(_ text: String) -> NSImage {
        let f = CIFilter(name: "CIQRCodeGenerator")!
        f.setValue(text.data(using: .utf8), forKey: "inputMessage")
        f.setValue("M", forKey: "inputCorrectionLevel")
        let out = f.outputImage!.transformed(by: CGAffineTransform(scaleX: 10, y: 10))
        let rep = NSCIImageRep(ciImage: out)
        let img = NSImage(size: rep.size)
        img.addRepresentation(rep)
        return img
    }
}

// MARK: - 마법사 상태

final class SetupModel: ObservableObject {
    enum Step: Int, CaseIterable { case adb, install, method, network, pair, done }
    @Published var transport: PhoneTransport
    @Published var step: Step = .adb
    @Published var skipped: Set<Step> = []
    @Published var useStudio = false
    @Published var busy = false
    @Published var message: String?
    @Published var wantLogin = true
    /// 2단계 스위치 '화면 미러링(scrcpy)도 설치' — Homebrew가 있고 scrcpy가 없을 때만 켤 수 있음
    @Published var wantMirror = false
    let hasScrcpy = ScreenMirror.isInstalled
    let hasBrew = ScreenMirror.brewPath() != nil
    @Published var device: Device?
    /// ③ 로컬 네트워크 권한 (단계에 있는 동안 2초마다 확인)
    @Published var network: LocalNetwork.Status = LocalNetwork.last
    private var networkTimer: Timer?
    /// 완료 화면에 보여 줄 IP (스냅샷에서는 예시 주소)
    var shownIP: String?
    let reviver: Reviver
    let pair: PairModel
    let requirePair: Bool
    let usbUpgradePhone: PhoneProfile?
    var onAdbReady: () -> Void = {}
    var onPaired: ((Device, String?) -> Void)?
    var close: () -> Void = {}
    private var closed = false

    /// 스냅샷용 (네트워크 확인 등 실제 동작은 하지 않음)
    let isPreview: Bool

    init(reviver: Reviver, connected: Device? = nil, preview: Step? = nil, startAt: Step? = nil,
         requirePair: Bool = false, transport: PhoneTransport = .wireless, lockTransport: Bool = false,
         usbUpgradePhone: PhoneProfile? = nil) {
        self.reviver = reviver
        self.requirePair = requirePair
        self.transport = transport
        self.usbUpgradePhone = usbUpgradePhone
        isPreview = preview != nil
        pair = PairModel(reviver: reviver)
        pair.autoConnectUSBProfile = usbUpgradePhone
        device = requirePair ? nil : connected ?? (preview == nil ? reviver.connected() : nil)
        shownIP = preview != nil ? "192.168.0.10" : (device?.isIPPort == true ? device?.serial.split(separator: ":").first.map(String.init) : nil)
        wantLogin = AppInstall.loginItemEnabled || !UserDefaults.standard.bool(forKey: "setupShown") || UserDefaults.standard.bool(forKey: "wantLogin")
        if reviver.adb != nil { skipped.insert(.adb) }
        // Adding/repairing a phone doesn't repeat optional mirroring setup in an installed app.
        let mirrorDeclined = UserDefaults.standard.bool(forKey: "mirrorDeclined")
        if AppInstall.isInApplications && (requirePair || hasScrcpy || mirrorDeclined) { skipped.insert(.install) }
        wantMirror = hasScrcpy || (hasBrew && !mirrorDeclined)
        if LocalNetwork.last == .allowed { skipped.insert(.network) }
        if lockTransport { skipped.insert(.method) }
        if !requirePair && (startAt != nil || device != nil || (preview == nil && reviver.winner != nil)) {
            skipped.formUnion([.method, .network, .pair])
        }
        if let startAt { skipped.remove(startAt) }
        step = preview ?? startAt ?? activeSteps.first ?? .done
        pair.onPaired = { [weak self] device, service in
            guard let self, !self.closed, self.step == .pair else { return }
            self.device = device
            self.shownIP = device.isIPPort ? device.serial.split(separator: ":").first.map(String.init) : nil
            self.step = .done
            self.onPaired?(device, service)
        }
    }

    private var route: [Step] { Step.allCases.filter { $0 != .network || transport == .wireless } }
    private var activeSteps: [Step] { route.filter { !skipped.contains($0) } }
    var visibleSteps: [Step] { isPreview ? route : activeSteps }

    func stepLabel(_ step: Step) -> String {
        let actionSteps = visibleSteps.filter { $0 != .done }
        let index = actionSteps.firstIndex(of: step) ?? 0
        return L("{0} / {1}단계", "Step {0} of {1}", index + 1, actionSteps.count)
    }

    func next() {
        guard !closed, step != .pair || !requirePair else { return }
        if step == .pair { pair.stop() }
        if let next = activeSteps.first(where: { $0.rawValue > step.rawValue }) { step = next }
    }

    func back() {
        guard !closed else { return }
        if step == .pair { pair.stop() }
        if let previous = activeSteps.last(where: { $0.rawValue < step.rawValue }) { step = previous }
    }

    var canGoBack: Bool { activeSteps.contains { $0.rawValue < step.rawValue } }

    func cancel(whenIdle completion: @escaping () -> Void) {
        closed = true
        stopNetwork()
        pair.stop(whenIdle: completion)
    }

    // ③ 로컬 네트워크 — 확인을 시작하면 처음엔 macOS가 '허용 / 허용 안 함' 창을 띄운다
    func watchNetwork() {
        guard networkTimer == nil else { return }
        checkNetwork()
        networkTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.checkNetwork() }
    }

    func stopNetwork() { networkTimer?.invalidate(); networkTimer = nil }

    private func checkNetwork() {
        LocalNetwork.check(timeout: 1.8) { [weak self] s in
            guard let self, !self.closed, self.step == .network, s != .unknown || self.network == .unknown else { return }
            let became = s == .allowed && self.network != .allowed
            self.network = s
            if s == .allowed { self.stopNetwork() }
            // 이 단계에서 허용하면 잠깐 보여 주고 넘어간다
            if became, self.step == .network {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { if self.step == .network { self.next() } }
            }
        }
    }

    func openNetworkHelp() {
        NetworkHelp.shared.show { [weak self] in
            guard let self, !self.closed else { return }
            self.onAdbReady()
        }
    }

    // ① adb
    func installAdb() {
        if useStudio {
            let viaBrew = AppInstall.installAndroidStudio()
            message = viaBrew ? L("터미널에서 Android Studio를 설치하고 있어요. 끝나면 Android Studio를 한 번 실행해 설정을 마친 뒤 '다시 확인'을 눌러 주세요.", "Installing Android Studio in Terminal. When done, open Android Studio once to finish setup, then press 'Check again'.")
                              : L("다운로드 페이지를 열었어요. 설치하고 Android Studio를 한 번 실행한 뒤 '다시 확인'을 눌러 주세요.", "Opened the download page. Install it, open Android Studio once, then press 'Check again'.")
            return
        }
        busy = true
        message = L("adb를 받는 중이에요…", "Downloading adb…")
        AppInstall.installPlatformTools { err in
            DispatchQueue.main.async {
                guard !self.closed else { return }
                self.busy = false
                if let err { self.message = L("설치하지 못했어요: ", "Couldn't install: ") + err; return }
                self.message = nil
                self.recheck()
            }
        }
    }

    func recheck() {
        reviver.refreshAdb()
        if reviver.adb != nil { onAdbReady(); next() } else { message = L("아직 adb를 찾지 못했어요.", "adb still not found.") }
    }

    // ② 설치 — '미러링도 설치'가 켜져 있고 scrcpy가 없으면 먼저 Homebrew로 받고, 그다음 앱 설치를 이어 간다
    func install() {
        UserDefaults.standard.set(wantLogin, forKey: "wantLogin")
        if wantMirror && !ScreenMirror.isInstalled {
            busy = true
            message = L("scrcpy를 설치하는 중이에요… (Homebrew, 1~5분)", "Installing scrcpy… (Homebrew, 1–5 min)")
            ScreenMirror.installWithBrew { err in
                DispatchQueue.main.async {
                    guard !self.closed else { return }
                    self.busy = false
                    if let err { self.message = L("scrcpy를 설치하지 못했어요 (앱은 계속 설치할 수 있어요): ", "Couldn't install scrcpy (you can still continue): ") + err; return }
                    self.message = nil
                    UserDefaults.standard.set(false, forKey: "mirrorDeclined")
                    self.installApp()
                }
            }
            return
        }
        if !wantMirror && !ScreenMirror.isInstalled { UserDefaults.standard.set(true, forKey: "mirrorDeclined") }
        installApp()
    }

    private func installApp() {
        if AppInstall.isInApplications {
            if wantLogin != AppInstall.loginItemEnabled { AppInstall.setLoginItem(wantLogin) }
            next()
            return
        }
        do { try AppInstall.moveToApplicationsAndRelaunch() } catch { message = L("옮기지 못했어요: ", "Couldn't move the app: ") + error.localizedDescription }
    }
}

// MARK: - 마법사 화면

private enum WizardLayout {
    static let width: CGFloat = 700
    static let height: CGFloat = 400
    static let contentPadding: CGFloat = 28
}

struct SetupView: View {
    @ObservedObject var m: SetupModel

    var body: some View {
        Group {
            switch m.step {
            case .adb: AdbStep(m: m)
            case .install: InstallStep(m: m)
            case .method: ConnectionMethodStep(m: m)
            case .network: NetworkStep(m: m)
            case .pair:
                if m.transport == .usb { USBStep(m: m, pair: m.pair) }
                else { PairStep(m: m, pair: m.pair) }
            case .done: DoneStep(m: m)
            }
        }
        .frame(width: WizardLayout.width, height: WizardLayout.height)
        .background(Color(nsColor: .windowBackgroundColor))
    }
}

private struct StepHeader: View {
    var eyebrow: String? = nil
    let title: String
    var desc: String? = nil
    var symbol: String? = nil
    var iconColor: Color = .accentColor

    var body: some View {
        VStack(spacing: 6) {
            if let symbol {
                Image(systemName: symbol)
                    .font(.system(size: 24, weight: .medium))
                    .foregroundStyle(iconColor)
                    .padding(.bottom, 2)
                    .accessibilityHidden(true)
            }
            if let eyebrow { Text(eyebrow).font(.caption).foregroundStyle(.secondary) }
            Text(title).font(.title.weight(.semibold)).accessibilityAddTraits(.isHeader)
            if let desc {
                Text(desc).font(.callout).foregroundStyle(.secondary)
                    .frame(maxWidth: 510)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
    }
}

// Keep the action row visible if a translated step or an ADB error needs to scroll.
private struct WizardPage<Content: View, Actions: View>: View {
    let header: StepHeader
    @ViewBuilder let content: Content
    @ViewBuilder let actions: Actions

    var body: some View {
        VStack(spacing: 0) {
            header
                .padding(.horizontal, WizardLayout.contentPadding)
                .padding(.top, 24)
                .padding(.bottom, 18)
            ScrollView {
                content
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, WizardLayout.contentPadding)
                    .padding(.bottom, 12)
            }
            Divider()
            HStack(spacing: 10) { actions }
                .controlSize(.large)
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
                .background(.bar)
        }
    }
}

// Offscreen bitmap caching has no compositor for Liquid Glass; use the legacy
// native button style in wizard previews, while real windows use the system glass.
private struct WizardSnapshotKey: EnvironmentKey {
    static let defaultValue = false
}

private extension EnvironmentValues {
    var wizardSnapshot: Bool {
        get { self[WizardSnapshotKey.self] }
        set { self[WizardSnapshotKey.self] = newValue }
    }
}

private struct WizardAction: View {
    @Environment(\.wizardSnapshot) private var wizardSnapshot
    let title: String
    var prominent = false
    var disabled = false
    var shortcut: KeyboardShortcut? = nil
    let action: () -> Void

    var body: some View {
        styledButton
            .keyboardShortcut(shortcut)
            .disabled(disabled)
    }

    @ViewBuilder private var styledButton: some View {
        let button = Button(title, action: action)
        #if compiler(>=6.2)
        if #available(macOS 26.0, *), !wizardSnapshot {
            if prominent { button.buttonStyle(.glassProminent) }
            else { button.buttonStyle(.glass) }
        } else {
            legacyButton(button)
        }
        #else
        legacyButton(button)
        #endif
    }

    @ViewBuilder private func legacyButton<Label: View>(_ button: Button<Label>) -> some View {
        if prominent { button.buttonStyle(.borderedProminent) }
        else { button.buttonStyle(.bordered) }
    }
}

private struct WizardBack: View {
    @ObservedObject var m: SetupModel
    var disabled = false
    var cancelIfFirst = true

    var body: some View {
        if m.canGoBack {
            WizardAction(title: L("이전", "Back"), disabled: disabled) { m.back() }
        } else if cancelIfFirst {
            WizardAction(title: L("취소", "Cancel"), shortcut: .cancelAction) { m.close() }
        }
    }
}

private struct WizardMessage: View {
    let text: String
    var busy = false

    var body: some View {
        settingsCard {
            HStack(alignment: .top, spacing: 8) {
                if busy { ProgressView().controlSize(.small) }
                Text(text).font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(12)
        }
    }
}

private struct AdbStep: View {
    @ObservedObject var m: SetupModel

    var body: some View {
        WizardPage(header: StepHeader(title: L("adb를 준비할게요", "Let's get adb"),
                                      desc: L("이 Mac에서 adb를 찾지 못했어요. 앱에 필요한 건 adb뿐이라 가벼운 설치를 추천해요.", "adb wasn't found on this Mac. The app only needs adb, so the lightweight install is recommended."),
                                      symbol: "terminal")) {
            VStack(alignment: .leading, spacing: 12) {
                settingsCard {
                    Picker(L("adb 준비", "Get adb"), selection: $m.useStudio) {
                        option(L("adb만 설치", "Install adb only"),
                               L("Google 공식 platform-tools · 약 15MB · 1분 이내", "Google's official platform-tools · ~15 MB · under a minute"),
                               badge: L("추천", "Recommended")).tag(false)
                        option(L("Android Studio 설치", "Install Android Studio"),
                               L("앱 개발도 한다면 · 1GB 이상 · 설치 후 한 번 실행해야 adb가 생겨요", "If you also build apps · 1 GB+ · open it once after install to get adb")).tag(true)
                    }
                    .labelsHidden()
                    .pickerStyle(.radioGroup)
                    .padding(12)
                }
                if let msg = m.message { WizardMessage(text: msg, busy: m.busy) }
            }
        } actions: {
            WizardBack(m: m)
            Spacer()
            WizardAction(title: L("이미 설치했어요 · 다시 확인", "Already installed · Check again")) { m.recheck() }
            WizardAction(title: m.useStudio ? L("Android Studio 설치", "Install Android Studio") : L("설치하고 계속", "Install & continue"),
                         prominent: true, disabled: m.busy, shortcut: .defaultAction) { m.installAdb() }
        }
    }

    private func option(_ title: String, _ detail: String, badge: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(title).font(.body.weight(.medium))
                if let badge {
                    Text(badge).font(.caption.weight(.medium)).foregroundStyle(Color.accentColor)
                }
            }
            Text(detail).font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 4)
    }
}

private struct InstallStep: View {
    @ObservedObject var m: SetupModel
    private var installed: Bool { AppInstall.isInApplications }

    var body: some View {
        WizardPage(header: StepHeader(title: installed ? L("설치되어 있어요", "Installed") : L("앱을 설치할게요", "Install the app"),
                                      desc: installed ? L("자동 실행을 바꾸거나, 화면 미러링(scrcpy)을 추가로 설치할 수 있어요.", "Change launch at login, or add screen mirroring (scrcpy).")
                                                      : L("설치 후 메뉴 막대에서 휴대폰에 다시 연결할 수 있어요.", "The app stays in the menu bar, ready to reconnect your phone."),
                                      symbol: "folder")) {
            VStack(alignment: .leading, spacing: 12) {
                settingsCard {
                    VStack(alignment: .leading, spacing: 0) {
                        installLabel(L("설치 위치", "Location"), installed ? L("응용 프로그램 폴더 · 이미 설치됨", "Applications folder · already installed") : L("응용 프로그램 폴더 (지금: ", "Applications folder (now in: ") + Bundle.main.bundleURL.deletingLastPathComponent().lastPathComponent + ")")
                            .padding(.vertical, 9)
                        Divider()
                        installToggle(L("로그인할 때 자동 실행", "Launch at login"), detail: L("Mac을 켜면 알아서 휴대폰을 붙여요", "Connects your phone automatically when you log in"), value: $m.wantLogin)
                        Divider()
                        installToggle(L("화면 미러링(scrcpy)도 설치", "Also install screen mirroring (scrcpy)"),
                                      detail: m.hasScrcpy ? L("이미 설치됨 · 메뉴 막대 패널에서 '화면 미러링' 선택", "Already installed · Choose 'Cast screen' in the menu bar panel")
                                          : m.hasBrew ? L("휴대폰 화면을 Mac에 띄우고 조작 · Homebrew로 설치 · 1~5분", "See and control your phone on the Mac · via Homebrew · 1–5 min")
                                              : L("Homebrew(brew.sh)가 필요해요 · 설치 후 설정에서 켤 수 있어요", "Needs Homebrew (brew.sh) · turn on later in Settings"),
                                      value: $m.wantMirror, disabled: m.hasScrcpy || !m.hasBrew)
                    }
                    .padding(.horizontal, 12)
                }
                if let msg = m.message { WizardMessage(text: msg, busy: m.busy) }
            }
        } actions: {
            WizardBack(m: m, disabled: m.busy)
            Spacer()
            WizardAction(title: installed && !(m.wantMirror && !m.hasScrcpy) ? L("계속", "Continue") : L("설치하고 계속", "Install & continue"),
                         prominent: true, disabled: m.busy, shortcut: .defaultAction) { m.install() }
        }
    }

    private func installLabel(_ title: String, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.body.weight(.medium))
            Text(detail).font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func installToggle(_ title: String, detail: String, value: Binding<Bool>, disabled: Bool = false) -> some View {
        HStack {
            installLabel(title, detail)
            Spacer()
            Toggle(title, isOn: value).labelsHidden().toggleStyle(.switch).controlSize(.small)
                .disabled(disabled)
        }
        .padding(.vertical, 9)
    }
}

private struct ConnectionMethodStep: View {
    @ObservedObject var m: SetupModel

    var body: some View {
        WizardPage(header: StepHeader(title: L("휴대폰 연결 방식을 선택하세요", "Choose how to connect your phone"))) {
            HStack(alignment: .top, spacing: 16) {
                methodCard(.wireless, title: L("Wi-Fi", "Wi-Fi"), symbol: "wifi",
                           detail: L("같은 Wi-Fi에서 QR 코드 또는 페어링 코드로 연결하세요.", "Pair using a QR code or pairing code on the same Wi-Fi."))
                methodCard(.usb, title: L("USB", "USB"), symbol: "cable.connector",
                           detail: L("USB 데이터 케이블로 연결하세요. Wi-Fi는 필요 없어요.", "Connect with a USB data cable. No Wi-Fi needed."))
            }
            .padding(.top, 22)
        } actions: {
            WizardBack(m: m)
            Spacer()
            WizardAction(title: L("계속", "Continue"), prominent: true, shortcut: .defaultAction) { m.next() }
        }
    }

    private func methodCard(_ transport: PhoneTransport, title: String, symbol: String, detail: String) -> some View {
        let selected = m.transport == transport
        let shape = RoundedRectangle(cornerRadius: 16)
        return Button {
            m.transport = transport
        } label: {
            VStack(spacing: 10) {
                HStack(spacing: 16) {
                    Image(systemName: "iphone").font(.system(size: 47, weight: .regular))
                    Image(systemName: symbol).font(.system(size: 30, weight: .medium))
                        .foregroundStyle(selected ? Color.accentColor : .secondary)
                    Image(systemName: "laptopcomputer").font(.system(size: 56, weight: .regular))
                }
                .foregroundStyle(.secondary)
                .frame(height: 76)
                .accessibilityHidden(true)
                Text(title).font(.title3.weight(.semibold))
                Text(detail).font(.callout).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 20)
            .frame(maxWidth: .infinity, minHeight: 210)
            .background(Color(nsColor: .controlBackgroundColor), in: shape)
            .overlay {
                shape.fill(selected ? Color.accentColor.opacity(0.09) : .clear)
                    .allowsHitTesting(false)
            }
            .overlay {
                shape.strokeBorder(selected ? Color.accentColor : Color(nsColor: .separatorColor),
                                   lineWidth: selected ? 2 : 1)
                    .allowsHitTesting(false)
            }
            .overlay(alignment: .topTrailing) {
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(selected ? Color.accentColor : Color(nsColor: .tertiaryLabelColor))
                    .padding(12)
                    .accessibilityHidden(true)
                    .allowsHitTesting(false)
            }
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityHint(detail)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct USBStep: View {
    @ObservedObject var m: SetupModel
    @ObservedObject var pair: PairModel

    var body: some View {
        let headerTitle = m.usbUpgradePhone.map { L("{0}을(를) USB로 연결하세요", "Switch {0} to USB", $0.name) }
            ?? L("USB로 휴대폰을 연결하세요", "Connect your phone via USB")
        let headerDesc = m.usbUpgradePhone != nil
            ? L("USB 디버깅을 허용하면 자동으로 더 안정적인 USB 연결로 전환해요.", "Once USB debugging is allowed, Paneo switches to USB automatically.")
            : nil
        WizardPage(header: StepHeader(title: headerTitle, desc: headerDesc, symbol: "cable.connector")) {
            VStack(alignment: .leading, spacing: 12) {
                settingsCard {
                    VStack(alignment: .leading, spacing: 10) {
                        numbered(1, L("USB 데이터 케이블로 휴대폰을 이 Mac에 연결하세요.", "Plug your phone into this Mac with a USB data cable."))
                        numbered(2, L("휴대폰의 설정 › 개발자 옵션에서 USB 디버깅을 켜세요.", "On the phone, enable USB debugging in Settings › Developer options."))
                        numbered(3, L("휴대폰을 잠금 해제하고, 메시지가 표시되면 USB 디버깅을 허용하세요.", "Unlock the phone and allow USB debugging when asked."))
                    }
                    .padding(12)
                }
                if !pair.usbPhones.isEmpty {
                    settingsCard {
                        Picker(L("USB 기기", "USB device"), selection: $pair.selectedUSBSerial) {
                            if pair.selectedUSBSerial == nil {
                                Text(L("연결할 휴대폰을 선택하세요.", "Choose a phone to connect.")).tag(String?.none)
                            }
                            ForEach(pair.usbPhones, id: \.serial) { phone in
                                Text(phone.model.map { "\($0) · \(phone.serial)" } ?? phone.serial).tag(Optional(phone.serial))
                            }
                        }
                        .padding(12)
                        .disabled(pair.isPairing)
                    }
                }
                HStack(spacing: 8) {
                    if pair.kind == .working && !m.isPreview {
                        ProgressView().controlSize(.small).accessibilityHidden(true)
                    } else {
                        Image(systemName: pair.kind == .error ? "exclamationmark.circle.fill" : "cable.connector")
                            .foregroundStyle(pair.kind == .error ? Color.orange : Color.accentColor)
                            .accessibilityHidden(true)
                    }
                    Text(m.isPreview ? L("USB 휴대폰을 기다리는 중…", "Waiting for a USB phone…") : pair.status)
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
        } actions: {
            WizardBack(m: m, disabled: pair.isPairing, cancelIfFirst: false)
            Spacer()
            WizardAction(title: L("취소", "Cancel"), shortcut: .cancelAction) { m.close() }
            WizardAction(title: L("연결", "Connect"), prominent: true,
                         disabled: pair.selectedUSBSerial == nil || pair.isPairing, shortcut: .defaultAction) { pair.connectUSB() }
        }
        .onAppear { if !m.isPreview { pair.start(usb: true) } }
        .onDisappear { pair.stop() }
    }

    private func numbered(_ n: Int, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text("\(n)").font(.caption.weight(.semibold)).foregroundStyle(Color.accentColor)
                .frame(width: 20, height: 20).background(Color.accentColor.opacity(0.10), in: Circle())
            Text(text).fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct NetworkStep: View {
    @ObservedObject var m: SetupModel

    var body: some View {
        WizardPage(header: StepHeader(title: L("로컬 네트워크를 허용해 주세요", "Allow Local Network access"),
                                      desc: L("같은 Wi‑Fi에 있는 휴대폰을 찾고 다시 붙이려면 macOS의 로컬 네트워크 권한이 필요해요.", "macOS Local Network permission is needed to find your phone on the same Wi‑Fi and reconnect it."),
                                      symbol: "wifi")) {
            VStack(alignment: .leading, spacing: 12) {
                settingsCard {
                    HStack(alignment: .top, spacing: 8) {
                        switch m.network {
                        case .allowed:
                            Image(systemName: "checkmark.circle.fill").foregroundStyle(Color.green)
                                .accessibilityHidden(true)
                            Text(L("허용되어 있어요", "Allowed")).font(.headline)
                        case .denied:
                            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Color.orange)
                                .accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(L("아직 허용되지 않았어요", "Not allowed yet")).font(.headline)
                                Text(L("macOS가 묻는 창이 떴다면 '허용'을 눌러 주세요. 창이 없었다면 전에 '허용 안 함'을 누른 거예요 — 시스템 설정에서 켜 주세요.", "If macOS asks, click 'Allow'. If nothing appeared, it was denied before — turn it on in System Settings."))
                                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                            }
                        case .unknown:
                            ProgressView().controlSize(.small)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(L("확인하는 중…", "Checking…")).font(.headline)
                                Text(L("macOS가 묻는 창이 뜨면 '허용'을 눌러 주세요.", "If macOS asks, click 'Allow'."))
                                    .font(.callout).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .padding(12)
                }
                Label(L("휴대폰과 주고받는 것은 adb 연결뿐이고, 같은 Wi‑Fi 밖으로는 나가지 않아요.", "Only the adb connection to your phone uses it, and it stays on your Wi‑Fi."), systemImage: "info.circle")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        } actions: {
            WizardBack(m: m)
            Spacer()
            if m.network != .allowed {
                WizardAction(title: L("나중에 하기", "Later")) { m.next() }
                WizardAction(title: L("시스템 설정에서 켜기", "Turn on in System Settings"),
                             prominent: true, shortcut: .defaultAction) { m.openNetworkHelp() }
            } else {
                WizardAction(title: L("계속", "Continue"), prominent: true, shortcut: .defaultAction) { m.next() }
            }
        }
        .onAppear { if !m.isPreview { m.watchNetwork() } }
        .onDisappear { m.stopNetwork() }
    }
}

private struct PairContent: View {
    @ObservedObject var pair: PairModel
    var autoStart = true

    var body: some View {
        VStack(spacing: 16) {
            Picker(L("휴대폰 페어링", "Pair phone"), selection: $pair.codeMode) {
                Text(L("QR로 하기", "Use QR code")).tag(false)
                Text(L("페어링 코드로 하기", "Use pairing code")).tag(true)
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .controlSize(.large)
            .frame(width: 320)

            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .center, spacing: 22) {
                    if pair.codeMode { codeFields }
                    else { qr }
                    Rectangle().fill(Color(nsColor: .separatorColor)).frame(width: 1, height: 148)
                        .accessibilityHidden(true)
                    instructions
                }
                HStack(spacing: 8) {
                    Group {
                        switch pair.kind {
                        case .waiting: Image(systemName: "dot.radiowaves.left.and.right").foregroundStyle(Color.accentColor)
                        case .working: ProgressView().controlSize(.small)
                        case .success: Image(systemName: "checkmark.circle.fill").foregroundStyle(Color.green)
                        case .error: Image(systemName: "exclamationmark.circle.fill").foregroundStyle(Color.orange)
                        }
                    }
                    .accessibilityHidden(true)
                    Text(pair.codeMode && pair.kind == .waiting
                         ? L("IP 주소:포트와 코드를 입력해 주세요.", "Enter the IP address:port and the code.")
                         : pair.status)
                        .font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: 570, alignment: .leading)
        }
        .onAppear { if autoStart { pair.start() } }
        .onDisappear { pair.stop() }
    }

    private var qr: some View {
        // Retain a four-module white quiet zone even in Dark Mode.
        Image(nsImage: pair.qr).interpolation(.none).resizable().frame(width: 148, height: 148)
            .padding(20)
            .background(.white, in: RoundedRectangle(cornerRadius: 12))
            .accessibilityLabel(L("휴대폰으로 QR을 찍어 주세요", "Scan the QR with your phone"))
    }

    private var codeFields: some View {
        VStack(alignment: .leading, spacing: 12) {
            codeField(L("IP 주소:포트", "IP address:port"), example: "192.168.1.10:37123", value: $pair.addr)
            codeField(L("6자리 코드", "6-digit code"), example: "123456", value: $pair.code)
        }
        .frame(width: 188, height: 188)
    }

    private func codeField(_ title: String, example: String, value: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.callout.weight(.medium)).accessibilityHidden(true)
            TextField(title, text: value, prompt: Text(example))
                .textFieldStyle(.roundedBorder)
                .monospacedDigit()
        }
    }

    private var instructions: some View {
        VStack(alignment: .leading, spacing: 12) {
            numbered(1) { boldText(L("휴대폰과 이 Mac을 **같은 Wi‑Fi**에 연결", "Connect your phone and this Mac to the **same Wi‑Fi**")) }
            numbered(2) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(L("휴대폰에서 무선 디버깅 열기", "On the phone, open Wireless debugging"))
                    Text(L("설정 › 개발자 옵션 › 무선 디버깅", "Settings › Developer options › Wireless debugging"))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            numbered(3) {
                if pair.codeMode {
                    boldText(L("**페어링 코드로 기기 페어링**을 누른 뒤 표시되는 주소와 코드를 입력하세요.",
                               "Tap **Pair device with pairing code**, then enter the address and code shown."))
                } else {
                    boldText(L("**QR 코드로 기기 페어링**을 눌러 왼쪽 QR 찍기", "Tap **Pair device with QR code** and scan this QR"))
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// "… **굵게** …" — 언어마다 굵은 부분의 자리가 달라서 문장 하나로 번역한다
    private func boldText(_ s: String) -> Text {
        Text((try? AttributedString(markdown: s)) ?? AttributedString(s))
    }

    private func numbered<V: View>(_ n: Int, @ViewBuilder _ content: () -> V) -> some View {
        HStack(alignment: .top, spacing: 9) {
            Text("\(n)").font(.caption.weight(.semibold)).foregroundStyle(Color.accentColor)
                .frame(width: 21, height: 21).background(Color.accentColor.opacity(0.10), in: Circle())
            content().fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }
}

private struct PairStep: View {
    @ObservedObject var m: SetupModel
    @ObservedObject var pair: PairModel

    var body: some View {
        WizardPage(header: StepHeader(title: L("휴대폰 페어링", "Pair phone"))) {
            PairContent(pair: pair, autoStart: !m.isPreview)
        } actions: {
            WizardBack(m: m, disabled: pair.isPairing, cancelIfFirst: false)
            Spacer()
            if m.requirePair {
                WizardAction(title: L("취소", "Cancel"), shortcut: .cancelAction) { m.close() }
            } else {
                WizardAction(title: L("이미 페어링했어요 · 건너뛰기", "Already paired · Skip")) { m.next() }
            }
            if pair.codeMode { PairCodeAction(pair: pair) }
        }
    }
}

private struct PairCodeAction: View {
    @ObservedObject var pair: PairModel

    var body: some View {
        WizardAction(title: L("페어링", "Pair"), prominent: true,
                     disabled: pair.isPairing || pair.kind == .success, shortcut: .defaultAction) { pair.pairWithCode() }
    }
}

private struct DoneStep: View {
    @ObservedObject var m: SetupModel
    private var connected: Bool { m.device != nil }
    private var usb: Bool { m.device?.isUSB ?? (m.transport == .usb) }

    private var description: String {
        if usb {
            return connected ? L("이 휴대폰은 USB로 연결되어 있어요.", "This phone is connected over USB.")
                             : L("USB 데이터 케이블로 연결하세요. Wi-Fi는 필요 없어요.", "Connect with a USB data cable. No Wi-Fi needed.")
        }
        return connected ? L("이제 무선 연결이 끊기면 원인을 찾아 다시 붙여요.", "From now on, when wireless debugging drops it finds the cause and reconnects.")
                         : L("휴대폰에서 무선 디버깅을 켜면 알아서 연결해요.", "Turn on Wireless debugging on your phone and it connects automatically.")
    }

    var body: some View {
        WizardPage(header: StepHeader(title: connected ? L("연결됐어요", "Connected") : L("준비됐어요", "All set"),
                                      desc: description,
                                      symbol: connected ? "checkmark" : (usb ? "cable.connector" : "wifi"), iconColor: connected ? .green : .accentColor)) {
            VStack(alignment: .leading, spacing: 12) {
                settingsCard {
                    HStack(spacing: 9) {
                        Image(systemName: "iphone").font(.system(size: 18)).frame(width: 20)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(m.device?.model ?? L("휴대폰", "Phone")).font(.body.weight(.medium))
                            Text(connected ? (usb ? L("USB", "USB") : L("무선", "Wireless")) + (m.shownIP.map { " · " + $0 } ?? "") : L("아직 연결 안 됨", "Not connected yet"))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Circle().fill(connected ? Color.green : .secondary).frame(width: 6, height: 6)
                            .accessibilityHidden(true)
                        Text(connected ? L("연결됨", "Connected") : L("끊김", "Disconnected"))
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    .padding(12)
                }
                Label((usb ? L("연결이 끊기면 USB 케이블을 다시 꽂으세요. 더하기 표시가 회색이면 연결됨, 빨간색이면 끊김이에요.", "If it disconnects, plug the USB cable back in. A gray plus means connected, red means disconnected.")
                           : L("끊기면 메뉴 막대의 아이콘을 누르거나, 앱을 다시 열기만 하면 돼요. 더하기 표시가 회색이면 연결됨, 빨간색이면 끊김이에요.", "If it drops, click the menu bar icon or just open the app again. A gray plus means connected, red means disconnected."))
                      + (ScreenMirror.isInstalled ? L(" 메뉴 막대 패널에서 '화면 미러링'을 누르면 휴대폰 화면을 띄울 수 있어요.", " Click 'Cast screen' in the menu bar panel to show your phone's screen.") : ""),
                      systemImage: "info.circle")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        } actions: {
            Spacer()
            WizardAction(title: L("완료", "Done"), prominent: true, shortcut: .defaultAction) { m.close() }
        }
    }
}

/// 메뉴에서 여는 페어링 창 (마법사 없이)
private struct PairWindowView: View {
    @ObservedObject var pair: PairModel
    var autoStart = true
    let close: () -> Void

    var body: some View {
        WizardPage(header: StepHeader(eyebrow: L("휴대폰 페어링 · 이 Mac에서 처음 한 번", "Pair phone · once per Mac"),
                                      title: L("휴대폰 페어링", "Pair phone"))) {
            PairContent(pair: pair, autoStart: autoStart)
        } actions: {
            Spacer()
            if pair.kind == .success {
                WizardAction(title: L("완료", "Done"), prominent: true, shortcut: .defaultAction, action: close)
            } else {
                WizardAction(title: L("닫기", "Close"), shortcut: .cancelAction, action: close)
                if pair.codeMode { PairCodeAction(pair: pair) }
            }
        }
        .frame(width: WizardLayout.width, height: WizardLayout.height)
        .background(Color(nsColor: .windowBackgroundColor))
    }
}

// MARK: - 창 만들기

private func hostWindow<V: View>(_ view: V, title: String, onClose: @escaping () -> Void) -> NSWindow {
    let host = NSHostingView(rootView: view)
    let w = PhoneUtilityWindow(contentRect: NSRect(origin: .zero, size: host.fittingSize), styleMask: [.titled, .closable],
                               backing: .buffered, defer: false)
    w.title = title
    w.isReleasedWhenClosed = false
    w.onClose = onClose
    w.delegate = w
    w.contentView = host
    // The accessory app may have no key window when opened from the menu bar.
    // Use the display the user is interacting with, excluding its Dock and menu bar.
    let pointer = NSEvent.mouseLocation
    if let screen = NSScreen.screens.first(where: { $0.frame.contains(pointer) }) ?? NSScreen.main {
        let area = screen.visibleFrame
        let size = w.frame.size
        w.setFrameOrigin(NSPoint(x: max(area.minX, area.midX - size.width / 2).rounded(),
                                 y: min(area.midY - size.height / 2, area.maxY - size.height).rounded()))
    } else {
        w.center()
    }
    return w
}

private struct WizardWindowProgress: View {
    @ObservedObject var m: SetupModel

    var body: some View {
        Text(m.step == .done ? L("완료", "Done") : m.stepLabel(m.step))
            .font(.callout.monospacedDigit())
            .foregroundStyle(.secondary)
            .frame(width: 140, alignment: .trailing)
            .padding(.trailing, 14)
    }
}

func makeSetupWindow(reviver: Reviver, startAt: SetupModel.Step? = nil, requirePair: Bool = false,
                     transport: PhoneTransport = .wireless, lockTransport: Bool = false,
                     usbUpgradePhone: PhoneProfile? = nil,
                     onAdbReady: @escaping () -> Void, onPaired: ((Device, String?) -> Void)? = nil, onClose: @escaping () -> Void) -> NSWindow {
    let m = SetupModel(reviver: reviver, startAt: startAt, requirePair: requirePair, transport: transport,
                       lockTransport: lockTransport, usbUpgradePhone: usbUpgradePhone)
    m.onAdbReady = onAdbReady
    m.onPaired = onPaired
    let title: String
    if usbUpgradePhone != nil {
        title = L("USB로 전환 — ", "Switch to USB — ") + appName
    } else if lockTransport {
        title = L("연결 마법사 — ", "Connection Wizard — ") + appName
    } else {
        title = L("기기 추가", "Add Device")
    }
    let w = hostWindow(SetupView(m: m), title: title) { m.cancel(whenIdle: onClose) }
    let progress = NSTitlebarAccessoryViewController()
    let progressView = NSHostingView(rootView: WizardWindowProgress(m: m))
    progressView.setFrameSize(progressView.fittingSize)
    progress.view = progressView
    progress.layoutAttribute = .right
    w.addTitlebarAccessoryViewController(progress)
    m.close = { [weak w] in w?.close() }
    return w
}

func makePairWindow(reviver: Reviver, onClose: @escaping () -> Void) -> NSWindow {
    let pair = PairModel(reviver: reviver)
    weak var window: NSWindow?
    let w = hostWindow(PairWindowView(pair: pair, close: { window?.close() }), title: L("휴대폰 페어링 — ", "Pair phone — ") + appName) { pair.stop(whenIdle: onClose) }
    window = w
    return w
}

// MARK: - (개발용) 화면을 PNG로 저장: --snapshot <폴더>  — adb 서버는 건드리지 않음

func saveSnapshots(to dir: URL) {
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let r = Reviver()
    func save<V: View>(_ view: V, _ name: String, appearance: NSAppearance.Name = .aqua) {
        let host = NSHostingView(rootView: view)
        host.appearance = NSAppearance(named: appearance)
        let w = NSWindow(contentRect: NSRect(origin: .zero, size: host.fittingSize), styleMask: [.borderless], backing: .buffered, defer: false)
        w.contentView = host
        host.layoutSubtreeIfNeeded()
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
        host.cacheDisplay(in: host.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: dir.appendingPathComponent(name))
    }
    let phone = Device(serial: "adb-XXXX._adb-tls-connect._tcp", state: "device", model: "SM-F971N")
    save(AppearanceChoices(selection: .constant(.system)).padding(16).background(Color(nsColor: .windowBackgroundColor)), "appearance-choices.png")
    let previews: [(SetupModel.Step, String)] = [(.adb, "1"), (.install, "2"), (.method, "method"),
                                                  (.network, "3"), (.pair, "4"), (.done, "5")]
    func saveWizard(_ m: SetupModel, _ name: String, dark: Bool = false) {
        save(SetupView(m: m).environment(\.wizardSnapshot, true).environment(\.colorScheme, dark ? .dark : .light),
             name, appearance: dark ? .darkAqua : .aqua)
    }
    for (step, name) in previews {
        let m = SetupModel(reviver: r, connected: step == .done ? phone : nil, preview: step)
        m.skipped = step == .adb ? [] : [.adb]
        saveWizard(m, "setup-\(name).png")
    }
    let usb = SetupModel(reviver: r, preview: .pair, transport: .usb)
    usb.skipped = [.adb, .install]
    saveWizard(usb, "setup-usb.png")
    let darkMethod = SetupModel(reviver: r, preview: .method, transport: .usb)
    darkMethod.skipped = [.adb, .install]
    saveWizard(darkMethod, "setup-method-dark.png", dark: true)
    let darkPair = SetupModel(reviver: r, preview: .pair, requirePair: true)
    darkPair.skipped = [.adb, .install]
    darkPair.pair.kind = .waiting
    darkPair.pair.status = L("휴대폰을 기다리는 중… QR을 찍으면 자동으로 연결돼요", "Waiting for your phone… it connects as soon as you scan the QR")
    saveWizard(darkPair, "setup-4-dark.png", dark: true)
    darkPair.pair.codeMode = true
    saveWizard(darkPair, "setup-4-code-dark.png", dark: true)
    save(PairWindowView(pair: PairModel(reviver: r), autoStart: false, close: {}).environment(\.wizardSnapshot, true), "pair-window.png")
    // 로컬 네트워크 도우미 창 (시스템 설정 옆) — 밝게·어둡게, 기다리는 중 / 허용됨
    for dark in [false, true] {
        for allowed in [false, true] {
            let hm = NetworkHelpModel()
            hm.allowed = allowed
            save(NetworkHelpView(m: hm).background(Color(nsColor: .windowBackgroundColor)).environment(\.colorScheme, dark ? .dark : .light),
                 "network-help-\(allowed ? "allowed" : "waiting")-\(dark ? "dark" : "light").png", appearance: dark ? .darkAqua : .aqua)
        }
    }

    // 메뉴 막대 아이콘 (연결됨·끊김·다시 붙이는 중) — 밝은/어두운 메뉴 막대, 2배 크기
    for (name, appearance, bg) in [("menubar-light.png", NSAppearance.Name.aqua, NSColor(white: 0.93, alpha: 1)),
                                   ("menubar-dark.png", NSAppearance.Name.darkAqua, NSColor(white: 0.17, alpha: 1))] {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 192, pixelsHigh: 48, bitsPerSample: 8, samplesPerPixel: 4,
                                   hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        rep.size = NSSize(width: 96, height: 24)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSAppearance(named: appearance)!.performAsCurrentDrawingAppearance {
            bg.setFill(); NSRect(x: 0, y: 0, width: 96, height: 24).fill()
            for (i, s) in [LinkState.connected, .disconnected, .working].enumerated() {
                statusImage(s).draw(in: NSRect(x: 6 + i * 30, y: 3, width: 24, height: 18))
            }
        }
        NSGraphicsContext.restoreGraphicsState()
        try? rep.representation(using: .png, properties: [:])?.write(to: dir.appendingPathComponent(name))
    }

    // Compact menu previews: connected, mirroring with overflow, failed, and reconnecting.
    let pm = ScreenMirror()
    let first = PhoneProfile(name: "Galaxy Z Flip", model: "SM-F971N", address: "192.168.0.10:37215")
    let backup = PhoneProfile(name: "Pixel 9", model: "Pixel 9", address: "192.168.0.11:37216")
    let extras = [PhoneProfile(name: "Xperia", model: "Xperia"), PhoneProfile(name: "OnePlus", model: "OnePlus")]
    let galaxy = PhoneInfo(serial: "adb-XXXX._adb-tls-connect._tcp", name: first.name, android: "15", addr: first.address, since: Date())
    let states: [(String, (PanelModel) -> Void)] = [
        ("connected", { $0.link = .connected; $0.phone = galaxy; $0.latency = .measured(24) }),
        ("options", { $0.link = .connected; $0.phone = galaxy; $0.mirroring = true; $0.latency = .measured(24); $0.phones += extras }),
        ("disconnected", { $0.link = .disconnected; $0.failedID = first.id }),
        ("working", { $0.link = .working; $0.busy = true; $0.status = L("연결하는 중…", "Connecting…") }),
    ]
    for dark in [false, true] {
        for (name, setup) in states {
            let m = PanelModel(mirror: pm)
            m.adbVersion = "37.0.0"
            m.phones = [first, backup]
            m.activeID = first.id
            setup(m)
            let view = PanelPreview(m: m, solid: dark ? Color(white: 0.17) : Color(white: 0.985))
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.primary.opacity(0.12), lineWidth: 1))
                .padding(20).background(dark ? Color(hex: 0x2B3440) : Color(hex: 0xC9DDF0))
                .environment(\.colorScheme, dark ? .dark : .light)
            save(view, "panel-\(name)-\(dark ? "dark" : "light").png", appearance: dark ? .darkAqua : .aqua)
        }
    }
}
