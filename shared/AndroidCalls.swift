import Foundation

/// Normalized lifecycle phase of the active phone call on the connected Android device.
enum AndroidCallPhase: String, Equatable {
    case idle
    case incoming
    case dialing
    case active
}

/// Wire events emitted by `com.lichen.paneo.CallBridge` over stdout.
enum AndroidCallBridgeEvent: Equatable {
    case ready(push: Bool)
    case state(rawState: Int, number: String?)
    case result(id: String, ok: Bool, detail: String)

    static func parse(_ line: String) -> Self? {
        let trimmed = line.trimmingCharacters(in: .newlines)
        guard !trimmed.isEmpty else { return nil }
        let parts = trimmed.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
        guard let tag = parts.first else { return nil }
        switch tag {
        case "READY":
            let mode = parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespaces) : ""
            return .ready(push: mode == "push")
        case "STATE":
            guard parts.count >= 2, let raw = Int(parts[1].trimmingCharacters(in: .whitespaces)) else { return nil }
            let rawNum = parts.count >= 3 ? parts[2] : ""
            return .state(rawState: raw, number: AndroidCallFormatting.cleanPhoneNumber(rawNum))
        case "RESULT":
            guard parts.count >= 3 else { return nil }
            let id = parts[1].trimmingCharacters(in: .whitespaces)
            let ok = parts[2].trimmingCharacters(in: .whitespaces) == "ok"
            let detail = parts.count >= 4 ? parts[3...].joined(separator: "\t") : ""
            return .result(id: id, ok: ok, detail: detail)
        default:
            return nil
        }
    }
}

/// Snapshot parsed from `adb shell dumpsys telephony.registry` (single- and dual-SIM).
struct AndroidTelephonyRegistrySnapshot: Equatable {
    struct Slot: Equatable {
        let phoneID: Int
        let callState: Int
        let ringingCallState: Int
        let foregroundCallState: Int
        let backgroundCallState: Int
        let incomingNumber: String?

        /// PreciseCallState values from AOSP `android.telephony.PreciseCallState`:
        /// 0=IDLE, 1=ACTIVE, 2=HOLDING, 3=DIALING, 4=ALERTING, 5=INCOMING, 6=WAITING, 7=DISCONNECTED, 8=DISCONNECTING
        var phase: AndroidCallPhase {
            if ringingCallState == 5 || ringingCallState == 6 || callState == 1 {
                return .incoming
            }
            if foregroundCallState == 1 || foregroundCallState == 2
                || backgroundCallState == 1 || backgroundCallState == 2 {
                return .active
            }
            if foregroundCallState == 3 || foregroundCallState == 4 {
                return .dialing
            }
            if callState == 2 {
                return .active
            }
            return .idle
        }
    }

    let slots: [Slot]

    var phase: AndroidCallPhase {
        let phases = slots.map(\.phase)
        if phases.contains(.incoming) { return .incoming }
        if phases.contains(.active) { return .active }
        if phases.contains(.dialing) { return .dialing }
        return .idle
    }

    var number: String? {
        if let active = slots.first(where: { $0.phase != .idle && $0.incomingNumber != nil })?.incomingNumber {
            return active
        }
        return slots.compactMap(\.incomingNumber).first
    }

    static func parse(_ dump: String) -> Self {
        let lines = dump.replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)

        var slots: [Slot] = []
        var currentPhoneID: Int?
        var callState = 0
        var ringing = 0
        var foreground = 0
        var background = 0
        var incomingNumber: String?

        func flush() {
            guard let id = currentPhoneID else { return }
            slots.append(Slot(
                phoneID: id,
                callState: callState,
                ringingCallState: ringing,
                foregroundCallState: foreground,
                backgroundCallState: background,
                incomingNumber: incomingNumber
            ))
        }

