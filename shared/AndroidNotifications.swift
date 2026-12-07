import Foundation

/// Parsed line from `adb shell logcat -b events` for notification lifecycle tags.
struct AndroidNotificationEvent: Equatable {
    enum Kind: String, Equatable {
        case enqueue = "notification_enqueue"
        case cancel = "notification_cancel"
        case cancelAll = "notification_cancel_all"
    }

    let kind: Kind
    let package: String?
    let flags: UInt32?

    /// Ongoing and foreground-service notifications are continuous status indicators rather than alerts.
    static let ongoingFlagMask: UInt32 = 0x0000_0002 | 0x0000_0040
    static let groupSummaryFlag: UInt32 = 0x0000_0200

    static let ignoredSystemPackages: Set<String> = [
        "android",
        "com.android.systemui",
        "com.android.providers.downloads",
    ]

    var shouldTriggerRefresh: Bool {
        switch kind {
        case .cancel, .cancelAll:
            return true
        case .enqueue:
            if let package, Self.ignoredSystemPackages.contains(package) { return false }
            if let flags, (flags & Self.ongoingFlagMask) != 0 { return false }
            return true
        }
    }

    static func parse(_ line: String) -> Self? {
        let kinds: [Kind] = [.enqueue, .cancelAll, .cancel]
        guard let kind = kinds.first(where: { line.contains($0.rawValue) }) else { return nil }
        guard let open = line.firstIndex(of: "["), let close = line.lastIndex(of: "]"), open < close else {
            return Self(kind: kind, package: nil, flags: nil)
        }
        let payload = line[line.index(after: open)..<close]
        let fields = payload.split(separator: ",", maxSplits: 3, omittingEmptySubsequences: false)
        let pkg: String?
        if fields.count >= 3 {
            let candidate = fields[2].trimmingCharacters(in: .whitespacesAndNewlines)
            pkg = candidate.isEmpty || candidate == "NULL" ? nil : candidate
        } else {
            pkg = nil
        }
        let flags = AndroidNotificationDumpParser.extractHexUInt32(named: "flags", in: String(payload))
        return Self(kind: kind, package: pkg, flags: flags)
    }
}

/// Active notification parsed from `adb shell dumpsys notification --noredact`.
struct AndroidNotificationRecord: Equatable {
    let key: String
    let package: String
    let tag: String?
    let id: Int?
    let userID: Int
    let flags: UInt32
    let importance: Int?
    let postTime: Int64?
    let groupKey: String?
    let category: String?
    let title: String?
    let text: String?
    let bigText: String?
    let subText: String?
    let conversationTitle: String?
    let textLines: [String]
    let isRedacted: Bool
    let hasProgress: Bool

    var isOngoing: Bool { (flags & AndroidNotificationEvent.ongoingFlagMask) != 0 }
    var isGroupSummary: Bool { (flags & AndroidNotificationEvent.groupSummaryFlag) != 0 }
    var isLowImportance: Bool { importance.map { $0 <= 2 } ?? false }
    var isCallCategory: Bool { category?.lowercased() == "call" }

    var displayTitle: String? {
        let base = Self.cleanInline(title)
        let conversation = Self.cleanInline(conversationTitle)
        let combined: String?
        if let conversation, let base, conversation != base {
            combined = base.hasPrefix(conversation) ? base : "\(conversation) · \(base)"
        } else {
            combined = base ?? conversation
        }
        return combined.map { Self.truncate($0, limit: 80) }
    }

    var displayBody: String? {
        let candidates: [String?] = [
            bigText,
            text,
            textLines.last,
            subText,
        ]
        for candidate in candidates {
            if let cleaned = Self.cleanInline(candidate) {
                return Self.truncate(cleaned, limit: 180)
            }
        }
        return nil
    }

    static func cleanInline(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let collapsed = raw
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
            .split(whereSeparator: { $0 == " " })
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return collapsed.isEmpty ? nil : collapsed
    }

    static func truncate(_ text: String, limit: Int) -> String {
        guard limit > 1, text.count > limit else { return text }
        let prefix = text.prefix(limit - 1).trimmingCharacters(in: .whitespacesAndNewlines)
        return String(prefix) + "…"
    }
}

