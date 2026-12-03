// Paneo (무선 ADB 자동 재연결) — 메뉴 막대 앱 (Mac)
// 무선 adb가 끊기면: 원인 진단 → 여러 방법을 순서대로 시도 → 붙은 방법을 기억해 다음엔 먼저 시도.
// adb 서버를 이 앱의 자식(nodaemon)으로 띄워, 이 앱의 로컬 네트워크 권한으로 휴대폰에 접속한다.
// (터미널/itda 데몬 등 권한 없는 프로그램이 띄운 서버는 휴대폰에 `No route to host`로 막힘)
import AppKit
import Combine
import IOKit
import IOKit.usb
import Network

// MARK: - 경로, 로그

let home = FileManager.default.homeDirectoryForCurrentUser
let appName = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "Paneo"
let paneoIconURL = (Bundle.main.object(forInfoDictionaryKey: "CFBundleIconFile") as? String)
    .flatMap { Bundle.main.url(forResource: $0, withExtension: nil) }

/// 화면 언어: 한국어·일본어·중국어(간체·번체), 그 밖의 언어는 모두 영어 (PANEO_LANG=ko|en|ja|zh-Hans|zh-Hant 로 강제 — 스냅샷용)
/// 어느 언어를 쓸지는 macOS가 번들의 lproj 중에서 고른다 (권한 안내문 InfoPlist.strings와 같은 규칙)
let uiLang: String = {
    let env = ProcessInfo.processInfo.environment
    return env["PANEO_LANG"] ?? env["PHONE_PLUS_LANG"] ?? Bundle.main.preferredLocalizations.first ?? "en"
}()
let isKorean = uiLang == "ko"
/// 일본어·중국어 문구: <lang>.lproj/App.strings (assets/i18n/<lang>.strings, 영어 문구가 키)
private let translations: [String: String] = {
    guard !isKorean, uiLang != "en",
          let path = Bundle.main.path(forResource: "App", ofType: "strings", inDirectory: nil, forLocalization: uiLang) else { return [:] }
    return NSDictionary(contentsOfFile: path) as? [String: String] ?? [:]
}()
/// 한국어는 ko, 일본어·중국어는 영어 문구로 번역을 찾고(없으면 영어), 그 밖은 en. {0} {1} … 자리에 args를 넣는다
func L(_ ko: String, _ en: String, _ args: Any...) -> String {
    var s = isKorean ? ko : translations[en] ?? en
    for (i, a) in args.enumerated() { s = s.replacingOccurrences(of: "{\(i)}", with: "\(a)") }
    return s
}
// Keep the existing data and diagnostics paths across the app rename.
let logDirectoryURL = home.appendingPathComponent("Library/Logs/PhonePlus", isDirectory: true)
let logURL = logDirectoryURL.appendingPathComponent("phone-plus.log")
let serverLogURL = logDirectoryURL.appendingPathComponent("phone-plus-server.log")
let supportDir = home.appendingPathComponent("Library/Application Support/phone-plus")
/// macOS 13~15는 로컬 네트워크 화면, macOS 27은 바로 가는 주소가 없어 '개인정보 보호 및 보안' 첫 화면이 열린다 (NetworkHelp가 안내)
let localNetworkSettings = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocalNetwork")!

func openLogForAppending(_ url: URL) -> FileHandle? {
    do {
        try FileManager.default.createDirectory(at: logDirectoryURL, withIntermediateDirectories: true)
    } catch {
        return nil
    }
    let fd = open(url.path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0o600)
    return fd < 0 ? nil : FileHandle(fileDescriptor: fd, closeOnDealloc: true)
}

func log(_ msg: String) {
    guard let output = openLogForAppending(logURL) else { return }
    let f = DateFormatter()
    f.dateFormat = "yyyy-MM-dd HH:mm:ss"
    try? output.write(contentsOf: Data("\(f.string(from: Date())) \(msg)\n".utf8))
}

// MARK: - Native alerts

private func whenNotModal(_ action: @escaping () -> Void) {
    guard NSApp.modalWindow != nil else { action(); return }
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { whenNotModal(action) }
}

private enum AppAlert {
    private static var pending: [() -> Void] = []
    private static var presenting = false

    static func show(title: String, body: String,
                     actions: [(title: String, run: () -> Void)] = [], onDismissed: (() -> Void)? = nil) {
        // Present after the current action finishes updating the app's state.
        DispatchQueue.main.async {
            pending.append {
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = title
                alert.informativeText = body
                for action in actions { alert.addButton(withTitle: action.title) }
                alert.addButton(withTitle: L("닫기", "Close")).keyEquivalent = actions.isEmpty ? "\r" : "\u{1b}"
                NSApp.activate(ignoringOtherApps: true)
                let response = alert.runModal()
                let index = response.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
                if actions.indices.contains(index) { actions[index].run() }
                if let onDismissed { DispatchQueue.main.async(execute: onDismissed) }
            }
            presentNext()
        }
    }

    private static func presentNext() {
        // AppKit runs a nested event loop while the dialog is open.
        guard !presenting, !pending.isEmpty else { return }
        presenting = true
        // Direct confirmation dialogs also run a modal loop; never stack a queued alert over one.
        whenNotModal {
            let present = pending.removeFirst()
            present()
            presenting = false
            if !pending.isEmpty { DispatchQueue.main.async { presentNext() } }
        }
    }
}

// MARK: - 명령 실행 (출력은 임시 파일로 받아 데몬이 파이프를 잡고 있어도 막히지 않게)

@discardableResult
func run(_ path: String, _ args: [String], env: [String: String] = [:], timeout: TimeInterval = 15) -> (code: Int32, out: String) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = args
    if !env.isEmpty { p.environment = ProcessInfo.processInfo.environment.merging(env) { $1 } }
    let tmp = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
    FileManager.default.createFile(atPath: tmp.path, contents: nil)
    guard let h = try? FileHandle(forWritingTo: tmp) else { return (-1, "") }
    p.standardOutput = h; p.standardError = h
    let done = DispatchSemaphore(value: 0)
    p.terminationHandler = { _ in done.signal() }
    do { try p.run() } catch { return (-1, "\(error)") }
    if done.wait(timeout: .now() + timeout) == .timedOut { p.terminate(); _ = done.wait(timeout: .now() + 2) }
    try? h.close()
    let out = (try? String(contentsOf: tmp, encoding: .utf8)) ?? ""
    try? FileManager.default.removeItem(at: tmp)
    return (p.isRunning ? -2 : p.terminationStatus, out.trimmingCharacters(in: .whitespacesAndNewlines))
}

func portOpen(_ port: UInt16 = 5038) -> Bool {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { return false }
    defer { close(fd) }
    var addr = sockaddr_in()
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = port.bigEndian
    addr.sin_addr.s_addr = inet_addr("127.0.0.1")
    return withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
        }
    }
}

func waitUntil(_ seconds: Int, _ cond: () -> Bool) -> Bool {
    for _ in 0..<seconds {
        if cond() { return true }
        Thread.sleep(forTimeInterval: 1)
    }
    return cond()
}

// MARK: - 휴대폰 찾기 (이 앱의 로컬 네트워크 권한도 함께 확인)

enum PhoneResult: Equatable {
    case found(String)          // "IP:포트", 이 앱에서 TCP 접속까지 성공
    case unreachable(String)    // mDNS로는 보이지만 접속 실패
    case permissionDenied       // 이 앱에 로컬 네트워크 권한 없음
    case notFound               // 무선 디버깅을 알리는 기기가 없음
}

func findPhone(service: String? = nil, timeout: TimeInterval = 8) -> PhoneResult {
    let q = DispatchQueue(label: "phone")
    let sem = DispatchSemaphore(value: 0)
    var result: PhoneResult?
    var denied = false
    var seen: String?               // mDNS로 발견한 휴대폰 이름
    var conn: NWConnection?
    func finish(_ r: PhoneResult) { if result == nil { result = r; sem.signal() } }   // q 위에서만 호출

    let tcp = NWParameters.tcp
    if let ip = tcp.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options { ip.version = .v4 }
    let browser = NWBrowser(for: .bonjour(type: "_adb-tls-connect._tcp", domain: "local."), using: NWParameters())
    browser.stateUpdateHandler = { st in
        switch st {
        case .waiting(let e), .failed(let e):
            if case .dns(let code) = e, code == -65570 { denied = true }   // kDNSServiceErr_PolicyDenied
            log(L("  mDNS 탐색 상태: ", "  mDNS browse state: ") + "\(e)")
        default: break
        }
    }
    browser.browseResultsChangedHandler = { results, _ in
        guard conn == nil, let r = results.first(where: { result in
            guard case .service(let name, _, _, _) = result.endpoint else { return false }
            return service == nil || service == name
        }), case .service(let name, _, _, _) = r.endpoint else { return }
        log(L("  mDNS: 휴대폰 발견 ", "  mDNS: found phone ") + name)
        seen = name
        let c = NWConnection(to: r.endpoint, using: tcp)
        conn = c
        c.stateUpdateHandler = { s in
            switch s {
            case .ready:
                if case .hostPort(let host, let port)? = c.currentPath?.remoteEndpoint {
                    var h = "\(host)"
                    if let i = h.firstIndex(of: "%") { h = String(h[..<i]) }
                    finish(.found("\(h):\(port.rawValue)"))
                } else {
                    finish(.unreachable(name))
                }
            case .waiting(let e), .failed(let e):
                log(L("  휴대폰 접속 테스트 실패: ", "  Phone reachability test failed: ") + "\(e)")
                if case .dns(let code) = e, code == -65570 { denied = true }
                if c.currentPath?.unsatisfiedReason == .localNetworkDenied { denied = true; finish(.permissionDenied); return }
                finish(.unreachable(name))
            default: break
            }
        }
        c.start(queue: q)
    }
    browser.start(queue: q)

    if sem.wait(timeout: .now() + timeout) == .timedOut, q.sync(execute: { denied }) {
        // 첫 실행이면 권한 요청 창이 떠 있는 중 → 사용자가 누를 시간을 준다
        log(L("  로컬 네트워크 권한 요청 대기 중…", "  Waiting for Local Network permission…"))
        _ = sem.wait(timeout: .now() + 25)
    }
    let r: PhoneResult = q.sync {
        if let result { return result }
        if denied { return .permissionDenied }
        if let seen { log(L("  휴대폰 접속 테스트 시간 초과", "  Phone reachability test timed out")); return .unreachable(seen) }
        return .notFound
    }
    browser.cancel(); conn?.cancel()
    return r
}

// MARK: - ADB transports

struct Device: Equatable {
    let serial: String
    let state: String
    var model: String? = nil
    var usbPath: String? = nil
    var transportID: String? = nil
    var isUSB: Bool { usbPath != nil }
    var transport: PhoneTransport { isUSB ? .usb : .wireless }
    var isIPPort: Bool {
        !isUSB && serial.range(of: #"^(?:[0-9.]+|\[[0-9a-fA-F:%._-]+\]):[0-9]+$"#, options: .regularExpression) != nil
    }
    var isWireless: Bool { !isUSB && (isIPPort || serial.contains("._adb-tls-connect.")) }

    func isSameConnection(as other: Device) -> Bool {
        serial == other.serial && transport == other.transport && (!isUSB || transportID == other.transportID)
    }

    static func parseADBListing(_ output: String) -> [Device]? {
        let lines = output.split(whereSeparator: \.isNewline)
        guard let header = lines.firstIndex(where: { $0 == "List of devices attached" }) else { return nil }
        return lines.dropFirst(header + 1).compactMap { line in
            // ADB cannot select a device without a stable serial using scrcpy's -s.
            guard !line.hasPrefix("(no serial number)") else { return nil }
            let fields = line.split(whereSeparator: \.isWhitespace)
            guard fields.count >= 2 else { return nil }
            let metadata = fields.dropFirst(2)
            func value(_ key: String) -> String? {
                metadata.first { $0.hasPrefix(key) && $0.count > key.count }.map { String($0.dropFirst(key.count)) }
            }
            // ADB's USB devpath explicitly identifies physical USB, including
            // unauthorized rows; bare serials can also be emulators or sockets.
            return Device(serial: String(fields[0]), state: String(fields[1]),
                          model: value("model:")?.replacingOccurrences(of: "_", with: "-"),
                          usbPath: value("usb:"), transportID: value("transport_id:"))
        }
    }
}

final class USBDeviceMonitor {
    private let queue = DispatchQueue(label: "paneo.usb-monitor")
    private var port: IONotificationPortRef?
    private var attachedIterator: io_iterator_t = 0
    private var detachedIterator: io_iterator_t = 0
    private var serialsByRegistryID: [UInt64: String] = [:]
    private let onEvent: (_ attached: Set<String>, _ added: [String], _ removed: [String]) -> Void

