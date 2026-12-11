import Foundation
import Darwin

/// Live state of background ADB call monitoring for the active device.
enum PhoneCallMonitorStatus: Equatable {
    case off
    case waitingForDevice
    case listening
    case polling
}

/// Control actions that can be sent to the connected Android phone during a call.
enum PhoneCallControlAction: String {
    case accept = "ACCEPT"
    case end = "END"
    case silence = "SILENCE"

    var fallbackKeyEvent: String {
        switch self {
        case .accept: return "79"  // KEYCODE_HEADSETHOOK
        case .end: return "6"      // KEYCODE_ENDCALL
        case .silence: return "25" // KEYCODE_VOLUME_DOWN
        }
    }
}

/// Monitors Android phone call state and executes answer/decline/hang-up/silence commands
/// without installing an APK. Prefers a long-lived `CallBridge` `app_process` helper
/// (zero-polling `ITelephonyRegistry` push + instant `ITelecomService` Binder control),
/// and automatically falls back to `dumpsys` polling + `input keyevent` when unavailable.
final class PhoneCallMonitor {
    struct Target: Equatable {
        let profileID: UUID
        let serial: String
        let adbPath: String
        let socket: String
        let environment: [String: String]
        let helperURL: URL?
    }

    private struct PendingCommand {
        let action: PhoneCallControlAction
        let timeoutWork: DispatchWorkItem
        let completion: (Bool) -> Void
    }

    private let queue = DispatchQueue(label: "paneo-phone-calls", qos: .userInitiated)
    private var target: Target?
    private var generation = 0
    private let stateMachine = AndroidCallStateMachine()
    private var lastEmittedSnapshot: AndroidCallSnapshot?

    private var bridgeProcess: Process?
    private var bridgeStdin: Pipe?
    private var bridgeReadSource: DispatchSourceRead?
    private var bridgeBuffer = Data()
    private var bridgeStartedAt = Date.distantPast
    private var bridgeReady = false
    private var bridgePushEnabled = false
    private var remoteJarPath: String?
    private var consecutiveFastFailures = 0

    private var nextCommandID: UInt64 = 1
    private var pendingCommands: [String: PendingCommand] = [:]

    private var restartWorkItem: DispatchWorkItem?
    private var idlePollTimer: DispatchSourceTimer?
    private var activePollTimer: DispatchSourceTimer?
    private var syncInFlight = false
    private var syncRequestedAgain = false
    private var activeStatus: PhoneCallMonitorStatus = .off

    var onSnapshotChange: ((UUID, AndroidCallSnapshot?) -> Void)?
    var onStatusChange: ((PhoneCallMonitorStatus) -> Void)?

    deinit {
        stop()
    }

    func start(_ newTarget: Target) {
        queue.async { [weak self] in
            guard let self else { return }
            if self.target == newTarget { return }
            self.stopLocked()
            self.generation += 1
            let currentGen = self.generation
            self.target = newTarget
            self.stateMachine.reset()
            self.lastEmittedSnapshot = nil
            self.consecutiveFastFailures = 0
            log("Phone calls: starting monitor for \(newTarget.serial)")
            self.launchBridgeLocked(generation: currentGen)
        }
    }

    func stop() {
        queue.async { [weak self] in
            self?.stopLocked()
        }
    }

    func performAction(_ action: PhoneCallControlAction, completion: @escaping (Bool) -> Void) {
        queue.async { [weak self] in
            guard let self, let target = self.target else {
                DispatchQueue.main.async { completion(false) }
                return
            }
            let gen = self.generation
            if self.bridgeReady, let stdin = self.bridgeStdin?.fileHandleForWriting,
               self.bridgeProcess?.isRunning == true {
                self.nextCommandID += 1
                let id = String(self.nextCommandID)
                let line = "\(action.rawValue) \(id)\n"
                if let data = line.data(using: .utf8) {
                    let timeoutWork = DispatchWorkItem { [weak self] in
                        guard let self, let pending = self.pendingCommands.removeValue(forKey: id) else { return }
                        log("Phone calls: bridge \(action.rawValue) timed out, trying keyevent fallback")
                        self.runKeyEventFallback(action, target: target, generation: gen, completion: pending.completion)
                    }
                    self.pendingCommands[id] = PendingCommand(action: action, timeoutWork: timeoutWork, completion: completion)
                    self.queue.asyncAfter(deadline: .now() + 2.5, execute: timeoutWork)
                    do {
                        try stdin.write(contentsOf: data)
                        self.scheduleVerificationSyncsLocked(generation: gen)
                        return
                    } catch {
                        timeoutWork.cancel()
                        self.pendingCommands.removeValue(forKey: id)
                        log("Phone calls: failed writing \(action.rawValue) to bridge: \(error)")
                    }
                }
            }
            self.runKeyEventFallback(action, target: target, generation: gen, completion: completion)
        }
    }