/// Incremental line scanner for `adb shell dumpsys notification --noredact`.
/// Tracks `extras={ ... }` blocks so unindented multiline notification text never
/// prematurely ends the `Notification List:` section.
struct AndroidNotificationDumpScanner {
    private(set) var inNotificationList = false
    private(set) var finished = false
    private var headerIndent = 0
    private var inExtras = false
    private var extrasIndent = 0
    private(set) var lines: [String] = []

    /// Feeds one line (without trailing newline). Returns `false` once `Notification List:` has ended.
    mutating func feed(_ rawLine: String) -> Bool {
        guard !finished else { return false }
        let line = rawLine.hasSuffix("\r") ? String(rawLine.dropLast()) : rawLine
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        let indent = AndroidNotificationDumpParser.leadingSpaces(line)

        if !inNotificationList {
            if AndroidNotificationDumpParser.isNotificationListHeader(line) {
                inNotificationList = true
                headerIndent = indent
                lines.append(line)
            }
            return true
        }

        if inExtras {
            lines.append(line)
            if trimmed == "}" && indent == extrasIndent {
                inExtras = false
            }
            return true
        }

        if trimmed == "extras={" {
            inExtras = true
            extrasIndent = indent
            lines.append(line)
            return true
        }

        if !trimmed.isEmpty && indent <= headerIndent && !trimmed.hasPrefix("NotificationRecord(") {
            finished = true
            return false
        }

        lines.append(line)
        return true
    }
}

/// Parses the `Notification List:` section of `adb shell dumpsys notification --noredact`.
enum AndroidNotificationDumpParser {
    static func isNotificationListHeader(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        return trimmed == "Notification List:" || trimmed.hasPrefix("Notification List (")
    }

    /// Leading spaces count for section-boundary detection while streaming `dumpsys`.
    static func leadingSpaces(_ line: String) -> Int {
        var count = 0
        for ch in line {
            if ch == " " { count += 1 }
            else if ch == "\t" { count += 4 }
            else { break }
        }
        return count
    }

    static func parse(_ dump: String) -> [AndroidNotificationRecord] {
        let normalized = dump.replacingOccurrences(of: "\r\n", with: "\n")
        let allLines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let slice: [String]
        if allLines.contains(where: isNotificationListHeader) {
            var scanner = AndroidNotificationDumpScanner()
            for line in allLines {
                if !scanner.feed(line) { break }
            }
            slice = Array(scanner.lines.dropFirst())
        } else {
            slice = allLines
        }

        var blocks: [[String]] = []
        var current: [String] = []
        for line in slice {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("NotificationRecord(") {
                if !current.isEmpty { blocks.append(current) }
                current = [line]
            } else if !current.isEmpty {
                current.append(line)
            }
        }
        if !current.isEmpty { blocks.append(current) }
        return blocks.compactMap(parseRecord)
    }