    init(onEvent: @escaping (_ attached: Set<String>, _ added: [String], _ removed: [String]) -> Void) {
        self.onEvent = onEvent
    }

    var currentSerials: Set<String> { queue.sync { Set(serialsByRegistryID.values) } }

    func start() {
        queue.sync {
            guard port == nil, let port = IONotificationPortCreate(kIOMainPortDefault) else { return }
            self.port = port
            IONotificationPortSetDispatchQueue(port, queue)
            let refcon = Unmanaged.passUnretained(self).toOpaque()
            if let match = IOServiceMatching("IOUSBHostDevice") {
                let status = IOServiceAddMatchingNotification(port, kIOFirstMatchNotification, match, { refcon, iterator in
                    guard let refcon else { return }
                    Unmanaged<USBDeviceMonitor>.fromOpaque(refcon).takeUnretainedValue().drainAttached(iterator, notify: true)
                }, refcon, &attachedIterator)
                if status == KERN_SUCCESS {
                    drainAttached(attachedIterator, notify: false)
                }
            }
            if let match = IOServiceMatching("IOUSBHostDevice") {
                let status = IOServiceAddMatchingNotification(port, kIOTerminatedNotification, match, { refcon, iterator in
                    guard let refcon else { return }
                    Unmanaged<USBDeviceMonitor>.fromOpaque(refcon).takeUnretainedValue().drainDetached(iterator, notify: true)
                }, refcon, &detachedIterator)
                if status == KERN_SUCCESS {
                    drainDetached(detachedIterator, notify: false)
                }
            }
        }
    }

    func stop() {
        queue.sync {
            if attachedIterator != 0 { IOObjectRelease(attachedIterator); attachedIterator = 0 }
            if detachedIterator != 0 { IOObjectRelease(detachedIterator); detachedIterator = 0 }
            if let port { IONotificationPortDestroy(port); self.port = nil }
            serialsByRegistryID.removeAll()
        }
    }

    deinit { stop() }

    private static func entryID(of service: io_object_t) -> UInt64? {
        var id: UInt64 = 0
        return IORegistryEntryGetRegistryEntryID(service, &id) == KERN_SUCCESS ? id : nil
    }

    private static func serialNumber(of service: io_object_t) -> String? {
        for key in ["USB Serial Number", "kUSBSerialNumberString"] {
            if let value = IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? String {
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { return trimmed }
            }
        }
        return nil
    }

    private func drainAttached(_ iterator: io_iterator_t, notify: Bool) {
        var added: [String] = []
        while true {
            let service = IOIteratorNext(iterator)
            guard service != 0 else { break }
            defer { IOObjectRelease(service) }
            guard let id = Self.entryID(of: service), let serial = Self.serialNumber(of: service) else { continue }
            serialsByRegistryID[id] = serial
            if notify { added.append(serial) }
        }
        if notify, !added.isEmpty {
            let snapshot = Set(serialsByRegistryID.values)
            DispatchQueue.main.async { [onEvent] in onEvent(snapshot, added, []) }
        }
    }

    private func drainDetached(_ iterator: io_iterator_t, notify: Bool) {
        var removed: [String] = []
        while true {
            let service = IOIteratorNext(iterator)
            guard service != 0 else { break }
            defer { IOObjectRelease(service) }
            guard let id = Self.entryID(of: service) else { continue }
            if let serial = serialsByRegistryID.removeValue(forKey: id), notify {
                removed.append(serial)
            }
        }
        if notify, !removed.isEmpty {
            let snapshot = Set(serialsByRegistryID.values)
            DispatchQueue.main.async { [onEvent] in onEvent(snapshot, [], removed) }
        }
    }
}

final class Reviver {
    enum USBMatch: Equatable {
        case ready(Device)
        case unauthorized(Device)
        case none
    }

    // Keep app transports separate from any other ADB instance.
    static let socket = "tcp:5038"
    static let clientEnvironment = ["ADB_SERVER_SOCKET": socket, "ADB_MDNS_AUTO_CONNECT": "0"]
    private(set) var adb: String?
    private var server: Process?
    private(set) var needsPermission = false
    private(set) var authenticationFailed = false
    private let serverLock = NSRecursiveLock()
    private var connectedDevice: Device?
    var winner: String? { UserDefaults.standard.string(forKey: "winner") } // legacy wizard preview

    init() {
        try? FileManager.default.createDirectory(at: supportDir, withIntermediateDirectories: true)
        refreshAdb()
    }

    static func findAdb() -> String? {
        let env = ProcessInfo.processInfo.environment
        var dirs = [home.path + "/Library/Android/sdk/platform-tools"]
        dirs += [env["ANDROID_HOME"], env["ANDROID_SDK_ROOT"]].compactMap { $0 }.map { $0 + "/platform-tools" }
        dirs += [platformToolsDir.path, "/opt/homebrew/bin", "/usr/local/bin"]
        return dirs.map { $0 + "/adb" }.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    func refreshAdb() { adb = Reviver.findAdb() }
    func permissionAllowed() { needsPermission = false }

    func adbCommand(_ args: [String], timeout: TimeInterval = 10) -> (code: Int32, out: String)? {
        guard let adb, server?.isRunning == true, portOpen() else { return nil }
        return run(adb, ["-L", Self.socket] + args, env: Self.clientEnvironment, timeout: timeout)
    }

    func mdnsServices() -> [(name: String, type: String, addr: String)] {
        (adbCommand(["mdns", "services"], timeout: 5)?.out ?? "").split(separator: "\n").compactMap { line in
            let f = line.split(whereSeparator: \.isWhitespace).map(String.init)
            guard f.count == 3, f[1].hasPrefix("_adb"), Device(serial: f[2], state: "").isIPPort else { return nil }
            return (f[0], f[1], f[2])
        }
    }

    private func readDevices() -> [Device]? {
        guard let result = adbCommand(["devices", "-l"], timeout: 5), result.code == 0 else { return nil }
        return Device.parseADBListing(result.out)
    }

    func devices() -> [Device] { readDevices() ?? [] }

    /// Physical Android ADB transports only; the wizard polls on its worker.
    func usbDevices() -> [Device] { Self.usbDevices(in: devices()) }

    static func usbDevices(in devices: [Device]) -> [Device] {
        let serials = Dictionary(grouping: devices, by: \.serial)
        return devices.filter { $0.isUSB && serials[$0.serial]?.count == 1
            && ["device", "unauthorized", "offline"].contains($0.state) }
    }

    func connected() -> Device? {
        guard let selection = connectedDevice else { return nil }
        let current = devices()
        if selection.isUSB {
            guard let usb = Self.usbDevice(serial: selection.serial, in: current), usb.state == "device",
                  usb.isSameConnection(as: selection) else { return nil }
            return usb
        }
        return current.first { $0.state == "device" && $0.isSameConnection(as: selection) }
    }

    func phoneInfo(_ device: Device) -> (name: String, android: String?, addr: String?) {
        let name = shell(device, ["settings", "get", "global", "device_name"]) ?? device.model ?? device.serial
        let android = shell(device, ["getprop", "ro.build.version.release"])
        guard device.isWireless else { return (name, android, nil) }
        let address = device.isIPPort ? device.serial : mdnsServices().first {
            $0.type.hasPrefix("_adb-tls-connect") && device.serial.hasPrefix($0.name + "._adb-tls-connect.")
        }?.addr
        return (name, android, address)
    }

    func hardwareSerial(_ device: Device) -> String? {
        for property in ["ro.serialno", "ro.boot.serialno"] {
            if let serial = shell(device, ["getprop", property]),
               !serial.isEmpty, serial.lowercased() != "unknown" {
                return serial
            }
        }
        return nil
    }

    private func shell(_ device: Device, _ args: [String]) -> String? {
        let target = device.isUSB ? device.transportID.map { ["-t", $0] } : nil
        guard let r = adbCommand((target ?? ["-s", device.serial]) + ["shell"] + args, timeout: 4),
              r.code == 0, !r.out.isEmpty, r.out != "null" else { return nil }
        return r.out
    }

    func adbVersion() -> String? {
        guard let adb else { return nil }
        return run(adb, ["version"], timeout: 5).out.split(separator: "\n").first { $0.hasPrefix("Version ") }
            .map { String($0.dropFirst(8).split(separator: "-").first ?? "") }
    }

    func ensureServer(for transport: PhoneTransport = .wireless) -> Bool {
        serverLock.lock(); defer { serverLock.unlock() }
        if let server, server.isRunning {
            if portOpen() { return true }
            connectedDevice = nil
            server.terminate()
            guard waitUntil(3, { !server.isRunning }) else { return false }
        }
        connectedDevice = nil
        refreshAdb()
        // Never replace an unrelated server listening on the reserved port.
        guard let adb, !portOpen() else { return false }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: adb)
        p.arguments = ["-L", Self.socket, "nodaemon", "server"]
        var environment = ProcessInfo.processInfo.environment.merging(Self.clientEnvironment) { $1 }
        // Run a single managed ADB server supporting both USB and wireless so switching
        // transports never tears down the server or requires re-pairing.
        environment.merge(["ADB_USB": "1", "ADB_EMU": "0"]) { $1 }
        p.environment = environment
        if let output = openLogForAppending(serverLogURL) {
            p.standardOutput = output; p.standardError = output
        }
        do { try p.run() } catch { log("Failed to start managed ADB: \(error)"); return false }
        server = p
        let ready = waitUntil(4) { p.isRunning && portOpen() } && p.isRunning
        if !ready && p.isRunning { p.terminate() }
        return ready
    }

    @discardableResult
    func disconnect(except serial: String? = nil) -> Bool {
        if serial == nil { connectedDevice = nil }
        guard server?.isRunning == true else { return serial == nil }
        if let serial {
            guard let devices = readDevices() else { return false }
            for device in devices where device.isWireless && device.serial != serial {
                _ = adbCommand(["disconnect", device.serial], timeout: 5)
            }
        } else {
            guard let devices = readDevices() else { return false }
            if devices.contains(where: \.isWireless) {
                _ = adbCommand(["disconnect"], timeout: 5)
            }
        }
        guard let devices = readDevices() else { return false }
        return !devices.contains { $0.isWireless && $0.serial != serial }
    }

    private func connectAddress(_ address: String, service: String?, verify: (Device) -> Bool) -> Device? {
        let result = adbCommand(["connect", address], timeout: 6)
        log("Managed adb connect \(address): \(result?.out ?? "server unavailable")")
        let output = result?.out.lowercased() ?? ""
        authenticationFailed = authenticationFailed || output.contains("failed to authenticate") || output.contains("authentication failed")
        let serviceSerial = service.map { $0 + "._adb-tls-connect." }
        var found: Device?
        _ = waitUntil(2) {
            found = self.devices().first { $0.isWireless && ($0.serial == address || $0.serial == serviceSerial) && $0.state == "device" }
            return found != nil
        }
        if let found, verify(found), disconnect(except: found.serial) {
            connectedDevice = found
            return found
        }
        _ = disconnect()
        return nil
    }