    private func stopLocked() {
        let hadTarget = target != nil
        let previousTarget = target
        let previousRemote = remoteJarPath
        generation += 1
        target = nil
        remoteJarPath = nil
        stateMachine.reset()
        emitSnapshotLocked(profileID: previousTarget?.profileID, snapshot: nil, force: lastEmittedSnapshot != nil)

        restartWorkItem?.cancel()
        restartWorkItem = nil
        stopIdlePollTimerLocked()
        stopActivePollTimerLocked()
        failAllPendingCommandsLocked()
        terminateBridgeLocked()
        syncInFlight = false
        syncRequestedAgain = false
        setStatusLocked(.off)

        if let previousTarget, let previousRemote {
            DispatchQueue.global(qos: .utility).async {
                _ = Self.runADB(previousTarget, args: ["shell", "-T", "rm", "-f", previousRemote], timeout: 3)
            }
        }
        if hadTarget { log("Phone calls: stopped monitor") }
    }

    private func setStatusLocked(_ next: PhoneCallMonitorStatus) {
        guard activeStatus != next else { return }
        activeStatus = next
        let callback = onStatusChange
        DispatchQueue.main.async { callback?(next) }
    }

    private func emitSnapshotLocked(profileID: UUID?, snapshot: AndroidCallSnapshot?, force: Bool = false) {
        guard force || snapshot != lastEmittedSnapshot else { return }
        lastEmittedSnapshot = snapshot
        if snapshot != nil {
            ensureActivePollTimerLocked(generation: generation)
        } else {
            stopActivePollTimerLocked()
        }
        guard let profileID, let callback = onSnapshotChange else { return }
        DispatchQueue.main.async { callback(profileID, snapshot) }
    }

    private func failAllPendingCommandsLocked() {
        let pending = pendingCommands
        pendingCommands.removeAll()
        for entry in pending.values {
            entry.timeoutWork.cancel()
            DispatchQueue.main.async { entry.completion(false) }
        }
    }

    private func cancelBridgeReadSourceLocked() {
        let source = bridgeReadSource
        bridgeReadSource = nil
        source?.cancel()
    }

    private func terminateBridgeLocked() {
        bridgeReady = false
        bridgePushEnabled = false
        cancelBridgeReadSourceLocked()
        let proc = bridgeProcess
        bridgeProcess = nil
        proc?.terminationHandler = nil
        if let stdin = bridgeStdin?.fileHandleForWriting {
            if proc?.isRunning == true {
                try? stdin.write(contentsOf: Data("QUIT\n".utf8))
            }
            try? stdin.close()
        }
        bridgeStdin = nil
        bridgeBuffer.removeAll(keepingCapacity: false)
        if let proc, proc.isRunning {
            proc.terminate()
        }
    }

    private func stopIdlePollTimerLocked() {
        idlePollTimer?.setEventHandler {}
        idlePollTimer?.cancel()
        idlePollTimer = nil
    }

    private func stopActivePollTimerLocked() {
        activePollTimer?.setEventHandler {}
        activePollTimer?.cancel()
        activePollTimer = nil
    }

