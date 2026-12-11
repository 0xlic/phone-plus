import Foundation
import Darwin

/// Live state of background ADB SMS monitoring for the active device.
enum PhoneSmsMonitorStatus: Equatable {
    case off
    case waitingForDevice
    case listening
    case polling
    case notificationFallback
}

/// Watches an ADB-connected Android device for incoming SMS messages without installing an APK.
///
/// Strategy:
/// 1. Android 10+ (where `shell` holds `READ_SMS`):
///    - Runs `SmsBridge` (`app_process`) subscribing to `content://sms` via `IContentService`
///      for zero-polling push notifications, then reads new rows via `content query --uri content://sms/inbox`.
///    - If `SmsBridge` push is unavailable, combines `logcat -b events` SMS wake-ups with lightweight
///      incremental `content://sms/inbox` polling.
/// 2. Android 9 and below (or OEM ROMs where `content://sms/inbox` returns `Permission Denial`):
///    - Automatically falls back to watching SMS-app notifications via `logcat -b events` +
///      `dumpsys notification --noredact`.
final class PhoneSmsMonitor {
    struct Target: Equatable {
        let profileID: UUID
        let serial: String
        let adbPath: String
        let socket: String
        let environment: [String: String]
        let helperURL: URL?
    }

    private enum Mode {
        case probing
        case inbox
        case notificationFallback
    }

    private let queue = DispatchQueue(label: "paneo-phone-sms", qos: .userInitiated)
    private var target: Target?
    private var generation = 0
    private var mode: Mode = .probing
    private let tracker = AndroidSmsTracker()
    private var activeStatus: PhoneSmsMonitorStatus = .off

    // SmsBridge push process
    private var bridgeProcess: Process?
    private var bridgeStdin: Pipe?
    private var bridgeReadSource: DispatchSourceRead?
    private var bridgeBuffer = Data()
    private var bridgeStartedAt = Date.distantPast
    private var remoteJarPath: String?
    private var consecutiveBridgeFastFailures = 0

    // logcat -b events process (used for notification fallback or SMS wake-ups during inbox polling)
    private var logcatProcess: Process?
    private var logcatReadSource: DispatchSourceRead?
    private var logcatBuffer = Data()
    private var logcatStartedAt = Date.distantPast
    private var consecutiveLogcatFastFailures = 0

    // Timers and work items
    private var retryWorkItem: DispatchWorkItem?
    private var syncWorkItem: DispatchWorkItem?
    private var followUpWorkItem: DispatchWorkItem?
    private var pollTimer: DispatchSourceTimer?
    private var syncInFlight = false
    private var syncRequestedAgain = false

    var onSmsReceived: ((UUID, AndroidSmsMessage) -> Void)?
    var onStatusChange: ((PhoneSmsMonitorStatus) -> Void)?

    deinit {
        stop()
    }

    func start(_ newTarget: Target) {
        queue.async { [weak self] in
            guard let self else { return }
            if self.target == newTarget { return }
            self.stopLocked()
            self.generation += 1
            let gen = self.generation
            self.target = newTarget
            self.mode = .probing
            self.tracker.reset()
            self.consecutiveBridgeFastFailures = 0
            self.consecutiveLogcatFastFailures = 0
            log("Phone SMS: starting monitor for \(newTarget.serial)")
            self.probeInboxBaselineLocked(generation: gen)
        }
    }

    func stop() {
        queue.async { [weak self] in
            self?.stopLocked()
        }
    }

    /// Optional external hint (e.g. from `PhoneNotificationMonitor`) when an SMS-app notification appears.
    func nudgeForPossibleSms() {
        queue.async { [weak self] in
            guard let self, self.target != nil else { return }
            switch self.mode {
            case .inbox:
                self.scheduleInboxSyncLocked(generation: self.generation, delay: 0.15, scheduleFollowUp: true)
            case .notificationFallback:
                self.scheduleNotificationSyncLocked(generation: self.generation, delay: 0.15)
            case .probing:
                break
            }
        }
    }