    private static func parseRecord(_ lines: [String]) -> AndroidNotificationRecord? {
        guard let header = lines.first else { return nil }
        guard let package = extractToken(named: "pkg", in: header) ?? extractPackageFromBody(lines),
              !package.isEmpty else { return nil }

        let headerTag = extractToken(named: "tag", in: header)
        let tag = (headerTag == "null" || headerTag == "NULL") ? nil : headerTag
        let id = extractToken(named: "id", in: header).flatMap { Int($0) }
        let userID = extractUserID(in: header) ?? extractUserIDFromBody(lines) ?? 0
        var key = extractKey(in: header)
        var flags: UInt32 = extractHexUInt32(named: "flags", in: header) ?? 0
        var importance: Int? = extractImportance(in: header)
        var postTime: Int64? = extractInt64(named: "postTime", in: header)
        var groupKey: String? = extractToken(named: "groupKey", in: header).flatMap { $0 == "null" ? nil : $0 }
        var category: String? = extractToken(named: "category", in: header).flatMap { $0 == "null" ? nil : $0 }

        var inExtras = false
        var extrasIndent = 0
        var extrasLines: [String] = []

        for line in lines.dropFirst() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            let indent = leadingSpaces(line)

            if inExtras {
                if trimmed == "}" && indent == extrasIndent {
                    inExtras = false
                    continue
                }
                extrasLines.append(line)
                continue
            }

            if trimmed == "extras={" || trimmed.hasPrefix("extras={") {
                if trimmed.hasSuffix("}") && trimmed != "extras={" {
                    let inner = trimmed.dropFirst("extras={".count).dropLast()
                    if !inner.isEmpty { extrasLines.append(String(inner)) }
                } else {
                    inExtras = true
                    extrasIndent = indent
                }
                continue
            }

            if key == nil, let found = extractKey(in: trimmed) { key = found }
            if groupKey == nil, trimmed.hasPrefix("groupKey=") {
                let raw = String(trimmed.dropFirst("groupKey=".count))
                groupKey = raw == "null" ? nil : raw
            }
            if flags == 0, let parsedFlags = extractHexUInt32(named: "flags", in: trimmed) {
                flags = parsedFlags
            }
            if category == nil, let parsedCategory = extractToken(named: "category", in: trimmed),
               parsedCategory != "null" {
                category = parsedCategory
            }
            if let parsedImportance = extractImportance(in: trimmed) {
                importance = parsedImportance
            }
            if postTime == nil, let parsedTime = extractInt64(named: "postTime", in: trimmed)
                ?? extractInt64(named: "mCreationTimeMs", in: trimmed) {
                postTime = parsedTime
            }
        }