    private func ensureActivePollTimerLocked(generation gen: Int) {
        guard activePollTimer == nil, gen == generation, target != nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 1.0, repeating: 1.0)
        timer.setEventHandler { [weak self] in
            guard let self, self.generation == gen else { return }
            self.performDetailedSyncLocked(generation: gen, includeNotification: true)
        }
        timer.resume()
        activePollTimer = timer
    }

    private func enterIdlePollingFallbackLocked(generation gen: Int, retryBridgeIn: TimeInterval?) {
        guard gen == generation, target != nil else { return }
        setStatusLocked(.polling)
        stopIdlePollTimerLocked()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 0.5, repeating: 3.0)
        timer.setEventHandler { [weak self] in
            guard let self, self.generation == gen else { return }
            // Active poll timer already polls every 1s during a call.
            if self.activePollTimer != nil { return }
            self.performDetailedSyncLocked(generation: gen, includeNotification: false)
        }
        timer.resume()
        idlePollTimer = timer
        if let retryBridgeIn {
            scheduleBridgeRestartLocked(generation: gen, delay: retryBridgeIn)
        }
    }

    private func scheduleBridgeRestartLocked(generation gen: Int, delay: TimeInterval) {
        restartWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.generation == gen, self.target != nil else { return }
            self.launchBridgeLocked(generation: gen)
        }
        restartWorkItem = work
        queue.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func scheduleVerificationSyncsLocked(generation gen: Int) {
        for delay in [0.35, 1.0] {
            queue.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, self.generation == gen else { return }
                self.performDetailedSyncLocked(generation: gen, includeNotification: true)
            }
        }
    }

    private func launchBridgeLocked(generation gen: Int) {
        guard gen == generation, let target else { return }
        terminateBridgeLocked()

        guard let helperURL = target.helperURL, FileManager.default.isReadableFile(atPath: helperURL.path) else {
            log("Phone calls: helper JAR missing, using dumpsys polling fallback")
            enterIdlePollingFallbackLocked(generation: gen, retryBridgeIn: nil)
            return
        }

        let remote = "/data/local/tmp/paneo-call-bridge-\(UUID().uuidString.lowercased()).jar"
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let pushed = Self.runADB(target, args: ["push", helperURL.path, remote], timeout: 8)?.code == 0
            let chmodOK = pushed && Self.runADB(target, args: ["shell", "-T", "chmod", "400", remote], timeout: 5)?.code == 0
            self?.queue.async {
                guard let self, self.generation == gen, self.target == target else {
                    if pushed {
                        DispatchQueue.global(qos: .utility).async {
                            _ = Self.runADB(target, args: ["shell", "-T", "rm", "-f", remote], timeout: 3)
                        }
                    }
                    return
                }
                guard chmodOK else {
                    log("Phone calls: failed pushing CallBridge JAR, falling back to polling")
                    self.enterIdlePollingFallbackLocked(generation: gen, retryBridgeIn: 30)
                    return
                }
                self.remoteJarPath = remote
                self.spawnBridgeProcessLocked(target: target, remote: remote, generation: gen)
            }
        }
    }

    private func spawnBridgeProcessLocked(target: Target, remote: String, generation gen: Int) {
        guard gen == generation, self.target == target else { return }

        let process = Process()
        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        _ = fcntl(stdinPipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        process.executableURL = URL(fileURLWithPath: target.adbPath)
        process.arguments = [
            "-L", target.socket,
            "-s", target.serial,
            "shell", "-T",
            "CLASSPATH=\(remote)", "app_process", "/", "com.lichen.paneo.CallBridge",
        ]
        process.environment = ProcessInfo.processInfo.environment.merging(target.environment) { $1 }
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = FileHandle.nullDevice

        bridgeProcess = process
        bridgeStdin = stdinPipe
        bridgeBuffer.removeAll(keepingCapacity: true)
        bridgeStartedAt = Date()
        bridgeReady = false
        bridgePushEnabled = false

        process.terminationHandler = { [weak self] finished in
            let status = finished.terminationStatus
            self?.queue.async {
                guard let self, self.generation == gen else { return }
                self.handleBridgeExitLocked(status: status, generation: gen)
            }
        }

        do {
            try process.run()
        } catch {
            log("Phone calls: failed to launch CallBridge: \(error)")
            terminateBridgeLocked()
            enterIdlePollingFallbackLocked(generation: gen, retryBridgeIn: 30)
            return
        }

        let readerHandle = stdoutPipe.fileHandleForReading
        let fd = readerHandle.fileDescriptor
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in
            guard let self, self.generation == gen, self.bridgeReadSource != nil else { return }
            var buf = [UInt8](repeating: 0, count: 4096)
            while self.generation == gen && self.bridgeReadSource != nil {
                let n = Darwin.read(fd, &buf, buf.count)
                if n > 0 {
                    self.consumeBridgeChunkLocked(Data(buf[0..<n]), generation: gen)
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    if n == 0 || errno != EAGAIN {
                        self.cancelBridgeReadSourceLocked()
                    }
                    return
                }
            }
        }
        source.setCancelHandler {
            try? readerHandle.close()
        }
        bridgeReadSource = source
        source.resume()
    }

    private func consumeBridgeChunkLocked(_ chunk: Data, generation gen: Int) {
        if Date().timeIntervalSince(bridgeStartedAt) >= 5 {
            consecutiveFastFailures = 0
        }
        bridgeBuffer.append(chunk)
        let newline = Data([0x0A])
        while let range = bridgeBuffer.range(of: newline) {
            let lineData = bridgeBuffer.subdata(in: 0..<range.lowerBound)
            bridgeBuffer.removeSubrange(0..<range.upperBound)
            let line = String(decoding: lineData, as: UTF8.self)
            guard let event = AndroidCallBridgeEvent.parse(line) else { continue }
            handleBridgeEventLocked(event, generation: gen)
        }
        if bridgeBuffer.count > 65_536 {
            bridgeBuffer.removeAll(keepingCapacity: false)
        }
    }

    private func handleBridgeEventLocked(_ event: AndroidCallBridgeEvent, generation gen: Int) {
        guard gen == generation, let target else { return }
        switch event {
        case .ready(let push):
            bridgeReady = true
            bridgePushEnabled = push
            if push {
                stopIdlePollTimerLocked()
                setStatusLocked(.listening)
                log("Phone calls: CallBridge ready (push mode)")
                // Sync once on connect in case a call is already active.
                performDetailedSyncLocked(generation: gen, includeNotification: false)
            } else {
                log("Phone calls: CallBridge ready (control-only mode, enabling polling)")
                enterIdlePollingFallbackLocked(generation: gen, retryBridgeIn: nil)
            }

        case .state(let rawState, let number):
            let updated = stateMachine.applyBridgeState(rawState: rawState, number: number)
            emitSnapshotLocked(profileID: target.profileID, snapshot: updated)
            if rawState != 0 {
                performDetailedSyncLocked(generation: gen, includeNotification: true)
            }

        case .result(let id, let ok, let detail):
            guard let pending = pendingCommands.removeValue(forKey: id) else { return }
            pending.timeoutWork.cancel()
            if ok {
                log("Phone calls: bridge \(pending.action.rawValue) succeeded (\(detail))")
                DispatchQueue.main.async { pending.completion(true) }
            } else {
                log("Phone calls: bridge \(pending.action.rawValue) failed (\(detail)), trying keyevent fallback")
                runKeyEventFallback(pending.action, target: target, generation: gen, completion: pending.completion)
            }
        }
    }

    private func handleBridgeExitLocked(status: Int32, generation gen: Int) {
        guard gen == generation, let target else { return }
        let uptime = Date().timeIntervalSince(bridgeStartedAt)
        let oldRemote = remoteJarPath
        remoteJarPath = nil
        terminateBridgeLocked()
        failAllPendingCommandsLocked()

        if let oldRemote {
            DispatchQueue.global(qos: .utility).async {
                _ = Self.runADB(target, args: ["shell", "-T", "rm", "-f", oldRemote], timeout: 3)
            }
        }

        if uptime < 5 {
            consecutiveFastFailures += 1
        } else {
            consecutiveFastFailures = 0
        }
        log("Phone calls: CallBridge exited (code \(status), uptime \(String(format: "%.1f", uptime))s)")

        if consecutiveFastFailures >= 3 {
            log("Phone calls: switching to polling fallback after repeated CallBridge exits")
            enterIdlePollingFallbackLocked(generation: gen, retryBridgeIn: 60)
            return
        }

        let backoff: TimeInterval
        switch consecutiveFastFailures {
        case 0: backoff = 2
        case 1: backoff = 5
        default: backoff = 10
        }
        scheduleBridgeRestartLocked(generation: gen, delay: backoff)
    }

    private func runKeyEventFallback(
        _ action: PhoneCallControlAction,
        target: Target,
        generation gen: Int,
        completion: @escaping (Bool) -> Void
    ) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let res = Self.runADB(target, args: ["shell", "-T", "input", "keyevent", action.fallbackKeyEvent], timeout: 4)
            let ok = res?.code == 0
            log("Phone calls: keyevent fallback \(action.rawValue) (code \(action.fallbackKeyEvent)) -> \(ok ? "ok" : "failed")")
            self?.queue.async {
                guard let self, self.generation == gen else { return }
                self.scheduleVerificationSyncsLocked(generation: gen)
            }
            DispatchQueue.main.async { completion(ok) }
        }
    }

    private func performDetailedSyncLocked(generation gen: Int, includeNotification: Bool) {
        guard gen == generation, let target else { return }
        if syncInFlight {
            syncRequestedAgain = true
            return
        }
        syncInFlight = true
        syncRequestedAgain = false

        DispatchQueue.global(qos: .utility).async { [weak self] in
            let dumps = Self.fetchCallDumps(target: target, timeout: 4)
            let registry = dumps.registry.map(AndroidTelephonyRegistrySnapshot.parse)
            let telecom = dumps.telecom.map(AndroidTelecomSnapshot.parse)

            let activePhase = (registry?.phase ?? .idle) != .idle || (telecom?.phase ?? .idle) != .idle
            var notifInfo: AndroidCallNotificationInfo?
            if activePhase && includeNotification {
                let notifTarget = PhoneNotificationMonitor.Target(
                    profileID: target.profileID,
                    serial: target.serial,
                    adbPath: target.adbPath,
                    socket: target.socket,
                    environment: target.environment
                )
                if let dump = PhoneNotificationMonitor.fetchNotificationList(target: notifTarget, timeout: 4) {
                    let records = AndroidNotificationDumpParser.parse(dump)
                    notifInfo = AndroidCallNotificationInfo.extract(from: records)
                }
            }

            self?.queue.async {
                guard let self else { return }
                self.syncInFlight = false
                defer {
                    if self.syncRequestedAgain, self.generation == gen {
                        self.syncRequestedAgain = false
                        self.performDetailedSyncLocked(generation: gen, includeNotification: true)
                    }
                }
                guard self.generation == gen, let currentTarget = self.target else { return }
                guard registry != nil || telecom != nil else { return }
                let updated = self.stateMachine.applyDetailedSnapshot(
                    registry: registry,
                    telecom: telecom,
                    notification: notifInfo
                )
                self.emitSnapshotLocked(profileID: currentTarget.profileID, snapshot: updated)
                // If an idle poll discovered a live call without notification lookup yet, fetch caller name immediately.
                if activePhase && !includeNotification && notifInfo == nil {
                    self.performDetailedSyncLocked(generation: gen, includeNotification: true)
                }
            }
        }
    }

    /// Reads both `dumpsys telephony.registry` and `dumpsys telecom` in one ADB shell invocation.
    private static func fetchCallDumps(target: Target, timeout: TimeInterval) -> (registry: String?, telecom: String?) {
        let marker = "---PANEO-TELECOM-DUMP---"
        let cmd = "dumpsys telephony.registry; echo \(marker); dumpsys telecom"
        guard let result = runADB(target, args: ["shell", "-T", cmd], timeout: timeout),
              result.code == 0 else {
            return (nil, nil)
        }
        if let range = result.out.range(of: marker) {
            let registry = String(result.out[..<range.lowerBound])
            let telecom = String(result.out[range.upperBound...])
            return (registry, telecom)
        }
        return (result.out, nil)
    }

    private static func runADB(_ target: Target, args: [String], timeout: TimeInterval) -> (code: Int32, out: String)? {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: target.adbPath)
        process.arguments = ["-L", target.socket, "-s", target.serial] + args
        process.environment = ProcessInfo.processInfo.environment.merging(target.environment) { $1 }
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice

        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }
        do {
            try process.run()
        } catch {
            return nil
        }

        let killer = DispatchWorkItem {
            if process.isRunning { process.terminate() }
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: killer)

        let data = (try? pipe.fileHandleForReading.readToEnd()) ?? Data()
        try? pipe.fileHandleForReading.close()
        _ = done.wait(timeout: .now() + 1)
        killer.cancel()
        if process.isRunning {
            process.terminate()
            _ = done.wait(timeout: .now() + 1)
        }
        guard !process.isRunning else { return nil }
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }
}