        for rawLine in lines {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("Phone Id=") {
                flush()
                let value = trimmed.dropFirst("Phone Id=".count).trimmingCharacters(in: .whitespaces)
                currentPhoneID = Int(value)
                callState = 0
                ringing = 0
                foreground = 0
                background = 0
                incomingNumber = nil
                continue
            }
            if currentPhoneID == nil {
                // Single-SIM older dumps may omit "Phone Id=" headers before mCallState.
                if trimmed.hasPrefix("mCallState=") {
                    currentPhoneID = 0
                } else {
                    continue
                }
            }
            if trimmed.hasPrefix("mCallState=") {
                callState = Int(trimmed.dropFirst("mCallState=".count).trimmingCharacters(in: .whitespaces)) ?? callState
            } else if trimmed.hasPrefix("mRingingCallState=") {
                ringing = Int(trimmed.dropFirst("mRingingCallState=".count).trimmingCharacters(in: .whitespaces)) ?? ringing
            } else if trimmed.hasPrefix("mForegroundCallState=") {
                foreground = Int(trimmed.dropFirst("mForegroundCallState=".count).trimmingCharacters(in: .whitespaces)) ?? foreground
            } else if trimmed.hasPrefix("mBackgroundCallState=") {
                background = Int(trimmed.dropFirst("mBackgroundCallState=".count).trimmingCharacters(in: .whitespaces)) ?? background
            } else if trimmed.hasPrefix("mCallIncomingNumber=") {
                let raw = String(trimmed.dropFirst("mCallIncomingNumber=".count))
                if let cleaned = AndroidCallFormatting.cleanPhoneNumber(raw) {
                    incomingNumber = cleaned
                }
            }
        }
        flush()
        return Self(slots: slots)
    }
}

/// Snapshot parsed from the `CallsManager:` -> `mCalls:` section of `adb shell dumpsys telecom`.
struct AndroidTelecomSnapshot: Equatable {
    let phase: AndroidCallPhase
    let number: String?
    let hasCalls: Bool

    static let empty = Self(phase: .idle, number: nil, hasCalls: false)

    static func parse(_ dump: String) -> Self {
        let lines = dump.replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)

        var inCallsManager = false
        var inMCalls = false
        var mCallsIndent = 0
        var phases: [AndroidCallPhase] = []
        var extractedNumber: String?

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            let indent = AndroidNotificationDumpParser.leadingSpaces(line)

            if !inCallsManager {
                if trimmed == "CallsManager:" || trimmed.hasPrefix("CallsManager:") {
                    inCallsManager = true
                }
                continue
            }

            if !trimmed.isEmpty && indent == 0 && !trimmed.hasPrefix("CallsManager:") {
                break
            }

            if !inMCalls {
                if trimmed == "mCalls:" || trimmed.hasPrefix("mCalls:") {
                    inMCalls = true
                    mCallsIndent = indent
                }
                continue
            }

            if !trimmed.isEmpty && indent <= mCallsIndent {
                break
            }
            guard !trimmed.isEmpty else { continue }

            if let phase = parseStateToken(in: trimmed) {
                phases.append(phase)
            }
            if extractedNumber == nil, let num = parseHandle(in: trimmed) {
                extractedNumber = num
            }
        }

        let resolved: AndroidCallPhase
        if phases.contains(.incoming) {
            resolved = .incoming
        } else if phases.contains(.active) {
            resolved = .active
        } else if phases.contains(.dialing) {
            resolved = .dialing
        } else {
            resolved = .idle
        }
        return Self(phase: resolved, number: extractedNumber, hasCalls: !phases.isEmpty)
    }

    private static func parseStateToken(in line: String) -> AndroidCallPhase? {
        guard let range = line.range(of: "state=") else { return nil }
        let rest = line[range.upperBound...]
        let end = rest.firstIndex(where: { $0 == "," || $0 == " " || $0 == "]" || $0 == ")" }) ?? rest.endIndex
        let token = rest[..<end].uppercased()
        switch token {
        case "RINGING", "SIMULATED_RINGING", "ANSWERED":
            return .incoming
        case "NEW", "CONNECTING", "SELECT_PHONE_ACCOUNT", "DIALING", "PULLING":
            return .dialing
        case "ACTIVE", "HOLDING":
            return .active
        default:
            return nil
        }
    }

    private static func parseHandle(in line: String) -> String? {
        guard let range = line.range(of: "handle=") else { return nil }
        let rest = line[range.upperBound...]
        let end = rest.firstIndex(where: { $0 == "," || $0 == " " || $0 == "]" || $0 == ")" }) ?? rest.endIndex
        var raw = String(rest[..<end])
        if raw.lowercased().hasPrefix("tel:") {
            raw = String(raw.dropFirst(4))
        }
        return AndroidCallFormatting.cleanPhoneNumber(raw)
    }
}