    func connectPaired(service: String?, pairingAddress: String) -> Device? {
        authenticationFailed = false
        let host = pairingAddress.lastIndex(of: ":").map { pairingAddress[..<$0] }
        // Prefer the GUID returned by adb pair. Older adb without a GUID may
        // use a sole connect advertisement for the host the user just paired.
        for attempt in 0..<5 {
            let services = mdnsServices().filter { $0.type.hasPrefix("_adb-tls-connect") }
            let matches = services.filter { entry in
                if let service { return entry.name == service }
                guard let host, let colon = entry.addr.lastIndex(of: ":") else { return false }
                return entry.addr[..<colon] == host
            }
            if matches.count == 1, let target = matches.first,
               let device = connectAddress(target.addr, service: target.name, verify: { _ in true }) { return device }
            if attempt == 0, let service, case .found(let address) = findPhone(service: service, timeout: 3),
               let device = connectAddress(address, service: service, verify: { _ in true }) { return device }
            if attempt < 4 { Thread.sleep(forTimeInterval: 1) }
        }
        _ = disconnect()
        return nil
    }

    func serviceName(for device: Device) -> String? {
        guard device.isWireless else { return nil }
        if let range = device.serial.range(of: "._adb-tls-connect.") { return String(device.serial[..<range.lowerBound]) }
        let names = Set(mdnsServices().filter { $0.type.hasPrefix("_adb-tls-connect") && $0.addr == device.serial }.map(\.name))
        return names.count == 1 ? names.first : nil
    }

    static func usbDevice(serial: String?, in devices: [Device]) -> Device? {
        guard let serial, !serial.isEmpty else { return nil }
        // All commands from scrcpy use -s; never adopt an ambiguous serial.
        let matches = devices.filter { $0.serial == serial }
        guard matches.count == 1, let device = matches.first, device.isUSB else { return nil }
        return device
    }

    static func directUSBMatch(for profile: PhoneProfile, in devices: [Device]) -> USBMatch {
        let candidates = [profile.usbSerial, profile.hardwareSerial].compactMap { $0 }.filter { !$0.isEmpty }
        for serial in candidates {
            if let device = usbDevice(serial: serial, in: devices) {
                if device.state == "device" { return .ready(device) }
                if device.state == "unauthorized" { return .unauthorized(device) }
            }
        }
        return .none
    }

    func matchingUSBDevice(for profile: PhoneProfile, in devices: [Device]? = nil) -> USBMatch {
        let list = devices ?? self.devices()
        switch Self.directUSBMatch(for: profile, in: list) {
        case .ready(let device):
            if let saved = profile.hardwareSerial, let observed = hardwareSerial(device), saved != observed {
                return .none
            }
            return .ready(device)
        case .unauthorized(let device):
            return .unauthorized(device)
        case .none:
            break
        }
        // Fallback for devices whose USB descriptor serial differs from ro.serialno.
        if let saved = profile.hardwareSerial, !saved.isEmpty {
            for device in Self.usbDevices(in: list) where device.state == "device" {
                if hardwareSerial(device) == saved { return .ready(device) }
            }
        }
        return .none
    }

    /// Recheck the wizard's explicit selection before it is saved and used.
    func adoptUSB(_ selected: Device) -> Device? {
        guard server?.isRunning == true, selected.isUSB, selected.state == "device",
              let device = Self.usbDevice(serial: selected.serial, in: devices()), device.state == "device",
              device.isSameConnection(as: selected) else { return nil }
        _ = disconnect()
        connectedDevice = device
        return device
    }

    func connect(_ profile: PhoneProfile, preservingMirrorSessions: Bool = false) -> (device: Device?, message: String) {
        needsPermission = false
        authenticationFailed = false
        if preservingMirrorSessions && (server?.isRunning != true || !portOpen()) {
            return (nil, L("다른 미러링 창을 유지하기 위해 adb 서버를 다시 시작하지 않았어요. 창을 닫고 다시 시도해 주세요.",
                           "ADB was not restarted to protect other mirroring windows. Close them and try again."))
        }
        guard ensureServer() else { return (nil, L("adb 서버를 시작하지 못했어요.", "Couldn’t start the managed ADB server.")) }

        let current = connected()
        var unauthorizedUSB = false
        if let devices = readDevices() {
            switch matchingUSBDevice(for: profile, in: devices) {
            case .ready(let usb):
                if let current, current.isSameConnection(as: usb) { return (current, "") }
                if preservingMirrorSessions, let current, !current.isSameConnection(as: usb) {
                    return (current, "")
                }
                guard disconnect() else { return (nil, L("이전 연결을 끊지 못했어요.", "Couldn’t disconnect the previous phone.")) }
                connectedDevice = usb
                return (usb, "")
            case .unauthorized:
                unauthorizedUSB = true
                if !profile.hasWireless {
                    return (nil, L("휴대폰 잠금을 해제하고 USB 디버깅을 허용해 주세요.", "Unlock the phone and allow USB debugging on it."))
                }
            case .none:
                if !profile.hasWireless {
                    if let usb = Self.usbDevice(serial: profile.usbSerial, in: devices), usb.state == "device",
                       let saved = profile.hardwareSerial, let observed = hardwareSerial(usb), saved != observed {
                        return (nil, L("다른 휴대폰이 연결됐어요. 원래 휴대폰으로 다시 시도하세요.", "A different phone was connected. Try again with the original phone."))
                    }
                    return (nil, L("데이터 케이블로 이 휴대폰을 연결하고 USB 디버깅을 켜 주세요.", "Connect this phone by USB with a data cable and turn on USB debugging."))
                }
            }
        } else if !profile.hasWireless {
            return (nil, L("관리되는 ADB 서버에서 USB 기기를 읽지 못했어요.", "Couldn't read USB devices from the managed ADB server."))
        }

        if let current, current.isWireless { return (current, "") }
        guard disconnect() else { return (nil, L("이전 연결을 끊지 못했어요.", "Couldn’t disconnect the previous phone.")) }

        let advertisements = mdnsServices().filter { $0.type.hasPrefix("_adb-tls-connect") }
        var trustedAddresses = advertisements.filter { $0.name == profile.service }.map(\.addr)
        if let service = profile.service, trustedAddresses.isEmpty {
            let result = findPhone(service: service, timeout: 3)
            needsPermission = result == .permissionDenied
            if case .found(let addr) = result { trustedAddresses.append(addr) }
        }
        var tried = Set<String>()
        for address in trustedAddresses where tried.insert(address).inserted {
            if let device = connectAddress(address, service: profile.service, verify: { device in
                profile.hardwareSerial == nil || self.hardwareSerial(device) == profile.hardwareSerial
            }) { return (device, "") }
        }
        if let address = profile.address, let hardware = profile.hardwareSerial, tried.insert(address).inserted,
           let device = connectAddress(address, service: nil, verify: { self.hardwareSerial($0) == hardware }) {
            return (device, "")
        }
        // Legacy stored only the last address/name. Permit a port change on
        // that host if it has an unambiguous advertisement and the name matches.
        if profile.hardwareSerial == nil, profile.service == nil, let address = profile.address,
           let separator = address.lastIndex(of: ":") {
            let host = address[..<separator]
            let candidates = advertisements.filter { entry in
                guard let end = entry.addr.lastIndex(of: ":") else { return false }
                return entry.addr[..<end] == host
            }
            if candidates.count == 1, let entry = candidates.first,
               let device = connectAddress(entry.addr, service: entry.name, verify: { device in
                !profile.name.isEmpty && (profile.name == self.phoneInfo(device).name || profile.name == device.model)
            }) { return (device, "") }
        }
        if unauthorizedUSB {
            return (nil, L("휴대폰 잠금을 해제하고 USB 디버깅을 허용해 주세요.", "Unlock the phone and allow USB debugging on it."))
        }
        if needsPermission { return (nil, L("로컬 네트워크 권한이 필요해요.", "Allow Paneo in Local Network settings.")) }
        if authenticationFailed {
            return (nil, L("휴대폰을 다시 페어링해 주세요.", "Pair this phone again to restore authorization."))
        }
        return (nil, L("같은 Wi-Fi에 연결하고 휴대폰의 무선 디버깅을 확인하세요.", "Check that the phone is on the same Wi-Fi and wireless debugging is on."))
    }

    func shutdown() { if let server, server.isRunning { server.terminate() } }
}

// MARK: - 메뉴 막대 UI

/// 메뉴 막대 상태 아이콘: 휴대폰 윤곽과 노치 안의 상태 표시등. 윤곽은 밝은 막대에 검정, 어두운 막대에 흰색.
/// 회색 = 연결됨, 빨강 = 끊김, 주황 = 다시 붙이는 중.
enum LinkState { case connected, disconnected, working }

/// 모양 마스크 (assets/make_icons.sh → 앱 Resources)
let statusMasks = (body: Bundle.main.image(forResource: "status-body"), dot: Bundle.main.image(forResource: "status-dot"))

/// 그림은 16pt, 좌우 4pt·위아래 1pt를 비운다 — 다른 메뉴 막대 아이콘들과 높이·앞뒤 간격(약 22pt)을 맞춤 (2026-10-28)
func statusImage(_ state: LinkState) -> NSImage {
    let img = NSImage(size: NSSize(width: 24, height: 18), flipped: false) { bounds in
        let rect = bounds.insetBy(dx: 4, dy: 1)
        let dark = NSAppearance.currentDrawing().bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        let accent: NSColor
        switch state {
        case .connected:
            accent = NSColor(white: dark ? 0.72 : 0.34, alpha: 1)
        case .disconnected:
            accent = NSColor(srgbRed: dark ? 1 : 0.82, green: dark ? 0.28 : 0.08, blue: dark ? 0.30 : 0.14, alpha: 1)
        case .working:
            accent = dark ? NSColor(srgbRed: 1, green: 0.72, blue: 0.23, alpha: 1)
                          : NSColor(srgbRed: 0.73, green: 0.36, blue: 0.02, alpha: 1)
        }
        // 마스크를 그린 자리만 색으로 칠한다
        func paint(_ mask: NSImage?, _ color: NSColor) {
            guard let mask, let ctx = NSGraphicsContext.current?.cgContext else { return }
            ctx.beginTransparencyLayer(auxiliaryInfo: nil)
            mask.draw(in: rect)
            color.setFill()
            rect.fill(using: .sourceAtop)
            ctx.endTransparencyLayer()
        }
        paint(statusMasks.body, dark ? .white : .black)
        paint(statusMasks.dot, accent)
        return true
    }
    img.isTemplate = false
    img.accessibilityDescription = appName
    return img
}

// A single TCP handshake to the connected ADB endpoint. No ADB command,
// payload, background polling, or interaction with the current transport.
final class MenuLatencyProbe {
    private let queue = DispatchQueue(label: "menu-latency")
    private var connection: NWConnection? // main run loop only

    static func endpoint(_ address: String) -> (host: String, port: UInt16)? {
        guard let separator = address.lastIndex(of: ":"),
              let port = UInt16(address[address.index(after: separator)...]), port > 0 else { return nil }
        var host = String(address[..<separator])
        if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        // Stored wireless addresses are numeric IP literals, not hostnames.
        let ip = host.split(separator: "%", maxSplits: 1).first.map(String.init) ?? ""
        guard IPv4Address(ip) != nil || IPv6Address(ip) != nil else { return nil }
        return (host, port)
    }

    func start(address: String, complete: @escaping (Int?) -> Void) {
        cancel()
        guard let (host, rawPort) = Self.endpoint(address), let port = NWEndpoint.Port(rawValue: rawPort) else {
            complete(nil)
            return
        }
        let probe = NWConnection(host: NWEndpoint.Host(host), port: port, using: .tcp)
        connection = probe
        let start = DispatchTime.now().uptimeNanoseconds
        let finish: (Int?) -> Void = { [weak self, weak probe] result in
            RunLoop.main.perform(inModes: [.default, .eventTracking]) {
                guard let self, let probe, self.connection === probe else { return }
                self.cancel()
                complete(result)
            }
        }
        probe.stateUpdateHandler = { state in
            switch state {
            case .ready:
                let duration = DispatchTime.now().uptimeNanoseconds - start
                finish(max(1, Int((duration + 500_000) / 1_000_000)))
            case .failed: finish(nil)
            default: break
            }
        }
        probe.start(queue: queue)
        queue.asyncAfter(deadline: .now() + .seconds(2)) { finish(nil) }
    }

