// 화면 미러링 (scrcpy) — 이 앱이 소유한 adb 서버를 그대로 쓴다.
// scrcpy를 `ADB=<앱이 찾은 adb>` 환경변수로 실행해, 다른 adb(Homebrew 등)가 버전 불일치로 서버를 죽이는 일을 막는다.
// 기기는 앱이 알고 있는 무선 serial을 `-s`로 지정 → USB가 같이 꽂혀 있어도 무선으로 미러링.
import AppKit
import AVFoundation
import Darwin
import ImageIO
import UniformTypeIdentifiers

let mirrorLogURL = logDirectoryURL.appendingPathComponent("phone-plus-mirror.log")

enum MirrorQuality: String, CaseIterable, Codable {
    case low = "4M", normal = "8M", high = "16M"
    var title: String {
        switch self {
        case .low: return L("Smooth")
        case .normal: return L("Balanced")
        case .high: return L("High quality")
        }
    }
}

struct VirtualDisplaySpec: Equatable {
    let size: AppResolution
    let dpi: Int
    var scrcpyValue: String { "\(size.width)x\(size.height)/\(dpi)" }
}

/// The Android phone's effective (override-aware) display metrics.
/// Decoupled virtual displays stay near the phone's native density so Retina
/// windows stay sharp and apps that cache main-display DPI don't blow up.
struct PhoneDisplayMetrics: Equatable {
    static let fallback = Self(size: AppResolution(width: 1080, height: 2400)!, dpi: 420)

    let size: AppResolution
    let dpi: Int

    static func parse(_ output: String) -> Self? {
        var size: AppResolution?, dpi: Int?
        for line in output.split(whereSeparator: \.isNewline) {
            let fields = line.split(separator: ":", maxSplits: 1)
            guard fields.count == 2 else { continue }
            let value = fields[1].trimmingCharacters(in: .whitespaces)
            switch fields[0] {
            case "Physical size", "Override size":
                let dimensions = value.split(separator: "x").compactMap { Int($0) }
                if dimensions.count == 2 { size = AppResolution(width: dimensions[0], height: dimensions[1]) ?? size }
            case "Physical density", "Override density":
                if let value = Int(value), (72...1200).contains(value) { dpi = value }
            default: break
            }
        }
        guard let size, let dpi else { return nil }
        return Self(size: size, dpi: dpi)
    }

    func defaultFlexWindow(available: CGSize, backingScale: CGFloat) -> AppResolution? {
        let scale = min(1 / max(1, backingScale), available.width * 0.9 / CGFloat(size.width),
                        available.height * 0.9 / CGFloat(size.height))
        guard scale.isFinite, scale > 0 else { return nil }
        func even(_ points: CGFloat) -> Int { max(2, Int(points / 2) * 2) }
        return AppResolution(width: even(CGFloat(size.width) * scale),
                             height: even(CGFloat(size.height) * scale))
    }

    /// Computes a high-DPI Android virtual display matching `window`'s aspect ratio.
    /// Aims for 1 Android dp per macOS point (at least 360 dp on the short edge)
    /// while keeping DPI close to the handset's native density within a smooth encoder budget.
    func virtualDisplay(forWindow window: AppResolution) -> VirtualDisplaySpec {
        let shortPt = CGFloat(min(window.width, window.height))
        let dpScale = max(1.0, 360.0 / max(1.0, shortPt))
        let targetWidthDp = CGFloat(window.width) * dpScale
        let targetHeightDp = CGFloat(window.height) * dpScale
        let nativeDensityScale = CGFloat(dpi) / 160.0
        let rawWidth = targetWidthDp * nativeDensityScale
        let rawHeight = targetHeightDp * nativeDensityScale
        let maxPixels = max(CGFloat(size.width) * CGFloat(size.height), 3_686_400)
        let maxLongEdge = max(CGFloat(max(size.width, size.height)), 2560)
        let fit = min(1.0, maxLongEdge / max(1.0, max(rawWidth, rawHeight)),
                      sqrt(maxPixels / max(1.0, rawWidth * rawHeight)))
        func align8(_ value: CGFloat) -> Int { max(16, Int((value / 8).rounded()) * 8) }
        let width = align8(rawWidth * fit)
        let height = align8(rawHeight * fit)
        let virtualDPI = max(160, min(1200, Int((CGFloat(dpi) * fit).rounded())))
        return VirtualDisplaySpec(size: AppResolution(width: width, height: height)!, dpi: virtualDPI)
    }

    /// Fixed 16:10 high-DPI tablet display (~960×600 dp, hitting sw600dp / w840dp
    /// breakpoints at 1:1 Android dp to macOS points inside the 960×600 window).
    var tabletDisplay: VirtualDisplaySpec {
        if dpi >= 440 {
            return VirtualDisplaySpec(size: AppResolution(width: 2560, height: 1600)!, dpi: 420)
        }
        return VirtualDisplaySpec(size: AppResolution(width: 1920, height: 1200)!, dpi: 320)
    }

    /// Virtual display spec for native HiDPI `--flex-display` (scrcpy sends physical
    /// backing pixels on resize, so initial pixel size and density match `backingScale`).
    func hiDPIFlexDisplay(forWindow window: AppResolution, backingScale: CGFloat) -> VirtualDisplaySpec {
        let scale = max(1.0, backingScale)
        func align8(_ value: CGFloat) -> Int { max(16, Int((value / 8).rounded()) * 8) }
        let width = align8(CGFloat(window.width) * scale)
        let height = align8(CGFloat(window.height) * scale)
        let virtualDPI = max(160, min(640, Int((160.0 * scale).rounded())))
        return VirtualDisplaySpec(size: AppResolution(width: width, height: height)!, dpi: virtualDPI)
    }
}

struct FlexibleDisplayGeometry {
    static let fallbackWindow = AppResolution(width: 400, height: 840)!

    static func initialWindowSize(remembered: AppResolution?, defaultWindow: AppResolution) -> AppResolution {
        guard let remembered else { return defaultWindow }
        let minimum = min(defaultWindow.width, defaultWindow.height, 280)
        return min(remembered.width, remembered.height) >= minimum ? remembered : defaultWindow
    }

    /// Re-creating the virtual display is only needed when the window's aspect ratio
    /// changes noticeably or crosses a major layout size threshold; pure proportional
    /// scaling already has 2×–3× Retina source pixels and needs no flicker.
    static func shouldReapplyDisplay(from oldWindow: AppResolution, to newWindow: AppResolution) -> Bool {
        if (oldWindow.width > oldWindow.height) != (newWindow.width > newWindow.height) { return true }
        let oldRatio = Double(oldWindow.width) / Double(oldWindow.height)
        let newRatio = Double(newWindow.width) / Double(newWindow.height)
        if abs(newRatio - oldRatio) / max(oldRatio, newRatio) >= 0.10 { return true }
        let oldTablet = min(oldWindow.width, oldWindow.height) >= 600 || max(oldWindow.width, oldWindow.height) >= 840
        let newTablet = min(newWindow.width, newWindow.height) >= 600 || max(newWindow.width, newWindow.height) >= 840
        if oldTablet != newTablet { return true }
        let widthDelta = abs(Double(newWindow.width - oldWindow.width)) / Double(max(1, oldWindow.width))
        let heightDelta = abs(Double(newWindow.height - oldWindow.height)) / Double(max(1, oldWindow.height))
        return max(newWindow.width, newWindow.height) >= 560 && max(widthDelta, heightDelta) >= 0.30
    }
}

final class ScreenMirror {
    enum Target: Hashable { case screen, app(String) }

    struct AppDisplayReset: Equatable {
        let profileID: UUID
        let package: String
        let resetsAspectRatio: Bool
        fileprivate let sessionID: UUID
    }

    enum CaptureReply: Equatable {
        case screenshotOK(id: UInt64, path: String)
        case screenshotError(id: UInt64, reason: String)
        case recordingStarted(id: UInt64, path: String)
        case recordingPaused(id: UInt64)
        case recordingResumed(id: UInt64)
        case recordingStopped(id: UInt64, path: String)
        case recordingError(id: UInt64, reason: String)

        static func parse(_ line: String) -> Self? {
            let prefix = "PANEO_CAPTURE:"
            guard line.hasPrefix(prefix) else { return nil }
            let rest = line.dropFirst(prefix.count)
            guard let firstSpace = rest.firstIndex(of: " ") else { return nil }
            let tag = rest[..<firstSpace]
            let afterTag = rest[rest.index(after: firstSpace)...]
            let idSlice: Substring
            let detail: String?
            if let secondSpace = afterTag.firstIndex(of: " ") {
                idSlice = afterTag[..<secondSpace]
                detail = String(afterTag[afterTag.index(after: secondSpace)...])
            } else {
                idSlice = afterTag
                detail = nil
            }
            guard let id = UInt64(idSlice) else { return nil }
            switch tag {
            case "SCREENSHOT_OK":
                guard let path = detail, !path.isEmpty else { return nil }
                return .screenshotOK(id: id, path: path)
            case "SCREENSHOT_ERR":
                return .screenshotError(id: id, reason: detail ?? "unknown")
            case "REC_STARTED":
                guard let path = detail, !path.isEmpty else { return nil }
                return .recordingStarted(id: id, path: path)
            case "REC_PAUSED":
                return .recordingPaused(id: id)
            case "REC_RESUMED":
                return .recordingResumed(id: id)
            case "REC_STOPPED":
                guard let path = detail, !path.isEmpty else { return nil }
                return .recordingStopped(id: id, path: path)
            case "REC_ERR":
                return .recordingError(id: id, reason: detail ?? "unknown")
            default:
                return nil
            }
        }
    }

    private struct PhonePower: Equatable {
        var keepActive = false
        var screenOff = false
    }

    private struct PendingScreenshot {
        let tempURL: URL
        let finalURL: URL
        let copyToClipboard: Bool
        let windowID: CGWindowID?
    }

    private final class LiveRecording {
        enum Phase { case starting, recording, paused, stopping }
        let reqID: UInt64
        let url: URL
        let revealInFinder: Bool
        let windowID: CGWindowID?
        var phase: Phase = .starting
        var timer = ProjectionRecordingTimer()
        var uiTimer: Timer?

        init(reqID: UInt64, url: URL, revealInFinder: Bool, windowID: CGWindowID?) {
            self.reqID = reqID
            self.url = url
            self.revealInFinder = revealInFinder
            self.windowID = windowID
        }
    }

    private final class Session {
        let id = UUID()
        let process = Process()
        let serial: String
        let scrcpy: String
        let adb: String
        let forwardsAudio: Bool
        let wantsAudio: Bool
        let supportsHeadlessAudio: Bool
        var supportsLiveCapture = false
        var autoStartLiveRecording = false
        var autoRecordVideoSettings: VideoSettings?
        var controlPipe: Pipe?
        var nextCaptureRequestID: UInt64 = 1
        var pendingScreenshots: [UInt64: PendingScreenshot] = [:]
        var liveRecording: LiveRecording?
        var stopRequested = false
        var recordingURL: URL?
        var recordingCompleted = false
        var needsStandaloneAudio = false
        var power = PhonePower()
        var startupFinished: (() -> Void)?
        var startupTimedOut = false
        var profileID: UUID?
        var flexDisplay = false
        var nativeFlexDisplay = false
        var isReplacement = false
        var promoting = false
        var superseded = false
        var needsAudioRelayOnExit = false
        var lockLandscapeOrientation = false
        var appliedOrientationLock = false
        var virtualDisplayID: Int?
        var activeFlexWindow: AppResolution?
        var savedResolution: AppResolution?
        var resettingDisplay = false
        var pendingResize: (size: AppResolution, placement: ScreenWindowPlacement?)?
        var restartAtDefault: ((@escaping () -> Void) -> (ok: Bool, message: String))?
        var restartAtSize: ((AppResolution, ScreenWindowPlacement?) -> (ok: Bool, message: String))?
        var startReplacement: ((AppResolution, ScreenWindowPlacement?, Bool) -> (ok: Bool, message: String))?
        var screenWindowTracker: ScreenWindowSizeTracker?
        var titleBarControls: ProjectionTitleBarControls?