/// Caller identity metadata extracted from an active Android `category=call` notification.
struct AndroidCallNotificationInfo: Equatable {
    let package: String
    let title: String?
    let subtitle: String?

    private static let dialerPackageHints = [
        "incallui",
        "dialer",
        "telecom",
        "contacts",
        "phone",
    ]

    /// Returns true when a forwarded Android notification is a redundant in-call UI / telecom
    /// banner that should be suppressed while Paneo's own call controls are enabled.
    static func shouldSuppressForwardedNotification(package: String, category: String?, callActive: Bool) -> Bool {
        if category?.lowercased() == "call" { return true }
        let pkg = package.lowercased()
        if pkg == "com.android.incallui" || pkg.hasSuffix(".incallui")
            || pkg == "com.android.server.telecom" || pkg == "com.android.phone" {
            return true
        }
        if callActive && (pkg == "com.android.dialer" || pkg.hasSuffix(".dialer")) {
            return true
        }
        return false
    }

    static func extract(from records: [AndroidNotificationRecord]) -> Self? {
        let callRecords = records.filter { record in
            guard record.isCallCategory else { return false }
            return record.displayTitle != nil || record.displayBody != nil
        }
        guard !callRecords.isEmpty else { return nil }

        let ranked = callRecords.sorted { lhs, rhs in
            let lhsScore = score(lhs)
            let rhsScore = score(rhs)
            if lhsScore != rhsScore { return lhsScore > rhsScore }
            return (lhs.postTime ?? 0) > (rhs.postTime ?? 0)
        }
        guard let best = ranked.first else { return nil }
        let title = AndroidCallFormatting.cleanDisplayText(best.displayTitle)
        let body = AndroidCallFormatting.cleanDisplayText(best.displayBody)
        let subtitle: String?
        if let body, body != title {
            subtitle = body
        } else {
            subtitle = nil
        }
        return Self(package: best.package, title: title, subtitle: subtitle)
    }

    private static func score(_ record: AndroidNotificationRecord) -> Int {
        var value = 0
        let pkg = record.package.lowercased()
        if dialerPackageHints.contains(where: { pkg.contains($0) }) { value += 10 }
        if !record.isGroupSummary { value += 4 }
        if record.displayTitle != nil { value += 2 }
        if record.displayBody != nil { value += 1 }
        return value
    }
}

enum AndroidCallFormatting {
    /// Returns a clean phone number, rejecting empty strings and Telecom PII masks like `*****`.
    static func cleanPhoneNumber(_ raw: String?) -> String? {
        guard let raw else { return nil }
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.lowercased().hasPrefix("tel:") {
            value = String(value.dropFirst(4))
        }
        if let decoded = value.removingPercentEncoding {
            value = decoded
        }
        value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return nil }
        let lower = value.lowercased()
        if lower == "null" || lower == "unknown" || lower == "private" || lower == "restricted" {
            return nil
        }
        // Reject redacted placeholders such as "*****", "***1234" only if purely masked
        let digits = value.filter(\.isNumber)
        if digits.isEmpty { return nil }
        if value.contains("*") && digits.count < 3 { return nil }
        return value
    }

    static func cleanDisplayText(_ raw: String?) -> String? {
        guard let cleaned = AndroidNotificationRecord.cleanInline(raw) else { return nil }
        let strippedStars = cleaned.replacingOccurrences(of: "*", with: "").trimmingCharacters(in: .whitespaces)
        return strippedStars.isEmpty ? nil : cleaned
    }

    static func formatDuration(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded(.down)))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        }
        return String(format: "%02d:%02d", minutes, secs)
    }
}