    func cancel() {
        let previous = connection
        connection = nil
        previous?.stateUpdateHandler = nil
        previous?.cancel()
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    let reviver = Reviver()
    let queue = DispatchQueue(label: "phone-connection")
    let store = PhoneStore()
    let mirror = ScreenMirror()
    lazy var settingsModel = SettingsModel(store: store)
    lazy var panelModel = PanelModel(mirror: mirror)
    private var storeObserver: AnyCancellable?
    private var item: NSStatusItem!
    private var panel: MenuPanel!
    private let menuLatencyProbe = MenuLatencyProbe()
    private var usbMonitor: USBDeviceMonitor?
    private var attachedUSBSerials: Set<String> = []
    private var dismissedUSBUpgradeSerials: Set<String> = []
    private var usbUpgradeProbeToken = 0
    private var pendingUSBCheck = false
    private var pendingNewlyAttachedUSBSerials: Set<String> = []
    private var deferredUSBUpgradeForRecording = false
    private var setupWindow: NSWindow?
    private var settingsWindow: NSWindow?
    private var pendingLaunches: [ProjectionLaunch] = []
    private var openingLaunch: ProjectionLaunch?
    private var launchQueueWaitingForModal = false
    private var appStartupFeedbackID: String?
    private var appStartupNotificationInput: FileHandle?
    private var appStartupDecisionPending = false
    private var catalogResult: Result<[ProjectionApp], Error>?
    private var catalogReaders: [(Result<[ProjectionApp], Error>) -> Void] = []
    private var needsCatalogRefresh = false
    private struct ShortcutKey: Hashable {
        let profileID: UUID
        let package: String
    }
    private var shortcutNames: [ShortcutKey: String] = [:]
    private var deviceShortcutNames: [UUID: String]?
    private var shortcutProfiles: Set<UUID>? // nil until the first sync, including an empty store
    private var shortcutActiveID: UUID?
    private let shortcutQueue = DispatchQueue(label: "phone-app-shortcuts", qos: .utility)
    private var pendingIconPackages: Set<String> = []
    private var readingIcons = false
    private var ready = false
    private var busy = false {
        didSet { panelModel.busy = busy; settingsModel.working = busy }
    }
    private var lastPoll = 0
    private var retryAfter = Date.distantPast
    private var autoRetry = true

    func applicationWillFinishLaunching(_ note: Notification) {
        if let paneoIconURL, let icon = NSImage(contentsOf: paneoIconURL) {
            NSApp.applicationIconImage = icon
        }
    }

    func applicationDidFinishLaunching(_ note: Notification) {
        PaneoAppearance.applySaved()
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.target = self
        item.button?.action = #selector(statusClicked(_:))
        item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        panelModel.act = { [weak self] in self?.panelAction($0) }
        panel = MenuPanel(model: panelModel)
        panel.didOpen = { [weak self] in self?.measureMenuLatency() }
        panel.didClose = { [weak self] in self?.clearMenuLatency() }
        storeObserver = store.objectWillChange.sink { [weak self] in
            DispatchQueue.main.async {
                self?.syncProfiles()
                self?.syncShortcuts()
            }
        }
        syncProfiles()
        syncShortcuts()
        settingsModel.add = { [weak self] in self?.addPhone() }
        settingsModel.connect = { [weak self] in self?.connect($0) }
        settingsModel.disconnect = { [weak self] in self?.disconnect() }
        settingsModel.remove = { [weak self] in self?.remove($0) }
        settingsModel.repair = { [weak self] in self?.addPhone(repair: $0) }
        settingsModel.catalog = { [weak self] id, refresh, done in self?.loadCatalog(id, refresh: refresh, done: done) }
        settingsModel.launch = { [weak self] id, package in self?.openApp(id, package: package) }
        settingsModel.revealShortcuts = { [weak self] id in
            self?.shortcutQueue.async {
                DispatchQueue.main.async { NSWorkspace.shared.open(AppShortcuts.directory(for: id)) }
            }
        }
        settingsModel.diagnostics = { [weak self] in self?.openLog() }
        mirror.onExit = { [weak self] target, code, user in self?.mirrorDidExit(target, code: code, byUser: user) }
        mirror.onAppResolutionChange = { [weak self] profileID, package, resolution in
            self?.store.setAppResolution(resolution, profileID: profileID, package: package)
        }
        mirror.onAppDisplayResetRequested = { [weak self] context in self?.resetAppDisplay(context) }
        mirror.onAppLaunchError = { [weak self] package, message in self?.appLaunchFailed(package, message) }
        mirror.onAppStartupTimeout = { [weak self] profileID, package in self?.appStartupTimedOut(profileID, package: package) }
        DispatchQueue.global().async { [weak self] in
            let version = self?.reviver.adbVersion()
            DispatchQueue.main.async { self?.panelModel.adbVersion = version }
        }
        Timer.scheduledTimer(withTimeInterval: 8, repeats: true) { [weak self] _ in self?.refresh() }
        let monitor = USBDeviceMonitor { [weak self] attached, added, removed in
            self?.handleUSBEvent(attached: attached, added: added, removed: removed)
        }
        monitor.start()
        attachedUSBSerials = monitor.currentSerials
        usbMonitor = monitor
        if CommandLine.arguments.contains("--after-move"), UserDefaults.standard.bool(forKey: "wantLogin") {
            AppInstall.setLoginItem(true)
        }
        ready = true
        restingStatus()
        if !pendingLaunches.isEmpty { openNextProjection() }
        else if store.phones.isEmpty && (!UserDefaults.standard.bool(forKey: "setupShown") || CommandLine.arguments.contains("--after-move")) {
            addPhone()
        } else if CommandLine.arguments.contains("--after-move"), store.activeID != nil {
            reviveNow()
        } else { refresh() }
        if CommandLine.arguments.contains("--network-help") { openNetworkSettings() }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if let setupWindow { setupWindow.makeKeyAndOrderFront(nil) }
        else if ready, store.activeID != nil { reviveNow() }
        else if ready { showPhoneSettings() }
        return false
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            guard let request = ProjectionLaunch.parse(url) else { continue }
            enqueueLaunch(request)
        }
        openNextProjection()
    }

    func applicationWillTerminate(_ n: Notification) {
        usbMonitor?.stop()
        endAppStartupFeedback()
        mirror.stopAll()
        reviver.shutdown()
    }

    private func syncProfiles() {
        panelModel.phones = store.phones
        panelModel.activeID = store.activeID
        panelModel.lastName = store.phone(store.activeID)?.name
        panelModel.paused = store.paused
        if var info = panelModel.phone, let name = store.phone(settingsModel.connectedID)?.name, info.name != name {
            info.name = name
            panelModel.phone = info
        }
    }

    private func syncShortcuts() {
        var desired: [ShortcutKey: String] = [:]
        for phone in store.phones {
            for app in phone.apps { desired[ShortcutKey(profileID: phone.id, package: app.package)] = app.name }
        }
        let changed = desired.filter { shortcutNames[$0.key] != $0.value }
        let removed = shortcutNames.keys.filter { desired[$0] == nil }
        if let connectedID = settingsModel.connectedID {
            for key in changed.keys where key.profileID == connectedID && shortcutNames[key] == nil {
                pendingIconPackages.insert(key.package)
            }
            for key in removed where key.profileID == connectedID { pendingIconPackages.remove(key.package) }
        }
        shortcutNames = desired
        let deviceNames = Dictionary(uniqueKeysWithValues: store.phones.map { ($0.id, $0.name) })
        let updateDevices = deviceShortcutNames != deviceNames
        deviceShortcutNames = deviceNames
        let packages = Dictionary(uniqueKeysWithValues: store.phones.map { ($0.id, Set($0.apps.map(\.package))) })
        let profiles = Set(packages.keys), activeID = store.activeID
        let updateLink = shortcutProfiles != profiles || shortcutActiveID != activeID
        shortcutProfiles = profiles
        shortcutActiveID = activeID
        guard updateDevices || updateLink || !changed.isEmpty || !removed.isEmpty else { return }
        shortcutQueue.async {
            var firstError: Error?
            func record(_ error: Error) {
                log("Mac app shortcut: \(error)")
                if firstError == nil { firstError = error }
            }
            if updateDevices {
                do { try AppShortcuts.syncDevices(deviceNames) }
                catch { record(error) }
            }
            if updateLink {
                do { try AppShortcuts.activate(profileID: activeID, savedProfiles: profiles, savedPackages: packages) }
                catch { record(error) }
            }
            for (key, name) in changed {
                do { try Self.installShortcut(key, name: name) }
                catch { record(error) }
                self.publishShortcutIcon(key)
            }
            for key in removed {
                // On a profile change, activate already reconciled every folder with this snapshot.
                if !updateLink {
                    do { _ = try AppShortcuts.remove(profileID: key.profileID, package: key.package) }
                    catch { record(error) }
                }
                DispatchQueue.main.async {
                    self.settingsModel.setAppIcon(nil, profileID: key.profileID, package: key.package)
                }
            }
            if let error = firstError {
                DispatchQueue.main.async {
                    AppAlert.show(title: L("Mac 앱을 업데이트하지 못했어요", "Couldn’t update Mac apps"), body: error.localizedDescription)
                }
            }
        }
        readShortcutIconsIfNeeded()
    }

    private static func installShortcut(_ key: ShortcutKey, name: String) throws {
        let icon = AndroidAppIcons.cachedIcon(profileID: key.profileID, package: key.package)
        try AppShortcuts.install(profileID: key.profileID, package: key.package, displayName: name, refresh: true, iconURL: icon)
    }

    // Called on shortcutQueue, after installation or refresh of the Finder icon.
    private func publishShortcutIcon(_ key: ShortcutKey) {
        let data = try? AppShortcuts.iconData(profileID: key.profileID, package: key.package)
        DispatchQueue.main.async {
            self.settingsModel.setAppIcon(data, profileID: key.profileID, package: key.package)
        }
    }

    private func readShortcutIconsIfNeeded() {
        guard !busy, !readingIcons, !pendingIconPackages.isEmpty, let id = settingsModel.connectedID,
              let serial = panelModel.phone?.serial else { return }
        let generation = settingsModel.connectionGeneration
        let packages = Array(pendingIconPackages.sorted().prefix(AndroidAppIcons.batchSize))
        pendingIconPackages.subtract(packages)
        readingIcons = true
        queue.async {
            let icons = AndroidAppIcons.fetch(packages, serial: serial) { args, timeout in
                self.reviver.adbCommand(args, timeout: timeout)
            }
            DispatchQueue.main.async {
                self.readingIcons = false
                if self.settingsModel.connectedID == id, self.settingsModel.connectionGeneration == generation,
                   self.panelModel.phone?.serial == serial {
                    self.applyShortcutIcons(icons, profileID: id)
                }
                self.readShortcutIconsIfNeeded()
            }
        }
    }

    private func applyShortcutIcons(_ icons: [String: Data], profileID: UUID) {
        // Use current membership and names, not the selection from before the ADB request.
        guard !icons.isEmpty, let phone = store.phone(profileID) else { return }
        let updates = phone.apps.compactMap { app in icons[app.package].map { (app, $0) } }
        guard !updates.isEmpty else { return }
        shortcutQueue.async {
            for (app, data) in updates {
                let key = ShortcutKey(profileID: profileID, package: app.package)
                let target = AndroidAppIcons.cachedIcon(profileID: profileID, package: app.package)
                do {
                    if (try? Data(contentsOf: target)) != data {
                        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                        try data.write(to: target, options: .atomic)
                    }
                    try Self.installShortcut(key, name: app.name)
                    self.publishShortcutIcon(key)
                } catch { log("Couldn’t update Mac app icon for \(app.package): \(error)") }
            }
        }
    }

    private func show(_ state: LinkState, _ title: String) {
        item.button?.image = statusImage(state)
        item.button?.toolTip = "\(appName) — \(title)"
        panelModel.link = state
        panelModel.status = title
    }

    private func restingStatus() {
        syncProfiles()
        if let phone = store.phone(settingsModel.connectedID) {
            show(.connected, L("연결됨 · ", "Connected · ") + phone.name)
        } else if store.paused {
            show(.disconnected, L("자동 재연결 일시 중지", "Auto-reconnect paused"))
        } else if let phone = store.phone(settingsModel.failedID) {
            show(.disconnected, L("{0}에 다시 연결하지 못했어요", "Couldn't reconnect to {0}", phone.name))
        } else {
            show(.disconnected, L("연결된 휴대폰 없음", "No phone connected"))
        }
        panelModel.mirroring = mirror.isRunning
    }