        let extras = parseExtras(extrasLines, extrasIndent: extrasIndent)
        let resolvedKey = key ?? "\(userID)|\(package)|\(id.map(String.init) ?? "0")|\(tag ?? "null")"
        return AndroidNotificationRecord(
            key: resolvedKey,
            package: package,
            tag: tag,
            id: id,
            userID: userID,
            flags: flags,
            importance: importance,
            postTime: postTime,
            groupKey: groupKey,
            category: category,
            title: extras.title,
            text: extras.text,
            bigText: extras.bigText,
            subText: extras.subText,
            conversationTitle: extras.conversationTitle,
            textLines: extras.textLines,
            isRedacted: extras.isRedacted,
            hasProgress: extras.hasProgress
        )
    }

    private struct ParsedExtras {
        var title: String?
        var text: String?
        var bigText: String?
        var subText: String?
        var conversationTitle: String?
        var textLines: [String] = []
        var isRedacted = false
        var hasProgress = false
    }

    private static func parseExtras(_ lines: [String], extrasIndent: Int) -> ParsedExtras {
        var entries: [(key: String, rawValue: String)] = []
        var currentKey: String?
        var currentValue = ""
        var entryIndent: Int?

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            let indent = leadingSpaces(line)
            if let (k, v) = splitExtraEntry(
                trimmed,
                indent: indent,
                extrasIndent: extrasIndent,
                entryIndent: entryIndent,
                previousClosed: currentKey != nil && isLikelyClosedTypedValue(currentValue)
            ) {
                if let existing = currentKey {
                    entries.append((existing, currentValue))
                }
                if entryIndent == nil, indent > extrasIndent {
                    entryIndent = indent
                }
                currentKey = k
                currentValue = v
            } else if currentKey != nil {
                currentValue += "\n" + trimmed
            }
        }
        if let existing = currentKey {
            entries.append((existing, currentValue))
        }

        var result = ParsedExtras()
        for (key, rawValue) in entries {
            switch key {
            case "android.title":
                let decoded = decodeStringExtra(rawValue)
                if decoded.redacted { result.isRedacted = true }
                if let value = decoded.value { result.title = value }
            case "android.text":
                let decoded = decodeStringExtra(rawValue)
                if decoded.redacted { result.isRedacted = true }
                if let value = decoded.value { result.text = value }
            case "android.bigText":
                let decoded = decodeStringExtra(rawValue)
                if decoded.redacted { result.isRedacted = true }
                if let value = decoded.value { result.bigText = value }
            case "android.subText":
                let decoded = decodeStringExtra(rawValue)
                if let value = decoded.value { result.subText = value }
            case "android.conversationTitle":
                let decoded = decodeStringExtra(rawValue)
                if decoded.redacted { result.isRedacted = true }
                if let value = decoded.value { result.conversationTitle = value }
            case "android.textLines":
                let decoded = decodeTextLines(rawValue)
                if decoded.redacted { result.isRedacted = true }
                if !decoded.lines.isEmpty { result.textLines = decoded.lines }
            case "android.progressMax":
                if let maxVal = decodeIntExtra(rawValue), maxVal > 0 { result.hasProgress = true }
            case "android.progressIndeterminate":
                if rawValue.contains("true") { result.hasProgress = true }
            default:
                break
            }
        }
        return result
    }

    private static func splitExtraEntry(
        _ trimmed: String,
        indent: Int,
        extrasIndent: Int,
        entryIndent: Int?,
        previousClosed: Bool
    ) -> (String, String)? {
        guard let eq = trimmed.firstIndex(of: "=") else { return nil }
        let key = String(trimmed[..<eq])
        guard !key.isEmpty, key.count <= 128,
              let first = key.first, first.isLetter || first == "_",
              key.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "." || $0 == "_" || $0 == "-" || $0 == "$" }) else {
            return nil
        }
        let value = String(trimmed[trimmed.index(after: eq)...])
        let indentedLikeEntry = entryIndent.map { indent == $0 } ?? (indent > extrasIndent)
        if key.contains(".") && (indentedLikeEntry || indent >= extrasIndent) {
            return (key, value)
        }
        if indentedLikeEntry && (hasDumpsysTypePrefix(value) || previousClosed) {
            return (key, value)
        }
        return nil
    }

    /// Matches Android `NotificationRecord` typed extra values such as `Integer (0)`,
    /// `String (...)`, `Boolean (true)`, `Parcelable[] (...)`, `Bundle[...]`, or `null`.
    private static func hasDumpsysTypePrefix(_ rawValue: String) -> Bool {
        let v = rawValue.trimmingCharacters(in: .whitespaces)
        if v == "null" || v == "NULL" { return true }
        return v.range(of: #"^[A-Za-z][A-Za-z0-9_.$]*(\[\])?\s*(\(|\[)"#, options: .regularExpression) != nil
    }

    private static func isLikelyClosedTypedValue(_ rawValue: String) -> Bool {
        let v = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if v == "null" || v == "NULL" { return true }
        if v.hasSuffix(")") || v.hasSuffix("]") {
            return hasDumpsysTypePrefix(v)
        }
        return false
    }

    private static func decodeStringExtra(_ raw: String) -> (value: String?, redacted: Bool) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "null", trimmed != "NULL" else { return (nil, false) }

        if isRedactedPlaceholder(trimmed) {
            return (nil, true)
        }

        // Standard Android dumpsys format: `String (Hello world)` or `SpannableString (Hello)`
        if let open = trimmed.firstIndex(of: "("), trimmed.hasSuffix(")") {
            let prefix = trimmed[..<open].trimmingCharacters(in: .whitespaces)
            if isKnownTextType(prefix) {
                let inner = String(trimmed[trimmed.index(after: open)..<trimmed.index(before: trimmed.endIndex)])
                if isRedactedPlaceholder(inner) { return (nil, true) }
                let cleaned = inner.trimmingCharacters(in: .whitespacesAndNewlines)
                return (cleaned.isEmpty || cleaned == "null" ? nil : cleaned, false)
            }
        }

        // Ignore raw object references like `Bundle[mParcelledData...]` or `android.graphics.Icon@...`
        if trimmed.hasPrefix("Bundle[") || trimmed.contains("@") && !trimmed.contains(" ") {
            return (nil, false)
        }

        return (trimmed, false)
    }

    private static func decodeTextLines(_ raw: String) -> (lines: [String], redacted: Bool) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "null" else { return ([], false) }
        if isRedactedPlaceholder(trimmed) { return ([], true) }

        var inner = trimmed
        if let open = inner.firstIndex(of: "("), inner.hasSuffix(")") {
            inner = String(inner[inner.index(after: open)..<inner.index(before: inner.endIndex)])
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if inner.hasPrefix("["), inner.hasSuffix("]") {
            inner = String(inner.dropFirst().dropLast())
        }
        if isRedactedPlaceholder(inner) { return ([], true) }
        let parts = inner
            .split(separator: "\n")
            .flatMap { $0.split(separator: ",") }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && $0 != "null" && !isRedactedPlaceholder($0) }
        return (parts, false)
    }

    private static func decodeIntExtra(_ raw: String) -> Int? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let direct = Int(trimmed) { return direct }
        if let open = trimmed.firstIndex(of: "("), let close = trimmed.lastIndex(of: ")"), open < close {
            return Int(trimmed[trimmed.index(after: open)..<close].trimmingCharacters(in: .whitespaces))
        }
        return nil
    }

    private static func isKnownTextType(_ prefix: String) -> Bool {
        let known: Set<String> = [
            "String", "SpannableString", "SpannedString", "SpannableStringBuilder",
            "CharSequence", "StringBuilder", "StringBuffer",
        ]
        return known.contains(prefix)
    }

    private static func isRedactedPlaceholder(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed == "<redacted>" || trimmed == "REDACTED" || trimmed == "redacted" { return true }
        if trimmed.contains("[length=") && trimmed.hasSuffix("]") { return true }
        return false
    }

    private static func extractPackageFromBody(_ lines: [String]) -> String? {
        for line in lines.dropFirst() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if let opPkg = extractToken(named: "opPkg", in: trimmed), !opPkg.isEmpty { return opPkg }
        }
        return nil
    }

    private static func extractUserID(in text: String) -> Int? {
        if let range = text.range(of: "UserHandle{") {
            let rest = text[range.upperBound...]
            if let end = rest.firstIndex(of: "}") {
                return Int(rest[..<end])
            }
        }
        if let token = extractToken(named: "userId", in: text) ?? extractToken(named: "user", in: text) {
            return Int(token)
        }
        return nil
    }

    private static func extractUserIDFromBody(_ lines: [String]) -> Int? {
        for line in lines.dropFirst() {
            if let uid = extractUserID(in: line) { return uid }
        }
        return nil
    }

    private static func extractKey(in text: String) -> String? {
        guard let range = text.range(of: "key=") else { return nil }
        let rest = text[range.upperBound...]
        let end = rest.firstIndex(where: { $0 == " " || $0 == ")" || $0 == "\t" }) ?? rest.endIndex
        let candidate = String(rest[..<end])
        return candidate.isEmpty ? nil : candidate
    }

    private static func extractImportance(in line: String) -> Int? {
        for name in ["calcImportance", "importance", "mImportance"] {
            if let token = extractToken(named: name, in: line), let value = Int(token) {
                return value
            }
        }
        return nil
    }

    static func extractHexUInt32(named field: String, in text: String) -> UInt32? {
        guard let token = extractToken(named: field, in: text) else { return nil }
        let hex = token.hasPrefix("0x") || token.hasPrefix("0X") ? String(token.dropFirst(2)) : token
        return UInt32(hex, radix: 16)
    }

    private static func extractInt64(named field: String, in text: String) -> Int64? {
        guard let token = extractToken(named: field, in: text) else { return nil }
        return Int64(token)
    }

    private static func extractToken(named field: String, in text: String) -> String? {
        let needle = field + "="
        var searchStart = text.startIndex
        while let range = text.range(of: needle, range: searchStart..<text.endIndex) {
            let validBoundary: Bool
            if range.lowerBound == text.startIndex {
                validBoundary = true
            } else {
                let prev = text[text.index(before: range.lowerBound)]
                validBoundary = prev == " " || prev == "\t" || prev == "(" || prev == "," || prev == ":"
            }
            if validBoundary {
                let rest = text[range.upperBound...]
                let end = rest.firstIndex(where: { $0 == " " || $0 == ")" || $0 == "," || $0 == "\t" }) ?? rest.endIndex
                let value = String(rest[..<end])
                if !value.isEmpty { return value }
            }
            searchStart = range.upperBound
        }
        return nil
    }
}

