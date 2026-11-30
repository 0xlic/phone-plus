// 화면 미러링 (scrcpy) — 이 앱이 소유한 adb 서버를 그대로 쓴다.
// scrcpy를 `ADB=<앱이 찾은 adb>` 환경변수로 실행해, 다른 adb(Homebrew 등)가 버전 불일치로 서버를 죽이는 일을 막는다.
// 기기는 앱이 알고 있는 무선 serial을 `-s`로 지정 → USB가 같이 꽂혀 있어도 무선으로 미러링.
import AppKit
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
        // Accept the legacy package-only route and the profile-bound route.
        let prefix = "phoneplus://launch?package="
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

final class ScreenMirror {
    enum Target: Hashable { case screen, app(String) }

    private final class Session {
        let process = Process()
        let serial: String
        let forwardsAudio: Bool
        var stopRequested = false
        var recording = false
        var startupFinished: (() -> Void)?
        var partialLine = Data()

        init(serial: String, forwardsAudio: Bool) {
            self.serial = serial
            self.forwardsAudio = forwardsAudio
        }
    }

    // Session state and callbacks belong to the main queue.
    private var sessions: [Target: Session] = [:]
    var onExit: (Target, Int32, Bool) -> Void = { _, _, _ in }
    var onAppLaunchError: (String, String) -> Void = { _, _ in }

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
        let iconOption: IconOption?

        init(help: String, exitCode: Int32) {
            let flags = Set(help.split(whereSeparator: \.isNewline).compactMap { line in
                line.split(whereSeparator: { $0.isWhitespace || $0 == "[" || $0 == "=" }).first
            })
            canLaunch = exitCode == 0 && flags.contains("--new-display") && flags.contains("--start-app")
                && flags.contains("--no-vd-system-decorations")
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
        // Android icons need the shortcut mask and Dock grid. Phone Plus already has both.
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
        let directory = files.temporaryDirectory.appendingPathComponent("phone-plus-mirror-icon-\(UUID())", isDirectory: true)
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
        guard let icon = NSImage(contentsOf: directory.appendingPathComponent("scrcpy.png")) else { return nil }
        let bundle = directory.appendingPathComponent("Projection.app", isDirectory: true)
        let contents = bundle.appendingPathComponent("Contents", isDirectory: true)
        let binaries = contents.appendingPathComponent("MacOS", isDirectory: true)
        let executable = binaries.appendingPathComponent("scrcpy")
        let info = ["CFBundleIdentifier": "io.github.0xlic.phone-plus.projection.\(identifier)",
                    "CFBundleName": title, "CFBundleDisplayName": title,
                    "CFBundleExecutable": "scrcpy", "CFBundlePackageType": "APPL", "CFBundleVersion": "1"]
        do {
            let files = FileManager.default
            try files.createDirectory(at: binaries, withIntermediateDirectories: true)
            // Use the installed executable directly; keep its signature, dependencies and resolved resource paths.
            try files.createSymbolicLink(at: executable, withDestinationURL: scrcpy)
            let plist = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            try plist.write(to: contents.appendingPathComponent("Info.plist"))
            // SDL registers the app before loading scrcpy.png. Give LaunchServices the same icon first.
            return NSWorkspace.shared.setIcon(icon, forFile: bundle.path) ? executable : nil
        } catch { return nil }
    }