    private func setConnected(_ id: UUID?, info: PhoneInfo? = nil) {
        if settingsModel.connectedID != id || panelModel.phone?.serial != info?.serial {
            catalogResult = nil
            needsCatalogRefresh = id != nil
            pendingIconPackages = Set(store.phone(id)?.apps.map(\.package) ?? [])
        }
        if settingsModel.connectedID != id || panelModel.phone?.addr != info?.addr { clearMenuLatency() }
        settingsModel.connectedID = id
        settingsModel.liveAddress = id == nil ? nil : info?.addr
        settingsModel.liveTransport = id == nil ? nil : info?.transport
        panelModel.phone = info
    }

    private func measureMenuLatency() {
        clearMenuLatency()
        guard let id = settingsModel.connectedID, let addr = panelModel.phone?.addr else { return }
        panelModel.latency = .measuring
        menuLatencyProbe.start(address: addr) { [weak self] value in
            guard let self, self.panel.isShown, self.settingsModel.connectedID == id,
                  self.panelModel.phone?.addr == addr else { return }
            self.panelModel.latency = value.map(PanelLatency.measured) ?? .unavailable
        }
    }

    private func clearMenuLatency() {
        menuLatencyProbe.cancel()
        if panelModel.latency != .hidden { panelModel.latency = .hidden }
    }

    private func clearFailure() {
        settingsModel.failedID = nil
        settingsModel.previousID = nil
        settingsModel.failure = nil
        panelModel.failedPreviousID = nil
        panelModel.failedID = nil
        settingsModel.needsRepair = false
    }

    private func connectionFailure(_ id: UUID, previous: UUID?, message: String, notify: Bool, denied: Bool, auth: Bool,
                                   retry: (() -> Void)? = nil) {
        setConnected(nil)
        settingsModel.failedID = id
        settingsModel.previousID = previous
        panelModel.failedPreviousID = previous
        panelModel.failedID = id
        settingsModel.failure = message
        settingsModel.needsRepair = auth
        panelModel.needsPermission = denied
        if denied { LocalNetwork.last = .denied }
        if notify {
            showReconnectAlert(title: L("연결하지 못했어요", "Couldn't reconnect"), body: message) { [weak self] in
                guard let self, self.settingsModel.failedID == id else { return }
                if let retry { retry() } else { self.connect(id) }
            }
        }
    }

    private func showReconnectAlert(title: String, body: String, retry: @escaping () -> Void) {
        AppAlert.show(title: title, body: body, actions: [
            (L("다시 시도", "Try again"), retry),
            (L("진단 보기", "Diagnostics"), { [weak self] in self?.openLog() })
        ])
    }

    private func finishWork() {
        endAppStartupFeedback()
        settingsModel.connectingID = nil
        // Keep launches and catalog reads parked until the timeout alert has been dismissed.
        guard !appStartupDecisionPending else { restingStatus(); return }
        openingLaunch = nil
        busy = false
        restingStatus()
        resumePendingWork()
    }

    private func resumePendingWork() {
        openNextProjection()
        guard !busy, !launchQueueWaitingForModal else { return }
        if pendingUSBCheck {
            let newlyAttached = Array(pendingNewlyAttachedUSBSerials)
            pendingUSBCheck = false
            pendingNewlyAttachedUSBSerials.removeAll()
            evaluateUSBUpgrade(newlyAttachedSerials: newlyAttached)
            if busy { return }
        }
        refreshCatalogIfNeeded()
        readShortcutIconsIfNeeded()
    }

    private func phoneDetails(_ device: Device) -> (info: PhoneInfo, hardware: String?, service: String?) {
        let p = reviver.phoneInfo(device)
        return (PhoneInfo(serial: device.serial, name: p.name, android: p.android, addr: p.addr, since: Date(),
                          transport: device.transport),
                reviver.hardwareSerial(device), reviver.serviceName(for: device))
    }

    private func adopt(_ profile: PhoneProfile, device: Device, details: (info: PhoneInfo, hardware: String?, service: String?)) {
        store.update(profile.id) {
            if device.isUSB {
                $0.usbSerial = device.serial
            } else {
                $0.address = details.info.addr ?? $0.address
                $0.service = details.service ?? $0.service
            }
            $0.hardwareSerial = details.hardware ?? $0.hardwareSerial
            $0.model = device.model ?? $0.model
        }
        var info = details.info
        info.name = store.phone(profile.id)?.name ?? profile.name
        setConnected(profile.id, info: info)
        clearFailure()
        panelModel.needsPermission = false
        if device.isWireless { LocalNetwork.last = .allowed }
        autoRetry = true
        retryAfter = .distantPast
    }

    @objc private func reviveNow() {
        guard let id = store.activeID else { showPhoneSettings(); return }
        connect(id)
    }

    private func connect(_ id: UUID, automatic: Bool = false) {
        guard !busy, let profile = store.phone(id) else { return }
        guard AppInstall.isInApplications, reviver.adb != nil else {
            if !automatic { showPrerequisites() }
            return
        }
        let force = settingsModel.connectedID == id
        if force && automatic { return }
        let different = store.activeID != id
        let previous = (different ? settingsModel.connectedID ?? store.activeID : settingsModel.previousID).flatMap { $0 == id ? nil : $0 }
        if (different || force) && !confirmEndingMirroring() { return }
        let preserve = !different && !force && mirror.hasActiveSessions
        lastPoll += 1
        busy = true
        settingsModel.connectingID = id
        store.select(id)
        clearFailure()
        if different || force { setConnected(nil) }
        syncProfiles()
        show(.working, different ? L("연결하는 중…", "Connecting…") : L("다시 연결하는 중…", "Reconnecting…"))
        if !automatic { autoRetry = true }
        queue.async {
            let (device, message): (Device?, String)
            if (different || force) && !self.reviver.disconnect() {
                (device, message) = (nil, L("이전 연결을 끊지 못했어요.", "Couldn’t disconnect the previous phone."))
            } else {
                (device, message) = self.reviver.connect(profile, preservingMirrorSessions: preserve)
            }
            let details = device.map(self.phoneDetails)
            let denied = self.reviver.needsPermission, auth = self.reviver.authenticationFailed
            // The wireless toggle keeps the status menu in AppKit's tracking mode.
            RunLoop.main.perform(inModes: [.default, .eventTracking]) {
                if let device, let details {
                    self.adopt(profile, device: device, details: details)
                } else {
                    self.autoRetry = automatic && previous == nil && !auth && !denied
                    self.retryAfter = profile.hasWireless ? Date().addingTimeInterval(30) : .distantPast
                    self.connectionFailure(id, previous: previous, message: message, notify: !automatic, denied: denied, auth: auth)
                }
                self.finishWork()
            }
        }
    }

    private func normalizedUSBSerial(_ serial: String) -> String {
        serial.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private func isUSBUpgradeDismissed(for profile: PhoneProfile, serial: String?) -> Bool {
        let keys = [serial, profile.usbSerial, profile.hardwareSerial].compactMap { $0 }.map(normalizedUSBSerial).filter { !$0.isEmpty }
        return keys.contains { dismissedUSBUpgradeSerials.contains($0) }
    }

    private func markUSBUpgradeDismissed(for profile: PhoneProfile, serial: String?) {
        let keys = [serial, profile.usbSerial, profile.hardwareSerial].compactMap { $0 }.map(normalizedUSBSerial).filter { !$0.isEmpty }
        dismissedUSBUpgradeSerials.formUnion(keys)
    }

    private func clearDismissedUSBUpgrade(for profile: PhoneProfile, serial: String?) {
        let keys = [serial, profile.usbSerial, profile.hardwareSerial].compactMap { $0 }.map(normalizedUSBSerial).filter { !$0.isEmpty }
        dismissedUSBUpgradeSerials.subtract(keys)
    }

    private func handleUSBEvent(attached: Set<String>, added: [String], removed: [String]) {
        attachedUSBSerials = attached
        for serial in removed {
            let normalized = normalizedUSBSerial(serial)
            // Delay clearing dismissal so an Android USB mode re-enumeration doesn't re-pop the wizard.
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                guard let self else { return }
                let stillAttached = self.attachedUSBSerials.contains { self.normalizedUSBSerial($0) == normalized }
                guard !stillAttached else { return }
                self.dismissedUSBUpgradeSerials.remove(normalized)
                if let active = self.store.phone(self.store.activeID), active.matchesUSBSerial(serial) {
                    self.clearDismissedUSBUpgrade(for: active, serial: serial)
                    self.deferredUSBUpgradeForRecording = false
                }
            }
            if panelModel.phone?.transport == .usb,
               let liveSerial = panelModel.phone?.serial,
               liveSerial.caseInsensitiveCompare(serial) == .orderedSame {
                refresh()
            }
        }
        if !added.isEmpty {
            evaluateUSBUpgrade(newlyAttachedSerials: added)
        }
    }

    private func evaluateUSBUpgrade(newlyAttachedSerials: [String] = [], allowDelayedRecheck: Bool = true) {
        guard ready, !store.paused, AppInstall.isInApplications, reviver.adb != nil,
              setupWindow == nil, let id = store.activeID, let profile = store.phone(id) else { return }
        if settingsModel.connectedID == id && panelModel.phone?.transport == .usb { return }
        if busy {
            pendingUSBCheck = true
            pendingNewlyAttachedUSBSerials.formUnion(newlyAttachedSerials)
            return
        }
        if settingsModel.connectedID == nil {
            retryAfter = .distantPast
        }
        usbUpgradeProbeToken += 1
        let token = usbUpgradeProbeToken
        queue.async {
            guard self.reviver.ensureServer() else { return }
            let devices = self.reviver.devices()
            let match = self.reviver.matchingUSBDevice(for: profile, in: devices)
            DispatchQueue.main.async {
                guard token == self.usbUpgradeProbeToken, self.setupWindow == nil,
                      !self.store.paused, self.store.activeID == id,
                      let latestProfile = self.store.phone(id) else { return }
                if self.settingsModel.connectedID == id && self.panelModel.phone?.transport == .usb { return }
                if self.busy {
                    self.pendingUSBCheck = true
                    self.pendingNewlyAttachedUSBSerials.formUnion(newlyAttachedSerials)
                    return
                }
                switch match {
                case .ready(let usbDevice):
                    self.upgradeActivePhoneToUSB(profileID: id, device: usbDevice)
                case .unauthorized(let usbDevice):
                    if !self.isUSBUpgradeDismissed(for: latestProfile, serial: usbDevice.serial) {
                        self.openUSBUpgradeWizard(for: latestProfile, candidateSerial: usbDevice.serial)
                    }
                case .none:
                    guard let matchedSerial = newlyAttachedSerials.first(where: { latestProfile.matchesUSBSerial($0) }) else {
                        return
                    }
                    if allowDelayedRecheck {
                        // Give Android adbd a short window to enumerate over USB before assuming USB debugging is off.
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                            guard let self, token == self.usbUpgradeProbeToken else { return }
                            self.evaluateUSBUpgrade(newlyAttachedSerials: [matchedSerial], allowDelayedRecheck: false)
                        }
                        return
                    }
                    let stillAttached = self.attachedUSBSerials.contains { $0.caseInsensitiveCompare(matchedSerial) == .orderedSame }
                    guard stillAttached, latestProfile.usbSerial == nil,
                          !self.isUSBUpgradeDismissed(for: latestProfile, serial: matchedSerial) else { return }
                    self.openUSBUpgradeWizard(for: latestProfile, candidateSerial: matchedSerial)
                }
            }
        }
    }

