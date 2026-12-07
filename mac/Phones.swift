import Foundation
import Combine

enum VideoFrameRate: Int, CaseIterable, Codable {
    case device = 0, fps30 = 30, fps60 = 60

    var title: String { self == .device ? L("Follow device") : L("{0} fps", String(rawValue)) }
}

enum VideoResolution: Int, CaseIterable, Codable {
    case original = 0, hd = 1280, fullHD = 1920

    var title: String {
        switch self {
        case .original: return L("Original resolution")
        case .hd: return "720p"
        case .fullHD: return "1080p"
        }
    }
}

struct VideoSettings {
    static let qualityKey = "video.defaultQuality"
    static let frameRateKey = "video.frameRate"
    static let resolutionKey = "video.resolution"
    static let customBitRateKey = "video.useCustomBitRate"
    static let bitRateKey = "video.bitRate"
    static let recordingsFolderKey = "video.recordingsFolder"
    static let recordAudioKey = "video.recordAudio"
    static let revealRecordingKey = "video.revealRecording"
    static let screenshotsFolderKey = "video.screenshotsFolder"
    static let copyScreenshotToClipboardKey = "video.copyScreenshotToClipboard"
    static let bitRateRange = 1...100
    static let defaultBitRate = 8

    var quality: MirrorQuality = .normal
    var frameRate: VideoFrameRate = .device
    var resolution: VideoResolution = .original
    var customBitRate: Int?
    var recordingsFolder = defaultRecordingsFolder
    var recordAudio = true
    var revealRecording = false
    var screenshotsFolder = defaultScreenshotsFolder
    var copyScreenshotToClipboard = true

    static var defaultRecordingsFolder: URL { home.appendingPathComponent("Movies", isDirectory: true) }
    static var defaultScreenshotsFolder: URL { home.appendingPathComponent("Pictures", isDirectory: true) }

    static func recordingsFolder(for path: String) -> URL {
        path.hasPrefix("/") ? URL(fileURLWithPath: path, isDirectory: true) : defaultRecordingsFolder
    }

    static func screenshotsFolder(for path: String) -> URL {
        path.hasPrefix("/") ? URL(fileURLWithPath: path, isDirectory: true) : defaultScreenshotsFolder
    }

    static func load(_ defaults: UserDefaults = .standard) -> Self {
        let bitRate = defaults.integer(forKey: bitRateKey)
        return Self(
            quality: defaults.string(forKey: qualityKey).flatMap(MirrorQuality.init) ?? .normal,
            frameRate: VideoFrameRate(rawValue: defaults.integer(forKey: frameRateKey)) ?? .device,
            resolution: VideoResolution(rawValue: defaults.integer(forKey: resolutionKey)) ?? .original,
            customBitRate: defaults.bool(forKey: customBitRateKey)
                ? (bitRateRange.contains(bitRate) ? bitRate : defaultBitRate) : nil,
            recordingsFolder: recordingsFolder(for: defaults.string(forKey: recordingsFolderKey) ?? ""),
            recordAudio: defaults.object(forKey: recordAudioKey) == nil || defaults.bool(forKey: recordAudioKey),
            revealRecording: defaults.bool(forKey: revealRecordingKey),
            screenshotsFolder: screenshotsFolder(for: defaults.string(forKey: screenshotsFolderKey) ?? ""),
            copyScreenshotToClipboard: defaults.object(forKey: copyScreenshotToClipboardKey) == nil
                || defaults.bool(forKey: copyScreenshotToClipboardKey)
        )
    }

    func arguments(for preferences: MirrorPreferences) -> [String] {
        let bitRate = preferences.quality?.rawValue ?? customBitRate.map { "\($0)M" } ?? quality.rawValue
        let fps = preferences.frameRate ?? frameRate
        let size = preferences.resolution ?? resolution
        var arguments = ["--video-bit-rate=\(bitRate)"]
        if fps != .device { arguments.append("--max-fps=\(fps.rawValue)") }
        if size != .original { arguments.append("--max-size=\(size.rawValue)") }
        return arguments
    }
}

struct MirrorPreferences: Codable, Equatable {
    var quality: MirrorQuality?
    var audio = true
    var alwaysOnTop = false
    var turnScreenOff = false
    var record = false
    var preventAutoLock = false
    var frameRate: VideoFrameRate?
    var resolution: VideoResolution?

    static func legacy(_ defaults: UserDefaults) -> Self {
        Self(quality: defaults.string(forKey: "mirrorQuality").flatMap(MirrorQuality.init),
             audio: defaults.object(forKey: "mirrorAudio") == nil || defaults.bool(forKey: "mirrorAudio"),
             alwaysOnTop: defaults.bool(forKey: "mirrorOnTop"), turnScreenOff: defaults.bool(forKey: "mirrorScreenOff"),
             record: defaults.bool(forKey: "mirrorRecord"))
    }
}

