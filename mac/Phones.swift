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
    static let audioKey = "mirror.audio"
    static let alwaysOnTopKey = "mirror.alwaysOnTop"
    static let turnScreenOffKey = "mirror.turnScreenOff"
    static let preventAutoLockKey = "mirror.preventAutoLock"

    var quality: MirrorQuality?
    var audio = true
    var alwaysOnTop = false
    var turnScreenOff = false
    var record = false
    var preventAutoLock = false
    var frameRate: VideoFrameRate?
    var resolution: VideoResolution?

    static func loadGlobal(_ defaults: UserDefaults = .standard) -> Self {
        Self(
            quality: nil,
            audio: defaults.object(forKey: audioKey) == nil ? true : defaults.bool(forKey: audioKey),
            alwaysOnTop: defaults.bool(forKey: alwaysOnTopKey),
            turnScreenOff: defaults.bool(forKey: turnScreenOffKey),
            record: false,
            preventAutoLock: defaults.bool(forKey: preventAutoLockKey),
            frameRate: nil,
            resolution: nil
        )
    }

    static func legacy(_ defaults: UserDefaults) -> Self {
        Self(quality: defaults.string(forKey: "mirrorQuality").flatMap(MirrorQuality.init),
             audio: defaults.object(forKey: "mirrorAudio") == nil || defaults.bool(forKey: "mirrorAudio"),
             alwaysOnTop: defaults.bool(forKey: "mirrorOnTop"), turnScreenOff: defaults.bool(forKey: "mirrorScreenOff"),
             record: defaults.bool(forKey: "mirrorRecord"))
    }
}

struct AlertSettings: Equatable {
    static let notificationsEnabledKey = "alerts.notifications.enabled"
    static let notificationsMuteWhileMirroringKey = "alerts.notifications.muteWhileMirroring"
    static let callsEnabledKey = "alerts.calls.enabled"
    static let callsShowActiveBarKey = "alerts.calls.showActiveCallBar"
    static let smsEnabledKey = "alerts.sms.enabled"
    static let smsAutoCopyKey = "alerts.sms.autoCopy"
    static let lowBatteryEnabledKey = "alerts.lowBattery.enabled"
    static let lowBatteryThresholdKey = "alerts.lowBattery.threshold"
    static let lowBatteryThresholdRange = 5...50
    static let lowBatteryThresholdStep = 5
    static let defaultLowBatteryThreshold = 20

    var notificationsEnabled = false
    var muteNotificationsWhileMirroring = true
    var callsEnabled = true
    var showActiveCallBar = true
    var smsEnabled = true
    var smsAutoCopy = true
    var lowBatteryEnabled = true
    var lowBatteryThreshold = defaultLowBatteryThreshold

    static func clampedThreshold(_ value: Int) -> Int {
        let clamped = min(lowBatteryThresholdRange.upperBound, max(lowBatteryThresholdRange.lowerBound, value))
        let snapped = Int((Double(clamped) / Double(lowBatteryThresholdStep)).rounded()) * lowBatteryThresholdStep
        return min(lowBatteryThresholdRange.upperBound, max(lowBatteryThresholdRange.lowerBound, snapped))
    }

    static func load(_ defaults: UserDefaults = .standard) -> Self {
        let rawThreshold = defaults.object(forKey: lowBatteryThresholdKey) == nil
            ? defaultLowBatteryThreshold
            : defaults.integer(forKey: lowBatteryThresholdKey)
        return Self(
            notificationsEnabled: defaults.bool(forKey: notificationsEnabledKey),
            muteNotificationsWhileMirroring: defaults.object(forKey: notificationsMuteWhileMirroringKey) == nil
                || defaults.bool(forKey: notificationsMuteWhileMirroringKey),
            callsEnabled: defaults.object(forKey: callsEnabledKey) == nil
                || defaults.bool(forKey: callsEnabledKey),
            showActiveCallBar: defaults.object(forKey: callsShowActiveBarKey) == nil
                || defaults.bool(forKey: callsShowActiveBarKey),
            smsEnabled: defaults.object(forKey: smsEnabledKey) == nil
                || defaults.bool(forKey: smsEnabledKey),
            smsAutoCopy: defaults.object(forKey: smsAutoCopyKey) == nil
                || defaults.bool(forKey: smsAutoCopyKey),
            lowBatteryEnabled: defaults.object(forKey: lowBatteryEnabledKey) == nil
                || defaults.bool(forKey: lowBatteryEnabledKey),
            lowBatteryThreshold: clampedThreshold(rawThreshold)
        )
    }
}

enum GlobalSettingsMigration {
    static let migratedKey = "settings.globalMigration.v1"

