import Foundation
import Darwin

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

    func connected(in snapshot: [Device]? = nil) -> Device? {
        guard let selection = connectedDevice else { return nil }
        let current = snapshot ?? devices()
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

    func battery(_ device: Device) -> AndroidBattery? {
        shell(device, ["dumpsys", "battery"]).flatMap(AndroidBattery.parse)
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
        guard let adb else { return false }
        if portOpen() {
            // Reclaim a stale adb daemon left on Paneo's reserved port (e.g. after a quit race or crash).
            // `adb kill-server` only speaks the ADB host:kill protocol, so non-ADB listeners stay untouched.
            _ = run(adb, ["-L", Self.socket, "kill-server"], env: Self.clientEnvironment, timeout: 3)
            guard waitUntil(3, { !portOpen() }) else { return false }
        }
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
            return (nil, L("ADB was not restarted to protect other mirroring windows. Close them and try again."))
        }
        guard ensureServer() else { return (nil, L("Couldn’t start the managed ADB server.")) }

        let current = connected()
        var unauthorizedUSB = false
        if let devices = readDevices() {
            switch matchingUSBDevice(for: profile, in: devices) {
            case .ready(let usb):
                if let current, current.isSameConnection(as: usb) { return (current, "") }
                if preservingMirrorSessions, let current, !current.isSameConnection(as: usb) {
                    return (current, "")
                }
                guard disconnect() else { return (nil, L("Couldn’t disconnect the previous phone.")) }
                connectedDevice = usb
                return (usb, "")
            case .unauthorized:
                unauthorizedUSB = true
                if !profile.hasWireless {
                    return (nil, L("Unlock the phone and allow USB debugging on it."))
                }
            case .none:
                if !profile.hasWireless {
                    if let usb = Self.usbDevice(serial: profile.usbSerial, in: devices), usb.state == "device",
                       let saved = profile.hardwareSerial, let observed = hardwareSerial(usb), saved != observed {
                        return (nil, L("A different phone was connected. Try again with the original phone."))
                    }
                    return (nil, L("Connect this phone by USB with a data cable and turn on USB debugging."))
                }
            }
        } else if !profile.hasWireless {
            return (nil, L("Couldn't read USB devices from the managed ADB server."))
        }

        if let current, current.isWireless { return (current, "") }
        guard disconnect() else { return (nil, L("Couldn’t disconnect the previous phone.")) }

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
            return (nil, L("Unlock the phone and allow USB debugging on it."))
        }
        if needsPermission { return (nil, L("Allow Paneo in Local Network settings.")) }
        if authenticationFailed {
            return (nil, L("Pair this phone again to restore authorization."))
        }
        return (nil, L("Check that the phone is on the same Wi-Fi and wireless debugging is on."))
    }

    func shutdown() { if let server, server.isRunning { server.terminate() } }
}