    private func upgradeActivePhoneToUSB(profileID: UUID, device: Device, forceInterruptRecording: Bool = false) {
        guard !busy, store.activeID == profileID, let profile = store.phone(profileID) else { return }
        if settingsModel.connectedID == profileID && panelModel.phone?.transport == .usb && panelModel.phone?.serial == device.serial {
            return
        }
        if mirror.isRecording && !forceInterruptRecording {
            guard !deferredUSBUpgradeForRecording else { restingStatus(); return }
            deferredUSBUpgradeForRecording = true
            restingStatus()
            AppAlert.show(
                title: L("USB 연결로 전환할까요?", "Switch to USB connection?"),
                body: L("현재 녹화가 진행 중입니다. USB로 전환하면 현재 미러링 창이 다시 열리고 녹화가 저장됩니다.",
                        "A screen recording is in progress. Switching to USB will save the recording and reopen your mirroring windows."),
                actions: [
                    (L("USB로 전환", "Switch to USB"), { [weak self] in
                        self?.upgradeActivePhoneToUSB(profileID: profileID, device: device, forceInterruptRecording: true)
                    })
                ]
            )
            return
        }
        let openTargets = mirror.activeTargets
        if !openTargets.isEmpty { mirror.stopAll() }
        lastPoll += 1
        busy = true
        settingsModel.connectingID = profileID
        clearFailure()
        show(.working, L("USB로 전환하는 중…", "Switching to USB…"))
        queue.async {
            let adopted = self.reviver.adoptUSB(device)
            let details = adopted.map(self.phoneDetails)
            RunLoop.main.perform(inModes: [.default, .eventTracking]) {
                if let usb = adopted, let details {
                    self.adopt(profile, device: usb, details: details)
                    self.clearDismissedUSBUpgrade(for: profile, serial: usb.serial)
                    self.deferredUSBUpgradeForRecording = false
                    for target in openTargets {
                        switch target {
                        case .screen: self.enqueueLaunch(.screen(profileID))
                        case .app(let package): self.enqueueLaunch(.app(AndroidAppLaunch(package: package, profileID: profileID)))
                        }
                    }
                    self.finishWork()
                } else {
                    self.setConnected(nil)
                    self.finishWork()
                    self.connect(profileID, automatic: true)
                }
            }
        }
    }

    private func openUSBUpgradeWizard(for profile: PhoneProfile, candidateSerial: String?) {
        guard setupWindow == nil, !busy, store.activeID == profile.id else { return }
        usbUpgradeProbeToken += 1
        busy = true
        var accepting = false
        setupWindow = makeSetupWindow(reviver: reviver, startAt: nil, requirePair: true,
                                      transport: .usb, lockTransport: true, usbUpgradePhone: profile,
                                      onAdbReady: {}, onPaired: { [weak self] selected, _ in
            guard let self else { return }
            accepting = true
            self.queue.async {
                let devices = self.reviver.devices()
                let valid = selected.isUSB && selected.state == "device" &&
                    Reviver.usbDevice(serial: selected.serial, in: devices)?.isSameConnection(as: selected) == true
                let observedHardware = valid ? self.reviver.hardwareSerial(selected) : nil
                DispatchQueue.main.async {
                    guard valid else {
                        let message = L("USB 연결이 끊겼어요. 케이블을 다시 연결하고 시도하세요.", "The USB connection was lost. Reconnect the cable and try again.")
                        AppAlert.show(title: L("연결하지 못했어요", "Couldn't reconnect"), body: message)
                        self.finishPairingWindow()
                        return
                    }
                    if let savedHardware = profile.hardwareSerial, let observedHardware, savedHardware != observedHardware {
                        let message = L("다른 휴대폰이 연결됐어요. 원래 휴대폰으로 다시 시도하세요.", "A different phone was connected. Try again with the original phone.")
                        AppAlert.show(title: L("연결하지 못했어요", "Couldn't reconnect"), body: message)
                        self.finishPairingWindow()
                        return
                    }
                    let window = self.setupWindow
                    self.setupWindow = nil
                    window?.close()
                    self.busy = false
                    self.upgradeActivePhoneToUSB(profileID: profile.id, device: selected)
                }
            }
        }, onClose: { [weak self] in
            guard let self else { return }
            self.setupWindow = nil
            guard !accepting else { return }
            self.markUSBUpgradeDismissed(for: profile, serial: candidateSerial)
            self.finishWork()
        })
        NSApp.activate(ignoringOtherApps: true)
        setupWindow?.makeKeyAndOrderFront(nil)
    }

    private func refresh() {
        guard !busy, !store.paused, let id = store.activeID, AppInstall.isInApplications else { return }
        guard settingsModel.connectedID == id else {
            // A data cable may be reattached or authorized at any time. Keep
            // polling USB-capable phones unless deliberately paused.
            if (store.phone(id)?.hasUSB == true || autoRetry) && Date() >= retryAfter {
                connect(id, automatic: true)
            }
            return
        }
        guard let profile = store.phone(id) else { return }
        lastPoll += 1
        let token = lastPoll
        queue.async {
            let device = self.reviver.connected()
            let usbMatch: Reviver.USBMatch
            if let device, device.isWireless {
                usbMatch = self.reviver.matchingUSBDevice(for: profile)
            } else {
                usbMatch = .none
            }
            DispatchQueue.main.async {
                guard !self.busy, token == self.lastPoll, self.store.activeID == id else { return }
                if device == nil {
                    self.setConnected(nil)
                    self.connect(id, automatic: true)
                    return
                }
                switch usbMatch {
                case .ready(let usbDevice):
                    self.upgradeActivePhoneToUSB(profileID: id, device: usbDevice)
                case .unauthorized(let usbDevice):
                    if self.setupWindow == nil, let latest = self.store.phone(id),
                       !self.isUSBUpgradeDismissed(for: latest, serial: usbDevice.serial) {
                        self.openUSBUpgradeWizard(for: latest, candidateSerial: usbDevice.serial)
                    }
                case .none:
                    break
                }
            }
        }
    }