/// UI-ready snapshot of the current Android phone call.
struct AndroidCallSnapshot: Equatable {
    let phase: AndroidCallPhase
    let displayName: String?
    let subtitle: String?
    let number: String?
    let startedAt: Date
    let connectedAt: Date?

    var isActiveSession: Bool { phase != .idle }
}

/// Fuses real-time `CallBridge` push events with `dumpsys telephony.registry`,
/// `dumpsys telecom`, and `category=call` notifications into a stable call state.
final class AndroidCallStateMachine {
    private(set) var snapshot: AndroidCallSnapshot?

    private var lastPhase: AndroidCallPhase = .idle
    private var cachedNumber: String?
    private var cachedNotification: AndroidCallNotificationInfo?
    private var startedAt: Date?
    private var connectedAt: Date?

    func reset() {
        snapshot = nil
        lastPhase = .idle
        cachedNumber = nil
        cachedNotification = nil
        startedAt = nil
        connectedAt = nil
    }

    /// Applies an immediate push callback from `CallBridge` (`0=IDLE, 1=RINGING, 2=OFFHOOK`).
    @discardableResult
    func applyBridgeState(rawState: Int, number: String?, now: Date = Date()) -> AndroidCallSnapshot? {
        if let clean = AndroidCallFormatting.cleanPhoneNumber(number) {
            cachedNumber = clean
        }
        let nextPhase: AndroidCallPhase
        switch rawState {
        case 0:
            nextPhase = .idle
        case 1:
            nextPhase = .incoming
        case 2:
            // Preserve dialing vs active distinction when already in a call;
            // going IDLE -> OFFHOOK starts as .dialing until precise snapshot confirms .active.
            switch lastPhase {
            case .idle:
                nextPhase = .dialing
            case .incoming:
                nextPhase = .active
            case .dialing, .active:
                nextPhase = lastPhase
            }
        default:
            return snapshot
        }
        return transition(to: nextPhase, now: now)
    }

    /// Applies a combined poll/enrichment snapshot from `dumpsys`.
    @discardableResult
    func applyDetailedSnapshot(
        registry: AndroidTelephonyRegistrySnapshot?,
        telecom: AndroidTelecomSnapshot?,
        notification: AndroidCallNotificationInfo?,
        now: Date = Date()
    ) -> AndroidCallSnapshot? {
        let registryPhase = registry?.phase ?? .idle
        let telecomPhase = telecom?.phase ?? .idle

        let resolvedPhase: AndroidCallPhase
        if registryPhase != .idle {
            // If registry reports generic .active (callState=2 without precise state) while telecom knows .dialing, honor telecom.
            if registryPhase == .active && telecomPhase == .dialing {
                resolvedPhase = .dialing
            } else {
                resolvedPhase = registryPhase
            }
        } else if telecomPhase != .idle {
            resolvedPhase = telecomPhase
        } else {
            resolvedPhase = .idle
        }

        if let num = registry?.number ?? telecom?.number {
            cachedNumber = num
        }
        if resolvedPhase != .idle, let notification {
            cachedNotification = notification
        }
        return transition(to: resolvedPhase, now: now)
    }

    private func transition(to nextPhase: AndroidCallPhase, now: Date) -> AndroidCallSnapshot? {
        if nextPhase == .idle {
            reset()
            return nil
        }
        if lastPhase == .idle {
            startedAt = now
            connectedAt = nextPhase == .active ? now : nil
        } else if nextPhase == .active && connectedAt == nil {
            connectedAt = now
        }
        lastPhase = nextPhase

        let displayName = cachedNotification?.title ?? cachedNumber
        let subtitle: String?
        if let notifSub = cachedNotification?.subtitle, notifSub != displayName {
            subtitle = notifSub
        } else if let number = cachedNumber, displayName != nil, displayName != number {
            subtitle = number
        } else {
            subtitle = nil
        }

        let current = AndroidCallSnapshot(
            phase: nextPhase,
            displayName: displayName,
            subtitle: subtitle,
            number: cachedNumber,
            startedAt: startedAt ?? now,
            connectedAt: connectedAt
        )
        snapshot = current
        return current
    }
}
