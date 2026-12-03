// 화면 미러링 (scrcpy) — 이 앱이 소유한 adb 서버를 그대로 쓴다.
// scrcpy를 `ADB=<앱이 찾은 adb>` 환경변수로 실행해, 다른 adb(Homebrew 등)가 버전 불일치로 서버를 죽이는 일을 막는다.
// 기기는 앱이 알고 있는 무선 serial을 `-s`로 지정 → USB가 같이 꽂혀 있어도 무선으로 미러링.
import AppKit
import Darwin
import ImageIO
import UniformTypeIdentifiers

let mirrorLogURL = logDirectoryURL.appendingPathComponent("phone-plus-mirror.log")

enum MirrorQuality: String, CaseIterable, Codable {
    case low = "4M", normal = "8M", high = "16M"
    var title: String {
        switch self {
        case .low: return L("낮음 (4M · 느린 Wi‑Fi)", "Low (4M · slow Wi‑Fi)")
        case .normal: return L("보통 (8M)", "Normal (8M)")
        case .high: return L("높음 (16M)", "High (16M)")
        }
    }
    /// 패널의 세그먼트 버튼용
    var shortTitle: String {
        switch self {
        case .low: return L("낮음", "Low")
        case .normal: return L("보통", "Normal")
        case .high: return L("높음", "High")
        }
    }
}

struct AndroidAppLaunch: Equatable {
    let package: String
    let profileID: UUID?

    static func parse(_ url: URL) -> Self? {
        let prefix = "paneo://launch?package="
        let raw = url.absoluteString
        guard raw.hasPrefix(prefix) else { return nil }
        let fields = raw.dropFirst(prefix.count).components(separatedBy: "&profile=")
        guard fields.count <= 2, isValidPackage(fields[0]) else { return nil }
        if fields.count == 1 { return Self(package: fields[0], profileID: nil) }
        guard let id = UUID(uuidString: fields[1]), id.uuidString.lowercased() == fields[1].lowercased() else { return nil }
        return Self(package: fields[0], profileID: id)
    }

    static func isValidPackage(_ package: String) -> Bool {
        package.utf8.count <= 255 && package.range(of: #"\A[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z][A-Za-z0-9_]*)+\z"#,
                                                  options: .regularExpression) != nil
    }
}

enum ProjectionLaunch: Equatable {
    case screen(UUID)
    case app(AndroidAppLaunch)

    var profileID: UUID? {
        switch self {
        case .screen(let id): return id
        case .app(let app): return app.profileID
        }
    }

    static func parse(_ url: URL) -> Self? {
        if let app = AndroidAppLaunch.parse(url) { return .app(app) }
        let prefix = "paneo://mirror?profile="
        let raw = url.absoluteString
        guard raw.hasPrefix(prefix) else { return nil }
        let value = raw.dropFirst(prefix.count)
        guard let id = UUID(uuidString: String(value)), id.uuidString.lowercased() == value.lowercased() else { return nil }
        return .screen(id)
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
        let oldRatio = Double(oldWindow.width) / Double(oldWindow.height)
        let newRatio = Double(newWindow.width) / Double(newWindow.height)
        if abs(newRatio - oldRatio) / max(oldRatio, newRatio) >= 0.06 { return true }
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
        fileprivate let sessionID: UUID
    }

    private final class Session {
        let id = UUID()
        let process = Process()
        let serial: String
        let adb: String
        let forwardsAudio: Bool
        var stopRequested = false
        var recording = false
        var startupFinished: (() -> Void)?
        var startupTimedOut = false
        var profileID: UUID?
        var flexDisplay = false
        var lockLandscapeOrientation = false
        var appliedOrientationLock = false
        var activeFlexWindow: AppResolution?
        var savedResolution: AppResolution?
        var resettingDisplay = false
        var restartAtDefault: ((@escaping () -> Void) -> (ok: Bool, message: String))?
        var restartAtSize: ((AppResolution, ScreenWindowPlacement?) -> (ok: Bool, message: String))?
        var screenWindowTracker: ScreenWindowSizeTracker?
        var resetButton: ProjectionResetButton?