/// Tracks active Android notifications for one device connection, deduplicating baseline
/// entries and computing incremental deliveries and removals.
final class AndroidNotificationTracker {
    struct DeliveredNotification: Equatable {
        let identifier: String
        let key: String
        let package: String
        let category: String?
        let title: String?
        let body: String?
        let isRedacted: Bool
        let postTime: Int64?

        var isCallCategory: Bool { category?.lowercased() == "call" }
    }

    struct Diff: Equatable {
        let deliver: [DeliveredNotification]
        let removeIdentifiers: [String]
    }

    private struct Fingerprint: Equatable {
        let title: String?
        let body: String?
        let postTime: Int64?
        let isRedacted: Bool
    }

    private let profileID: UUID
    private var initialized = false
    private var seen: [String: Fingerprint] = [:]
    private var deliveredIDs: [String: String] = [:]

    init(profileID: UUID) {
        self.profileID = profileID
    }

    func reset() {
        initialized = false
        seen.removeAll()
        deliveredIDs.removeAll()
    }

    func applyBaseline(_ records: [AndroidNotificationRecord]) {
        let eligible = Self.filterEligible(records)
        seen = Dictionary(uniqueKeysWithValues: eligible.map { ($0.key, Self.fingerprint($0)) })
        deliveredIDs.removeAll()
        initialized = true
    }