    private func confirmEndingMirroring() -> Bool {
        guard mirror.hasActiveSessions else { return true }
        let alert = NSAlert()
        alert.messageText = L("현재 미러링을 종료할까요?", "End the current mirroring sessions?")
        alert.informativeText = mirror.isRecording
            ? L("미러링 창이 닫히고 현재 녹화가 저장됩니다.", "Mirroring windows will close and the current recording will be saved.")
            : L("현재 미러링 창이 닫힙니다.", "The current mirroring windows will close.")
        alert.addButton(withTitle: L("계속", "Continue"))
        alert.addButton(withTitle: L("취소", "Cancel"))
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return false }
        mirror.stopAll()
        return true
    }

    private func disconnect(removing idToRemove: UUID? = nil) {
        guard !busy, let id = store.activeID, idToRemove != nil || confirmEndingMirroring() else { return }
        if idToRemove != nil { mirror.stopAll() }  // the removal dialog already asked for confirmation
        lastPoll += 1
        busy = true
        autoRetry = false
        pendingLaunches.removeAll()
        clearFailure()
        show(.working, L("연결을 끊는 중…", "Disconnecting…"))
        queue.async {
            let ok = self.reviver.disconnect()
            RunLoop.main.perform(inModes: [.default, .eventTracking]) {
                self.setConnected(nil)
                if let idToRemove, ok { self.store.remove(idToRemove) }
                else { self.store.select(id, paused: true) }
                if !ok {
                    self.connectionFailure(id, previous: nil, message: L("이전 연결을 끊지 못했어요.", "Couldn’t disconnect the previous phone."), notify: true, denied: false, auth: false)
                }
                self.finishWork()
            }
        }
    }

    private func remove(_ id: UUID) {
        guard !busy else { return }
        if store.activeID == id { disconnect(removing: id) }
        else {
            store.remove(id)
            if settingsModel.previousID == id { settingsModel.previousID = nil; panelModel.failedPreviousID = nil }
        }
    }

    @objc private func showPhoneSettings() { openPhoneSettings(selecting: nil) }

    private func openPhoneSettings(selecting id: UUID?) {
        if let id, store.phone(id) != nil { settingsModel.requestedSelection = id }
        if settingsWindow == nil {
            settingsWindow = makePhoneSettingsWindow(model: settingsModel) { [weak self] in self?.settingsWindow = nil }
        }
        NSApp.activate(ignoringOtherApps: true)
        settingsWindow?.makeKeyAndOrderFront(nil)
    }

    private func showPrerequisites() {
        if store.phones.isEmpty { addPhone(); return }
        guard !busy else { return }
        openWizard(step: reviver.adb == nil ? .adb : .install, repair: nil, pair: false)
    }

    private func addPhone(repair: UUID? = nil) {
        if let setupWindow { setupWindow.makeKeyAndOrderFront(nil); return }
        guard !busy, repair == nil || store.phone(repair) != nil else { return }
        guard confirmEndingMirroring() else { return }
        lastPoll += 1
        busy = true
        let before = store.activeID
        pendingLaunches.removeAll()
        show(.working, L("페어링 준비 중…", "Preparing to pair…"))
        queue.async {
            let disconnected = self.reviver.disconnect()
            DispatchQueue.main.async {
                if disconnected {
                    self.setConnected(nil)
                    if let before { self.store.select(before, paused: true) }
                    self.clearFailure()
                    self.openWizard(step: nil, repair: repair, pair: true)
                } else {
                    if let before {
                        self.connectionFailure(before, previous: nil, message: L("이전 연결을 끊지 못했어요.", "Couldn’t disconnect the previous phone."), notify: true, denied: false, auth: false)
                    }
                    self.finishWork()
                }
            }
        }
    }

    private func openWizard(step: SetupModel.Step?, repair: UUID?, pair: Bool) {
        guard setupWindow == nil else { return }
        UserDefaults.standard.set(true, forKey: "setupShown")
        busy = true
        // A successful pair owns the connection until its metadata has been
        // saved; closing the wizard must not release that ownership early.
        var accepting = false
        let repairTransport: PhoneTransport = store.phone(repair).map { $0.hasWireless ? .wireless : .usb } ?? .wireless
        setupWindow = makeSetupWindow(reviver: reviver, startAt: step, requirePair: pair,
                                      transport: repairTransport, lockTransport: repair != nil,
                                      onAdbReady: {}, onPaired: { [weak self] selected, guid in
            guard let self, pair else { return }
            accepting = true
            self.queue.async {
                guard let device = selected.isUSB ? self.reviver.adoptUSB(selected) : selected else {
                    let message = L("USB 연결이 끊겼어요. 케이블을 다시 연결하고 시도하세요.", "The USB connection was lost. Reconnect the cable and try again.")
                    DispatchQueue.main.async { self.finishSetupFailure(repair, message: message) }
                    return
                }
                let details = self.phoneDetails(device)
                DispatchQueue.main.async {
                    let service = device.isUSB ? nil : guid ?? details.service
                    let matching = self.store.phones.first { profile in
                        if device.isUSB, let savedUSB = profile.usbSerial, savedUSB == device.serial { return true }
                        if !device.isUSB, let savedService = profile.service, let service, savedService == service { return true }
                        if let savedHardware = profile.hardwareSerial, let observedHardware = details.hardware,
                           savedHardware == observedHardware { return true }
                        if device.isUSB, let savedHardware = profile.hardwareSerial, savedHardware == device.serial { return true }
                        return false
                    }
                    let repaired = self.store.phone(repair)
                    let wrongPhone: Bool
                    if let profile = repaired {
                        if let hardware = profile.hardwareSerial, let observed = details.hardware {
                            wrongPhone = hardware != observed
                        } else if device.isUSB, let savedUSB = profile.usbSerial, savedUSB != device.serial {
                            wrongPhone = true
                        } else if !device.isUSB, let saved = profile.service, let service {
                            wrongPhone = saved != service
                        } else {
                            wrongPhone = matching != nil && matching?.id != profile.id
                        }
                    } else if let profile = matching, device.isUSB,
                              let hardware = profile.hardwareSerial, let observed = details.hardware {
                        wrongPhone = hardware != observed
                    } else { wrongPhone = false }
                    if wrongPhone {
                        let message = device.isUSB
                            ? L("다른 휴대폰이 연결됐어요. 원래 휴대폰으로 다시 시도하세요.", "A different phone was connected. Try again with the original phone.")
                            : L("다른 휴대폰이 페어링됐어요. 원래 휴대폰으로 다시 시도하세요.", "A different phone was paired. Try again with the original phone.")
                        self.queue.async {
                            self.reviver.disconnect()
                            DispatchQueue.main.async { self.finishSetupFailure(repair, message: message) }
                        }
                        return
                    }
                    let profile = repaired ?? matching ?? PhoneProfile(name: details.info.name, model: device.model ?? details.info.name,
                                                                      transport: device.transport, usbSerial: device.isUSB ? device.serial : nil)
                    if self.store.phone(profile.id) == nil { self.store.add(profile) }
                    if let service { self.store.update(profile.id) { $0.service = service } }
                    self.store.select(profile.id)
                    self.adopt(profile, device: device, details: (details.info, details.hardware, service))
                    self.settingsModel.requestedSelection = profile.id
                    self.finishPairingWindow()
                }
            }
        }, onClose: { [weak self] in
            guard let self else { return }
            self.setupWindow = nil
            guard !accepting else { return }
            self.queue.async {
                if pair { self.reviver.disconnect() }
                DispatchQueue.main.async { self.finishWork() }
            }
        })
        NSApp.activate(ignoringOtherApps: true)
        setupWindow?.makeKeyAndOrderFront(nil)
    }

    private func finishSetupFailure(_ repair: UUID?, message: String) {
        if let repair {
            connectionFailure(repair, previous: nil, message: message, notify: false, denied: false, auth: false)
            settingsModel.requestedSelection = repair
        }
        AppAlert.show(title: L("연결하지 못했어요", "Couldn't reconnect"), body: message)
        finishPairingWindow()
    }

    private func finishPairingWindow() {
        setupWindow?.close()
        finishWork()
    }

    private func loadCatalog(_ id: UUID, refresh: Bool, done: @escaping (Result<[ProjectionApp], Error>) -> Void) {
        guard settingsModel.connectedID == id else {
            done(.failure(ProjectionCatalogError(message: L("앱을 보려면 이 휴대폰을 연결하세요.", "Connect this phone to browse its installed apps."))))
            return
        }
        if !refresh, let catalogResult, !settingsModel.readingCatalog { done(catalogResult); return }
        if refresh, let phone = store.phone(id) { pendingIconPackages.formUnion(phone.apps.map(\.package)) }
        catalogReaders.append(done)
        if !settingsModel.readingCatalog { needsCatalogRefresh = true }
        refreshCatalogIfNeeded()
        readShortcutIconsIfNeeded()
    }

    private func refreshCatalogIfNeeded() {
        guard !busy, needsCatalogRefresh, let serial = panelModel.phone?.serial else { return }
        needsCatalogRefresh = false
        guard let scrcpy = ScreenMirror.findScrcpy() else {
            completeCatalog(.failure(ProjectionCatalogError(message: L("scrcpy가 필요해요", "scrcpy is required"))))
            return
        }
        // Listing and mirroring startup share scrcpy's remote server jar. Serialize
        // them and let an already queued projection launch go first.
        settingsModel.readingCatalog = true
        busy = true
        queue.async {
            var apps: [ProjectionApp]?
            if let adb = self.reviver.adb {
                let result = run(scrcpy, ["-s", serial, "--list-apps"], env: ScreenMirror.scrcpyEnvironment(for: scrcpy, adb: adb), timeout: 35)
                if result.code == 0 { apps = ProjectionCatalog.parse(result.out) }
                if apps == nil { log("scrcpy --list-apps failed: \(result.out.suffix(1500))") }
            }
            DispatchQueue.main.async {
                if let apps { self.completeCatalog(.success(apps)) }
                else { self.completeCatalog(.failure(ProjectionCatalogError(message: L("앱 목록을 읽지 못했어요. 연결과 scrcpy 버전을 확인하세요.", "Couldn’t read apps. Check the connection and scrcpy version.")))) }
                self.settingsModel.readingCatalog = false
                self.finishWork()
            }
        }
    }

    private func completeCatalog(_ result: Result<[ProjectionApp], Error>) {
        catalogResult = result
        let readers = catalogReaders
        catalogReaders.removeAll()
        readers.forEach { $0(result) }
    }

    private func openApp(_ id: UUID, package: String) {
        guard AndroidAppLaunch.isValidPackage(package) else { return }
        enqueueLaunch(.app(AndroidAppLaunch(package: package, profileID: id)))
        openNextProjection()
    }

    private func enqueueLaunch(_ request: ProjectionLaunch) {
        guard openingLaunch != request, !pendingLaunches.contains(request) else { return }
        pendingLaunches.append(request)
    }

    private func openNextProjection() {
        guard ready, !busy, openingLaunch == nil, !pendingLaunches.isEmpty else { return }
        // A shortcut URL can arrive inside a confirmation's nested event loop.
        if NSApp.modalWindow != nil {
            guard !launchQueueWaitingForModal else { return }
            launchQueueWaitingForModal = true
            whenNotModal { [weak self] in
                self?.launchQueueWaitingForModal = false
                self?.resumePendingWork()
            }
            return
        }
        while !pendingLaunches.isEmpty {
            let request = pendingLaunches.removeFirst()
            let id = request.profileID ?? store.activeID
            let profile = store.phone(id)
            let target: ScreenMirror.Target
            switch request {
            case .screen:
                guard profile != nil else {
                    AppAlert.show(title: L("미러링을 시작하지 못했어요", "Couldn't start mirroring"),
                                  body: L("이 바로가기의 휴대폰이 Paneo에서 삭제됐어요.", "This shortcut’s phone was removed from Paneo."))
                    continue
                }
                target = .screen
            case .app(let app):
                guard let profile, app.profileID == nil || profile.apps.contains(where: { $0.package == app.package }) else {
                    let message = app.profileID == nil
                        ? L("연결할 휴대폰을 선택하세요.", "Choose a phone to connect.")
                        : L("이 바로가기의 휴대폰이나 앱이 Paneo에서 삭제됐어요.", "This shortcut’s phone or app was removed from Paneo.")
                    appLaunchFailed(app.package, message)
                    continue
                }
                target = .app(app.package)
            }
            guard let profile else { continue }
            if store.activeID == id, settingsModel.connectedID == id, mirror.focus(target) { continue }
            openingLaunch = request
            startMirror(target, profile: profile)
            return
        }
    }

    @objc private func mirrorNow() {
        if mirror.isRunning { mirror.stop(); return }
        guard panelModel.canCast, let id = settingsModel.connectedID, let profile = store.phone(id) else { return }
        startMirror(.screen, profile: profile)
    }

    private func startMirror(_ target: ScreenMirror.Target, profile: PhoneProfile) {
        guard AppInstall.isInApplications, reviver.adb != nil else { pendingLaunches.removeAll(); openingLaunch = nil; showPrerequisites(); return }
        guard let scrcpy = ScreenMirror.findScrcpy() else {
            pendingLaunches.removeAll(); openingLaunch = nil
            AppAlert.show(title: L("scrcpy가 필요해요", "scrcpy is required"),
                          body: L("설치 화면에서 화면 미러링을 설치하세요.", "Install screen mirroring from the setup window."))
            openWizard(step: .install, repair: nil, pair: false)
            return
        }
        busy = true
        let different = store.activeID != profile.id
        let previous = different ? settingsModel.connectedID ?? store.activeID : settingsModel.previousID
        // After a failed switch, an old ADB transport may still exist. Don't
        // reuse it for a launcher bound to a different phone.
        let switchTransport = different || (settingsModel.connectedID == nil && previous != nil)
        if switchTransport {
            if case .screen = openingLaunch { mirror.stopAll() }
            else if !confirmEndingMirroring() { finishWork(); return }
        }
        lastPoll += 1
        store.select(profile.id)
        clearFailure()
        if switchTransport { setConnected(nil) }
        if case .app(let package) = target {
            beginAppStartupFeedback(name: profile.apps.first { $0.package == package }?.name ?? package)
        } else {
            show(.working, L("미러링 준비 중…", "Preparing mirroring…"))
        }
        let preserve = !switchTransport && mirror.hasActiveSessions
        let wantsDisplayMetrics: Bool
        if case .app(let package) = target {
            let mode = profile.appDisplayModes[package] ?? .phone
            wantsDisplayMetrics = mode == .flexible || mode == .tablet
        } else { wantsDisplayMetrics = false }
        queue.async {
            let reusing = switchTransport ? nil : self.reviver.connected()
            let r: (device: Device?, message: String)
            if let reusing {
                r = (reusing, "")
            } else if switchTransport && !self.reviver.disconnect() {
                r = (nil, L("이전 연결을 끊지 못했어요.", "Couldn’t disconnect the previous phone."))
            } else {
                r = self.reviver.connect(profile, preservingMirrorSessions: preserve)
            }
            let details = r.device.map(self.phoneDetails)
            let denied = self.reviver.needsPermission, auth = self.reviver.authenticationFailed
            let adb = self.reviver.adb
            let appSupport = r.device.map { _ in ScreenMirror.appLaunchSupport(scrcpy) }
            let phoneMetrics: PhoneDisplayMetrics?
            if wantsDisplayMetrics, appSupport?.canLaunch == true, let device = r.device,
               let metrics = self.reviver.adbCommand(["-s", device.serial, "shell", "wm size; wm density"], timeout: 3),
               metrics.code == 0 {
                phoneMetrics = PhoneDisplayMetrics.parse(metrics.out)
            } else { phoneMetrics = nil }
            DispatchQueue.main.async {
                guard let device = r.device, let adb, let details else {
                    self.pendingLaunches.removeAll { $0.profileID == nil || $0.profileID == profile.id }
                    self.autoRetry = false
                    let request = self.openingLaunch
                    let retry: (() -> Void)? = request.map { request in
                        { [weak self] in
                            self?.enqueueLaunch(request)
                            self?.openNextProjection()
                        }
                    }
                    self.connectionFailure(profile.id, previous: previous, message: r.message, notify: true, denied: denied, auth: auth, retry: retry)
                    self.finishWork()
                    return
                }
                if reusing == nil { self.setConnected(nil) }
                self.adopt(profile, device: device, details: details)
                if case .app(let package) = target, appSupport?.canLaunch != true {
                    self.endAppStartupFeedback()
                    whenNotModal { [weak self] in
                        self?.offerScreenFallback(package, phone: profile, device: device, scrcpy: scrcpy, adb: adb, appSupport: appSupport)
                    }
                    return
                }
                self.launchMirror(target, phone: profile, device: device, scrcpy: scrcpy, adb: adb,
                                  appSupport: appSupport, phoneMetrics: phoneMetrics)
            }
        }
    }

    private func offerScreenFallback(_ package: String, phone: PhoneProfile, device: Device, scrcpy: String, adb: String,
                                     appSupport: ScreenMirror.AppLaunchSupport?) {
        let alert = NSAlert()
        alert.messageText = L("휴대폰 미러링에서 열까요?", "Open in phone mirroring?")
        alert.informativeText = L("현재 scrcpy는 독립 앱 창을 지원하지 않아요. 앱을 열면 휴대폰의 전체 화면을 미러링합니다.", "This version of scrcpy doesn’t support app windows. The app will open in the full phone mirror.")
        alert.addButton(withTitle: L("휴대폰 미러링에서 열기", "Open in Phone Mirror"))
        alert.addButton(withTitle: L("취소", "Cancel"))
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { finishWork(); return }
        queue.async {
            let result = self.reviver.adbCommand(["-s", device.serial, "shell", "monkey", "-p", package, "-c", "android.intent.category.LAUNCHER", "1"], timeout: 8)
            DispatchQueue.main.async {
                guard let result, result.code == 0, result.out.contains("Events injected: 1") else {
                    self.appLaunchFailed(package, L("앱을 시작하지 못했어요.", "The app could not be started on the phone.")); self.finishWork(); return
                }
                if self.mirror.isRunning { self.finishWork() }
                else { self.launchMirror(.screen, phone: phone, device: device, scrcpy: scrcpy, adb: adb, appSupport: appSupport) }
            }
        }
    }

    private func launchMirror(_ target: ScreenMirror.Target, phone: PhoneProfile, device: Device, scrcpy: String, adb: String,
                              appSupport: ScreenMirror.AppLaunchSupport?, phoneMetrics: PhoneDisplayMetrics? = nil) {
        let current = store.phone(phone.id) ?? phone
        let title: String
        let iconOption = appSupport?.iconOption
        var resolution: AppResolution?
        var displayMode: AppDisplayMode = .phone
        let iconURL: URL?
        switch target {
        case .screen:
            title = current.name
            iconURL = nil
        case .app(let package):
            resolution = current.appResolutions[package]
            displayMode = current.appDisplayModes[package] ?? .phone
            title = current.apps.first { $0.package == package }?.name ?? package
            iconURL = AndroidAppIcons.cachedIcon(profileID: current.id, package: package)
        }
        let backingScale = NSScreen.main?.backingScaleFactor ?? 2
        let defaultFlexWindow = NSScreen.main.flatMap { screen in
            phoneMetrics?.defaultFlexWindow(available: screen.visibleFrame.size, backingScale: screen.backingScaleFactor)
        }
        let result = mirror.start(target, scrcpy: scrcpy, adb: adb, serial: device.serial,
                                  title: title + " · " + appName, preferences: current.mirror,
                                  profileID: current.id, appLaunchSupport: appSupport, appResolution: resolution,
                                  appDisplayMode: displayMode, phoneMetrics: phoneMetrics,
                                  defaultFlexWindow: defaultFlexWindow, backingScale: backingScale,
                                  appIcon: (iconURL, iconOption),
                                  screenWindowSize: current.screenWindowSize,
                                  onScreenWindowSizeChanged: { [weak self, id = current.id] size in
                                      guard let store = self?.store, store.phone(id)?.screenWindowSize != size else { return }
                                      store.update(id) { $0.screenWindowSize = size }
                                  }) { [weak self] in self?.finishWork() }
        panelModel.mirroring = mirror.isRunning
        if !result.ok {
            if case .app(let package) = target { appLaunchFailed(package, result.message) }
            else {
                let request = openingLaunch
                showReconnectAlert(title: L("미러링을 시작하지 못했어요", "Couldn't start mirroring"), body: result.message) { [weak self] in
                    if let request {
                        self?.enqueueLaunch(request)
                        self?.openNextProjection()
                    } else { self?.reviveNow() }
                }
            }
            finishWork()
        }
    }

    private func beginAppStartupFeedback(name: String) {
        let message = L("{0} 열기 준비 중…", "Opening {0}…", name)
        show(.working, message)
        let id = UUID().uuidString
        appStartupFeedbackID = id
        // Wait before asking for permission or posting a banner, so fast launches stay quiet.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard self?.appStartupFeedbackID == id else { return }
            whenNotModal { [weak self] in
                guard let self, self.appStartupFeedbackID == id else { return }
                self.postAppStartupNotification(message, id: id)
            }
        }
    }

    private func postAppStartupNotification(_ message: String, id: String) {
        let helper = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/Paneo Notifications.app")
        guard let executable = Bundle(url: helper)?.executableURL else {
            log("Paneo notification helper is missing")
            return
        }
        let process = Process()
        let lifetime = Pipe()
        process.executableURL = executable
        process.arguments = [id, message]
        process.standardInput = lifetime
        if let output = openLogForAppending(logURL) { process.standardError = output }
        do {
            try process.run()
            appStartupNotificationInput = lifetime.fileHandleForWriting
        } catch {
            log("Could not start Paneo notification helper: \(error)")
        }
    }

    private func endAppStartupFeedback() {
        appStartupFeedbackID = nil
        // Closing the pipe also lets the helper clean up if Paneo exits during startup.
        try? appStartupNotificationInput?.close()
        appStartupNotificationInput = nil
    }

    private func appStartupTimedOut(_ profileID: UUID?, package: String) {
        endAppStartupFeedback()
        appStartupDecisionPending = true
        let request = openingLaunch
        let name = store.phone(profileID)?.apps.first { $0.package == package }?.name ?? package
        var retry = false
        var actions: [(title: String, run: () -> Void)] = []
        if profileID != nil { actions.append((L("다시 시도", "Try again"), { retry = true })) }
        actions.append((L("진단 보기", "Diagnostics"), { [weak self] in self?.openLog(.mirror) }))
        AppAlert.show(title: L("{0} 앱을 여는 데 시간이 너무 오래 걸렸어요", "{0} took too long to open", name),
                      body: L("휴대폰에서 영상이 들어오지 않아 앱 창 열기를 중단했어요. 휴대폰 연결을 확인하고 다시 시도하세요.",
                              "No video arrived from your phone, so Paneo stopped opening the app. Check your phone’s connection and try again."),
                      actions: actions, onDismissed: { [weak self] in
            guard let self else { return }
            self.appStartupDecisionPending = false
            if retry, let phone = self.store.phone(profileID),
               request?.profileID == nil || phone.apps.contains(where: { $0.package == package }) {
                // Retry the exact phone and app even if the original URL did not specify a phone.
                self.busy = false
                self.openingLaunch = request ?? .app(AndroidAppLaunch(package: package, profileID: phone.id))
                self.startMirror(.app(package), profile: phone)
            } else {
                self.finishWork()
            }
        })
    }

    private func appLaunchFailed(_ package: String, _ message: String) {
        log("Android app \(package): \(message)")
        AppAlert.show(title: L("Android 앱을 열지 못했어요", "Couldn't open Android app"), body: "\(package) · \(message)")
    }

    private func mirrorDidExit(_ target: ScreenMirror.Target, code: Int32, byUser: Bool) {
        panelModel.mirroring = mirror.isRunning
        if !mirror.isRecording { deferredUSBUpgradeForRecording = false }
        if !byUser && code != 0 {
            switch target {
            case .screen:
                showReconnectAlert(title: L("미러링이 끊겼어요", "Mirroring stopped"),
                                   body: L("연결 상태와 미러링 로그를 확인하세요.", "Check the connection and mirroring log.")) { [weak self] in
                    self?.reviveNow()
                }
            case .app(let package):
                appLaunchFailed(package, L("scrcpy가 종료됐어요. 미러링 로그를 확인해 주세요.", "scrcpy exited. See the mirroring log."))
            }
        }
        refresh()
    }

    @objc private func statusClicked(_ sender: NSStatusBarButton) {
        if panel.isShown { panel.dismiss(); return }
        panelModel.now = Date()
        refresh()
        panel.show(from: item)
    }

    private func panelAction(_ action: PanelAction) {
        switch action {
        case .mirror: panel.dismiss { self.mirrorNow() }
        case .toggleLink(let id):
            let toggle = {
                if self.settingsModel.connectedID == id { self.disconnect() }
                else { self.connect(id) }
            }
            // Only leave tracking when we need a separate mirroring confirmation dialog.
            if mirror.hasActiveSessions && (settingsModel.connectedID == id || store.activeID != id) {
                panel.dismiss(perform: toggle)
            } else {
                toggle()
            }
        case .deviceSettings(let id): panel.dismiss { self.openPhoneSettings(selecting: id) }
        case .moreDevices: panel.dismiss {
            self.settingsModel.devicesRequest = UUID()
            self.showPhoneSettings()
        }
        case .switchPhone(let id), .retryPrevious(let id): panel.dismiss { self.connect(id) }
        case .launchApp(let package):
            if let id = store.activeID { panel.dismiss { self.openApp(id, package: package) } }
        case .copyAddress:
            if let addr = panelModel.phone?.addr {
                NSPasteboard.general.clearContents(); NSPasteboard.general.setString(addr, forType: .string)
            }
        case .pair: panel.dismiss { self.addPhone() }
        case .openLog(let log): panel.dismiss { self.openLog(log) }
        case .permission: panel.dismiss { self.openNetworkSettings() }
        case .settings: panel.dismiss { self.showPhoneSettings() }
        case .quit: panel.dismiss { NSApp.terminate(nil) }
        }
    }

    private func resetAppDisplay(_ context: ScreenMirror.AppDisplayReset) {
        let profileID = context.profileID, package = context.package
        guard !busy, store.activeID == profileID, settingsModel.connectedID == profileID,
              let phone = store.phone(profileID), mirror.appDisplayResets(for: profileID).contains(context) else { return }
        let connection = settingsModel.connectionGeneration
        let name = phone.apps.first { $0.package == package }?.name ?? package
        let alert = NSAlert()
        alert.messageText = L("{0} 크기를 기본값으로 되돌릴까요?", "Reset {0} to Default Size?", name)
        alert.informativeText = context.resetsAspectRatio
            ? L("앱 창이 기본 크기와 화면 비율로 다시 열립니다. 앱에서 저장하지 않은 변경 사항이 사라질 수 있어요.",
                "The app window will reopen at its default size and aspect ratio. Unsaved changes in the app may be lost.")
            : L("앱 창이 기본 크기로 다시 열립니다. 앱에서 저장하지 않은 변경 사항이 사라질 수 있어요.",
                "The app window will reopen at its default size. Unsaved changes in the app may be lost.")
        alert.addButton(withTitle: L("크기 재설정", "Reset Size"))
        alert.addButton(withTitle: L("취소", "Cancel"))
        NSApp.activate(ignoringOtherApps: true)
        // A modal alert can process new launches or connection changes. Mirror also checks the live session token.
        guard alert.runModal() == .alertFirstButtonReturn, !busy, store.activeID == profileID,
              settingsModel.connectedID == profileID,
              settingsModel.connectionGeneration == connection else { return }
        if mirror.resetAppDisplay(context, onStartupFinished: { [weak self] in self?.finishWork() }) {
            busy = true
            openingLaunch = .app(AndroidAppLaunch(package: package, profileID: profileID))
            beginAppStartupFeedback(name: name)
        }
    }

    private func openLog(_ log: PhoneLog = .app) {
        guard NSWorkspace.shared.open(log.url) else {
            AppAlert.show(title: L("로그를 열 수 없어요", "Couldn’t open log"), body: log.url.path)
            return
        }
    }
    @objc private func openNetworkSettings() {
        NetworkHelp.shared.show { [weak self] in
            guard let self else { return }
            self.panelModel.needsPermission = false
            if !self.store.paused { self.reviveNow() }
        }
    }
}