extension MirrorPreferences {
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        quality = try values.decodeIfPresent(MirrorQuality.self, forKey: .quality)
        audio = try values.decode(Bool.self, forKey: .audio)
        alwaysOnTop = try values.decode(Bool.self, forKey: .alwaysOnTop)
        turnScreenOff = try values.decode(Bool.self, forKey: .turnScreenOff)
        record = try values.decode(Bool.self, forKey: .record)
        preventAutoLock = try values.decodeIfPresent(Bool.self, forKey: .preventAutoLock) ?? false
        frameRate = try? values.decode(VideoFrameRate.self, forKey: .frameRate)
        resolution = try? values.decode(VideoResolution.self, forKey: .resolution)
    }
}

struct ProjectionApp: Identifiable, Hashable, Codable {
    var package: String
    var name: String
    var isSystem = false
    var id: String { package }

    // The flag comes from the live catalog, not the saved app shortcut.
    private enum CodingKeys: String, CodingKey { case package, name }
}

struct AppResolution: Codable, Equatable {
    let width: Int
    let height: Int

    init?(width: Int, height: Int) {
        guard (1...16384).contains(width), (1...16384).contains(height) else { return nil }
        self.width = width
        self.height = height
    }
}

enum AppDisplayMode: String, Codable { case phone, flexible, tablet }

struct PhoneNotificationPreferences: Codable, Equatable {
    var enabled = false
    var muteWhileMirroring = true

    init(enabled: Bool = false, muteWhileMirroring: Bool = true) {
        self.enabled = enabled
        self.muteWhileMirroring = muteWhileMirroring
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try values.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        muteWhileMirroring = try values.decodeIfPresent(Bool.self, forKey: .muteWhileMirroring) ?? true
    }
}

struct PhoneCallPreferences: Codable, Equatable {
    var enabled = true
    var showActiveCallBar = true

    init(enabled: Bool = true, showActiveCallBar: Bool = true) {
        self.enabled = enabled
        self.showActiveCallBar = showActiveCallBar
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try values.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        showActiveCallBar = try values.decodeIfPresent(Bool.self, forKey: .showActiveCallBar) ?? true
    }
}

struct PhoneSmsPreferences: Codable, Equatable {
    var enabled = true
    var autoCopy = true

    init(enabled: Bool = true, autoCopy: Bool = true) {
        self.enabled = enabled
        self.autoCopy = autoCopy
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try values.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        autoCopy = try values.decodeIfPresent(Bool.self, forKey: .autoCopy) ?? true
    }
}

struct PhoneProfile: Identifiable, Codable {
    var id = UUID()
    var name: String
    var model: String
    var service: String? = nil
    var hardwareSerial: String? = nil
    var address: String? = nil
    var transport: PhoneTransport = .wireless
    var usbSerial: String? = nil
    var mirror = MirrorPreferences()
    var notifications = PhoneNotificationPreferences()
    var calls = PhoneCallPreferences()
    var sms = PhoneSmsPreferences()
    var apps: [ProjectionApp] = []
    var appResolutions: [String: AppResolution] = [:]
    var screenWindowSize: ScreenWindowSize? = nil
    var appDisplayModes: [String: AppDisplayMode] = [:]

    var hasWireless: Bool { transport == .wireless || service != nil || address != nil }
    var hasUSB: Bool { transport == .usb || usbSerial != nil }

    func matchesUSBSerial(_ serial: String) -> Bool {
        guard !serial.isEmpty else { return false }
        if let usbSerial, !usbSerial.isEmpty, usbSerial.caseInsensitiveCompare(serial) == .orderedSame { return true }
        if let hardwareSerial, !hardwareSerial.isEmpty, hardwareSerial.caseInsensitiveCompare(serial) == .orderedSame { return true }
        return false
    }
}

extension PhoneProfile {
    // Earlier versions saved only wireless profiles without a transport field.
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(UUID.self, forKey: .id)
        name = try values.decode(String.self, forKey: .name)
        model = try values.decode(String.self, forKey: .model)
        service = try values.decodeIfPresent(String.self, forKey: .service)
        hardwareSerial = try values.decodeIfPresent(String.self, forKey: .hardwareSerial)
        address = try values.decodeIfPresent(String.self, forKey: .address)
        transport = try values.decodeIfPresent(PhoneTransport.self, forKey: .transport) ?? .wireless
        usbSerial = try values.decodeIfPresent(String.self, forKey: .usbSerial)
        mirror = try values.decode(MirrorPreferences.self, forKey: .mirror)
        notifications = (try? values.decode(PhoneNotificationPreferences.self, forKey: .notifications)) ?? PhoneNotificationPreferences()
        calls = (try? values.decode(PhoneCallPreferences.self, forKey: .calls)) ?? PhoneCallPreferences()
        sms = (try? values.decode(PhoneSmsPreferences.self, forKey: .sms)) ?? PhoneSmsPreferences()
        apps = try values.decode([ProjectionApp].self, forKey: .apps)
        // Missing in older profiles. Invalid size preferences must not prevent loading a phone.
        screenWindowSize = try? values.decode(ScreenWindowSize.self, forKey: .screenWindowSize)
        struct SavedSize: Decodable {
            let size: AppResolution?
            init(from decoder: Decoder) {
                size = (try? AppResolution(from: decoder)).flatMap { AppResolution(width: $0.width, height: $0.height) }
            }
        }
        let sizes = (try? values.decode([String: SavedSize].self, forKey: .appResolutions)) ?? [:]
        appResolutions = sizes.filter { AndroidAppLaunch.isValidPackage($0.key) }.compactMapValues(\.size)
        let modes = (try? values.decode([String: String].self, forKey: .appDisplayModes)) ?? [:]
        appDisplayModes = modes.filter { AndroidAppLaunch.isValidPackage($0.key) }.compactMapValues(AppDisplayMode.init(rawValue:))
    }
}