    static func migrateIfNeeded(store: PhoneStore, defaults: UserDefaults = .standard) {
        guard !defaults.bool(forKey: migratedKey) else { return }
        defer { defaults.set(true, forKey: migratedKey) }
        guard let source = store.phone(store.activeID) ?? store.phones.first else { return }

        if defaults.object(forKey: MirrorPreferences.audioKey) == nil {
            defaults.set(source.mirror.audio, forKey: MirrorPreferences.audioKey)
        }
        if defaults.object(forKey: MirrorPreferences.alwaysOnTopKey) == nil {
            defaults.set(source.mirror.alwaysOnTop, forKey: MirrorPreferences.alwaysOnTopKey)
        }
        if defaults.object(forKey: MirrorPreferences.turnScreenOffKey) == nil {
            defaults.set(source.mirror.turnScreenOff, forKey: MirrorPreferences.turnScreenOffKey)
        }
        if defaults.object(forKey: MirrorPreferences.preventAutoLockKey) == nil {
            defaults.set(source.mirror.preventAutoLock, forKey: MirrorPreferences.preventAutoLockKey)
        }
        if let quality = source.mirror.quality, defaults.object(forKey: VideoSettings.qualityKey) == nil {
            defaults.set(quality.rawValue, forKey: VideoSettings.qualityKey)
        }
        if let frameRate = source.mirror.frameRate, defaults.object(forKey: VideoSettings.frameRateKey) == nil {
            defaults.set(frameRate.rawValue, forKey: VideoSettings.frameRateKey)
        }
        if let resolution = source.mirror.resolution, defaults.object(forKey: VideoSettings.resolutionKey) == nil {
            defaults.set(resolution.rawValue, forKey: VideoSettings.resolutionKey)
        }
        if defaults.object(forKey: AlertSettings.notificationsEnabledKey) == nil {
            defaults.set(source.notifications.enabled, forKey: AlertSettings.notificationsEnabledKey)
        }
        if defaults.object(forKey: AlertSettings.notificationsMuteWhileMirroringKey) == nil {
            defaults.set(source.notifications.muteWhileMirroring, forKey: AlertSettings.notificationsMuteWhileMirroringKey)
        }
        if defaults.object(forKey: AlertSettings.callsEnabledKey) == nil {
            defaults.set(source.calls.enabled, forKey: AlertSettings.callsEnabledKey)
        }
        if defaults.object(forKey: AlertSettings.callsShowActiveBarKey) == nil {
            defaults.set(source.calls.showActiveCallBar, forKey: AlertSettings.callsShowActiveBarKey)
        }
        if defaults.object(forKey: AlertSettings.smsEnabledKey) == nil {
            defaults.set(source.sms.enabled, forKey: AlertSettings.smsEnabledKey)
        }
        if defaults.object(forKey: AlertSettings.smsAutoCopyKey) == nil {
            defaults.set(source.sms.autoCopy, forKey: AlertSettings.smsAutoCopyKey)
        }
    }
}

struct NotificationAppRecord: Identifiable, Codable, Equatable {
    var package: String
    var name: String
    var lastNotifiedAt: Date
    var enabled: Bool = true
    var id: String { package }

    static func sortedForDisplay(_ records: [NotificationAppRecord]) -> [NotificationAppRecord] {
        records.sorted { lhs, rhs in
            if lhs.enabled != rhs.enabled { return lhs.enabled && !rhs.enabled }
            if lhs.lastNotifiedAt != rhs.lastNotifiedAt { return lhs.lastNotifiedAt > rhs.lastNotifiedAt }
            let order = lhs.name.localizedStandardCompare(rhs.name)
            return order == .orderedSame ? lhs.package < rhs.package : order == .orderedAscending
        }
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
    var notificationApps: [NotificationAppRecord] = []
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
        let savedNotificationApps = (try? values.decode([NotificationAppRecord].self, forKey: .notificationApps)) ?? []
        var seenNotificationPackages = Set<String>()
        notificationApps = savedNotificationApps.filter {
            AndroidAppLaunch.isValidPackage($0.package) && seenNotificationPackages.insert($0.package).inserted
        }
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

    func recordNotificationApp(profileID: UUID, package: String, name: String, at date: Date = Date()) {
        guard AndroidAppLaunch.isValidPackage(package), phone(profileID) != nil else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayName = trimmed.isEmpty ? package : trimmed
        update(profileID) { profile in
            if let index = profile.notificationApps.firstIndex(where: { $0.package == package }) {
                profile.notificationApps[index].lastNotifiedAt = max(profile.notificationApps[index].lastNotifiedAt, date)
                if !trimmed.isEmpty && (trimmed != package || profile.notificationApps[index].name == package) {
                    profile.notificationApps[index].name = displayName
                }
            } else {
                profile.notificationApps.append(
                    NotificationAppRecord(package: package, name: displayName, lastNotifiedAt: date, enabled: true)
                )
            }
            // Keep all muted apps plus up to 150 most recently active enabled apps.
            let enabledCount = profile.notificationApps.filter(\.enabled).count
            if enabledCount > 150 {
                let disabled = profile.notificationApps.filter { !$0.enabled }
                let recentEnabled = profile.notificationApps
                    .filter(\.enabled)
                    .sorted { $0.lastNotifiedAt > $1.lastNotifiedAt }
                    .prefix(150)
                profile.notificationApps = Array(recentEnabled) + disabled
            }
        }
    }

    func setNotificationAppEnabled(_ enabled: Bool, profileID: UUID, package: String) {
        guard let profile = phone(profileID),
              let existing = profile.notificationApps.first(where: { $0.package == package }),
              existing.enabled != enabled else { return }
        update(profileID) { phone in
            guard let index = phone.notificationApps.firstIndex(where: { $0.package == package }) else { return }
            phone.notificationApps[index].enabled = enabled
        }
    }

    func isNotificationAppEnabled(profileID: UUID, package: String) -> Bool {
        phone(profileID)?.notificationApps.first(where: { $0.package == package })?.enabled ?? true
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