    /// 무선 기기(serial)로 scrcpy를 띄운다. adb는 앱이 찾은 것을 그대로 쓴다.
    func start(_ target: Target, scrcpy: String, adb: String, serial: String, title: String,
               preferences: MirrorPreferences, appIcon: (url: URL, option: IconOption?)? = nil,
               onStartupFinished: @escaping () -> Void) -> (ok: Bool, message: String) {
        guard !isRunning(target) else {
            DispatchQueue.main.async(execute: onStartupFinished)
            return (true, "")
        }
        var args = ["-s", serial, "--video-bit-rate=\(preferences.quality.rawValue)", "--window-title=\(title)"]
        if preferences.alwaysOnTop { args.append("--always-on-top") }
        // scrcpy captures device-wide audio, not just the audio of a virtual display.
        let forwardsAudio = preferences.audio && !sessions.values.contains {
            $0.serial == serial && $0.forwardsAudio && $0.process.isRunning
        }
        if !forwardsAudio { args.append("--no-audio") }
        switch target {
        case .screen:
            args += ["--stay-awake", "--keyboard=uhid"]   // HID 키보드: 한글 입력 호환
            if preferences.turnScreenOff { args.append("--turn-screen-off") }
            if preferences.record {
                let f = DateFormatter(); f.dateFormat = "yyyyMMdd-HHmmss"
                let file = home.appendingPathComponent("Movies").appendingPathComponent("\(appName) \(f.string(from: Date())).mp4")
                args.append("--record=\(file.path)")
            }
        case .app(let package):
            // The default SDK keyboard targets this virtual display, unlike UHID on older Android releases.
            // Keep the wallpaper service off the virtual display; it can disrupt the phone's home wallpaper.
            args += ["--new-display", "--no-vd-system-decorations", "--start-app=\(package)", "--no-power-on"]
        }

        let session = Session(serial: serial, forwardsAudio: forwardsAudio)
        session.recording = target == .screen && preferences.record
        session.startupFinished = onStartupFinished
        let p = session.process
        p.executableURL = URL(fileURLWithPath: scrcpy)
        p.arguments = args
        // ADB: 앱의 adb를 쓰게 함 (서버 버전 불일치 방지). PATH: scrcpy 폴더를 앞에 (scrcpy-server 탐색용)
        var env = ProcessInfo.processInfo.environment
        env.merge(Reviver.clientEnvironment) { _, new in new }
        env["ADB"] = adb
        env["PATH"] = (scrcpy as NSString).deletingLastPathComponent + ":" + (env["PATH"] ?? "/usr/bin:/bin")
        var iconDirectory: URL?
        if let appIcon, let directory = Self.prepareIconDirectory(from: appIcon.url, option: appIcon.option, target: target) {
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
        let pipe = Pipe()
        p.standardOutput = pipe; p.standardError = pipe
        pipe.fileHandleForReading.readabilityHandler = { [weak self, weak session] handle in
            let data = handle.availableData
            guard !data.isEmpty else { handle.readabilityHandler = nil; return }
            try? output?.write(contentsOf: data)
            DispatchQueue.main.async { [weak self, weak session] in
                guard let self, let session, self.sessions[target] === session else { return }
                self.handleOutput(data, from: session, target: target)
            }
        }
        p.terminationHandler = { [weak self, weak session, iconDirectory] proc in
            if let iconDirectory { try? FileManager.default.removeItem(at: iconDirectory) }
            let code = proc.terminationStatus
            DispatchQueue.main.async { [weak self, weak session] in
                guard let self, let session, self.sessions[target] === session else { return }
                self.sessions.removeValue(forKey: target)
                log(L("  미러링 종료, 코드 ", "  Mirroring ended, code ") + "\(code) · \(title)")
                self.onExit(target, code, session.stopRequested)
                self.finishStartup(session)
            }
        }
        do { try p.run() } catch {
            if let iconDirectory { try? FileManager.default.removeItem(at: iconDirectory) }
            pipe.fileHandleForReading.readabilityHandler = nil
            log(L("  scrcpy 실행 실패: ", "  Failed to start scrcpy: ") + "\(error)")
            return (false, L("scrcpy를 실행하지 못했어요: ", "Couldn't start scrcpy: ") + error.localizedDescription)
        }
        sessions[target] = session
        let startupDeadline = DispatchTime.now() + 8
        activateWindow(for: target, session: session, until: startupDeadline)
        // scrcpy instances share the same remote server-jar path. Wait for startup (not for
        // the window to close) before letting another instance push its jar. Bound the wait
        // in case a scrcpy build does not emit the expected startup log.
        DispatchQueue.main.asyncAfter(deadline: startupDeadline) { [weak self, weak session] in
            if let session { self?.finishStartup(session) }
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
           windows.contains(where: { window in
               guard window[kCGWindowOwnerPID as String] as? pid_t == pid,
                     let layer = window[kCGWindowLayer as String] as? CGWindowLevel else { return false }
               return layer == CGWindowLevelForKey(.normalWindow) || layer == CGWindowLevelForKey(.floatingWindow)
           }) {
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

    private func handleOutput(_ data: Data, from session: Session, target: Target) {
        session.partialLine.append(data)
        while let newline = session.partialLine.firstIndex(of: 10) {
            let line = String(decoding: session.partialLine[..<newline], as: UTF8.self)
            session.partialLine.removeFirst(newline - session.partialLine.startIndex + 1)
            if line.hasPrefix("INFO: Texture:") { finishStartup(session) }
            if case .app(let package) = target, !session.stopRequested {
                let failure: String?
                if line.hasSuffix("No app found for package \"\(package)\"") || line.hasSuffix("Cannot create launch intent for app \(package)") {
                    failure = L("휴대폰에 앱이 없거나 실행할 수 없어요.", "The app is missing or cannot be launched on the phone.")
                } else if line.hasSuffix("No known display id to start app \"\(package)\"") {
                    failure = L("가상 화면을 열지 못했어요. 미러링 로그를 확인해 주세요.", "The virtual display was not ready. See the mirroring log.")
                } else { failure = nil }
                if let failure {
                    stop(target)
                    onAppLaunchError(package, failure)
                }
            }
        }
        if session.partialLine.count > 4096 { session.partialLine.removeAll() }
    }

    private func finishStartup(_ session: Session) {
        let callback = session.startupFinished
        session.startupFinished = nil
        callback?()
    }

    func stop(_ target: Target = .screen) {
        guard let session = sessions[target], session.process.isRunning, !session.stopRequested else { return }
        session.stopRequested = true
        let p = session.process
        p.terminate()                       // SIGTERM → scrcpy가 정상 종료 (녹화 파일도 마무리)
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { if p.isRunning { kill(p.processIdentifier, SIGKILL) } }
    }

    func stopAll() {
        for target in sessions.keys { stop(target) }
        // At app termination the main queue will not run the delayed SIGKILL.
        if !waitUntil(3, { !hasActiveSessions }) {
            for s in sessions.values where s.process.isRunning { kill(s.process.processIdentifier, SIGKILL) }
        }
    }
}
