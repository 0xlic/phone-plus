import Foundation
import Darwin

/// Live state of background ADB notification forwarding for the active device.
enum PhoneNotificationRelayStatus: Equatable {
    case off
    case waitingForDevice
    case listening
    case polling
}

/// Delivers and removes macOS Notification Center alerts through either a configured
/// standalone app bundle (so its own icon appears on the left) or `Paneo Notifications.app`.
final class PhoneNotificationDeliverer {
    private struct PostPayload: Encodable {
        let id: String
        let title: String
        let subtitle: String?
        let body: String
        let launchURL: String?
        let iconPath: String?
    }

    private let queue = DispatchQueue(label: "paneo-notification-deliverer", qos: .utility)
    private var senderBundlesByID: [String: URL] = [:]

    func post(
        id: String,
        title: String,
        subtitle: String?,
        body: String,
        launchURL: String?,
        iconURL: URL? = nil,
        standaloneApp: (profileID: UUID, package: String)? = nil
    ) {
        let payload = PostPayload(
            id: id,
            title: title,
            subtitle: subtitle,
            body: body,
            launchURL: launchURL,
            iconPath: iconURL?.path
        )
        guard let encoded = try? JSONEncoder().encode(payload) else { return }
        queue.async { [weak self] in
            guard let self else { return }
            let senderBundleURL = standaloneApp.flatMap {
                AppShortcuts.notificationBundleURL(profileID: $0.profileID, package: $0.package)
            }
            if let senderBundleURL,
               self.runBundle(senderBundleURL, flag: "--notify-post", stdin: encoded) {
                self.senderBundlesByID[id] = senderBundleURL
                return
            }
            self.senderBundlesByID.removeValue(forKey: id)
            let helper = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/Paneo Notifications.app")
            _ = self.runBundle(helper, flag: "--post", stdin: encoded)
        }
    }

    func remove(identifiers: [String]) {
        guard !identifiers.isEmpty else { return }
        queue.async { [weak self] in
            guard let self else { return }
            var standaloneGroups: [URL: [String]] = [:]
            var defaultIDs: [String] = []
            for id in identifiers {
                if let bundleURL = self.senderBundlesByID.removeValue(forKey: id) {
                    standaloneGroups[bundleURL, default: []].append(id)
                } else {
                    defaultIDs.append(id)
                }
            }
            for (bundleURL, ids) in standaloneGroups {
                if let encoded = try? JSONEncoder().encode(ids) {
                    _ = self.runBundle(bundleURL, flag: "--notify-remove", stdin: encoded)
                }
            }
            if !defaultIDs.isEmpty, let encoded = try? JSONEncoder().encode(defaultIDs) {
                let helper = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/Paneo Notifications.app")
                _ = self.runBundle(helper, flag: "--remove", stdin: encoded)
            }
        }
    }

    private func runBundle(_ bundleURL: URL, flag: String, stdin: Data) -> Bool {
        guard let executable = Bundle(url: bundleURL)?.executableURL else {
            log("Phone notifications: sender bundle executable missing at \(bundleURL.lastPathComponent)")
            return false
        }
        let process = Process()
        let input = Pipe()
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        process.executableURL = executable
        process.arguments = [flag]
        process.standardInput = input
        if let output = openLogForAppending(logURL) { process.standardError = output }
        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }
        do {
            try process.run()
            try input.fileHandleForWriting.write(contentsOf: stdin)
            try input.fileHandleForWriting.close()
        } catch {
            try? input.fileHandleForWriting.close()
            log("Phone notifications: could not invoke \(bundleURL.lastPathComponent) (\(flag)): \(error)")
            return false
        }
        if done.wait(timeout: .now() + 8) == .timedOut {
            process.terminate()
            _ = done.wait(timeout: .now() + 1)
            return false
        }
        return process.terminationStatus == 0
    }
}

/// Watches an ADB-connected Android device for notifications without mirroring or an APK.
/// Uses `logcat -b events` to detect enqueue/cancel events and reads only the
/// `Notification List:` section of `dumpsys notification --noredact` on demand.
final class PhoneNotificationMonitor {
    struct Target: Equatable {
        let profileID: UUID
        let serial: String
        let adbPath: String
        let socket: String
        let environment: [String: String]
    }

    private let queue = DispatchQueue(label: "paneo-phone-notifications", qos: .utility)
    private var target: Target?
    private var generation = 0
    private var tracker: AndroidNotificationTracker?
    private var logcatProcess: Process?
    private var logcatReadSource: DispatchSourceRead?
    private var logcatBuffer = Data()
    private var logcatStartedAt = Date.distantPast
    private var consecutiveFastFailures = 0
    private var syncWorkItem: DispatchWorkItem?
    private var restartWorkItem: DispatchWorkItem?
    private var pollTimer: DispatchSourceTimer?
    private var syncInFlight = false
    private var syncRequestedAgain = false
    private var activeStatus: PhoneNotificationRelayStatus = .off