// All published state and writes are owned by the main thread. Save the list,
// active choice, and deliberate disconnect together so they survive a restart.
final class PhoneStore: ObservableObject {
    private struct Saved: Codable {
        var phones: [PhoneProfile]
        var activeID: UUID?
        var paused: Bool
    }
    private let defaults: UserDefaults
    private let key = "phoneProfiles.v1"
    @Published private(set) var phones: [PhoneProfile] = []
    @Published private(set) var activeID: UUID?
    private(set) var paused = false

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: key), let saved = try? JSONDecoder().decode(Saved.self, from: data) {
            phones = saved.phones
            activeID = saved.phones.contains { $0.id == saved.activeID } ? saved.activeID : nil
            paused = saved.paused
        } else if defaults.object(forKey: key) == nil, let addr = defaults.string(forKey: "lastAddr") {
            let name = defaults.string(forKey: "lastPhoneName") ?? L("Phone")
            let phone = PhoneProfile(name: name, model: name, address: addr, mirror: .legacy(defaults))
            phones = [phone]
            activeID = phone.id
            save()
        }
    }

    func phone(_ id: UUID?) -> PhoneProfile? { phones.first { $0.id == id } }

    func update(_ id: UUID, _ change: (inout PhoneProfile) -> Void) {
        guard let index = phones.firstIndex(where: { $0.id == id }) else { return }
        change(&phones[index])
        save()
    }

    func setAppResolution(_ size: AppResolution?, profileID: UUID, package: String) {
        guard let profile = phone(profileID), AndroidAppLaunch.isValidPackage(package),
              profile.appResolutions[package] != size else { return }
        update(profileID) { $0.appResolutions[package] = size }
    }

    func setAppDisplayMode(_ mode: AppDisplayMode, profileID: UUID, package: String) {
        guard let profile = phone(profileID), profile.apps.contains(where: { $0.package == package }),
              (profile.appDisplayModes[package] ?? .phone) != mode else { return }
        update(profileID) { $0.appDisplayModes[package] = mode == .phone ? nil : mode }
    }

    func add(_ phone: PhoneProfile) {
        phones.append(phone)
        save()
    }

    func select(_ id: UUID?, paused: Bool = false) {
        guard id == nil || phone(id) != nil else { return }
        self.paused = paused
        activeID = id
        save()
    }

    func remove(_ id: UUID) {
        if activeID == id { activeID = nil; paused = false }
        phones.removeAll { $0.id == id }
        save()
    }

    private func save() {
        if let data = try? JSONEncoder().encode(Saved(phones: phones, activeID: activeID, paused: paused)) {
            defaults.set(data, forKey: key)
        }
    }
}

struct ProjectionCatalogError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

enum ProjectionCatalog {
    /// scrcpy lists launchable system (` * `) and non-system (` - `) apps.
    /// A label that fills the column puts the package on an indented new line.
    static func parse(_ output: String) -> [ProjectionApp]? {
        let lines = output.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        guard let start = lines.firstIndex(where: { $0.hasSuffix("List of apps:") }) else { return nil }
        var apps: [ProjectionApp] = []
        var seen = Set<String>()
        func append(_ label: Substring, _ package: String, isSystem: Bool) {
            guard AndroidAppLaunch.isValidPackage(package), seen.insert(package).inserted else { return }
            let name = label.trimmingCharacters(in: .whitespaces)
            apps.append(ProjectionApp(package: package, name: name.isEmpty ? package : name, isSystem: isSystem))
        }
        let rows = lines.dropFirst(start + 1)
        for index in rows.indices {
            let line = rows[index]
            let isSystem = line.hasPrefix(" * ")
            guard isSystem || line.hasPrefix(" - ") else { continue }
            let row = line.dropFirst(3)
            let next = rows.index(after: index)
            // Prefer the continuation: a long label can end in a package-like word.
            if next != rows.endIndex, rows[next].hasPrefix("   ") {
                append(row, rows[next].trimmingCharacters(in: .whitespaces), isSystem: isSystem)
            } else if let package = row.split(whereSeparator: \.isWhitespace).last, package.startIndex != row.startIndex {
                append(row[..<package.startIndex], String(package), isSystem: isSystem)
            }
        }
        return apps.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}
