import Foundation

/// Parsed snapshot of Android's `dumpsys battery` output.
struct AndroidBattery: Equatable {
    enum ChargingState: Equatable {
        case discharging
        case charging
        case full
        case notCharging
    }

    let level: Int
    let state: ChargingState
    let isPlugged: Bool

    var isCharging: Bool { state == .charging }
    var isLow: Bool { isLow(threshold: 20) }

    func isLow(threshold: Int) -> Bool {
        level <= threshold && !isCharging && !isPlugged
    }

    /// SF Symbol name compatible with macOS 13 and later.
    var symbolName: String {
        if isCharging || (state == .full && isPlugged) { return "battery.100.bolt" }
        switch level {
        case 88...: return "battery.100"
        case 63..<88: return "battery.75"
        case 38..<63: return "battery.50"
        case 13..<38: return "battery.25"
        default: return "battery.0"
        }
    }

    /// Parses standard Android `dumpsys battery` output.
    static func parse(_ output: String) -> AndroidBattery? {
        var rawLevel: Int?
        var rawScale: Int?
        var rawStatus: Int?
        var present: Bool?
        var acPowered = false
        var usbPowered = false
        var wirelessPowered = false
        var dockPowered = false

        for line in output.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard let colon = trimmed.firstIndex(of: ":") else { continue }
            let key = trimmed[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = trimmed[trimmed.index(after: colon)...].trimmingCharacters(in: .whitespaces).lowercased()
            switch key {
            case "level":
                rawLevel = Int(value)
            case "scale":
                rawScale = Int(value)
            case "status":
                rawStatus = Int(value)
            case "present":
                if value == "true" { present = true }
                else if value == "false" { present = false }
            case "ac powered":
                acPowered = value == "true"
            case "usb powered":
                usbPowered = value == "true"
            case "wireless powered":
                wirelessPowered = value == "true"
            case "dock powered":
                dockPowered = value == "true"
            default:
                break
            }
        }

        if present == false { return nil }
        guard let rawLevel, rawLevel >= 0 else { return nil }
        let scale = (rawScale ?? 100) > 0 ? (rawScale ?? 100) : 100
        let percentage = min(100, max(0, Int((Double(rawLevel) * 100.0 / Double(scale)).rounded())))
        let isPlugged = acPowered || usbPowered || wirelessPowered || dockPowered

        let state: ChargingState
        switch rawStatus {
        case 2: // BatteryManager.BATTERY_STATUS_CHARGING
            state = .charging
        case 5: // BatteryManager.BATTERY_STATUS_FULL
            state = .full
        case 4: // BatteryManager.BATTERY_STATUS_NOT_CHARGING
            state = isPlugged ? .notCharging : .discharging
        case 3: // BatteryManager.BATTERY_STATUS_DISCHARGING
            state = .discharging
        default:
            if isPlugged {
                state = percentage >= 100 ? .full : .charging
            } else {
                state = .discharging
            }
        }

        return AndroidBattery(level: percentage, state: state, isPlugged: isPlugged)
    }
}