    var onDeliver: ((UUID, AndroidNotificationTracker.DeliveredNotification) -> Void)?
    var onRemove: (([String]) -> Void)?
    var onStatusChange: ((PhoneNotificationRelayStatus) -> Void)?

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
            self.tracker = AndroidNotificationTracker(profileID: newTarget.profileID)
            self.consecutiveFastFailures = 0
            log("Phone notifications: starting monitor for \(newTarget.serial)")
            self.performSyncLocked(generation: currentGen, isBaseline: true)
            self.launchLogcatLocked(generation: currentGen)
        }
    }

    func stop() {
        queue.async { [weak self] in
            self?.stopLocked()
        }
    }

    /// Manually trigger one sync cycle (useful after wake/reconnect or settings testing).
    func syncNow() {
        queue.async { [weak self] in
            guard let self, self.target != nil else { return }
            self.scheduleSyncLocked(generation: self.generation, delay: 0.05)
        }
    }

    private func stopLocked() {
        let hadTarget = target != nil
        generation += 1
        target = nil
        tracker = nil
        syncWorkItem?.cancel()
        syncWorkItem = nil
        restartWorkItem?.cancel()
        restartWorkItem = nil
        stopPollTimerLocked()
        terminateLogcatLocked()
        syncInFlight = false
        syncRequestedAgain = false
        setStatusLocked(.off)
        if hadTarget { log("Phone notifications: stopped monitor") }
    }

    private func setStatusLocked(_ next: PhoneNotificationRelayStatus) {
        guard activeStatus != next else { return }
        activeStatus = next
        let callback = onStatusChange
        DispatchQueue.main.async { callback?(next) }
    }

    private func cancelLogcatReadSourceLocked() {
        let source = logcatReadSource
        logcatReadSource = nil
        source?.cancel()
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

    private func stopPollTimerLocked() {
        pollTimer?.setEventHandler {}
        pollTimer?.cancel()
        pollTimer = nil
    }

    private func launchLogcatLocked(generation gen: Int) {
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
            "-s", "notification_enqueue:I", "notification_cancel:I", "notification_cancel_all:I",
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
            stopPollTimerLocked()
            setStatusLocked(.listening)
        } catch {
            log("Phone notifications: failed to start logcat events stream: \(error)")
            terminateLogcatLocked()
            enterPollingFallbackLocked(generation: gen, retryLogcatIn: 30)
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
            consecutiveFastFailures = 0
        }
        logcatBuffer.append(chunk)
        let newline = Data([0x0A])
        var shouldSync = false
        while let range = logcatBuffer.range(of: newline) {
            let lineData = logcatBuffer.subdata(in: 0..<range.lowerBound)
            logcatBuffer.removeSubrange(0..<range.upperBound)
            guard let line = String(data: lineData, encoding: .utf8),
                  let event = AndroidNotificationEvent.parse(line) else { continue }
            if event.shouldTriggerRefresh {
                shouldSync = true
            }
        }
        if logcatBuffer.count > 65_536 {
            logcatBuffer.removeAll(keepingCapacity: false)
        }
        if shouldSync {
            scheduleSyncLocked(generation: gen, delay: 0.25)
        }
    }

    private func handleLogcatExitLocked(status: Int32, generation gen: Int) {
        guard gen == generation, target != nil else { return }
        let uptime = Date().timeIntervalSince(logcatStartedAt)
        terminateLogcatLocked()
        if uptime < 5 {
            consecutiveFastFailures += 1
        } else {
            consecutiveFastFailures = 0
        }
        log("Phone notifications: logcat events stream exited (code \(status), uptime \(String(format: "%.1f", uptime))s)")

        if consecutiveFastFailures >= 3 {
            log("Phone notifications: switching to polling fallback after repeated logcat exits")
            enterPollingFallbackLocked(generation: gen, retryLogcatIn: 60)
            return
        }

        let backoff: TimeInterval
        switch consecutiveFastFailures {
        case 0: backoff = 2
        case 1: backoff = 5
        default: backoff = 10
        }
        scheduleLogcatRestartLocked(generation: gen, delay: backoff)
    }

    private func enterPollingFallbackLocked(generation gen: Int, retryLogcatIn: TimeInterval) {
        guard gen == generation, target != nil else { return }
        setStatusLocked(.polling)
        stopPollTimerLocked()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 5, repeating: 5)
        timer.setEventHandler { [weak self] in
            guard let self, self.generation == gen else { return }
            self.performSyncLocked(generation: gen, isBaseline: false)
        }
        timer.resume()
        pollTimer = timer
        scheduleLogcatRestartLocked(generation: gen, delay: retryLogcatIn)
    }

    private func scheduleLogcatRestartLocked(generation gen: Int, delay: TimeInterval) {
        restartWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.generation == gen, self.target != nil else { return }
            // Catch up any missed alerts when recovering from a dropped stream.
            self.performSyncLocked(generation: gen, isBaseline: false)
            self.launchLogcatLocked(generation: gen)
        }
        restartWorkItem = work
        queue.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func scheduleSyncLocked(generation gen: Int, delay: TimeInterval) {
        syncWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.generation == gen else { return }
            self.performSyncLocked(generation: gen, isBaseline: false)
        }
        syncWorkItem = work
        queue.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func performSyncLocked(generation gen: Int, isBaseline: Bool) {
        guard gen == generation, let target else { return }
        if syncInFlight {
            syncRequestedAgain = true
            return
        }
        syncInFlight = true
        syncRequestedAgain = false

        let started = Date()
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let dump = Self.fetchNotificationList(target: target, timeout: 6)
            let elapsedMs = Int(Date().timeIntervalSince(started) * 1000)
            self?.queue.async {
                guard let self else { return }
                self.syncInFlight = false
                defer {
                    if self.syncRequestedAgain, self.generation == gen {
                        self.syncRequestedAgain = false
                        self.scheduleSyncLocked(generation: gen, delay: 0.25)
                    }
                }
                guard self.generation == gen, let tracker = self.tracker else { return }
                guard let dump else {
                    log("Phone notifications: dumpsys notification failed (\(elapsedMs)ms)")
                    return
                }
                let records = AndroidNotificationDumpParser.parse(dump)
                if isBaseline {
                    tracker.applyBaseline(records)
                    let eligibleCount = AndroidNotificationTracker.filterEligible(records).count
                    log("Phone notifications: baseline loaded (\(records.count) active, \(eligibleCount) eligible, \(elapsedMs)ms)")
                    return
                }
                let diff = tracker.reconcile(records)
                if !diff.deliver.isEmpty || !diff.removeIdentifiers.isEmpty {
                    let packages = Set(diff.deliver.map(\.package)).sorted().joined(separator: ",")
                    let redactedCount = diff.deliver.filter(\.isRedacted).count
                    log("Phone notifications: deliver=\(diff.deliver.count) (redacted=\(redactedCount), pkgs=[\(packages)]), remove=\(diff.removeIdentifiers.count) (\(elapsedMs)ms)")
                }
                if !diff.removeIdentifiers.isEmpty {
                    let removeCallback = self.onRemove
                    let ids = diff.removeIdentifiers
                    DispatchQueue.main.async { removeCallback?(ids) }
                }
                if !diff.deliver.isEmpty {
                    let deliverCallback = self.onDeliver
                    let profileID = target.profileID
                    for item in diff.deliver {
                        DispatchQueue.main.async { deliverCallback?(profileID, item) }
                    }
                }
            }
        }
    }

    /// Streams `adb shell dumpsys notification --noredact` and stops as soon as the
    /// `Notification List:` section ends so large history/channel sections are skipped.
    static func fetchNotificationList(target: Target, timeout: TimeInterval) -> String? {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: target.adbPath)
        process.arguments = [
            "-L", target.socket,
            "-s", target.serial,
            "shell", "-T",
            "dumpsys", "notification", "--noredact",
        ]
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

        let reader = pipe.fileHandleForReading
        let fd = reader.fileDescriptor
        var readBuf = [UInt8](repeating: 0, count: 16_384)
        var buffer = Data()
        var scanner = AndroidNotificationDumpScanner()
        let newline = Data([0x0A])
        let maxBytes = 2 * 1024 * 1024
        var totalRead = 0

        while !scanner.finished && totalRead < maxBytes {
            let n = Darwin.read(fd, &readBuf, readBuf.count)
            if n < 0 {
                if errno == EINTR { continue }
                break
            }
            if n == 0 { break }
            totalRead += n
            buffer.append(contentsOf: readBuf[0..<n])
            while let range = buffer.range(of: newline) {
                let lineData = buffer.subdata(in: 0..<range.lowerBound)
                buffer.removeSubrange(0..<range.upperBound)
                let line = String(decoding: lineData, as: UTF8.self)
                if !scanner.feed(line) { break }
            }
        }
        if !scanner.finished && !buffer.isEmpty {
            _ = scanner.feed(String(decoding: buffer, as: UTF8.self))
        }

        try? reader.close()
        if scanner.finished && process.isRunning {
            process.terminate()
        }
        _ = done.wait(timeout: .now() + 1)
        killer.cancel()
        if process.isRunning {
            process.terminate()
            _ = done.wait(timeout: .now() + 1)
        }

        if scanner.finished || (!process.isRunning && process.terminationStatus == 0) {
            return scanner.lines.joined(separator: "\n")
        }
        return nil
    }
}
