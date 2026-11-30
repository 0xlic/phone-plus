import Foundation
import Combine

struct MirrorPreferences: Codable, Equatable {
    var quality: MirrorQuality = .normal
    var audio = true
    var alwaysOnTop = false
    var turnScreenOff = false
    var record = false

    static func legacy(_ defaults: UserDefaults) -> Self {
        Self(quality: defaults.string(forKey: "mirrorQuality").flatMap(MirrorQuality.init) ?? .normal,
             audio: defaults.object(forKey: "mirrorAudio") == nil || defaults.bool(forKey: "mirrorAudio"),
             alwaysOnTop: defaults.bool(forKey: "mirrorOnTop"), turnScreenOff: defaults.bool(forKey: "mirrorScreenOff"),
             record: defaults.bool(forKey: "mirrorRecord"))
    }
}

struct ProjectionApp: Identifiable, Hashable, Codable {
    var package: String
    var name: String
    var id: String { package }
}

enum PhoneTransport: String, Codable { case wireless, usb }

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
    var apps: [ProjectionApp] = []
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
        apps = try values.decode([ProjectionApp].self, forKey: .apps)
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
            let name = defaults.string(forKey: "lastPhoneName") ?? L("휴대폰", "Phone")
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
    /// Keep scrcpy's non-system (` - `) launchable apps and their Android labels.
    /// Names too wide for the column put the package on a new line.
    static func parse(_ output: String) -> [ProjectionApp]? {
        let lines = output.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        guard let start = lines.firstIndex(where: { $0.hasSuffix("List of apps:") }) else { return nil }
        var apps: [ProjectionApp] = []
        var seen = Set<String>()
        var continuedName: String?
        func append(_ name: String, _ package: String) {
            guard AndroidAppLaunch.isValidPackage(package), seen.insert(package).inserted else { return }
            apps.append(ProjectionApp(package: package, name: name.isEmpty ? package : name))
        }
        for line in lines.dropFirst(start + 1) {
            if line.hasPrefix(" - ") {
                let row = String(line.dropFirst(3)).trimmingCharacters(in: .whitespacesAndNewlines)
                if let space = row.lastIndex(where: { $0.isWhitespace }),
                   AndroidAppLaunch.isValidPackage(String(row[row.index(after: space)...])) {
                    append(String(row[..<space]).trimmingCharacters(in: .whitespaces), String(row[row.index(after: space)...]))
                    continuedName = nil
                } else { continuedName = row }
            } else if let name = continuedName, line.hasPrefix("   ") {
                append(name, line.trimmingCharacters(in: .whitespacesAndNewlines))
                continuedName = nil
            } else { continuedName = nil }
        }
        return apps.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}