    func reconcile(_ records: [AndroidNotificationRecord]) -> Diff {
        guard initialized else {
            applyBaseline(records)
            return Diff(deliver: [], removeIdentifiers: [])
        }

        let eligible = Self.filterEligible(records)
        var currentKeys: Set<String> = []
        var deliver: [DeliveredNotification] = []

        for record in eligible {
            currentKeys.insert(record.key)
            let fp = Self.fingerprint(record)
            let previous = seen[record.key]
            seen[record.key] = fp

            let shouldDeliver: Bool
            if let previous {
                let contentChanged = previous.title != fp.title || previous.body != fp.body
                let timeAdvanced = (fp.postTime ?? 0) > (previous.postTime ?? 0)
                shouldDeliver = contentChanged || (timeAdvanced && (fp.title != nil || fp.body != nil))
            } else {
                shouldDeliver = true
            }

            if shouldDeliver {
                let identifier = Self.stableIdentifier(profileID: profileID, key: record.key)
                deliveredIDs[record.key] = identifier
                deliver.append(DeliveredNotification(
                    identifier: identifier,
                    key: record.key,
                    package: record.package,
                    category: record.category,
                    title: record.displayTitle,
                    body: record.displayBody,
                    isRedacted: record.isRedacted && record.displayTitle == nil && record.displayBody == nil,
                    postTime: record.postTime
                ))
            }
        }

        var removeIdentifiers: [String] = []
        for key in Array(seen.keys) where !currentKeys.contains(key) {
            seen.removeValue(forKey: key)
            if let identifier = deliveredIDs.removeValue(forKey: key) {
                removeIdentifiers.append(identifier)
            }
        }

        return Diff(deliver: deliver, removeIdentifiers: removeIdentifiers)
    }

    static func filterEligible(_ records: [AndroidNotificationRecord]) -> [AndroidNotificationRecord] {
        let base = records.filter { record in
            guard AndroidAppLaunch.isValidPackage(record.package) else { return false }
            guard !AndroidNotificationEvent.ignoredSystemPackages.contains(record.package) else { return false }
            guard !record.isOngoing, !record.hasProgress, !record.isLowImportance else { return false }
            // Keep records that carry at least a title, body, or redacted marker.
            return record.displayTitle != nil || record.displayBody != nil || record.isRedacted
        }

        // Drop group summary shells only when the same app/group already has concrete child alerts.
        var groupsWithChildren: Set<String> = []
        for record in base where !record.isGroupSummary {
            if let groupKey = record.groupKey {
                groupsWithChildren.insert(record.package + "|" + groupKey)
            }
        }
        return base.filter { record in
            guard record.isGroupSummary, let groupKey = record.groupKey else { return true }
            return !groupsWithChildren.contains(record.package + "|" + groupKey)
        }
    }

    static func stableIdentifier(profileID: UUID, key: String) -> String {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in key.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        return "paneo-phone-\(profileID.uuidString.lowercased())-\(String(hash, radix: 16))"
    }

    private static func fingerprint(_ record: AndroidNotificationRecord) -> Fingerprint {
        Fingerprint(
            title: record.displayTitle,
            body: record.displayBody,
            postTime: record.postTime,
            isRedacted: record.isRedacted
        )
    }
}