    private func stopLocked() {
        let hadTarget = target != nil
        let previousTarget = target
        let previousRemote = remoteJarPath
        generation += 1
        target = nil
        remoteJarPath = nil
        mode = .probing
        tracker.reset()

        retryWorkItem?.cancel()
        retryWorkItem = nil
        syncWorkItem?.cancel()
        syncWorkItem = nil
        followUpWorkItem?.cancel()
        followUpWorkItem = nil
        stopPollTimerLocked()
        terminateBridgeLocked()
        terminateLogcatLocked()
        syncInFlight = false
        syncRequestedAgain = false
        setStatusLocked(.off)

        if let previousTarget, let previousRemote {
            DispatchQueue.global(qos: .utility).async {
                _ = Self.runADB(previousTarget, args: ["shell", "-T", "rm", "-f", previousRemote], timeout: 3)
            }
        }
        if hadTarget { log("Phone SMS: stopped monitor") }
    }

    private func setStatusLocked(_ next: PhoneSmsMonitorStatus) {
        guard activeStatus != next else { return }
        activeStatus = next
        let callback = onStatusChange
        DispatchQueue.main.async { callback?(next) }
    }

    private func stopPollTimerLocked() {
        pollTimer?.setEventHandler {}
        pollTimer?.cancel()
        pollTimer = nil
    }

    private func cancelBridgeReadSourceLocked() {
        let source = bridgeReadSource
        bridgeReadSource = nil
        source?.cancel()
    }

    private func cancelLogcatReadSourceLocked() {
        let source = logcatReadSource
        logcatReadSource = nil
        source?.cancel()
    }

    private func terminateBridgeLocked() {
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

    private func terminateLogcatLocked() {
        cancelLogcatReadSourceLocked()
        logcatBuffer.removeAll(keepingCapacity: false)
        if let proc = logcatProcess {
            proc.terminationHandler = nil
            if proc.isRunning { proc.terminate() }
        }
        logcatProcess = nil
    }

    // MARK: - Baseline probe

    private func probeInboxBaselineLocked(generation gen: Int) {
        guard gen == generation, let target else { return }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let result = Self.queryInboxBaseline(target: target, timeout: 6)
            self?.queue.async {
                guard let self, self.generation == gen, self.target == target else { return }
                switch result {
                case .messages(let deviceNowMs, let messages):
                    self.mode = .inbox
                    self.tracker.applyInboxBaseline(deviceNowMs: deviceNowMs, messages: messages)
                    log("Phone SMS: inbox baseline loaded (\(messages.count) recent)")
                    self.launchBridgeLocked(generation: gen)

                case .permissionDenied(let detail):
                    log("Phone SMS: inbox READ_SMS denied (\(detail)); switching to notification fallback")
                    self.enterNotificationFallbackLocked(generation: gen)

                case .failed:
                    log("Phone SMS: baseline query failed; retrying in 3s")
                    self.scheduleRetryLocked(generation: gen, delay: 3) { [weak self] in
                        self?.probeInboxBaselineLocked(generation: gen)
                    }
                }
            }
        }
    }

    // MARK: - Inbox push via SmsBridge