        var isLiveRecordingActive: Bool { liveRecording != nil }

        init(serial: String, scrcpy: String, adb: String, forwardsAudio: Bool,
             wantsAudio: Bool = false, supportsHeadlessAudio: Bool = false) {
            self.serial = serial
            self.scrcpy = scrcpy
            self.adb = adb
            self.forwardsAudio = forwardsAudio
            self.wantsAudio = wantsAudio
            self.supportsHeadlessAudio = supportsHeadlessAudio
        }
    }

    /// scrcpy logs to C stdout, which is block-buffered on a pipe. Use a PTY for app sessions so
    /// startup and resize events arrive while scrcpy is still running, without changing its PID.
    private final class ProcessOutput {
        let writer: FileHandle
        let usesPTY: Bool
        private let queue = DispatchQueue(label: "paneo.scrcpy-output")
        private let source: DispatchSourceRead
        private let descriptor: Int32
        private let receive: (String) -> Void
        private var line = Data()
        private var discardLine = false

        init?(lineBuffered: Bool, receive: @escaping (String) -> Void) {
            var reader: Int32 = -1
            var output: Int32 = -1
            let usesPTY = lineBuffered && openpty(&reader, &output, nil, nil, nil) == 0
            if !usesPTY {
                var pair: [Int32] = [-1, -1]
                guard Darwin.pipe(&pair) == 0 else { return nil }
                reader = pair[0]
                output = pair[1]
            } else {
                // Avoid the terminal translating the child's newlines; still keep isatty true.
                var settings = termios()
                if tcgetattr(output, &settings) == 0 {
                    settings.c_oflag &= ~tcflag_t(OPOST)
                    _ = tcsetattr(output, TCSANOW, &settings)
                }
            }
            guard fcntl(reader, F_SETFL, O_NONBLOCK) != -1,
                  fcntl(reader, F_SETFD, FD_CLOEXEC) != -1,
                  fcntl(output, F_SETFD, FD_CLOEXEC) != -1 else {
                Darwin.close(reader)
                Darwin.close(output)
                return nil
            }
            self.usesPTY = usesPTY
            descriptor = reader
            writer = FileHandle(fileDescriptor: output, closeOnDealloc: true)
            self.receive = receive
            source = DispatchSource.makeReadSource(fileDescriptor: reader, queue: queue)
            source.setEventHandler { [weak self] in self?.drain() }
            source.setCancelHandler { Darwin.close(reader) }
            source.activate()
        }

        private func drain() {
            guard !source.isCancelled else { return }
            var buffer = [UInt8](repeating: 0, count: 4096)
            while true {
                let count = Darwin.read(descriptor, &buffer, buffer.count)
                if count > 0 {
                    for byte in buffer.prefix(count) {
                        if byte == 10 { emitLine() }
                        else if !discardLine {
                            if line.count < 8192 { line.append(byte) }
                            else { line.removeAll(keepingCapacity: true); discardLine = true }
                        }
                    }
                } else if count < 0 && errno == EINTR {
                    continue
                } else {
                    // Darwin PTYs can report EIO rather than EOF when the last slave closes.
                    if count == 0 || errno != EAGAIN { source.cancel() }
                    return
                }
            }
        }

        private func emitLine() {
            if !discardLine && !line.isEmpty {
                if line.last == 13 { line.removeLast() } // PTYs use CRLF by default.
                receive(String(decoding: line, as: UTF8.self))
            }
            line.removeAll(keepingCapacity: true)
            discardLine = false
        }

        func finish(_ completion: @escaping () -> Void) {
            queue.async {
                self.drain()
                self.emitLine()
                self.source.cancel()
                // Queue the exit after all the line data, including anything flushed just before exit.
                DispatchQueue.main.async { completion() }
            }
        }
    }

    // Session state and callbacks belong to the main queue.
    private var sessions: [Target: Session] = [:]
    private var replacingSessions: [Target: Session] = [:]
    private var retiringSessions: [UUID: Session] = [:]
    private var audioRelays: [String: Session] = [:]
    private var manualScreenOff = Set<String>()
    var onScreenOffFailed: () -> Void = {}
    private var keepAwakeSessions: [String: Session] = [:]
    private var pendingAudioRelays: [String: (scrcpy: String, adb: String)] = [:]
    private var pendingAppReset: (target: Target, start: () -> Void)?
    var onExit: (Target, Int32, Bool) -> Void = { _, _, _ in }
    var onAppLaunchError: (String, String) -> Void = { _, _ in }
    var onAppStartupTimeout: (UUID?, String) -> Void = { _, _ in }
    private let appStartupTimeout: TimeInterval
    var onAppResolutionChange: (UUID, String, AppResolution?) -> Void = { _, _, _ in }
    var onAppDisplayResetRequested: (AppDisplayReset) -> Void = { _ in }
    var onCaptureCompleted: (CaptureResult, CGWindowID?) -> Void = { _, _ in }
    var onCaptureFailed: (String, String) -> Void = { _, _ in }

    init(appStartupTimeout: TimeInterval = 15) {
        self.appStartupTimeout = appStartupTimeout
    }

    private var allSessions: [Session] {
        Array(sessions.values) + Array(replacingSessions.values)
            + Array(retiringSessions.values) + Array(audioRelays.values) + Array(keepAwakeSessions.values)
    }

    private var hasSessionStartingUp: Bool {
        allSessions.contains { $0.startupFinished != nil }
    }

    private func isTrackedSession(_ session: Session, for target: Target) -> Bool {
        sessions[target] === session || replacingSessions[target] === session
    }

    private func hasActiveAudioForwarder(for serial: String) -> Bool {
        allSessions.contains { $0.serial == serial && $0.forwardsAudio && $0.process.isRunning && !$0.stopRequested }
    }

    var isRunning: Bool { isRunning(.screen) }
    func isRunning(_ target: Target) -> Bool {
        guard let session = sessions[target] else { return false }
        return session.process.isRunning && !session.stopRequested
    }
    var hasActiveSessions: Bool { allSessions.contains { $0.process.isRunning } }
    var activeTargets: [Target] {
        sessions.compactMap { target, session in
            session.process.isRunning && !session.stopRequested ? target : nil
        }.sorted { lhs, rhs in
            switch (lhs, rhs) {
            case (.screen, .app): return true
            case (.app, .screen): return false
            case (.app(let a), .app(let b)): return a < b
            case (.screen, .screen): return false
            }
        }
    }

    @discardableResult
    func focus(_ target: Target) -> Bool {
        guard isRunning(target), let session = sessions[target] else { return false }
        activateWindow(for: target, session: session, until: .now() + 2)
        return true
    }

    var isRecording: Bool {
        sessions.values.contains { session in
            session.process.isRunning && !session.stopRequested
                && (session.recordingURL != nil || session.isLiveRecordingActive)
        }
    }

    // MARK: scrcpy 찾기

    static func bundledScrcpyURL(in bundleURL: URL = Bundle.main.bundleURL) -> URL {
        bundleURL.appendingPathComponent("Contents/Helpers/scrcpy/scrcpy")
    }

    static func bundledServerURL(for scrcpyPath: String) -> URL? {
        let dir = URL(fileURLWithPath: scrcpyPath).resolvingSymlinksInPath().deletingLastPathComponent()
        let candidates = [
            dir.appendingPathComponent("scrcpy-server"),
            dir.deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("Resources/scrcpy/scrcpy-server"),
        ]
        return candidates.first { FileManager.default.isReadableFile(atPath: $0.path) }
    }

    static func scrcpyMetadata(for scrcpyPath: String) -> (hiDPIFlex: Bool, arch: String?, shortcutMapping: Bool, liveCapture: Bool)? {
        let dir = URL(fileURLWithPath: scrcpyPath).resolvingSymlinksInPath().deletingLastPathComponent()
        let candidates = [
            dir.appendingPathComponent("paneo-scrcpy.json"),
            dir.deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("Resources/scrcpy/paneo-scrcpy.json"),
        ]
        guard let meta = candidates.first(where: { FileManager.default.isReadableFile(atPath: $0.path) }),
              let data = try? Data(contentsOf: meta),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return (json["hiDPIFlex"] as? Bool ?? false, json["arch"] as? String,
                json["shortcutMapping"] as? Int == 1, json["liveCapture"] as? Int == 1)
    }

    private static var currentArch: String {
        #if arch(arm64)
        return "arm64"
        #elseif arch(x86_64)
        return "x86_64"
        #else
        return ""
        #endif
    }