        init(serial: String, adb: String, forwardsAudio: Bool) {
            self.serial = serial
            self.adb = adb
            self.forwardsAudio = forwardsAudio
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
    private var pendingAppReset: (target: Target, start: () -> Void)?
    var onExit: (Target, Int32, Bool) -> Void = { _, _, _ in }
    var onAppLaunchError: (String, String) -> Void = { _, _ in }
    var onAppStartupTimeout: (UUID?, String) -> Void = { _, _ in }
    private let appStartupTimeout: TimeInterval
    var onAppResolutionChange: (UUID, String, AppResolution?) -> Void = { _, _, _ in }
    var onAppDisplayResetRequested: (AppDisplayReset) -> Void = { _ in }

    init(appStartupTimeout: TimeInterval = 15) {
        self.appStartupTimeout = appStartupTimeout
    }

    var isRunning: Bool { isRunning(.screen) }
    func isRunning(_ target: Target) -> Bool {
        guard let session = sessions[target] else { return false }
        return session.process.isRunning && !session.stopRequested
    }
    var hasActiveSessions: Bool { sessions.values.contains { $0.process.isRunning } }

    @discardableResult
    func focus(_ target: Target) -> Bool {
        guard isRunning(target), let session = sessions[target] else { return false }
        activateWindow(for: target, session: session, until: .now() + 2)
        return true
    }

    var isRecording: Bool { sessions[.screen]?.recording == true && isRunning }

    // MARK: scrcpy 찾기

    static func findScrcpy() -> String? {
        let env = ProcessInfo.processInfo.environment
        var paths = [env["SCRCPY"]].compactMap { $0 }
        paths += ["/opt/homebrew/bin", "/usr/local/bin", "/opt/local/bin"].map { $0 + "/scrcpy" }
        return paths.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    static var isInstalled: Bool { findScrcpy() != nil }

    static func brewPath() -> String? {
        ["/opt/homebrew/bin/brew", "/usr/local/bin/brew"].first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// Homebrew로 scrcpy 설치 (수 분 걸릴 수 있음). 끝나면 done(오류 메시지 또는 nil)
    static func installWithBrew(done: @escaping (String?) -> Void) {
        guard let brew = brewPath() else { done(L("Homebrew가 없어요.", "Homebrew is not installed.")); return }
        DispatchQueue.global().async {
            log(L("scrcpy 설치 시작 (brew)", "Installing scrcpy (brew)"))
            let r = run(brew, ["install", "scrcpy"], env: ["HOMEBREW_NO_AUTO_UPDATE": "1"], timeout: 900)
            let ok = isInstalled
            log((ok ? L("scrcpy 설치 완료", "scrcpy installed") : L("scrcpy 설치 실패: ", "scrcpy install failed: ") + String(r.out.suffix(300))))
            done(ok ? nil : L("설치하지 못했어요 (코드 ", "Couldn't install (code ") + "\(r.code)). " + String(r.out.suffix(200)))
        }
    }

    // MARK: 실행 · 중지

    struct AppLaunchSupport {
        let canLaunch: Bool
        let supportsFlexDisplay: Bool
        let iconOption: IconOption?
        fileprivate let supportsUnlockingAspectRatio: Bool
        fileprivate let supportsDisablingTerminalTitle: Bool
        fileprivate let supportsRenderFit: Bool

        init(help: String, exitCode: Int32) {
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
            supportsUnlockingAspectRatio = flags.contains("--no-window-aspect-ratio-lock")
            supportsDisablingTerminalTitle = flags.contains("--no-terminal-title")
            supportsRenderFit = exitCode == 0 && flags.contains("--render-fit")
            iconOption = exitCode == 0 ? IconOption.allCases.first { flags.contains(Substring($0.rawValue)) } : nil
        }
    }

    enum IconOption: String, CaseIterable {
        case directory = "SCRCPY_ICON_DIR"
        case file = "SCRCPY_ICON_PATH"
    }

    static func appLaunchSupport(_ scrcpy: String) -> AppLaunchSupport {
        let help = run(scrcpy, ["--help"], timeout: 5)
        return AppLaunchSupport(help: help.out, exitCode: help.code)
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
               preferences: MirrorPreferences, profileID: UUID? = nil, appLaunchSupport: AppLaunchSupport? = nil,
               appResolution: AppResolution? = nil, appDisplayMode: AppDisplayMode = .phone,
               phoneMetrics: PhoneDisplayMetrics? = nil, defaultFlexWindow: AppResolution? = nil,
               windowPlacement: ScreenWindowPlacement? = nil,
               appIcon: (url: URL?, option: IconOption?)? = nil, fallbackIconURL: URL? = paneoIconURL,
               screenWindowSize: ScreenWindowSize? = nil,
               onScreenWindowSizeChanged: ((ScreenWindowSize) -> Void)? = nil,
               onStartupFinished: @escaping () -> Void) -> (ok: Bool, message: String) {
        guard !isRunning(target), pendingAppReset?.target != target else {
            DispatchQueue.main.async(execute: onStartupFinished)
            return (true, "")
        }
        // Decoupled high-DPI free resize requires unlocking the window's aspect ratio;
        // older scrcpy builds fall back to the phone's native virtual display.
        let flexDisplay = target != .screen && appDisplayMode == .flexible &&
            appLaunchSupport?.supportsUnlockingAspectRatio == true
        var args = ["-s", serial, "--video-bit-rate=\(preferences.quality.rawValue)", "--window-title=\(title)"]
        if preferences.alwaysOnTop { args.append("--always-on-top") }
        // scrcpy captures device-wide audio, not just the audio of a virtual display.
        let forwardsAudio = preferences.audio && !sessions.values.contains {
            $0.serial == serial && $0.forwardsAudio && $0.process.isRunning
        }
        if !forwardsAudio { args.append("--no-audio") }
        var activeFlexWindow: AppResolution?
        var lockLandscapeOrientation = false
        switch target {
        case .screen:
            args += ["--stay-awake", "--keyboard=uhid"]   // HID 키보드: 한글 입력 호환
            if let screenWindowSize { args += screenWindowSize.scrcpyArguments }
            if preferences.turnScreenOff { args.append("--turn-screen-off") }
            if preferences.record {
                let f = DateFormatter(); f.dateFormat = "yyyyMMdd-HHmmss"
                let file = home.appendingPathComponent("Movies").appendingPathComponent("\(appName) \(f.string(from: Date())).mp4")
                args.append("--record=\(file.path)")
            }
        case .app(let package):
            // The default SDK keyboard targets this virtual display, unlike UHID on older Android releases.
            // Keep the wallpaper service off the virtual display; it can disrupt the phone's home wallpaper.
            if appDisplayMode == .tablet {
                // Use a high-DPI 16:10 display (~960×600 dp, hitting sw600dp / w840dp
                // breakpoints at 1:1 Android dp to macOS points) and lock the virtual
                // display to landscape once created, just like a physical Android tablet.
                let spec = (phoneMetrics ?? PhoneDisplayMetrics.fallback).tabletDisplay
                args += ["--new-display=\(spec.scrcpyValue)", "--window-width=960", "--window-height=600"]
                if appLaunchSupport?.supportsRenderFit == true { args.append("--render-fit=letterbox") }
                lockLandscapeOrientation = true
            } else if flexDisplay {
                // Keep the Android virtual display decoupled from 1× macOS logical points:
                // scrcpy's --flex-display sends logical points as pixels and forces ultra-low
                // DPIs that break apps caching main-display density (such as WeChat).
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

        let session = Session(serial: serial, adb: adb, forwardsAudio: forwardsAudio)
        session.recording = target == .screen && preferences.record
        session.startupFinished = onStartupFinished
        session.flexDisplay = flexDisplay
        session.lockLandscapeOrientation = lockLandscapeOrientation
        session.activeFlexWindow = activeFlexWindow
        session.profileID = profileID
        session.savedResolution = flexDisplay ? appResolution : nil
        if flexDisplay, let profileID {
            session.restartAtDefault = { [weak self] done in
                guard let self else { return (false, "") }
                return self.start(target, scrcpy: scrcpy, adb: adb, serial: serial, title: title,
                                  preferences: preferences, profileID: profileID, appLaunchSupport: appLaunchSupport,
                                  appDisplayMode: .flexible, phoneMetrics: phoneMetrics,
                                  defaultFlexWindow: defaultFlexWindow, appIcon: appIcon, fallbackIconURL: fallbackIconURL,
                                  onStartupFinished: done)
            }
            session.restartAtSize = { [weak self] newSize, placement in
                guard let self else { return (false, "") }
                return self.start(target, scrcpy: scrcpy, adb: adb, serial: serial, title: title,
                                  preferences: preferences, profileID: profileID, appLaunchSupport: appLaunchSupport,
                                  appResolution: newSize, appDisplayMode: .flexible, phoneMetrics: phoneMetrics,
                                  defaultFlexWindow: defaultFlexWindow, windowPlacement: placement,
                                  appIcon: appIcon, fallbackIconURL: fallbackIconURL, onStartupFinished: {})
            }
        }
        let p = session.process
        p.executableURL = URL(fileURLWithPath: scrcpy)
        p.arguments = args
        // ADB: 앱의 adb를 쓰게 함 (서버 버전 불일치 방지). PATH: scrcpy 폴더를 앞에 (scrcpy-server 탐색용)
        var env = ProcessInfo.processInfo.environment
        env.merge(Reviver.clientEnvironment) { _, new in new }
        env["ADB"] = adb
        env["PATH"] = (scrcpy as NSString).deletingLastPathComponent + ":" + (env["PATH"] ?? "/usr/bin:/bin")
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
        guard let processOutput = ProcessOutput(lineBuffered: target != .screen, receive: { [weak self, weak session] line in
            try? output?.write(contentsOf: Data((line + "\n").utf8))
            DispatchQueue.main.async { [weak self, weak session] in
                guard let self, let session, self.sessions[target] === session else { return }
                self.handleOutput(line, from: session, target: target)
            }
        }) else {
            if let iconDirectory { try? FileManager.default.removeItem(at: iconDirectory) }
            return (false, L("미러링 로그를 열지 못했어요.", "Couldn't open the mirroring log."))
        }
        p.standardOutput = processOutput.writer; p.standardError = processOutput.writer
        p.terminationHandler = { [weak self, weak session, iconDirectory] proc in
            if let iconDirectory { try? FileManager.default.removeItem(at: iconDirectory) }
            let code = proc.terminationStatus
            processOutput.finish { [weak self, weak session] in
                guard let self, let session, self.sessions[target] === session else { return }
                session.screenWindowTracker?.finish()
                session.resetButton?.detach()
                self.sessions.removeValue(forKey: target)
                log(L("  미러링 종료, 코드 ", "  Mirroring ended, code ") + "\(code) · \(title)")
                self.onExit(target, code, session.stopRequested)
                if session.startupTimedOut, case .app(let package) = target {
                    self.onAppStartupTimeout(session.profileID, package)
                }
                self.finishStartup(session)
            }
        }
        do { try p.run() } catch {
            if let iconDirectory { try? FileManager.default.removeItem(at: iconDirectory) }
            try? processOutput.writer.close()
            processOutput.finish {}
            log(L("  scrcpy 실행 실패: ", "  Failed to start scrcpy: ") + "\(error)")
            return (false, L("scrcpy를 실행하지 못했어요: ", "Couldn't start scrcpy: ") + error.localizedDescription)
        }
        try? processOutput.writer.close()
        sessions[target] = session
        if target == .screen, let onScreenWindowSizeChanged {
            session.screenWindowTracker = ScreenWindowSizeTracker(pid: p.processIdentifier, onChange: onScreenWindowSizeChanged)
        } else if flexDisplay, case .app(let package) = target, let profileID {
            session.screenWindowTracker = ScreenWindowSizeTracker(pid: p.processIdentifier, settleDelay: 0.45) { [weak self, weak session] size, placement in
                guard let self, let session, self.sessions[target] === session, !session.resettingDisplay,
                      let newSize = AppResolution(width: size.width, height: size.height) else { return }
                if session.savedResolution != newSize {
                    session.savedResolution = newSize
                    self.onAppResolutionChange(profileID, package, newSize)
                }
                guard session.startupFinished == nil, !session.stopRequested, session.process.isRunning,
                      self.pendingAppReset == nil, let currentWindow = session.activeFlexWindow,
                      FlexibleDisplayGeometry.shouldReapplyDisplay(from: currentWindow, to: newSize) else { return }
                self.reapplyFlexDisplay(session, target: target, package: package, newSize: newSize, placement: placement)
            }
        }
        // Without a PTY, the texture log may be buffered even after video is visible.
        // Keep the bounded startup handoff, but don't kill a possibly healthy session.
        let canDetectTimeout = target != .screen && processOutput.usesPTY
        let deadline = DispatchTime.now() + (target == .screen ? 8 : appStartupTimeout)
        activateWindow(for: target, session: session, until: deadline)
        // scrcpy instances share the same remote server-jar path. Wait for startup (not for
        // the window to close) before letting another instance push its jar.
        DispatchQueue.main.asyncAfter(deadline: deadline) { [weak self, weak session] in
            guard let self, let session, self.sessions[target] === session,
                  session.startupFinished != nil, !session.stopRequested else { return }
            if canDetectTimeout {
                guard session.process.isRunning else { return }
                // End the unsuccessful projection so Retry won't just focus a black window.
                session.startupTimedOut = true
                self.stopSession(session)
            } else {
                self.finishStartup(session)
            }
        }
        log(L("▶ 미러링 시작 pid ", "▶ Mirroring started pid ") + "\(p.processIdentifier) · \(serial) · \(scrcpy) · ADB=\(adb)")
        return (true, "")
    }

    private func activateWindow(for target: Target, session: Session, until deadline: DispatchTime) {
        guard DispatchTime.now() < deadline, sessions[target] === session,
              session.process.isRunning, !session.stopRequested else { return }
        let pid = session.process.processIdentifier
        // scrcpy is a CLI process and may not have a visible window until its first frame.
        // Match the window by PID without relying on scrcpy's version-specific log messages.
        if let app = NSRunningApplication(processIdentifier: pid), app.activationPolicy != .prohibited,
           let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]],
           let window = windows.first(where: { window in
               guard window[kCGWindowOwnerPID as String] as? pid_t == pid,
                     let layer = window[kCGWindowLayer as String] as? CGWindowLevel else { return false }
               return layer == CGWindowLevelForKey(.normalWindow) || layer == CGWindowLevelForKey(.floatingWindow)
           }) {
            if session.resetButton == nil, session.flexDisplay, case .app(let package) = target,
               let profileID = session.profileID, let windowID = window[kCGWindowNumber as String] as? CGWindowID {
                let context = AppDisplayReset(profileID: profileID, package: package, sessionID: session.id)
                let button = ProjectionResetButton(accessibilityLabel: L("기본 크기로 재설정", "Reset to Default Size")) { [weak self] in
                    self?.onAppDisplayResetRequested(context)
                }
                session.resetButton = button
                button.attach(to: windowID, ownerPID: pid)
            }
            guard !app.isActive else { return }
            // Transfer focus once. The separate always-on-top setting still controls the window level.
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

    private func lockLandscapeDisplay(id: Int, session: Session) {
        let adb = session.adb
        let serial = session.serial
        DispatchQueue.global(qos: .userInitiated).async {
            // Keep widescreen virtual displays in landscape even when an app requests portrait,
            // matching physical Android tablet display behavior. Never touches display 0.
            let command = "wm set-ignore-orientation-request -d \(id) true; wm user-rotation -d \(id) lock 0"
            _ = run(adb, ["-s", serial, "shell", command], env: Reviver.clientEnvironment, timeout: 3)
        }
    }

    private func handleOutput(_ line: String, from session: Session, target: Target) {
        // Once we commit to a timeout, wait for cleanup even if a late texture comes in.
        guard !session.startupTimedOut else { return }
        if session.lockLandscapeOrientation, !session.appliedOrientationLock,
           let displayID = Self.virtualDisplayID(line) {
            session.appliedOrientationLock = true
            lockLandscapeDisplay(id: displayID, session: session)
        }
        if let prefix = ["INFO: Texture: ", "INFO: Texture (VideoToolbox): "].first(where: { line.hasPrefix($0) }),
           Self.resolution(line.dropFirst(prefix.count), separator: "x") != nil {
            finishStartup(session)
        }
        if case .app(let package) = target, !session.stopRequested {
            let failure: String?
            if line.hasSuffix("No app found for package \"\(package)\"") || line.hasSuffix("Cannot create launch intent for app \(package)") {
                failure = L("휴대폰에 앱이 없거나 실행할 수 없어요.", "The app is missing or cannot be launched on the phone.")
            } else if line.hasSuffix("No known display id to start app \"\(package)\"") {
                failure = L("가상 화면을 열지 못했어요. 미러링 로그를 확인해 주세요.", "The virtual display was not ready. See the mirroring log.")
            } else { failure = nil }
            if let failure {
                stop(target)
                session.stopRequested = true // The process may have already exited with the same error.
                onAppLaunchError(package, failure)
            }
        }
    }

    private func reapplyFlexDisplay(_ session: Session, target: Target, package: String,
                                    newSize: AppResolution, placement: ScreenWindowPlacement?) {
        guard pendingAppReset == nil, let restart = session.restartAtSize else { return }
        session.resettingDisplay = true
        pendingAppReset = (target, { [weak self] in
            let result = restart(newSize, placement)
            if !result.ok {
                self?.onAppLaunchError(package, result.message)
            }
        })
        stopSession(session)
    }

    private func finishStartup(_ session: Session) {
        let callback = session.startupFinished
        session.startupFinished = nil
        callback?()
        restartAppDisplayIfReady()
    }

    func appDisplayResets(for profileID: UUID) -> [AppDisplayReset] {
        sessions.compactMap { target, session in
            guard case .app(let package) = target, session.profileID == profileID,
                  session.restartAtDefault != nil, isRunning(target) else { return nil }
            return AppDisplayReset(profileID: profileID, package: package, sessionID: session.id)
        }.sorted { $0.package < $1.package }
    }

    @discardableResult
    func resetAppDisplay(_ context: AppDisplayReset, onStartupFinished: (() -> Void)? = nil) -> Bool {
        let target = Target.app(context.package)
        guard pendingAppReset == nil, let session = sessions[target], isRunning(target),
              session.id == context.sessionID, session.profileID == context.profileID,
              let restart = session.restartAtDefault else { return false }
        session.resettingDisplay = true // Ignore any stale resize logs while shutting down.
        pendingAppReset = (target, { [weak self] in
            let result = restart { onStartupFinished?() }
            if !result.ok {
                self?.onAppLaunchError(context.package, result.message)
                onStartupFinished?()
            }
        })
        stopSession(session)
        onAppResolutionChange(context.profileID, context.package, nil)
        return true
    }

    private func restartAppDisplayIfReady() {
        // The old process must exit first (including scrcpy's remote cleanup), and another
        // launch must not be pushing to the same scrcpy-server.jar path concurrently.
        guard let reset = pendingAppReset, sessions[reset.target] == nil,
              sessions.values.allSatisfy({ $0.startupFinished == nil }) else { return }
        pendingAppReset = nil
        reset.start()
    }

    func stop(_ target: Target = .screen) {
        if pendingAppReset?.target == target { pendingAppReset = nil }
        guard let session = sessions[target] else { return }
        stopSession(session)
    }

    private func stopSession(_ session: Session) {
        guard !session.stopRequested else { return }
        session.stopRequested = true
        session.screenWindowTracker?.finish()
        session.resetButton?.detach()
        let p = session.process
        guard p.isRunning else { return }
        p.terminate()                       // SIGTERM → scrcpy가 정상 종료 (녹화 파일도 마무리)
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { if p.isRunning { kill(p.processIdentifier, SIGKILL) } }
    }

    func stopAll() {
        pendingAppReset = nil
        for session in sessions.values { stopSession(session) }
        // At app termination the main queue will not run the delayed SIGKILL.
        if !waitUntil(3, { !hasActiveSessions }) {
            for s in sessions.values where s.process.isRunning { kill(s.process.processIdentifier, SIGKILL) }
        }
    }
}
