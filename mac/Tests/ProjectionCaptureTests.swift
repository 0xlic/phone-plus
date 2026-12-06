import AppKit
import Foundation

@main struct ProjectionCaptureTests {
    static func main() throws {
        // 1. VideoSettings screenshot defaults & persistence
        let suite = "paneo-capture-tests-\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let initial = VideoSettings.load(defaults)
        precondition(initial.screenshotsFolder == VideoSettings.defaultScreenshotsFolder)
        precondition(initial.copyScreenshotToClipboard == true)

        defaults.set("/tmp/Custom Shots", forKey: VideoSettings.screenshotsFolderKey)
        defaults.set(false, forKey: VideoSettings.copyScreenshotToClipboardKey)
        let custom = VideoSettings.load(defaults)
        precondition(custom.screenshotsFolder.path == "/tmp/Custom Shots")
        precondition(custom.copyScreenshotToClipboard == false)

        defaults.set("relative/path", forKey: VideoSettings.screenshotsFolderKey)
        precondition(VideoSettings.load(defaults).screenshotsFolder == VideoSettings.defaultScreenshotsFolder)

        // 2. Recording timer pause/resume & formatting
        var timer = ProjectionRecordingTimer()
        precondition(timer.elapsed(at: 100) == 0)
        timer.start(at: 100)
        precondition(timer.isRunning)
        precondition(abs(timer.elapsed(at: 105.5) - 5.5) < 0.001)
        timer.pause(at: 105.5)
        precondition(!timer.isRunning)
        precondition(abs(timer.elapsed(at: 130.0) - 5.5) < 0.001)
        timer.resume(at: 130.0)
        precondition(timer.isRunning)
        precondition(abs(timer.elapsed(at: 134.5) - 10.0) < 0.001)
        timer.pause(at: 134.5)
        precondition(abs(timer.elapsed(at: 200.0) - 10.0) < 0.001)

        precondition(ProjectionRecordingTimer.format(0) == "00:00")
        precondition(ProjectionRecordingTimer.format(59.9) == "00:59")
        precondition(ProjectionRecordingTimer.format(65) == "01:05")
        precondition(ProjectionRecordingTimer.format(3661) == "1:01:01")
        precondition(ProjectionRecordingTimer.format(-5) == "00:00")

        // 3. Title-bar layout fitting & narrow-window degradation
        let wideAppIdle = ProjectionTitleBarLayout.fit(
            targetWidth: 420, isRecordingActive: false, hasReset: true,
            pillWidthWithTimer: 102, pillWidthCompact: 60
        )
        precondition(wideAppIdle == ProjectionTitleBarLayout(
            showScreenshot: true, showTimer: false, showReset: true, totalWidth: 74
        ))

        let screenIdle = ProjectionTitleBarLayout.fit(
            targetWidth: 320, isRecordingActive: false, hasReset: false,
            pillWidthWithTimer: 102, pillWidthCompact: 60
        )
        precondition(screenIdle == ProjectionTitleBarLayout(
            showScreenshot: true, showTimer: false, showReset: false, totalWidth: 48
        ))

        // Recording on standard phone window fits screenshot + timer pill + reset
        let wideAppRec = ProjectionTitleBarLayout.fit(
            targetWidth: 360, isRecordingActive: true, hasReset: true,
            pillWidthWithTimer: 102, pillWidthCompact: 60
        )
        precondition(wideAppRec?.showScreenshot == true)
        precondition(wideAppRec?.showTimer == true)
        precondition(wideAppRec?.showReset == true)

        // Narrower window drops screenshot first while preserving timer + reset
        let mediumAppRec = ProjectionTitleBarLayout.fit(
            targetWidth: 220, isRecordingActive: true, hasReset: true,
            pillWidthWithTimer: 102, pillWidthCompact: 60
        )
        precondition(mediumAppRec?.showScreenshot == false)
        precondition(mediumAppRec?.showTimer == true)
        precondition(mediumAppRec?.showReset == true)

        // Very narrow window drops timer next while keeping pause/stop pill safe from traffic lights
        let tightAppRec = ProjectionTitleBarLayout.fit(
            targetWidth: 180, isRecordingActive: true, hasReset: true,
            pillWidthWithTimer: 102, pillWidthCompact: 60
        )
        precondition(tightAppRec?.showScreenshot == false)
        precondition(tightAppRec?.showTimer == false)
        precondition(tightAppRec?.showReset == true)

        // Ultra-narrow window still keeps pause/stop controls reachable
        let tinyRec = ProjectionTitleBarLayout.fit(
            targetWidth: 150, isRecordingActive: true, hasReset: true,
            pillWidthWithTimer: 102, pillWidthCompact: 60
        )
        precondition(tinyRec?.showScreenshot == false)
        precondition(tinyRec?.showTimer == false)
        precondition(tinyRec?.showReset == false)
        precondition(tinyRec?.totalWidth == 60)

        // 4. Capture protocol reply parsing
        precondition(ScreenMirror.CaptureReply.parse("PANEO_CAPTURE:SCREENSHOT_OK 1 /tmp/Paneo Shot 1.bmp")
                     == .screenshotOK(id: 1, path: "/tmp/Paneo Shot 1.bmp"))
        precondition(ScreenMirror.CaptureReply.parse("PANEO_CAPTURE:SCREENSHOT_ERR 2 no_frame")
                     == .screenshotError(id: 2, reason: "no_frame"))
        precondition(ScreenMirror.CaptureReply.parse("PANEO_CAPTURE:REC_STARTED 3 /Users/u/Movies/Paneo 2026.mp4")
                     == .recordingStarted(id: 3, path: "/Users/u/Movies/Paneo 2026.mp4"))
        precondition(ScreenMirror.CaptureReply.parse("PANEO_CAPTURE:REC_PAUSED 4")
                     == .recordingPaused(id: 4))
        precondition(ScreenMirror.CaptureReply.parse("PANEO_CAPTURE:REC_RESUMED 5")
                     == .recordingResumed(id: 5))
        precondition(ScreenMirror.CaptureReply.parse("PANEO_CAPTURE:REC_STOPPED 6 /tmp/My Video.mp4")
                     == .recordingStopped(id: 6, path: "/tmp/My Video.mp4"))
        precondition(ScreenMirror.CaptureReply.parse("PANEO_CAPTURE:REC_ERR 7 no_frames")
                     == .recordingError(id: 7, reason: "no_frames"))
        precondition(ScreenMirror.CaptureReply.parse("PANEO_CAPTURE:UI_ACTION 0 screenshot")
                     == .uiAction("screenshot"))
        precondition(ScreenMirror.CaptureReply.parse("PANEO_CAPTURE:UI_ACTION 0 record_start")
                     == .uiAction("record_start"))
        precondition(ScreenMirror.CaptureReply.parse("PANEO_CAPTURE:UI_ACTION 0") == nil)
        precondition(ScreenMirror.CaptureReply.parse("INFO: Texture: 1080x2400") == nil)
        precondition(ScreenMirror.CaptureReply.parse("PANEO_CAPTURE:SCREENSHOT_OK bad /tmp/a.bmp") == nil)
        precondition(ScreenMirror.CaptureReply.parse("PANEO_CAPTURE:UNKNOWN 1") == nil)

        // 5. scrcpy metadata liveCapture capability parsing
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let meta = root.appendingPathComponent("paneo-scrcpy.json")
        try Data("{\"hiDPIFlex\":true,\"shortcutMapping\":1,\"liveCapture\":1,\"nativeTitleBar\":1}".utf8).write(to: meta)
        let scrcpyPath = root.appendingPathComponent("scrcpy").path
        precondition(ScreenMirror.scrcpyMetadata(for: scrcpyPath)?.liveCapture == true)
        precondition(ScreenMirror.scrcpyMetadata(for: scrcpyPath)?.nativeTitleBar == true)

        try Data("{\"hiDPIFlex\":true,\"shortcutMapping\":1}".utf8).write(to: meta)
        precondition(ScreenMirror.scrcpyMetadata(for: scrcpyPath)?.liveCapture == false)
        precondition(ScreenMirror.scrcpyMetadata(for: scrcpyPath)?.nativeTitleBar == false)

        print("Projection capture settings, timer, title-bar layout, protocol parsing and capability tests passed")
    }
}