    static func findScrcpy(env: [String: String] = ProcessInfo.processInfo.environment,
                           bundleURL: URL = Bundle.main.bundleURL) -> String? {
        var paths: [String] = []
        if let override = env["SCRCPY"], !override.isEmpty { paths.append(override) }
        let bundled = bundledScrcpyURL(in: bundleURL).path
        if FileManager.default.isExecutableFile(atPath: bundled) {
            let arch = scrcpyMetadata(for: bundled)?.arch
            if arch == nil || arch == currentArch || arch == "universal" {
                paths.append(bundled)
            }
        }
        paths += ["/opt/homebrew/bin", "/usr/local/bin", "/opt/local/bin"].map { $0 + "/scrcpy" }
        return paths.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    static func scrcpyEnvironment(for scrcpy: String, adb: String,
                                  base: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
        var env = base
        env.merge(Reviver.clientEnvironment) { _, new in new }
        env["ADB"] = adb
        // Never inherit mappings from the shell or send them to an unsupported engine.
        env[ProjectionShortcutStore.environmentKey] = scrcpyMetadata(for: scrcpy)?.shortcutMapping == true
            ? ProjectionShortcutStore().wireValue : nil
        env["PATH"] = (scrcpy as NSString).deletingLastPathComponent + ":" + (env["PATH"] ?? "/usr/bin:/bin")
        if let server = bundledServerURL(for: scrcpy) {
            env["SCRCPY_SERVER_PATH"] = server.path
        }
        return env
    }

    static var isInstalled: Bool { findScrcpy() != nil }

    static func brewPath() -> String? {
        ["/opt/homebrew/bin/brew", "/usr/local/bin/brew"].first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// Homebrew로 scrcpy 설치 (수 분 걸릴 수 있음). 끝나면 done(오류 메시지 또는 nil)
    static func installWithBrew(done: @escaping (String?) -> Void) {
        guard let brew = brewPath() else { done(L("Homebrew is not installed.")); return }
        DispatchQueue.global().async {
            log(L("Installing scrcpy (brew)"))
            let r = run(brew, ["install", "scrcpy"], env: ["HOMEBREW_NO_AUTO_UPDATE": "1"], timeout: 900)
            let ok = isInstalled
            log((ok ? L("scrcpy installed") : L("scrcpy install failed: ") + String(r.out.suffix(300))))
            done(ok ? nil : L("Couldn't install (code ") + "\(r.code)). " + String(r.out.suffix(200)))
        }
    }

    // MARK: 실행 · 중지

    struct AppLaunchSupport {
        let canLaunch: Bool
        let supportsFlexDisplay: Bool
        let supportsHiDPIFlex: Bool
        let iconOption: IconOption?
        fileprivate let supportsUnlockingAspectRatio: Bool
        fileprivate let supportsDisablingTerminalTitle: Bool
        fileprivate let supportsRenderFit: Bool
        fileprivate let supportsHeadlessAudio: Bool
        fileprivate let supportsKeepActive: Bool

        init(help: String, exitCode: Int32, hiDPIFlex: Bool = false) {
            let flags = Set(help.split(whereSeparator: \.isNewline).compactMap { line -> Substring? in
                let words = line.split(whereSeparator: \.isWhitespace)
                guard let first = words.first else { return nil }
                // Options may share their line with a short name (e.g. "-x, --flex-display").
                let flag = first.hasPrefix("-") && first.hasSuffix(",") ? words.dropFirst().first : first
                return flag?.prefix(while: { $0 != "[" && $0 != "=" })
            })
            let canLaunch = exitCode == 0 && flags.contains("--new-display") && flags.contains("--start-app")
                && flags.contains("--no-vd-system-decorations")
            self.canLaunch = canLaunch
            supportsFlexDisplay = canLaunch && flags.contains("--flex-display")
            supportsHiDPIFlex = supportsFlexDisplay && hiDPIFlex
            supportsUnlockingAspectRatio = flags.contains("--no-window-aspect-ratio-lock")
            supportsDisablingTerminalTitle = flags.contains("--no-terminal-title")
            supportsRenderFit = exitCode == 0 && flags.contains("--render-fit")
            supportsHeadlessAudio = exitCode == 0 && flags.contains("--no-video")
                && flags.contains("--no-window") && flags.contains("--no-control")
            supportsKeepActive = exitCode == 0 && flags.contains("--keep-active")
            iconOption = exitCode == 0 ? IconOption.allCases.first { flags.contains(Substring($0.rawValue)) } : nil
        }
    }

    enum IconOption: String, CaseIterable {
        case directory = "SCRCPY_ICON_DIR"
        case file = "SCRCPY_ICON_PATH"
    }

    static func appLaunchSupport(_ scrcpy: String) -> AppLaunchSupport {
        let help = run(scrcpy, ["--help"], timeout: 5)
        let hiDPI = scrcpyMetadata(for: scrcpy)?.hiDPIFlex == true
        return AppLaunchSupport(help: help.out, exitCode: help.code, hiDPIFlex: hiDPI)
    }

    /// Find the artwork in image pixel coordinates (origin at the top left).
    private static func iconArtworkBounds(_ image: CGImage) -> CGRect? {
        let width = image.width, height = image.height
        guard let bitmap = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                     bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                     bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
              let data = bitmap.data else { return nil }
        bitmap.setBlendMode(.copy)
        bitmap.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let stride = bitmap.bytesPerRow
        let pixels = data.bindMemory(to: UInt8.self, capacity: stride * height)
        func bounds(atLeast threshold: UInt8) -> CGRect? {
            var minX = width, minY = height, maxX = -1, maxY = -1
            for y in 0..<height {
                for x in 0..<width where pixels[y * stride + x * 4 + 3] >= threshold {
                    minX = min(minX, x)
                    minY = min(minY, y)
                    maxX = max(maxX, x)
                    maxY = y
                }
            }
            guard maxX >= minX, maxY >= minY else { return nil }
            return CGRect(x: minX, y: minY, width: maxX - minX + 1, height: maxY - minY + 1)
        }
        // Ignore faint shadows when sizing, but support artwork that is entirely translucent.
        return bounds(atLeast: 128) ?? bounds(atLeast: 1)
    }

    private static func prepareIconDirectory(from iconURL: URL, option: IconOption?, target: Target) -> URL? {
        guard let icon = try? Data(contentsOf: iconURL) else { return nil }
        // Android icons need the shortcut mask and Dock grid. Paneo already has both.
        let isScreen = target == .screen
        let iconData = isScreen ? icon : AndroidAppIcons.roundedForMac(icon)
        guard let source = CGImageSourceCreateWithData(iconData as CFData, nil) else { return nil }
        let size = 256
        let index = isScreen ? (0..<CGImageSourceGetCount(source)).first { index in
            let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [String: Any]
            return properties?[kCGImagePropertyPixelWidth as String] as? Int == size
        } ?? 0 : 0
        guard let image = CGImageSourceCreateImageAtIndex(source, index, nil) else { return nil }
        let space = image.colorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? CGColorSpaceCreateDeviceRGB()
        guard let canvas = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8,
                                     bytesPerRow: 0, space: space,
                                     bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let bounds = CGRect(x: 0, y: 0, width: size, height: size)
        canvas.clear(bounds)
        canvas.interpolationQuality = .high
        if isScreen {
            canvas.draw(image, in: bounds)
        } else {
            // scrcpy supplies a finished raster to the Dock; fit Android artwork into the macOS icon grid.
            let inset = CGFloat(size) * 100 / 1024
            let grid = bounds.insetBy(dx: inset, dy: inset)
            let sourceBounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
            let artwork = iconArtworkBounds(image) ?? sourceBounds
            let scale = min(grid.width / artwork.width, grid.height / artwork.height)
            let fittedWidth = artwork.width * scale, fittedHeight = artwork.height * scale
            let fitted = CGRect(x: grid.midX - fittedWidth / 2, y: grid.midY - fittedHeight / 2,
                                width: fittedWidth, height: fittedHeight)
            // Keep a little of the original antialiasing without drawing distant faint pixels.
            canvas.clip(to: fitted.insetBy(dx: -2, dy: -2))
            // The alpha mask uses top-left pixel coordinates; Quartz draws from the bottom left.
            canvas.draw(image, in: CGRect(x: fitted.minX - artwork.minX * scale,
                                          y: fitted.minY - (sourceBounds.height - artwork.maxY) * scale,
                                          width: sourceBounds.width * scale, height: sourceBounds.height * scale))
        }
        let png = NSMutableData()
        guard let dockIcon = canvas.makeImage(),
              let destination = CGImageDestinationCreateWithData(png, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, dockIcon, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }

        let files = FileManager.default
        let directory = files.temporaryDirectory.appendingPathComponent("paneo-mirror-icon-\(UUID())", isDirectory: true)
        do {
            try files.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        } catch { return nil }
        do {
            try png.write(to: directory.appendingPathComponent("scrcpy.png"), options: .withoutOverwriting)
            // Newer scrcpy can switch the app icon when the device disconnects. Keep this app identifiable.
            if option == .directory {
                try png.write(to: directory.appendingPathComponent("disconnected.png"), options: .withoutOverwriting)
            }
            return directory
        } catch {
            try? files.removeItem(at: directory)
            return nil
        }
    }

    private static func prepareDockExecutable(_ scrcpy: URL, in directory: URL, target: Target, title: String) -> URL? {
        let identifier: String
        switch target {
        case .screen: identifier = "screen"
        case .app(let package):
            guard AndroidAppLaunch.isValidPackage(package) else { return nil }
            identifier = package.replacingOccurrences(of: "_", with: "-")
        }
        let bundle = directory.appendingPathComponent("Projection.app", isDirectory: true)
        let contents = bundle.appendingPathComponent("Contents", isDirectory: true)
        let binaries = contents.appendingPathComponent("MacOS", isDirectory: true)
        let resources = contents.appendingPathComponent("Resources", isDirectory: true)
        let executable = binaries.appendingPathComponent("scrcpy")
        let info = ["CFBundleIdentifier": "io.github.0xlic.phone-plus.projection.\(identifier)",
                    "CFBundleName": title, "CFBundleDisplayName": title,
                    "CFBundleExecutable": "scrcpy", "CFBundlePackageType": "APPL", "CFBundleVersion": "2",
                    "CFBundleIconFile": "scrcpy.png"]
        do {
            let files = FileManager.default
            try files.createDirectory(at: binaries, withIntermediateDirectories: true)
            try files.createDirectory(at: resources, withIntermediateDirectories: false)
            // LaunchServices can resolve the bundle icon before SDL applies the window icon.
            try files.copyItem(at: directory.appendingPathComponent("scrcpy.png"),
                               to: resources.appendingPathComponent("scrcpy.png"))
            // Use the installed executable directly; keep its signature, dependencies and resolved resource paths.
            try files.createSymbolicLink(at: executable, withDestinationURL: scrcpy)
            let plist = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            try plist.write(to: contents.appendingPathComponent("Info.plist"))
            return executable
        } catch { return nil }
    }

    /// 무선 기기(serial)로 scrcpy를 띄운다. adb는 앱이 찾은 것을 그대로 쓴다.
    func start(_ target: Target, scrcpy: String, adb: String, serial: String, title: String,
               preferences: MirrorPreferences, video: VideoSettings = VideoSettings(),
               profileID: UUID? = nil, appLaunchSupport: AppLaunchSupport? = nil,
               appResolution: AppResolution? = nil, appDisplayMode: AppDisplayMode = .phone,
               phoneMetrics: PhoneDisplayMetrics? = nil, defaultFlexWindow: AppResolution? = nil,
               windowPlacement: ScreenWindowPlacement? = nil, backingScale: CGFloat = 2,
               appIcon: (url: URL?, option: IconOption?)? = nil, fallbackIconURL: URL? = paneoIconURL,
               screenWindowSize: ScreenWindowSize? = nil,
               onScreenWindowSizeChanged: ((ScreenWindowSize) -> Void)? = nil,
               onStartupFinished: @escaping () -> Void) -> (ok: Bool, message: String) {
        launch(target, scrcpy: scrcpy, adb: adb, serial: serial, title: title, preferences: preferences, video: video,
               profileID: profileID, appLaunchSupport: appLaunchSupport, appResolution: appResolution,
               appDisplayMode: appDisplayMode, phoneMetrics: phoneMetrics, defaultFlexWindow: defaultFlexWindow,
               windowPlacement: windowPlacement, backingScale: backingScale,
               appIcon: appIcon, fallbackIconURL: fallbackIconURL,
               screenWindowSize: screenWindowSize, onScreenWindowSizeChanged: onScreenWindowSizeChanged,
               asReplacement: false, forceNoAudio: false, onStartupFinished: onStartupFinished)
    }

    private func launch(_ target: Target, scrcpy: String, adb: String, serial: String, title: String,
                        preferences: MirrorPreferences, video: VideoSettings,
                        profileID: UUID?, appLaunchSupport: AppLaunchSupport?,
                        appResolution: AppResolution?, appDisplayMode: AppDisplayMode,
                        phoneMetrics: PhoneDisplayMetrics?, defaultFlexWindow: AppResolution?,
                        windowPlacement: ScreenWindowPlacement?, backingScale: CGFloat,
                        appIcon: (url: URL?, option: IconOption?)?, fallbackIconURL: URL?,
                        screenWindowSize: ScreenWindowSize?,
                        onScreenWindowSizeChanged: ((ScreenWindowSize) -> Void)?,
                        asReplacement: Bool, forceNoAudio: Bool,
                        onStartupFinished: @escaping () -> Void) -> (ok: Bool, message: String) {
        if asReplacement {
            guard isRunning(target), replacingSessions[target] == nil, pendingAppReset == nil else {
                DispatchQueue.main.async(execute: onStartupFinished)
                return (false, "")
            }
        } else {
            guard !isRunning(target), pendingAppReset?.target != target else {
                DispatchQueue.main.async(execute: onStartupFinished)
                return (true, "")
            }
        }
        let usesPhysicalPixels = appLaunchSupport?.supportsHiDPIFlex == true
        let pixelScale = usesPhysicalPixels ? max(1.0, backingScale) : 1.0
        func windowSizeArgs(_ width: Int, _ height: Int) -> [String] {
            let scaledW = max(1, min(Int(UInt16.max), Int((CGFloat(width) * pixelScale).rounded())))
            let scaledH = max(1, min(Int(UInt16.max), Int((CGFloat(height) * pixelScale).rounded())))
            return ["--window-width=\(scaledW)", "--window-height=\(scaledH)"]
        }
        // Native HiDPI --flex-display resizes the virtual display in-place with physical Retina
        // pixels; older scrcpy builds fall back to decoupled high-DPI + overlapping hot-swap.
        let nativeFlexDisplay = target != .screen && appDisplayMode == .flexible && usesPhysicalPixels
        let flexDisplay = target != .screen && appDisplayMode == .flexible &&
            (nativeFlexDisplay || appLaunchSupport?.supportsUnlockingAspectRatio == true)
        var args = ["-s", serial, "--window-title=\(title)"] + video.arguments(for: preferences)
        let preventAutoLock = preferences.preventAutoLock && appLaunchSupport?.supportsKeepActive == true
        if preferences.alwaysOnTop { args.append("--always-on-top") }
        let supportsLiveCapture = Self.scrcpyMetadata(for: scrcpy)?.liveCapture == true
        let recording = target == .screen && preferences.record
        let legacyCLIRecording = recording && !supportsLiveCapture
        let recordsAudio = recording && video.recordAudio
        let needsStandaloneAudio = legacyCLIRecording && !recordsAudio && preferences.audio
        let supportsHeadlessAudio = appLaunchSupport?.supportsHeadlessAudio == true
        if needsStandaloneAudio && !supportsHeadlessAudio {
            return (false, L("This version of scrcpy can’t play phone audio while making a silent recording."))
        }
        // scrcpy captures device-wide audio, not just the audio of a virtual display.
        let forwardsAudio = !needsStandaloneAudio && !forceNoAudio && preferences.audio && !hasActiveAudioForwarder(for: serial)
        if !forwardsAudio { args.append(recordsAudio ? "--no-audio-playback" : "--no-audio") }
        var activeFlexWindow: AppResolution?
        var lockLandscapeOrientation = false
        var recordingURL: URL?
        switch target {
        case .screen:
            args.append("--keyboard=uhid")   // HID 키보드: 한글 입력 호환
            if let screenWindowSize { args += windowSizeArgs(screenWindowSize.width, screenWindowSize.height) }
            if !preventAutoLock && preferences.turnScreenOff { args.append("--turn-screen-off") }
            if keepAwakeSessions[serial]?.power.screenOff == true {
                args.append("--no-power-on")
            }
            if recording {
                switch Self.prepareWritableFolder(video.recordingsFolder, defaultFolder: VideoSettings.defaultRecordingsFolder) {
                case .success(let folder):
                    if legacyCLIRecording {
                        let file = Self.timestampedFile(in: folder, ext: "mp4")
                        recordingURL = file
                        args.append("--record=\(file.path)")
                    }
                case .failure(let error):
                    return (false, error.message)
                }
            }
        case .app(let package):
            // The default SDK keyboard targets this virtual display, unlike UHID on older Android releases.
            // Keep the wallpaper service off the virtual display; it can disrupt the phone's home wallpaper.
            if appDisplayMode == .tablet {
                // Use a high-DPI 16:10 display (~960×600 dp, hitting sw600dp / w840dp
                // breakpoints at 1:1 Android dp to macOS points) and lock the virtual
                // display to landscape once created, just like a physical Android tablet.
                let spec = (phoneMetrics ?? PhoneDisplayMetrics.fallback).tabletDisplay
                args += ["--new-display=\(spec.scrcpyValue)"] + windowSizeArgs(960, 600)
                if appLaunchSupport?.supportsRenderFit == true { args.append("--render-fit=letterbox") }
                lockLandscapeOrientation = true
            } else if nativeFlexDisplay {
                // Bundled HiDPI scrcpy reports Retina physical pixels on resize, so Android's
                // VirtualDisplay resizes smoothly in-place with zero process restarts.
                let metrics = phoneMetrics ?? PhoneDisplayMetrics.fallback
                let defaultWindow = defaultFlexWindow ?? FlexibleDisplayGeometry.fallbackWindow
                let initialWindow = FlexibleDisplayGeometry.initialWindowSize(remembered: appResolution,
                                                                              defaultWindow: defaultWindow)
                let spec = metrics.hiDPIFlexDisplay(forWindow: initialWindow, backingScale: backingScale)
                activeFlexWindow = initialWindow
                lockLandscapeOrientation = initialWindow.width > initialWindow.height
                args += ["--new-display=\(spec.scrcpyValue)", "--flex-display"]
                if let windowPlacement { args += windowPlacement.scrcpyArguments }
                if appLaunchSupport?.supportsUnlockingAspectRatio == true { args.append("--no-window-aspect-ratio-lock") }
                if appLaunchSupport?.supportsDisablingTerminalTitle == true { args.append("--no-terminal-title") }
                if appLaunchSupport?.supportsRenderFit == true { args.append("--render-fit=letterbox") }
            } else if flexDisplay {
                // Keep the Android virtual display decoupled from 1× macOS logical points:
                // older scrcpy --flex-display sends logical points as pixels and forces low DPIs.
                let metrics = phoneMetrics ?? PhoneDisplayMetrics.fallback
                let defaultWindow = defaultFlexWindow ?? FlexibleDisplayGeometry.fallbackWindow
                let initialWindow = FlexibleDisplayGeometry.initialWindowSize(remembered: appResolution,
                                                                              defaultWindow: defaultWindow)
                let spec = metrics.virtualDisplay(forWindow: initialWindow)
                activeFlexWindow = initialWindow
                lockLandscapeOrientation = initialWindow.width > initialWindow.height
                args += ["--new-display=\(spec.scrcpyValue)",
                         "--window-width=\(initialWindow.width)", "--window-height=\(initialWindow.height)"]
                if let windowPlacement { args += windowPlacement.scrcpyArguments }
                args.append("--no-window-aspect-ratio-lock")
                if appLaunchSupport?.supportsRenderFit == true { args.append("--render-fit=letterbox") }
            } else {
                // Follow the main display's native size and density. Do not reuse a flex
                // resolution or let window dimensions reduce the video to logical points.
                args.append("--new-display")
            }
            args += ["--no-vd-system-decorations", "--start-app=\(package)", "--no-power-on"]
        }

        let session = Session(serial: serial, scrcpy: scrcpy, adb: adb, forwardsAudio: forwardsAudio,
                              wantsAudio: preferences.audio,
                              supportsHeadlessAudio: supportsHeadlessAudio)
        session.supportsLiveCapture = supportsLiveCapture
        session.autoStartLiveRecording = recording && supportsLiveCapture
        session.autoRecordVideoSettings = recording && supportsLiveCapture ? video : nil
        session.recordingURL = recordingURL
        session.needsStandaloneAudio = needsStandaloneAudio
        session.power = PhonePower(keepActive: preventAutoLock, screenOff: preventAutoLock && preferences.turnScreenOff)
        session.startupFinished = onStartupFinished
        session.flexDisplay = flexDisplay
        session.nativeFlexDisplay = nativeFlexDisplay
        session.isReplacement = asReplacement
        session.lockLandscapeOrientation = lockLandscapeOrientation
        session.activeFlexWindow = activeFlexWindow
        session.profileID = profileID
        session.savedResolution = flexDisplay ? appResolution : nil
        if case .app = target, let profileID {
            session.restartAtDefault = { [weak self] done in
                guard let self else { return (false, "") }
                return self.start(target, scrcpy: scrcpy, adb: adb, serial: serial, title: title,
                                  preferences: preferences, video: video, profileID: profileID, appLaunchSupport: appLaunchSupport,
                                  appDisplayMode: appDisplayMode, phoneMetrics: phoneMetrics,
                                  defaultFlexWindow: defaultFlexWindow, backingScale: backingScale,
                                  appIcon: appIcon, fallbackIconURL: fallbackIconURL,
                                  onStartupFinished: done)
            }
        }
        if flexDisplay, let profileID {
            session.restartAtSize = { [weak self] newSize, placement in
                guard let self else { return (false, "") }
                return self.start(target, scrcpy: scrcpy, adb: adb, serial: serial, title: title,
                                  preferences: preferences, video: video, profileID: profileID, appLaunchSupport: appLaunchSupport,
                                  appResolution: newSize, appDisplayMode: .flexible, phoneMetrics: phoneMetrics,
                                  defaultFlexWindow: defaultFlexWindow, windowPlacement: placement,
                                  backingScale: backingScale, appIcon: appIcon, fallbackIconURL: fallbackIconURL,
                                  onStartupFinished: {})
            }
            session.startReplacement = { [weak self] newSize, placement, forceNoAudio in
                guard let self else { return (false, "") }
                return self.launch(target, scrcpy: scrcpy, adb: adb, serial: serial, title: title,
                                   preferences: preferences, video: video, profileID: profileID, appLaunchSupport: appLaunchSupport,
                                   appResolution: newSize, appDisplayMode: .flexible, phoneMetrics: phoneMetrics,
                                   defaultFlexWindow: defaultFlexWindow, windowPlacement: placement,
                                   backingScale: backingScale, appIcon: appIcon, fallbackIconURL: fallbackIconURL,
                                   screenWindowSize: nil, onScreenWindowSizeChanged: nil,
                                   asReplacement: true, forceNoAudio: forceNoAudio, onStartupFinished: {})
            }
        }
        let p = session.process
        p.executableURL = URL(fileURLWithPath: scrcpy)
        p.arguments = args
        // ADB: 앱의 adb를 쓰게 함 (서버 버전 불일치 방지). PATH/SCRCPY_SERVER_PATH: 내장 scrcpy-server 지정
        var env = Self.scrcpyEnvironment(for: scrcpy, adb: adb)
        if supportsLiveCapture {
            env["PANEO_CAPTURE_STDIN"] = "1"
            let controlPipe = Pipe()
            p.standardInput = controlPipe
            session.controlPipe = controlPipe
        }
        var iconDirectory: URL?
        if let appIcon, let directory = appIcon.url.flatMap({ Self.prepareIconDirectory(from: $0, option: appIcon.option, target: target) })
            ?? fallbackIconURL.flatMap({ Self.prepareIconDirectory(from: $0, option: appIcon.option, target: .screen) }) {
            iconDirectory = directory
            if let bundled = Self.prepareDockExecutable(URL(fileURLWithPath: scrcpy), in: directory,
                                                        target: target, title: title) {
                p.executableURL = bundled
            }
            if let option = appIcon.option {
                env[IconOption.directory.rawValue] = nil
                env[IconOption.file.rawValue] = nil
                env[option.rawValue] = option == .directory
                    ? directory.path : directory.appendingPathComponent("scrcpy.png").path
            }
        }
        p.environment = env
        let output = openLogForAppending(mirrorLogURL)
        try? output?.write(contentsOf: Data("\n===== \(Date()) scrcpy \(args.joined(separator: " "))\n".utf8))
        guard let processOutput = ProcessOutput(lineBuffered: target != .screen || needsStandaloneAudio || supportsLiveCapture, receive: { [weak self, weak session] line in
            try? output?.write(contentsOf: Data((line + "\n").utf8))
            DispatchQueue.main.async { [weak self, weak session] in
                guard let self, let session, self.isTrackedSession(session, for: target) else { return }
                self.handleOutput(line, from: session, target: target)
            }
        }) else {
            if let iconDirectory { try? FileManager.default.removeItem(at: iconDirectory) }
            return (false, L("Couldn't open the mirroring log."))
        }
        p.standardOutput = processOutput.writer; p.standardError = processOutput.writer
        p.terminationHandler = { [weak self, weak session, iconDirectory] proc in
            if let iconDirectory { try? FileManager.default.removeItem(at: iconDirectory) }
            let code = proc.terminationStatus
            processOutput.finish { [weak self, weak session] in
                if session?.recordingCompleted == true, let recordingURL,
                   let properties = try? recordingURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                   properties.isRegularFile == true, (properties.fileSize ?? 0) > 0 {
                    if video.revealRecording {
                        NSWorkspace.shared.activateFileViewerSelecting([recordingURL])
                    }
                    self?.deliverCompletedRecording(url: recordingURL, fallbackDuration: 0,
                                                    revealInFinder: false, windowID: nil)
                }
                guard let self, let session else { return }
                self.cleanupSessionCapture(session)
                if self.retiringSessions.removeValue(forKey: session.id) != nil {
                    let shouldStartRelay = session.needsAudioRelayOnExit
                    session.needsAudioRelayOnExit = false
                    if shouldStartRelay {
                        self.startAudioRelayIfNeeded(serial: session.serial, scrcpy: session.scrcpy, adb: session.adb)
                    } else {
                        self.reconcileAudioRelay(for: session.serial)
                    }
                    self.drainPendingWork()
                    return
                }
                if self.replacingSessions[target] === session {
                    self.replacingSessions.removeValue(forKey: target)
                    session.titleBarControls?.detach()
                    log(L("  Resize replacement ended, code ") + "\(code) · \(title)")
                    self.finishStartup(session)
                    return
                }
                guard self.sessions[target] === session else { return }
                session.screenWindowTracker?.finish()
                session.titleBarControls?.detach()
                self.sessions.removeValue(forKey: target)
                if let incoming = self.replacingSessions.removeValue(forKey: target) {
                    incoming.superseded = true
                    self.retiringSessions[incoming.id] = incoming
                    self.stopSession(incoming)
                }
                log(L("  Mirroring ended, code ") + "\(code) · \(title)")
                self.onExit(target, code, session.stopRequested)
                if session.startupTimedOut, case .app(let package) = target {
                    self.onAppStartupTimeout(session.profileID, package)
                }
                self.reconcileAudioRelay(for: session.serial)
                self.finishStartup(session)
            }
        }
        do { try p.run() } catch {
            if let iconDirectory { try? FileManager.default.removeItem(at: iconDirectory) }
            try? processOutput.writer.close()
            processOutput.finish {}
            log(L("  Failed to start scrcpy: ") + "\(error)")
            return (false, L("Couldn't start scrcpy: ") + error.localizedDescription)
        }
        try? processOutput.writer.close()
        if asReplacement {
            replacingSessions[target] = session
        } else {
            sessions[target] = session
            if needsStandaloneAudio { reconcileAudioRelay(for: serial) }
            if target == .screen, let onScreenWindowSizeChanged {
                session.screenWindowTracker = ScreenWindowSizeTracker(pid: p.processIdentifier, onChange: onScreenWindowSizeChanged)
            } else {
                attachFlexTrackerIfNeeded(to: session, target: target)
            }
        }
        // Without a PTY, the texture log may be buffered even after video is visible.
        // Keep the bounded startup handoff, but don't kill a possibly healthy session.
        let canDetectTimeout = target != .screen && processOutput.usesPTY
        let deadline = DispatchTime.now() + (target == .screen ? 8 : appStartupTimeout)
        if !asReplacement {
            activateWindow(for: target, session: session, until: deadline)
        }
        // scrcpy instances share the same remote server-jar path. Wait for startup (not for
        // the window to close) before letting another instance push its jar.
        DispatchQueue.main.asyncAfter(deadline: deadline) { [weak self, weak session] in
            guard let self, let session, self.isTrackedSession(session, for: target),
                  session.startupFinished != nil, !session.stopRequested else { return }
            if session.isReplacement {
                self.stopSession(session)
            } else if canDetectTimeout {
                guard session.process.isRunning else { return }
                // End the unsuccessful projection so Retry won't just focus a black window.
                session.startupTimedOut = true
                self.stopSession(session)
            } else {
                self.finishStartup(session)
            }
        }
        log(L("▶ Mirroring started pid ") + "\(p.processIdentifier) · \(serial) · \(scrcpy) · ADB=\(adb)")
        return (true, "")
    }

    private func attachFlexTrackerIfNeeded(to session: Session, target: Target) {
        guard session.flexDisplay, case .app = target, session.profileID != nil else { return }
        session.screenWindowTracker = ScreenWindowSizeTracker(pid: session.process.processIdentifier, settleDelay: 0.50) { [weak self, weak session] size, placement in
            guard let self, let session, self.sessions[target] === session,
                  let newSize = AppResolution(width: size.width, height: size.height) else { return }
            self.handleFlexWindowResize(target, size: newSize, placement: placement)
        }
    }

    func handleFlexWindowResize(_ target: Target, size newSize: AppResolution, placement: ScreenWindowPlacement? = nil) {
        guard case .app(let package) = target,
              let session = sessions[target], !session.resettingDisplay,
              let profileID = session.profileID else { return }
        if session.savedResolution != newSize {
            session.savedResolution = newSize
            onAppResolutionChange(profileID, package, newSize)
        }
        guard session.startupFinished == nil, !session.stopRequested, session.process.isRunning,
              !session.isLiveRecordingActive, pendingAppReset == nil else { return }
        if session.nativeFlexDisplay {
            let wantsLandscape = newSize.width > newSize.height
            if wantsLandscape != session.lockLandscapeOrientation {
                session.lockLandscapeOrientation = wantsLandscape
                if let displayID = session.virtualDisplayID {
                    applyDisplayOrientation(id: displayID, landscape: wantsLandscape, session: session)
                }
            }
            return
        }
        guard let currentWindow = session.activeFlexWindow,
              FlexibleDisplayGeometry.shouldReapplyDisplay(from: currentWindow, to: newSize) else { return }
        reapplyFlexDisplay(session, target: target, package: package, newSize: newSize, placement: placement)
    }

    private func onscreenWindow(for pid: pid_t) -> [String: Any]? {
        guard let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return nil }
        return windows.first(where: { window in
            guard window[kCGWindowOwnerPID as String] as? pid_t == pid,
                  let layer = window[kCGWindowLayer as String] as? CGWindowLevel else { return false }
            return layer == CGWindowLevelForKey(.normalWindow) || layer == CGWindowLevelForKey(.floatingWindow)
        })
    }

    private struct FolderError: Error {
        let message: String
    }

    private static func prepareWritableFolder(_ folder: URL, defaultFolder: URL, isScreenshot: Bool = false) -> Result<URL, FolderError> {
        let files = FileManager.default
        if folder == defaultFolder {
            try? files.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        var isDirectory: ObjCBool = false
        guard files.fileExists(atPath: folder.path, isDirectory: &isDirectory), isDirectory.boolValue,
              files.isWritableFile(atPath: folder.path) else {
            let message = isScreenshot
                ? L("The screenshots folder is unavailable or can’t be written to: {0}", folder.path)
                : L("The recordings folder is unavailable or can’t be written to: {0}", folder.path)
            return .failure(FolderError(message: message))
        }
        return .success(folder)
    }

    private static func timestampedFile(in folder: URL, ext: String) -> URL {
        let date = DateFormatter()
        date.locale = Locale(identifier: "en_US_POSIX")
        date.dateFormat = "yyyyMMdd-HHmmss-SSS"
        return folder.appendingPathComponent("\(appName) \(date.string(from: Date())).\(ext)")
    }

    private func attachTitleBarControlsIfNeeded(to session: Session, target: Target, windowID: CGWindowID) {
        guard session.titleBarControls == nil else { return }
        var onReset: (() -> Void)?
        if session.restartAtDefault != nil, case .app(let package) = target, let profileID = session.profileID {
            let context = AppDisplayReset(profileID: profileID, package: package,
                                          resetsAspectRatio: session.flexDisplay, sessionID: session.id)
            onReset = { [weak self] in self?.onAppDisplayResetRequested(context) }
        }
        let canScreenshot = session.supportsLiveCapture || target == .screen
        let canRecord = session.supportsLiveCapture
        let handlers = ProjectionTitleBarControls.Handlers(
            onScreenshot: { [weak self, weak session] in
                guard let self, let session else { return }
                self.captureScreenshot(for: session, target: target)
            },
            onStartRecording: { [weak self, weak session] in
                guard let self, let session else { return }
                self.startLiveRecording(for: session, target: target, video: .load())
            },
            onPauseRecording: { [weak self, weak session] in
                guard let self, let session else { return }
                self.pauseLiveRecording(for: session)
            },
            onResumeRecording: { [weak self, weak session] in
                guard let self, let session else { return }
                self.resumeLiveRecording(for: session)
            },
            onStopRecording: { [weak self, weak session] in
                guard let self, let session else { return }
                self.stopLiveRecording(for: session)
            },
            onReset: onReset
        )
        let controls = ProjectionTitleBarControls(canScreenshot: canScreenshot, canRecord: canRecord, handlers: handlers)
        session.titleBarControls = controls
        controls.setRecordingState(currentRecordingUIState(for: session))
        controls.attach(to: windowID, ownerPID: session.process.processIdentifier)
    }

    private func currentRecordingUIState(for session: Session) -> ProjectionRecordingUIState {
        guard let live = session.liveRecording else { return .idle }
        let now = ProcessInfo.processInfo.systemUptime
        switch live.phase {
        case .starting: return .starting
        case .recording: return .recording(elapsed: live.timer.elapsed(at: now))
        case .paused: return .paused(elapsed: live.timer.elapsed(at: now))
        case .stopping: return .stopping
        }
    }

    private func sendCaptureCommand(_ command: String, to session: Session) -> Bool {
        guard session.supportsLiveCapture, session.process.isRunning, !session.stopRequested,
              let pipe = session.controlPipe else { return false }
        let payload = Data((command + "\n").utf8)
        do {
            try pipe.fileHandleForWriting.write(contentsOf: payload)
            return true
        } catch {
            log("Paneo capture command write failed: \(error)")
            return false
        }
    }

    private func nextRequestID(for session: Session) -> UInt64 {
        let id = session.nextCaptureRequestID
        session.nextCaptureRequestID += 1
        return id
    }

    private func captureScreenshot(for session: Session, target: Target) {
        guard session.process.isRunning, !session.stopRequested else { return }
        let video = VideoSettings.load()
        let folder: URL
        switch Self.prepareWritableFolder(video.screenshotsFolder, defaultFolder: VideoSettings.defaultScreenshotsFolder, isScreenshot: true) {
        case .success(let resolved): folder = resolved
        case .failure(let error):
            onCaptureFailed(L("Couldn’t take screenshot"), error.message)
            return
        }
        let finalURL = Self.timestampedFile(in: folder, ext: "png")
        let windowID = session.titleBarControls?.attachedWindowID

        if session.supportsLiveCapture {
            let reqID = nextRequestID(for: session)
            let tempURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("paneo-shot-\(UUID().uuidString).bmp")
            session.pendingScreenshots[reqID] = PendingScreenshot(
                tempURL: tempURL, finalURL: finalURL,
                copyToClipboard: video.copyScreenshotToClipboard, windowID: windowID
            )
            session.titleBarControls?.setScreenshotBusy(true)
            if !sendCaptureCommand("SCREENSHOT \(reqID) \(tempURL.path)", to: session) {
                session.pendingScreenshots.removeValue(forKey: reqID)
                session.titleBarControls?.setScreenshotBusy(!session.pendingScreenshots.isEmpty)
                onCaptureFailed(L("Couldn’t take screenshot"), L("The projection window is not ready for screenshots."))
            }
            return
        }

        // Graceful fallback for external unpatched scrcpy on main screen mirroring.
        guard target == .screen else {
            onCaptureFailed(L("Couldn’t take screenshot"), L("Screenshots from the title bar require Paneo’s built-in scrcpy."))
            return
        }
        session.titleBarControls?.setScreenshotBusy(true)
        let adb = session.adb
        let serial = session.serial
        let copyToClipboard = video.copyScreenshotToClipboard
        DispatchQueue.global(qos: .userInitiated).async { [weak self, weak session] in
            let proc = Process()
            let outPipe = Pipe()
            proc.executableURL = URL(fileURLWithPath: adb)
            proc.arguments = ["-s", serial, "exec-out", "screencap", "-p"]
            proc.environment = Reviver.clientEnvironment
            proc.standardOutput = outPipe
            proc.standardError = Pipe()
            var pngData = Data()
            var ok = false
            do {
                try proc.run()
                pngData = outPipe.fileHandleForReading.readDataToEndOfFile()
                proc.waitUntilExit()
                ok = proc.terminationStatus == 0 && !pngData.isEmpty
            } catch {
                ok = false
            }
            guard ok,
                  let source = CGImageSourceCreateWithData(pngData as CFData, nil),
                  let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
                DispatchQueue.main.async {
                    session?.titleBarControls?.setScreenshotBusy(false)
                    self?.onCaptureFailed(L("Couldn’t take screenshot"), L("Check the phone connection and try again."))
                }
                return
            }
            do {
                try pngData.write(to: finalURL, options: .atomic)
                let image = NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
                let size = CGSize(width: cgImage.width, height: cgImage.height)
                DispatchQueue.main.async {
                    session?.titleBarControls?.setScreenshotBusy(false)
                    session?.titleBarControls?.flashScreenshotSuccess()
                    if copyToClipboard {
                        CaptureClipboard.copyScreenshot(image: image, pngData: pngData)
                    }
                    self?.onCaptureCompleted(
                        .screenshot(url: finalURL, image: image, pixelSize: size, copiedToClipboard: copyToClipboard),
                        windowID
                    )
                }
            } catch {
                DispatchQueue.main.async {
                    session?.titleBarControls?.setScreenshotBusy(false)
                    self?.onCaptureFailed(L("Couldn’t take screenshot"), error.localizedDescription)
                }
            }
        }
    }

    private func startLiveRecording(for session: Session, target: Target, video: VideoSettings) {
        guard session.supportsLiveCapture, session.process.isRunning, !session.stopRequested,
              session.liveRecording == nil else { return }
        let folder: URL
        switch Self.prepareWritableFolder(video.recordingsFolder, defaultFolder: VideoSettings.defaultRecordingsFolder, isScreenshot: false) {
        case .success(let resolved): folder = resolved
        case .failure(let error):
            onCaptureFailed(L("Couldn’t start recording"), error.message)
            return
        }
        let file = Self.timestampedFile(in: folder, ext: "mp4")
        let reqID = nextRequestID(for: session)
        let includeAudio = video.recordAudio ? 1 : 0
        let live = LiveRecording(reqID: reqID, url: file, revealInFinder: video.revealRecording,
                                 windowID: session.titleBarControls?.attachedWindowID)
        session.liveRecording = live
        session.titleBarControls?.setRecordingState(.starting)
        if !sendCaptureCommand("REC_START \(reqID) \(includeAudio) \(file.path)", to: session) {
            session.liveRecording = nil
            session.titleBarControls?.setRecordingState(.idle)
            onCaptureFailed(L("Couldn’t start recording"), L("The projection window is not ready for recording."))
        }
    }

    private func pauseLiveRecording(for session: Session) {
        guard let live = session.liveRecording, live.phase == .recording else { return }
        let reqID = nextRequestID(for: session)
        _ = sendCaptureCommand("REC_PAUSE \(reqID)", to: session)
    }

    private func resumeLiveRecording(for session: Session) {
        guard let live = session.liveRecording, live.phase == .paused else { return }
        let reqID = nextRequestID(for: session)
        _ = sendCaptureCommand("REC_RESUME \(reqID)", to: session)
    }

    private func stopLiveRecording(for session: Session) {
        guard let live = session.liveRecording, live.phase == .recording || live.phase == .paused else { return }
        live.phase = .stopping
        live.timer.pause(at: ProcessInfo.processInfo.systemUptime)
        live.uiTimer?.invalidate()
        live.uiTimer = nil
        session.titleBarControls?.setRecordingState(.stopping)
        let reqID = nextRequestID(for: session)
        if !sendCaptureCommand("REC_STOP \(reqID)", to: session) {
            session.liveRecording = nil
            session.titleBarControls?.setRecordingState(.idle)
        }
    }

    private func startRecordingUITimer(for session: Session) {
        guard let live = session.liveRecording else { return }
        live.uiTimer?.invalidate()
        let timer = Timer(timeInterval: 0.2, repeats: true) { [weak self, weak session] _ in
            guard let self, let session, let current = session.liveRecording, current.phase == .recording else { return }
            session.titleBarControls?.setRecordingState(self.currentRecordingUIState(for: session))
        }
        timer.tolerance = 0.05
        RunLoop.main.add(timer, forMode: .common)
        live.uiTimer = timer
    }

    private func handleCaptureReply(_ reply: CaptureReply, from session: Session) {
        switch reply {
        case .screenshotOK(let id, let bmpPath):
            guard let pending = session.pendingScreenshots.removeValue(forKey: id) else {
                try? FileManager.default.removeItem(atPath: bmpPath)
                return
            }
            session.titleBarControls?.setScreenshotBusy(!session.pendingScreenshots.isEmpty)
            let bmpURL = URL(fileURLWithPath: bmpPath)
            DispatchQueue.global(qos: .userInitiated).async { [weak self, weak session] in
                defer { try? FileManager.default.removeItem(at: bmpURL) }
                guard let source = CGImageSourceCreateWithURL(bmpURL as CFURL, nil),
                      let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
                    DispatchQueue.main.async {
                        self?.onCaptureFailed(L("Couldn’t take screenshot"), L("Could not decode the captured video frame."))
                    }
                    return
                }
                let pngData = NSMutableData()
                guard let dest = CGImageDestinationCreateWithData(pngData, UTType.png.identifier as CFString, 1, nil) else {
                    DispatchQueue.main.async {
                        self?.onCaptureFailed(L("Couldn’t take screenshot"), L("Could not encode the screenshot as PNG."))
                    }
                    return
                }
                CGImageDestinationAddImage(dest, cgImage, nil)
                guard CGImageDestinationFinalize(dest) else {
                    DispatchQueue.main.async {
                        self?.onCaptureFailed(L("Couldn’t take screenshot"), L("Could not encode the screenshot as PNG."))
                    }
                    return
                }
                let data = pngData as Data
                do {
                    try data.write(to: pending.finalURL, options: .atomic)
                } catch {
                    DispatchQueue.main.async {
                        self?.onCaptureFailed(L("Couldn’t take screenshot"), error.localizedDescription)
                    }
                    return
                }
                let image = NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
                let size = CGSize(width: cgImage.width, height: cgImage.height)
                DispatchQueue.main.async {
                    session?.titleBarControls?.flashScreenshotSuccess()
                    if pending.copyToClipboard {
                        CaptureClipboard.copyScreenshot(image: image, pngData: data)
                    }
                    self?.onCaptureCompleted(
                        .screenshot(url: pending.finalURL, image: image, pixelSize: size, copiedToClipboard: pending.copyToClipboard),
                        pending.windowID ?? session?.titleBarControls?.attachedWindowID
                    )
                }
            }

        case .screenshotError(let id, let reason):
            if let pending = session.pendingScreenshots.removeValue(forKey: id) {
                try? FileManager.default.removeItem(at: pending.tempURL)
            }
            session.titleBarControls?.setScreenshotBusy(!session.pendingScreenshots.isEmpty)
            log("Screenshot failed (\(reason))")
            onCaptureFailed(L("Couldn’t take screenshot"), L("The projection window is not ready for screenshots."))

        case .recordingStarted(_, _):
            guard let live = session.liveRecording else { return }
            live.phase = .recording
            live.timer.start(at: ProcessInfo.processInfo.systemUptime)
            session.titleBarControls?.setRecordingState(.recording(elapsed: 0))
            startRecordingUITimer(for: session)

        case .recordingPaused:
            guard let live = session.liveRecording else { return }
            live.phase = .paused
            live.timer.pause(at: ProcessInfo.processInfo.systemUptime)
            live.uiTimer?.invalidate()
            live.uiTimer = nil
            session.titleBarControls?.setRecordingState(currentRecordingUIState(for: session))

        case .recordingResumed:
            guard let live = session.liveRecording else { return }
            live.phase = .recording
            live.timer.resume(at: ProcessInfo.processInfo.systemUptime)
            session.titleBarControls?.setRecordingState(currentRecordingUIState(for: session))
            startRecordingUITimer(for: session)

        case .recordingStopped(_, let path):
            let live = session.liveRecording
            live?.uiTimer?.invalidate()
            live?.uiTimer = nil
            let elapsed = live?.timer.elapsed(at: ProcessInfo.processInfo.systemUptime) ?? 0
            let revealInFinder = live?.revealInFinder ?? VideoSettings.load().revealRecording
            let windowID = live?.windowID ?? session.titleBarControls?.attachedWindowID
            session.liveRecording = nil
            session.titleBarControls?.setRecordingState(.idle)
            let url = URL(fileURLWithPath: path)
            deliverCompletedRecording(url: url, fallbackDuration: elapsed,
                                      revealInFinder: revealInFinder, windowID: windowID)

        case .recordingError(_, let reason):
            let live = session.liveRecording
            live?.uiTimer?.invalidate()
            live?.uiTimer = nil
            session.liveRecording = nil
            session.titleBarControls?.setRecordingState(.idle)
            log("Live recording failed (\(reason))")
            if reason == "no_frames" {
                onCaptureFailed(L("Recording was not saved"), L("No video frames arrived before recording stopped."))
            } else {
                onCaptureFailed(L("Couldn’t complete recording"), L("Check the recordings folder and mirroring log."))
            }
        }
    }