// Exercise the actual settings window (including its native toolbar) in the
// existing developer snapshot mode. Never load real profiles or start ADB.
private func saveSettingsSnapshots(to directory: URL) {
    let suite = "Paneo.Snapshots.\(UUID().uuidString)"
    guard let defaults = UserDefaults(suiteName: suite) else { return }
    defer { defaults.removePersistentDomain(forName: suite) }
    let store = PhoneStore(defaults: defaults)
    let phone = PhoneProfile(name: "V2339A", model: "V2339A")
    store.add(phone)
    store.add(PhoneProfile(name: "Pixel 8", model: "Pixel 8", transport: .usb))
    store.select(phone.id, paused: true)
    let window = makePhoneSettingsWindow(model: SettingsModel(store: store), onClose: {})
    defer { window.close() }
    for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", NSAppearance.Name.darkAqua)] {
        window.appearance = NSAppearance(named: appearance)
        window.displayIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.12))
        guard let frame = window.contentView?.superview else { continue }
        frame.layoutSubtreeIfNeeded()
        guard let rep = frame.bitmapImageRepForCachingDisplay(in: frame.bounds) else { continue }
        frame.cacheDisplay(in: frame.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: directory.appendingPathComponent("settings-\(name).png"))
    }
}

// MARK: - Executable entry point
let app = NSApplication.shared
if CommandLine.arguments.contains("--uninstall") {
    AppInstall.uninstall()
    exit(0)
}
if let i = CommandLine.arguments.firstIndex(of: "--snapshot"), i + 1 < CommandLine.arguments.count {
    app.setActivationPolicy(.prohibited)
    let directory = URL(fileURLWithPath: CommandLine.arguments[i + 1])
    saveSnapshots(to: directory)
    saveSettingsSnapshots(to: directory)
    exit(0)
}
// (개발용) 로컬 네트워크 권한 상태를 로그에 남기고 끝: open -n <앱> --args --check-network
// 터미널에서 실행 파일을 바로 띄우면 터미널의 권한이 확인되므로 open으로 띄운다
if CommandLine.arguments.contains("--check-network") {
    app.setActivationPolicy(.prohibited)
    LocalNetwork.check(timeout: 5) { s in log(L("로컬 네트워크 확인: ", "Local Network check: ") + "\(s)"); exit(0) }
    app.run()
}
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