    private func launchBridgeLocked(generation gen: Int) {
        guard gen == generation, mode == .inbox, let target else { return }
        terminateBridgeLocked()

        guard let helperURL = target.helperURL, FileManager.default.isReadableFile(atPath: helperURL.path) else {
            log("Phone SMS: helper JAR missing, using inbox polling + events")
            enterInboxPollingFallbackLocked(generation: gen, retryBridgeIn: nil)
            return
        }

        let remote = "/data/local/tmp/paneo-sms-bridge-\(UUID().uuidString.lowercased()).jar"
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let pushed = Self.runADB(target, args: ["push", helperURL.path, remote], timeout: 8)?.code == 0
            let chmodOK = pushed && Self.runADB(target, args: ["shell", "-T", "chmod", "400", remote], timeout: 5)?.code == 0
            self?.queue.async {
                guard let self, self.generation == gen, self.target == target, self.mode == .inbox else {
                    if pushed {
                        DispatchQueue.global(qos: .utility).async {
                            _ = Self.runADB(target, args: ["shell", "-T", "rm", "-f", remote], timeout: 3)
                        }
                    }
                    return
                }
                guard chmodOK else {
                    log("Phone SMS: failed pushing SmsBridge JAR, falling back to polling")
                    self.enterInboxPollingFallbackLocked(generation: gen, retryBridgeIn: 30)
                    return
                }
                self.remoteJarPath = remote
                self.spawnBridgeProcessLocked(target: target, remote: remote, generation: gen)
            }
        }
    }

    private func spawnBridgeProcessLocked(target: Target, remote: String, generation gen: Int) {
        guard gen == generation, self.target == target, mode == .inbox else { return }

        let process = Process()
        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        _ = fcntl(stdinPipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        process.executableURL = URL(fileURLWithPath: target.adbPath)
        process.arguments = [
            "-L", target.socket,
            "-s", target.serial,
            "shell", "-T",
            "CLASSPATH=\(remote)", "app_process", "/", "com.lichen.paneo.SmsBridge",
        ]
        process.environment = ProcessInfo.processInfo.environment.merging(target.environment) { $1 }
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = FileHandle.nullDevice

        bridgeProcess = process
        bridgeStdin = stdinPipe
        bridgeBuffer.removeAll(keepingCapacity: true)
        bridgeStartedAt = Date()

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
            log("Phone SMS: failed to launch SmsBridge: \(error)")
            terminateBridgeLocked()
            enterInboxPollingFallbackLocked(generation: gen, retryBridgeIn: 30)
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
            consecutiveBridgeFastFailures = 0
        }
        bridgeBuffer.append(chunk)
        let newline = Data([0x0A])
        while let range = bridgeBuffer.range(of: newline) {
            let lineData = bridgeBuffer.subdata(in: 0..<range.lowerBound)
            bridgeBuffer.removeSubrange(0..<range.upperBound)
            let line = String(decoding: lineData, as: UTF8.self)
            guard let event = AndroidSmsBridgeEvent.parse(line) else { continue }
            handleBridgeEventLocked(event, generation: gen)
        }
        if bridgeBuffer.count > 65_536 {
            bridgeBuffer.removeAll(keepingCapacity: false)
        }
    }

    private func handleBridgeEventLocked(_ event: AndroidSmsBridgeEvent, generation gen: Int) {
        guard gen == generation, mode == .inbox else { return }
        switch event {
        case .ready(let push):
            if push {
                stopPollTimerLocked()
                terminateLogcatLocked()
                setStatusLocked(.listening)
                log("Phone SMS: SmsBridge ready (push mode)")
                scheduleInboxSyncLocked(generation: gen, delay: 0.1, scheduleFollowUp: false)
            } else {
                log("Phone SMS: SmsBridge observer unavailable, falling back to polling")
                terminateBridgeLocked()
                enterInboxPollingFallbackLocked(generation: gen, retryBridgeIn: nil)
            }

        case .change:
            scheduleInboxSyncLocked(generation: gen, delay: 0.15, scheduleFollowUp: true)
        }
    }

    private func handleBridgeExitLocked(status: Int32, generation gen: Int) {
        guard gen == generation, mode == .inbox, let target else { return }
        let uptime = Date().timeIntervalSince(bridgeStartedAt)
        let oldRemote = remoteJarPath
        remoteJarPath = nil
        terminateBridgeLocked()

        if let oldRemote {
            DispatchQueue.global(qos: .utility).async {
                _ = Self.runADB(target, args: ["shell", "-T", "rm", "-f", oldRemote], timeout: 3)
            }
        }

        if uptime < 5 {
            consecutiveBridgeFastFailures += 1
        } else {
            consecutiveBridgeFastFailures = 0
        }
        log("Phone SMS: SmsBridge exited (code \(status), uptime \(String(format: "%.1f", uptime))s)")

        if consecutiveBridgeFastFailures >= 3 {
            log("Phone SMS: switching to inbox polling fallback after repeated SmsBridge exits")
            enterInboxPollingFallbackLocked(generation: gen, retryBridgeIn: 60)
            return
        }

        let backoff: TimeInterval
        switch consecutiveBridgeFastFailures {
        case 0: backoff = 2
        case 1: backoff = 5
        default: backoff = 10
        }
        scheduleRetryLocked(generation: gen, delay: backoff) { [weak self] in
            self?.launchBridgeLocked(generation: gen)
        }
    }

    // MARK: - Inbox polling fallback (+ logcat SMS wake-up)

    private func enterInboxPollingFallbackLocked(generation gen: Int, retryBridgeIn: TimeInterval?) {
        guard gen == generation, mode == .inbox, target != nil else { return }
        setStatusLocked(.polling)
        stopPollTimerLocked()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 0.5, repeating: 2.0)
        timer.setEventHandler { [weak self] in
            guard let self, self.generation == gen, self.mode == .inbox else { return }
            self.performInboxSyncLocked(generation: gen, scheduleFollowUpIfEmpty: false)
        }
        timer.resume()
        pollTimer = timer
        launchLogcatForSmsWakeupLocked(generation: gen)

        if let retryBridgeIn {
            scheduleRetryLocked(generation: gen, delay: retryBridgeIn) { [weak self] in
                self?.launchBridgeLocked(generation: gen)
            }
        }
    }

    private func scheduleInboxSyncLocked(generation gen: Int, delay: TimeInterval, scheduleFollowUp: Bool) {
        syncWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.generation == gen, self.mode == .inbox else { return }
            self.performInboxSyncLocked(generation: gen, scheduleFollowUpIfEmpty: scheduleFollowUp)
        }
        syncWorkItem = work
        queue.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func performInboxSyncLocked(generation gen: Int, scheduleFollowUpIfEmpty: Bool) {
        guard gen == generation, mode == .inbox, let target else { return }
        if syncInFlight {
            syncRequestedAgain = true
            return
        }
        syncInFlight = true
        syncRequestedAgain = false

        let fallbackNow = Int64(Date().timeIntervalSince1970 * 1000)
        let sinceMs = tracker.querySinceMs(fallbackNowMs: fallbackNow)

        DispatchQueue.global(qos: .utility).async { [weak self] in
            let result = Self.queryInbox(target: target, sinceMs: sinceMs, timeout: 5)
            self?.queue.async {
                guard let self else { return }
                self.syncInFlight = false
                defer {
                    if self.syncRequestedAgain, self.generation == gen, self.mode == .inbox {
                        self.syncRequestedAgain = false
                        self.scheduleInboxSyncLocked(generation: gen, delay: 0.15, scheduleFollowUp: false)
                    }
                }
                guard self.generation == gen, self.mode == .inbox, let currentTarget = self.target else { return }

                switch result {
                case .messages(let deviceNowMs, let messages):
                    let arrived = self.tracker.ingestInboxMessages(messages, deviceNowMs: deviceNowMs)
                    if !arrived.isEmpty {
                        self.followUpWorkItem?.cancel()
                        self.followUpWorkItem = nil
                        self.emitMessagesLocked(profileID: currentTarget.profileID, messages: arrived)
                    } else if scheduleFollowUpIfEmpty {
                        // Some devices fire content://sms/raw before committing the row to /inbox.
                        self.followUpWorkItem?.cancel()
                        let follow = DispatchWorkItem { [weak self] in
                            guard let self, self.generation == gen, self.mode == .inbox else { return }
                            self.performInboxSyncLocked(generation: gen, scheduleFollowUpIfEmpty: false)
                        }
                        self.followUpWorkItem = follow
                        self.queue.asyncAfter(deadline: .now() + 0.45, execute: follow)
                    }

                case .permissionDenied(let detail):
                    log("Phone SMS: inbox READ_SMS denied mid-session (\(detail)); switching to notification fallback")
                    self.enterNotificationFallbackLocked(generation: gen)

                case .failed:
                    break
                }
            }
        }
    }

    // MARK: - Notification fallback (Android <= 9 / restricted OEMs)

    private func enterNotificationFallbackLocked(generation gen: Int) {
        guard gen == generation, target != nil else { return }
        mode = .notificationFallback
        retryWorkItem?.cancel()
        retryWorkItem = nil
        followUpWorkItem?.cancel()
        followUpWorkItem = nil
        terminateBridgeLocked()
        stopPollTimerLocked()
        setStatusLocked(.notificationFallback)
        performNotificationSyncLocked(generation: gen, isBaseline: true)
        launchLogcatForSmsWakeupLocked(generation: gen)
    }

    private func launchLogcatForSmsWakeupLocked(generation gen: Int) {
        guard gen == generation, let target else { return }
        terminateLogcatLocked()

        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: target.adbPath)
        process.arguments = [
            "-L", target.socket,
            "-s", target.serial,
            "shell", "-T",
            "logcat", "-b", "events", "-T", "1",
            "-s", "notification_enqueue:I",
        ]
        process.environment = ProcessInfo.processInfo.environment.merging(target.environment) { $1 }
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice

        logcatProcess = process
        logcatBuffer.removeAll(keepingCapacity: true)
        logcatStartedAt = Date()

        process.terminationHandler = { [weak self] finished in
            let status = finished.terminationStatus
            self?.queue.async {
                guard let self, self.generation == gen else { return }
                self.handleLogcatExitLocked(status: status, generation: gen)
            }
        }

        do {
            try process.run()
        } catch {
            log("Phone SMS: failed to launch logcat events watcher: \(error)")
            terminateLogcatLocked()
            if mode == .notificationFallback {
                ensureNotificationPollTimerLocked(generation: gen)
            }
            return
        }

        let readerHandle = pipe.fileHandleForReading
        let fd = readerHandle.fileDescriptor
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in
            guard let self, self.generation == gen, self.logcatReadSource != nil else { return }
            var buf = [UInt8](repeating: 0, count: 4096)
            while self.generation == gen && self.logcatReadSource != nil {
                let n = Darwin.read(fd, &buf, buf.count)
                if n > 0 {
                    self.consumeLogcatChunkLocked(Data(buf[0..<n]), generation: gen)
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    if n == 0 || errno != EAGAIN {
                        self.cancelLogcatReadSourceLocked()
                    }
                    return
                }
            }
        }
        source.setCancelHandler {
            try? readerHandle.close()
        }
        logcatReadSource = source
        source.resume()
    }

    private func consumeLogcatChunkLocked(_ chunk: Data, generation gen: Int) {
        if Date().timeIntervalSince(logcatStartedAt) >= 5 {
            consecutiveLogcatFastFailures = 0
        }
        logcatBuffer.append(chunk)
        let newline = Data([0x0A])
        var sawSmsEvent = false
        while let range = logcatBuffer.range(of: newline) {
            let lineData = logcatBuffer.subdata(in: 0..<range.lowerBound)
            logcatBuffer.removeSubrange(0..<range.upperBound)
            guard let line = String(data: lineData, encoding: .utf8),
                  let event = AndroidNotificationEvent.parse(line),
                  event.kind == .enqueue,
                  event.shouldTriggerRefresh,
                  let pkg = event.package,
                  AndroidSmsNotificationExtractor.isSmsPackage(pkg) else { continue }
            sawSmsEvent = true
        }
        if logcatBuffer.count > 65_536 {
            logcatBuffer.removeAll(keepingCapacity: false)
        }
        guard sawSmsEvent else { return }
        switch mode {
        case .inbox:
            scheduleInboxSyncLocked(generation: gen, delay: 0.15, scheduleFollowUp: true)
        case .notificationFallback:
            scheduleNotificationSyncLocked(generation: gen, delay: 0.2)
        case .probing:
            break
        }
    }

    private func handleLogcatExitLocked(status: Int32, generation gen: Int) {
        guard gen == generation, target != nil else { return }
        let uptime = Date().timeIntervalSince(logcatStartedAt)
        terminateLogcatLocked()
        if uptime < 5 {
            consecutiveLogcatFastFailures += 1
        } else {
            consecutiveLogcatFastFailures = 0
        }
        guard mode == .notificationFallback || (mode == .inbox && activeStatus == .polling) else { return }
        log("Phone SMS: logcat events watcher exited (code \(status), uptime \(String(format: "%.1f", uptime))s)")
        if consecutiveLogcatFastFailures >= 3 {
            if mode == .notificationFallback {
                ensureNotificationPollTimerLocked(generation: gen)
            }
            scheduleRetryLocked(generation: gen, delay: 60) { [weak self] in
                self?.launchLogcatForSmsWakeupLocked(generation: gen)
            }
            return
        }
        let backoff: TimeInterval = consecutiveLogcatFastFailures <= 1 ? 3 : 8
        scheduleRetryLocked(generation: gen, delay: backoff) { [weak self] in
            self?.launchLogcatForSmsWakeupLocked(generation: gen)
        }
    }

    private func ensureNotificationPollTimerLocked(generation gen: Int) {
        guard pollTimer == nil, gen == generation, mode == .notificationFallback else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 2.5, repeating: 3.0)
        timer.setEventHandler { [weak self] in
            guard let self, self.generation == gen, self.mode == .notificationFallback else { return }
            self.performNotificationSyncLocked(generation: gen, isBaseline: false)
        }
        timer.resume()
        pollTimer = timer
    }

    private func scheduleNotificationSyncLocked(generation gen: Int, delay: TimeInterval) {
        syncWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.generation == gen, self.mode == .notificationFallback else { return }
            self.performNotificationSyncLocked(generation: gen, isBaseline: false)
        }
        syncWorkItem = work
        queue.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func performNotificationSyncLocked(generation gen: Int, isBaseline: Bool) {
        guard gen == generation, mode == .notificationFallback, let target else { return }
        if syncInFlight {
            syncRequestedAgain = true
            return
        }
        syncInFlight = true
        syncRequestedAgain = false

        let notifTarget = PhoneNotificationMonitor.Target(
            profileID: target.profileID,
            serial: target.serial,
            adbPath: target.adbPath,
            socket: target.socket,
            environment: target.environment
        )
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let dump = PhoneNotificationMonitor.fetchNotificationList(target: notifTarget, timeout: 6)
            self?.queue.async {
                guard let self else { return }
                self.syncInFlight = false
                defer {
                    if self.syncRequestedAgain, self.generation == gen, self.mode == .notificationFallback {
                        self.syncRequestedAgain = false
                        self.scheduleNotificationSyncLocked(generation: gen, delay: 0.2)
                    }
                }
                guard self.generation == gen, self.mode == .notificationFallback, let currentTarget = self.target,
                      let dump else { return }
                let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
                let records = AndroidNotificationDumpParser.parse(dump)
                if isBaseline {
                    self.tracker.applyNotificationBaseline(records, nowMs: nowMs)
                    log("Phone SMS: notification fallback baseline loaded")
                    return
                }
                let arrived = self.tracker.ingestNotifications(records, nowMs: nowMs)
                if !arrived.isEmpty {
                    self.emitMessagesLocked(profileID: currentTarget.profileID, messages: arrived)
                }
            }
        }
    }

    private func emitMessagesLocked(profileID: UUID, messages: [AndroidSmsMessage]) {
        guard let callback = onSmsReceived else { return }
        for message in messages {
            log("Phone SMS: received message from \(message.address ?? "unknown") via \(message.source.rawValue) (\(message.body.count) chars)")
            DispatchQueue.main.async {
                callback(profileID, message)
            }
        }
    }

    private func scheduleRetryLocked(generation gen: Int, delay: TimeInterval, action: @escaping () -> Void) {
        retryWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.generation == gen, self.target != nil else { return }
            action()
        }
        retryWorkItem = work
        queue.asyncAfter(deadline: .now() + delay, execute: work)
    }

    // MARK: - ADB query helpers

    /// Queries the phone's current timestamp and any SMS received in the past 60 seconds
    /// without 32-bit `mksh` integer overflow (`${now_s}000`).
    static func queryInboxBaseline(target: Target, timeout: TimeInterval) -> AndroidSmsQueryResult {
        let cmd = """
        now_s=$(date +%s 2>/dev/null || echo 0); \
        since_s=$((now_s - 60)); \
        echo "\(AndroidSmsQueryParser.nowPrefix)${now_s}000"; \
        content query --uri content://sms/inbox --projection _id:address:date:body --where "date >= ${since_s}000" 2>&1
        """
        guard let result = runADB(target, args: ["shell", "-T", cmd], timeout: timeout) else {
            return .failed
        }
        let parsed = AndroidSmsQueryParser.parse(result.out)
        if case .messages = parsed, result.code != 0 {
            return .failed
        }
        return parsed
    }

    /// Queries SMS inbox rows with `date >= sinceMs`.
    static func queryInbox(target: Target, sinceMs: Int64, timeout: TimeInterval) -> AndroidSmsQueryResult {
        let cmd = """
        now_s=$(date +%s 2>/dev/null || echo 0); \
        echo "\(AndroidSmsQueryParser.nowPrefix)${now_s}000"; \
        content query --uri content://sms/inbox --projection _id:address:date:body --where "date >= \(sinceMs)" 2>&1
        """
        guard let result = runADB(target, args: ["shell", "-T", cmd], timeout: timeout) else {
            return .failed
        }
        let parsed = AndroidSmsQueryParser.parse(result.out)
        if case .messages = parsed, result.code != 0 {
            return .failed
        }
        return parsed
    }

    private static func runADB(_ target: Target, args: [String], timeout: TimeInterval) -> (code: Int32, out: String)? {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: target.adbPath)
        process.arguments = ["-L", target.socket, "-s", target.serial] + args
        process.environment = ProcessInfo.processInfo.environment.merging(target.environment) { $1 }
        process.standardOutput = pipe
        process.standardError = pipe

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