    private func deliverCompletedRecording(url: URL, fallbackDuration: TimeInterval,
                                           revealInFinder: Bool, windowID: CGWindowID?) {
        let onCompleted = self.onCaptureCompleted
        Task(priority: .userInitiated) {
            let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard values?.isRegularFile == true, let size = values?.fileSize, size > 0 else { return }

            let asset = AVURLAsset(url: url)
            let loadedDuration = (try? await asset.load(.duration)).map(CMTimeGetSeconds) ?? 0
            let duration = (loadedDuration.isFinite && loadedDuration > 0) ? loadedDuration : fallbackDuration

            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 640, height: 640)
            let primaryTime = CMTime(seconds: min(0.2, duration / 2), preferredTimescale: 600)
            var cgThumb = try? await generator.image(at: primaryTime).image
            if cgThumb == nil {
                cgThumb = try? await generator.image(at: .zero).image
            }
            let thumb = cgThumb.map { NSImage(cgImage: $0, size: NSSize(width: $0.width, height: $0.height)) }

            await MainActor.run {
                if revealInFinder {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                }
                onCompleted(
                    .recording(url: url, thumbnail: thumb, duration: duration, fileSizeBytes: Int64(size)),
                    windowID
                )
            }
        }
    }

    private func cleanupSessionCapture(_ session: Session) {
        session.liveRecording?.uiTimer?.invalidate()
        session.liveRecording?.uiTimer = nil
        session.liveRecording = nil
        for pending in session.pendingScreenshots.values {
            try? FileManager.default.removeItem(at: pending.tempURL)
        }
        session.pendingScreenshots.removeAll()
        try? session.controlPipe?.fileHandleForWriting.close()
        session.controlPipe = nil
    }

    private func bringApplicationToFront(_ app: NSRunningApplication) {
        guard !app.isActive else { return }
        if #available(macOS 14, *) {
            if NSApp.isActive {
                NSApp.yieldActivation(to: app)
                app.activate(from: .current, options: [])
            } else {
                app.activate(options: [])
            }
        } else {
            app.activate(options: [.activateIgnoringOtherApps])
        }
    }

    private func activateWindow(for target: Target, session: Session, until deadline: DispatchTime) {
        guard DispatchTime.now() < deadline, sessions[target] === session,
              session.process.isRunning, !session.stopRequested else { return }
        let pid = session.process.processIdentifier
        // scrcpy is a CLI process and may not have a visible window until its first frame.
        // Match the window by PID without relying on scrcpy's version-specific log messages.
        if let app = NSRunningApplication(processIdentifier: pid), app.activationPolicy != .prohibited,
           let window = onscreenWindow(for: pid) {
            if let windowID = window[kCGWindowNumber as String] as? CGWindowID {
                attachTitleBarControlsIfNeeded(to: session, target: target, windowID: windowID)
            }
            // Transfer focus once. The separate always-on-top setting still controls the window level.
            bringApplicationToFront(app)
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self, weak session] in
            if let session { self?.activateWindow(for: target, session: session, until: deadline) }
        }
    }

    private static func resolution(_ dimensions: Substring, separator: Character) -> AppResolution? {
        let values = dimensions.split(separator: separator, omittingEmptySubsequences: false)
        guard values.count == 2, values.allSatisfy({ $0.utf8.allSatisfy { (48...57).contains($0) } }),
              let width = Int(values[0]), let height = Int(values[1]) else { return nil }
        return AppResolution(width: width, height: height)
    }

    static func virtualDisplayID(_ line: String) -> Int? {
        let prefix = "[server] INFO: New display: "
        guard line.hasPrefix(prefix),
              let idRange = line.range(of: " (id="),
              line.hasSuffix(")") else { return nil }
        let digits = line[idRange.upperBound..<line.index(before: line.endIndex)]
        guard !digits.isEmpty, digits.utf8.allSatisfy({ (48...57).contains($0) }),
              let id = Int(digits), id > 0 else { return nil }
        return id
    }

    private func applyDisplayOrientation(id: Int, landscape: Bool, session: Session) {
        let adb = session.adb
        let serial = session.serial
        DispatchQueue.global(qos: .userInitiated).async {
            // Keep widescreen virtual displays in landscape even when an app requests portrait,
            // matching physical Android tablet display behavior. Never touches display 0.
            let command = landscape
                ? "wm set-ignore-orientation-request -d \(id) true; wm user-rotation -d \(id) lock 0"
                : "wm set-ignore-orientation-request -d \(id) false; wm user-rotation -d \(id) free"
            _ = run(adb, ["-s", serial, "shell", command], env: Reviver.clientEnvironment, timeout: 3)
        }
    }

    private func handleOutput(_ line: String, from session: Session, target: Target) {
        if let reply = CaptureReply.parse(line) {
            handleCaptureReply(reply, from: session)
            return
        }
        if let file = session.recordingURL, line.hasPrefix("INFO: Recording complete to "),
           line.hasSuffix(" file: \(file.path)") {
            session.recordingCompleted = true
        }
        // Once we commit to a timeout, wait for cleanup even if a late texture comes in.
        guard !session.startupTimedOut else { return }
        if let displayID = Self.virtualDisplayID(line) {
            session.virtualDisplayID = displayID
            if session.lockLandscapeOrientation, !session.appliedOrientationLock {
                session.appliedOrientationLock = true
                applyDisplayOrientation(id: displayID, landscape: true, session: session)
            }
        }
        if let prefix = ["INFO: Texture: ", "INFO: Texture (VideoToolbox): "].first(where: { line.hasPrefix($0) }),
           Self.resolution(line.dropFirst(prefix.count), separator: "x") != nil {
            if session.isReplacement {
                beginReplacementPromotion(for: target, incoming: session)
            } else {
                finishStartup(session)
                if session.autoStartLiveRecording {
                    session.autoStartLiveRecording = false
                    let video = session.autoRecordVideoSettings ?? .load()
                    session.autoRecordVideoSettings = nil
                    startLiveRecording(for: session, target: target, video: video)
                }
            }
        }
        if case .app(let package) = target, !session.stopRequested {
            let failure: String?
            if line.hasSuffix("No app found for package \"\(package)\"") || line.hasSuffix("Cannot create launch intent for app \(package)") {
                failure = L("The app is missing or cannot be launched on the phone.")
            } else if line.hasSuffix("No known display id to start app \"\(package)\"") {
                failure = L("The virtual display was not ready. See the mirroring log.")
            } else { failure = nil }
            if let failure {
                if session.isReplacement {
                    stopSession(session)
                } else {
                    stop(target)
                    session.stopRequested = true // The process may have already exited with the same error.
                    onAppLaunchError(package, failure)
                }
            }
        }
    }

    private func reapplyFlexDisplay(_ session: Session, target: Target, package: String,
                                    newSize: AppResolution, placement: ScreenWindowPlacement?) {
        guard pendingAppReset == nil else { return }
        // Wait if another scrcpy instance is pushing scrcpy-server.jar or a replacement
        // for this app is already warming up — coalesce to the latest size.
        if hasSessionStartingUp || replacingSessions[target] != nil {
            session.pendingResize = (newSize, placement)
            return
        }
        // Keep the current window visible and the Android app alive while the replacement
        // high-DPI virtual display renders its first frame at the exact same location.
        if let startReplacement = session.startReplacement,
           !session.forwardsAudio || session.supportsHeadlessAudio {
            session.pendingResize = nil
            let result = startReplacement(newSize, placement, session.forwardsAudio)
            if !result.ok {
                log(L("  Seamless resize failed: ") + result.message)
            }
            return
        }
        guard let restart = session.restartAtSize else { return }
        session.resettingDisplay = true
        pendingAppReset = (target, { [weak self] in
            let result = restart(newSize, placement)
            if !result.ok {
                self?.onAppLaunchError(package, result.message)
            }
        })
        stopSession(session)
    }

    private func beginReplacementPromotion(for target: Target, incoming: Session) {
        guard !incoming.promoting, replacingSessions[target] === incoming,
              incoming.process.isRunning, !incoming.stopRequested else { return }
        incoming.promoting = true
        waitForReplacementWindow(for: target, incoming: incoming, until: .now() + 1.2)
    }

    private func waitForReplacementWindow(for target: Target, incoming: Session, until deadline: DispatchTime) {
        guard replacingSessions[target] === incoming, incoming.process.isRunning, !incoming.stopRequested else { return }
        let pid = incoming.process.processIdentifier
        let app = NSRunningApplication(processIdentifier: pid)
        let isGUIApp = app != nil && app?.activationPolicy != .prohibited
        if !isGUIApp {
            promoteReplacement(for: target, incoming: incoming, windowID: nil, app: nil, hasVisibleWindow: false)
            return
        }
        if let window = onscreenWindow(for: pid) {
            let windowID = window[kCGWindowNumber as String] as? CGWindowID
            promoteReplacement(for: target, incoming: incoming, windowID: windowID, app: app, hasVisibleWindow: true)
            return
        }
        if DispatchTime.now() >= deadline {
            promoteReplacement(for: target, incoming: incoming, windowID: nil, app: app, hasVisibleWindow: false)
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.025) { [weak self, weak incoming] in
            if let incoming { self?.waitForReplacementWindow(for: target, incoming: incoming, until: deadline) }
        }
    }

    private func promoteReplacement(for target: Target, incoming: Session, windowID: CGWindowID?,
                                    app: NSRunningApplication?, hasVisibleWindow: Bool) {
        guard replacingSessions[target] === incoming, incoming.process.isRunning, !incoming.stopRequested else { return }
        replacingSessions.removeValue(forKey: target)
        guard let oldSession = sessions[target], !oldSession.stopRequested else {
            incoming.superseded = true
            retiringSessions[incoming.id] = incoming
            stopSession(incoming)
            finishStartup(incoming)
            return
        }
        incoming.isReplacement = false
        let queuedResize = oldSession.pendingResize
        oldSession.pendingResize = nil
        oldSession.resettingDisplay = true
        oldSession.superseded = true
        oldSession.screenWindowTracker?.finish()
        oldSession.screenWindowTracker = nil
        oldSession.needsAudioRelayOnExit = oldSession.forwardsAudio && !incoming.forwardsAudio
            && incoming.wantsAudio && oldSession.supportsHeadlessAudio
        retiringSessions[oldSession.id] = oldSession

        let oldWasActive = NSRunningApplication(processIdentifier: oldSession.process.processIdentifier)?.isActive == true
        sessions[target] = incoming
        attachFlexTrackerIfNeeded(to: incoming, target: target)
        if let windowID {
            attachTitleBarControlsIfNeeded(to: incoming, target: target, windowID: windowID)
        } else if app != nil {
            activateWindow(for: target, session: incoming, until: .now() + 2)
        }
        oldSession.titleBarControls?.detach()
        oldSession.titleBarControls = nil
        if let app, oldWasActive { bringApplicationToFront(app) }

        if let queuedResize, let active = incoming.activeFlexWindow,
           FlexibleDisplayGeometry.shouldReapplyDisplay(from: active, to: queuedResize.size) {
            incoming.pendingResize = queuedResize
        }

        let closeOld = { [weak self, weak oldSession] in
            guard let self, let oldSession else { return }
            self.stopSession(oldSession)
        }
        if hasVisibleWindow {
            // Let WindowServer composite the new window cleanly on top before closing the old one.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.06, execute: closeOld)
        } else {
            closeOld()
        }
        finishStartup(incoming)
    }

    private func needsAudioRelay(for serial: String) -> Bool {
        let wantsAudio = sessions.values.contains { $0.serial == serial && $0.wantsAudio && $0.process.isRunning && !$0.stopRequested }
            || replacingSessions.values.contains { $0.serial == serial && $0.wantsAudio && $0.process.isRunning && !$0.stopRequested }
        let retiringAudioOwner = retiringSessions.values.contains { $0.serial == serial && $0.forwardsAudio && $0.process.isRunning }
        return wantsAudio && !hasActiveAudioForwarder(for: serial) && !retiringAudioOwner
    }

    private func startAudioRelayIfNeeded(serial: String, scrcpy: String, adb: String) {
        guard needsAudioRelay(for: serial) else {
            pendingAudioRelays.removeValue(forKey: serial)
            return
        }
        if hasSessionStartingUp {
            pendingAudioRelays[serial] = (scrcpy, adb)
            return
        }
        pendingAudioRelays.removeValue(forKey: serial)
        let relay = Session(serial: serial, scrcpy: scrcpy, adb: adb, forwardsAudio: true,
                            wantsAudio: true, supportsHeadlessAudio: true)
        _ = startHeadless(relay, options: ["--no-control"])
    }

    func isProjecting(to serial: String) -> Bool {
        sessions.values.contains { $0.serial == serial && $0.process.isRunning && !$0.stopRequested }
    }

    func turnScreenOff(serial: String) {
        guard isProjecting(to: serial) else { return }
        manualScreenOff.insert(serial)
        if let keeper = keepAwakeSessions[serial] {
            // The user may have woken the panel since the last request. Reapply after cleanup.
            stopSession(keeper)
        } else {
            _ = reconcileKeepAwake(for: serial, onStartupFinished: nil)
        }
    }

    private func reportScreenOffFailure(for serial: String) {
        if manualScreenOff.remove(serial) != nil && isProjecting(to: serial) { onScreenOffFailed() }
    }

    private func reconcileKeepAwake(for serial: String, onStartupFinished: (() -> Void)?) -> Bool {
        let consumers = sessions.values.filter { $0.serial == serial && $0.process.isRunning && !$0.stopRequested }
        if consumers.isEmpty { manualScreenOff.remove(serial) }
        let power = PhonePower(keepActive: consumers.contains { $0.power.keepActive },
                               screenOff: manualScreenOff.contains(serial) || consumers.contains { $0.power.screenOff })
        if let current = keepAwakeSessions[serial] {
            if current.power != power { stopSession(current) }
            return false
        }
        guard power.keepActive || power.screenOff, let owner = consumers.first, !hasSessionStartingUp else { return false }

        // One control connection owns physical display power until the last projection closes.
        let keeper = Session(serial: serial, scrcpy: owner.scrcpy, adb: owner.adb, forwardsAudio: false)
        keeper.power = power
        var options = ["--no-audio", "--no-power-on", "--no-clipboard-autosync",
                       "--keyboard=disabled", "--mouse=disabled"]
        if power.keepActive { options.append("--keep-active") }
        if power.screenOff { options.append("--turn-screen-off") }
        let started = startHeadless(keeper, options: options, onStartupFinished: onStartupFinished)
        if !started { reportScreenOffFailure(for: serial) }
        return started
    }

    private func startHeadless(_ session: Session, options: [String], onStartupFinished: (() -> Void)? = nil) -> Bool {
        let serial = session.serial
        let keyPath = session.forwardsAudio ? \ScreenMirror.audioRelays : \ScreenMirror.keepAwakeSessions
        let purpose = session.forwardsAudio ? "Audio relay" : "Phone display control"
        session.startupFinished = onStartupFinished ?? {}
        let p = session.process
        let args = ["-s", serial, "--no-video", "--no-window"] + options
        p.executableURL = URL(fileURLWithPath: session.scrcpy)
        p.arguments = args
        p.environment = Self.scrcpyEnvironment(for: session.scrcpy, adb: session.adb)
        let output = openLogForAppending(mirrorLogURL)
        try? output?.write(contentsOf: Data("\n===== \(Date()) scrcpy \(args.joined(separator: " "))\n".utf8))
        guard let processOutput = ProcessOutput(lineBuffered: true, receive: { [weak self, weak session] line in
            try? output?.write(contentsOf: Data((line + "\n").utf8))
            DispatchQueue.main.async { [weak self, weak session] in
                guard let self, let session, self[keyPath: keyPath][serial] === session else { return }
                if line.hasPrefix("[server] INFO: Device: ") {
                    self.finishStartup(session, reconcilePower: session.forwardsAudio)
                }
            }
        }) else { return false }
        p.standardOutput = processOutput.writer; p.standardError = processOutput.writer
        p.terminationHandler = { [weak self, weak session] proc in
            let code = proc.terminationStatus
            processOutput.finish { [weak self, weak session] in
                guard let self, let session else { return }
                self.retiringSessions.removeValue(forKey: session.id)
                if self[keyPath: keyPath][serial] === session {
                    self[keyPath: keyPath].removeValue(forKey: serial)
                }
                if !session.forwardsAudio && !session.stopRequested && session.power.screenOff {
                    self.reportScreenOffFailure(for: serial)
                }
                log("  \(purpose) ended, code \(code) · \(serial)")
                self.finishStartup(session, reconcilePower: session.forwardsAudio || session.stopRequested)
            }
        }
        do { try p.run() } catch {
            try? processOutput.writer.close()
            processOutput.finish {}
            log("  Failed to start \(purpose): \(error)")
            return false
        }
        try? processOutput.writer.close()
        self[keyPath: keyPath][serial] = session
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self, weak session] in
            guard let self, let session, self[keyPath: keyPath][serial] === session,
                  session.startupFinished != nil else { return }
            self.finishStartup(session, reconcilePower: session.forwardsAudio)
        }
        log("▶ \(purpose) started pid \(p.processIdentifier) · \(serial)")
        return true
    }

    private func reconcileAudioRelay(for serial: String) {
        let hasAudioConsumer = sessions.values.contains { $0.serial == serial && $0.wantsAudio && $0.process.isRunning && !$0.stopRequested }
            || replacingSessions.values.contains { $0.serial == serial && $0.wantsAudio && $0.process.isRunning && !$0.stopRequested }
        let otherAudioOwner = sessions.values.contains { $0.serial == serial && $0.forwardsAudio && $0.process.isRunning && !$0.stopRequested }
            || replacingSessions.values.contains { $0.serial == serial && $0.forwardsAudio && $0.process.isRunning && !$0.stopRequested }
        if !hasAudioConsumer || otherAudioOwner {
            pendingAudioRelays.removeValue(forKey: serial)
            if let relay = audioRelays.removeValue(forKey: serial) {
                retiringSessions[relay.id] = relay
                stopSession(relay)
            }
        } else if let screen = sessions[.screen], screen.serial == serial, screen.needsStandaloneAudio,
                  screen.process.isRunning, !screen.stopRequested {
            startAudioRelayIfNeeded(serial: serial, scrcpy: screen.scrcpy, adb: screen.adb)
        }
    }

    private func finishStartup(_ session: Session, reconcilePower: Bool = true) {
        let callback = session.startupFinished
        session.startupFinished = nil
        if reconcilePower {
            restartAppDisplayIfReady()
            if reconcileKeepAwake(for: session.serial, onStartupFinished: callback) { return }
        }
        callback?()
        drainPendingWork()
    }

    private func drainPendingWork() {
        restartAppDisplayIfReady()
        guard pendingAppReset == nil, !hasSessionStartingUp else { return }
        if let (serial, config) = pendingAudioRelays.first {
            startAudioRelayIfNeeded(serial: serial, scrcpy: config.scrcpy, adb: config.adb)
            if hasSessionStartingUp { return }
        }
        drainPendingFlexResize()
    }

    private func drainPendingFlexResize() {
        guard pendingAppReset == nil, !hasSessionStartingUp else { return }
        for (target, session) in sessions {
            guard case .app(let package) = target,
                  let pending = session.pendingResize,
                  replacingSessions[target] == nil,
                  !session.resettingDisplay, !session.stopRequested, session.process.isRunning else { continue }
            session.pendingResize = nil
            if let currentWindow = session.activeFlexWindow,
               FlexibleDisplayGeometry.shouldReapplyDisplay(from: currentWindow, to: pending.size) {
                reapplyFlexDisplay(session, target: target, package: package, newSize: pending.size, placement: pending.placement)
                return
            }
        }
    }

    func appDisplayResets(for profileID: UUID) -> [AppDisplayReset] {
        sessions.compactMap { target, session in
            guard case .app(let package) = target, session.profileID == profileID,
                  session.restartAtDefault != nil, isRunning(target) else { return nil }
            return AppDisplayReset(profileID: profileID, package: package,
                                   resetsAspectRatio: session.flexDisplay, sessionID: session.id)
        }.sorted { $0.package < $1.package }
    }

    @discardableResult
    func resetAppDisplay(_ context: AppDisplayReset, onStartupFinished: (() -> Void)? = nil) -> Bool {
        let target = Target.app(context.package)
        guard pendingAppReset == nil, let session = sessions[target], isRunning(target),
              session.id == context.sessionID, session.profileID == context.profileID,
              let restart = session.restartAtDefault else { return false }
        session.resettingDisplay = true // Ignore any stale resize logs while shutting down.
        session.pendingResize = nil
        if let incoming = replacingSessions.removeValue(forKey: target) {
            incoming.superseded = true
            retiringSessions[incoming.id] = incoming
            stopSession(incoming)
        }
        pendingAppReset = (target, { [weak self] in
            let result = restart { onStartupFinished?() }
            if !result.ok {
                self?.onAppLaunchError(context.package, result.message)
                onStartupFinished?()
            }
        })
        stopSession(session)
        if session.flexDisplay {
            onAppResolutionChange(context.profileID, context.package, nil)
        }
        return true
    }

    private func restartAppDisplayIfReady() {
        // The old process must exit first (including scrcpy's remote cleanup), and another
        // launch must not be pushing to the same scrcpy-server.jar path concurrently.
        guard let reset = pendingAppReset, sessions[reset.target] == nil,
              replacingSessions[reset.target] == nil, !hasSessionStartingUp else { return }
        pendingAppReset = nil
        reset.start()
    }

    func stop(_ target: Target = .screen) {
        if pendingAppReset?.target == target { pendingAppReset = nil }
        if let incoming = replacingSessions.removeValue(forKey: target) {
            incoming.superseded = true
            retiringSessions[incoming.id] = incoming
            stopSession(incoming)
        }
        guard let session = sessions[target] else { return }
        session.pendingResize = nil
        stopSession(session)
    }

    private func stopSession(_ session: Session) {
        guard !session.stopRequested else { return }
        session.stopRequested = true
        session.screenWindowTracker?.finish()
        session.titleBarControls?.detach()
        try? session.controlPipe?.fileHandleForWriting.close()
        let p = session.process
        guard p.isRunning else { return }
        p.terminate()                       // SIGTERM → scrcpy가 정상 종료 (녹화 파일도 마무리)
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { if p.isRunning { kill(p.processIdentifier, SIGKILL) } }
    }

    func stopAll() {
        pendingAppReset = nil
        pendingAudioRelays.removeAll()
        for session in allSessions { stopSession(session) }
        // At app termination the main queue will not run the delayed SIGKILL.
        if !waitUntil(3, { !hasActiveSessions }) {
            for s in allSessions where s.process.isRunning { kill(s.process.processIdentifier, SIGKILL) }
        }
    }
}
