import Foundation

/// Wire events emitted by `com.lichen.paneo.SmsBridge` over stdout.
enum AndroidSmsBridgeEvent: Equatable {
    case ready(push: Bool)
    case change(uri: String?)

    static func parse(_ line: String) -> Self? {
        let trimmed = line.trimmingCharacters(in: .newlines)
        guard !trimmed.isEmpty else { return nil }
        let parts = trimmed.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
        guard let tag = parts.first else { return nil }
        switch tag {
        case "READY":
            let mode = parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespaces) : ""
            return .ready(push: mode == "push")
        case "CHANGE":
            let uri = parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespacesAndNewlines) : ""
            return .change(uri: uri.isEmpty ? nil : uri)
        default:
            return nil
        }
    }
}

/// Origin of a captured Android SMS message.
enum AndroidSmsSource: String, Equatable {
    case inbox
    case notification
}

/// One incoming SMS message read from Android over ADB.
struct AndroidSmsMessage: Equatable {
    let id: Int64?
    let address: String?
    let dateMs: Int64
    let body: String
    let source: AndroidSmsSource
}

/// UI-ready extraction outcome for an incoming SMS message.
struct AndroidSmsCapture: Equatable {
    let message: AndroidSmsMessage
    /// Extracted verification code, or `nil` when extraction failed.
    let code: String?
    /// Brand signature such as `阿里云` parsed from `【阿里云】`, when present.
    let senderTag: String?
    let receivedAt: Date

    /// Text placed on the clipboard by default: the code when recognized, otherwise the full SMS text.
    var copiedText: String { code ?? message.body }
    var hasCode: Bool { code != nil }

    var displaySender: String? {
        if let senderTag, !senderTag.isEmpty { return senderTag }
        if let addr = message.address?.trimmingCharacters(in: .whitespacesAndNewlines), !addr.isEmpty {
            return addr
        }
        return nil
    }
}

/// Outcome of querying `content://sms/inbox` over ADB.
enum AndroidSmsQueryResult: Equatable {
    case messages(deviceNowMs: Int64?, messages: [AndroidSmsMessage])
    case permissionDenied(String)
    case failed
}

/// Parses `adb shell content query --uri content://sms/inbox --projection _id:address:date:body`.
enum AndroidSmsQueryParser {
    static let nowPrefix = "PANEO_NOW="

    static func parse(_ output: String) -> AndroidSmsQueryResult {
        let normalized = output.replacingOccurrences(of: "\r\n", with: "\n")
        var deviceNowMs: Int64?
        var bodyLines: [String] = []
        bodyLines.reserveCapacity(16)

        for rawLine in normalized.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(rawLine)
            if deviceNowMs == nil, line.hasPrefix(nowPrefix) {
                let value = line.dropFirst(nowPrefix.count).trimmingCharacters(in: .whitespacesAndNewlines)
                deviceNowMs = Int64(value)
                continue
            }
            bodyLines.append(line)
        }

        let contentText = bodyLines.joined(separator: "\n")
        let trimmed = contentText.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return .messages(deviceNowMs: deviceNowMs, messages: [])
        }
        if isPermissionDenied(trimmed) {
            let firstLine = trimmed.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? trimmed
            return .permissionDenied(firstLine)
        }
        if trimmed == "No result found." || trimmed.hasPrefix("No result found.") {
            return .messages(deviceNowMs: deviceNowMs, messages: [])
        }

        // Split rows at lines beginning with `Row: <index> _id=<id>`.
        var rowBlocks: [String] = []
        var current: [String] = []
        for line in bodyLines {
            if isRowHeader(line) {
                if !current.isEmpty {
                    rowBlocks.append(current.joined(separator: "\n"))
                }
                current = [line]
            } else if !current.isEmpty {
                current.append(line)
            }
        }
        if !current.isEmpty {
            rowBlocks.append(current.joined(separator: "\n"))
        }

        if rowBlocks.isEmpty {
            // Unexpected error string from `content` tool.
            if trimmed.lowercased().contains("error") || trimmed.lowercased().contains("exception") {
                return .failed
            }
            return .messages(deviceNowMs: deviceNowMs, messages: [])
        }

        let messages = rowBlocks.compactMap(parseRow)
        return .messages(deviceNowMs: deviceNowMs, messages: messages)
    }

    private static func isPermissionDenied(_ text: String) -> Bool {
        let lower = text.lowercased()
        return lower.contains("permission denial")
            || lower.contains("securityexception")
            || lower.contains("requires android.permission.read_sms")
            || lower.contains("error while accessing provider:sms")
            || lower.contains("not allowed to access sms")
    }

    private static func isRowHeader(_ line: String) -> Bool {
        guard line.hasPrefix("Row:") else { return false }
        return line.range(of: #"^Row:\s+\d+\s+_id=-?\d+"#, options: .regularExpression) != nil
    }

    private static func parseRow(_ row: String) -> AndroidSmsMessage? {
        guard let idRange = row.range(of: "_id="),
              let addrMarker = row.range(of: ", address=", range: idRange.upperBound..<row.endIndex),
              let dateMarker = row.range(of: ", date=", range: addrMarker.upperBound..<row.endIndex),
              let bodyMarker = row.range(of: ", body=", range: dateMarker.upperBound..<row.endIndex) else {
            return nil
        }

        let idStr = row[idRange.upperBound..<addrMarker.lowerBound].trimmingCharacters(in: .whitespaces)
        let rawAddr = String(row[addrMarker.upperBound..<dateMarker.lowerBound]).trimmingCharacters(in: .whitespaces)
        let dateStr = row[dateMarker.upperBound..<bodyMarker.lowerBound].trimmingCharacters(in: .whitespaces)
        let rawBody = String(row[bodyMarker.upperBound...])

        guard let id = Int64(idStr), let dateMs = Int64(dateStr) else { return nil }
        let cleanedBody = rawBody.trimmingCharacters(in: .newlines)
        guard !cleanedBody.isEmpty, cleanedBody != "NULL" else { return nil }
        let address = (rawAddr.isEmpty || rawAddr == "NULL" || rawAddr == "null") ? nil : rawAddr

        return AndroidSmsMessage(
            id: id,
            address: address,
            dateMs: dateMs,
            body: cleanedBody,
            source: .inbox
        )
    }
}

/// Fast, purely local verification code extractor for Chinese and English SMS messages.
enum AndroidSmsCodeExtractor {
    private static let chineseStrongKeywords: [String] = [
        "动态验证码", "短信验证码", "身份验证码", "登录验证码", "注册验证码", "安全验证码",
        "验证码", "校验码", "动态码", "安全码", "确认码", "随机码", "登录码", "短信码", "交易码",
        "动态密码", "动态口令", "一次性密码", "一次性代码", "账户代码", "安全代码", "验证代码",
        "授权码", "短信密码", "激活码",
        "動態驗證碼", "簡訊驗證碼", "登入驗證碼", "驗證碼", "校驗碼", "動態碼", "安全碼",
        "確認碼", "隨機碼", "登入碼", "動態密碼", "動態口令", "一次性密碼", "帳戶代碼",
        "安全代碼", "驗證代碼", "授權碼",
    ]

    private static let englishStrongRegex = try! NSRegularExpression(
        pattern: #"(?i)\b(?:verification\s+code|verify\s+code|security\s+code|pass\s*code|one[-\s]?time\s+(?:code|passcode|password)|auth(?:entication)?\s+code|log\s*in\s+code|sign[-\s]?in\s+code|confirm(?:ation)?\s+code|access\s+code|recovery\s+code|account\s+code|pin\s+code|2fa\s+code|otp\s+code|otp|2fa)\b"#
    )

    private static let nonOtpCodeLookbehind = #"(?<!promo\s)(?<!coupon\s)(?<!discount\s)(?<!zip\s)(?<!postal\s)(?<!area\s)(?<!qr\s)(?<!bar\s)(?<!referral\s)(?<!invite\s)(?<!gift\s)(?<!voucher\s)(?<!tracking\s)(?<!order\s)"#

    private static let englishContextualCodeRegex = try! NSRegularExpression(
        pattern: "(?i)(?:\\b(?:your|the|use|enter|input)\\s+(?:[A-Za-z0-9-]+\\s+){0,2}\(nonOtpCodeLookbehind)\\bcode\\b|\(nonOtpCodeLookbehind)\\bcode\\s*(?:is\\b|[:：])|\\bis\\s+your\\b.{0,24}\(nonOtpCodeLookbehind)\\bcode\\b)"
    )

    private static let englishVerifyContextRegex = try! NSRegularExpression(
        pattern: #"(?i)\b(?:to\s+verify|verify\s+your|for\s+verification)\b"#
    )

    private static let webOtpRegex = try! NSRegularExpression(
        pattern: #"(?m)@[A-Za-z0-9][A-Za-z0-9.-]*\.[A-Za-z]{2,}\s+#([A-Za-z0-9]{4,8})\b"#
    )

    private static let urlRegex = try! NSRegularExpression(
        pattern: #"(?i)https?://\S+|www\.\S+"#
    )

    /// Matches brand signature at the very start or end of an SMS, e.g. `【阿里云】` or `[招商银行]`.
    private static let leadingSignatureRegex = try! NSRegularExpression(
        pattern: #"^\s*(?:【([^【】\n]{1,20})】|\[([^\[\]\n]{1,20})\])"#
    )
    private static let trailingSignatureRegex = try! NSRegularExpression(
        pattern: #"(?:【([^【】\n]{1,20})】|\[([^\[\]\n]{1,20})\])\s*$"#
    )

    /// Captures a numeric or hyphen/space-grouped code (optionally prefixed with `G-`), e.g. `123456`, `G-123456`, `123-456`, `123 456`.
    private static let numericCandidateRegex = try! NSRegularExpression(
        pattern: #"(?<![0-9A-Za-z.])(?:G-)?([0-9]{3}[\s-][0-9]{3}(?![\s-][0-9])|[0-9]{4,8})(?![0-9A-Za-z%]|\.[0-9])"#
    )

    /// Direct keyword -> code (numeric or alphanumeric).
    private static let keywordToNumericRegex: NSRegularExpression = {
        let cn = chineseStrongKeywords.map(NSRegularExpression.escapedPattern).joined(separator: "|")
        let en = #"(?:verification\s+code|verify\s+code|security\s+code|pass\s*code|one[-\s]?time\s+(?:code|passcode|password)|auth(?:entication)?\s+code|log\s*in\s+code|sign[-\s]?in\s+code|confirm(?:ation)?\s+code|access\s+code|recovery\s+code|account\s+code|pin\s+code|otp|2fa|(?<!promo\s)(?<!coupon\s)(?<!discount\s)(?<!zip\s)(?<!postal\s)(?<!area\s)(?<!qr\s)(?<!bar\s)(?<!referral\s)(?<!invite\s)(?<!gift\s)(?<!voucher\s)(?<!tracking\s)(?<!order\s)\bcode\b)"#
        let pattern = "(?i)(?:\(cn)|\(en))\\s*(?:为|是|為|is|of)?\\s*[:：=]?\\s*(?:is\\s+|为\\s*|是\\s*|為\\s*)?[\\[【「『(\"'“‘#]?\\s*(?:G-)?([0-9]{3}[\\s-][0-9]{3}(?![\\s-][0-9])|[0-9]{4,8})(?![0-9A-Za-z%]|\\.[0-9])"
        return try! NSRegularExpression(pattern: pattern)
    }()

    private static let keywordToAlphaNumRegex: NSRegularExpression = {
        let cn = chineseStrongKeywords.map(NSRegularExpression.escapedPattern).joined(separator: "|")
        let en = #"(?:verification\s+code|verify\s+code|security\s+code|pass\s*code|one[-\s]?time\s+(?:code|passcode|password)|auth(?:entication)?\s+code|log\s*in\s+code|sign[-\s]?in\s+code|confirm(?:ation)?\s+code|access\s+code|recovery\s+code|account\s+code|otp|2fa|(?<!promo\s)(?<!coupon\s)(?<!discount\s)(?<!zip\s)(?<!postal\s)(?<!area\s)(?<!qr\s)(?<!bar\s)(?<!referral\s)(?<!invite\s)(?<!gift\s)(?<!voucher\s)(?<!tracking\s)(?<!order\s)\bcode\b)"#
        let pattern = "(?i)(?:\(cn)|\(en))\\s*(?:(?:为|是|為|is)\\s*[:：=]?|[:：=])\\s*[\\[【「『(\"'“‘]?([A-Z0-9]{4,8})(?![0-9A-Za-z])"
        return try! NSRegularExpression(pattern: pattern)
    }()

    /// Direct code -> keyword (e.g. `123456（登录验证码）`, `123456 is your Instagram code`).
    private static let codeToKeywordRegex: NSRegularExpression = {
        let cn = chineseStrongKeywords.map(NSRegularExpression.escapedPattern).joined(separator: "|")
        let en = "(?:verification\\s+code|verify\\s+code|security\\s+code|pass\\s*code|one[-\\s]?time\\s+(?:code|passcode|password)|auth(?:entication)?\\s+code|log\\s*in\\s+code|sign[-\\s]?in\\s+code|confirm(?:ation)?\\s+code|access\\s+code|account\\s+code|otp|2fa|\(nonOtpCodeLookbehind)\\bcode\\b)"
        let pattern = "(?i)(?<![0-9A-Za-z.])(?:G-)?([0-9]{3}[\\s-][0-9]{3}(?![\\s-][0-9])|[0-9]{4,8})(?![0-9A-Za-z%]|\\.[0-9])[^。！？!?\n]{0,28}(?:\(cn)|\(en))"
        return try! NSRegularExpression(pattern: pattern)
    }()

    private static let badPrefixPatterns: [String] = [
        "尾号", "尾號", "卡号", "卡號", "账号", "帳號", "订单号", "訂單號", "单号", "單號",
        "序号", "序號", "编号", "編號", "房间号", "房號", "致电", "致電", "拨打", "撥打",
        "热线", "熱線", "电话", "電話", "客服", "详询", "詳詢", "咨询", "諮詢", "联系", "聯繫",
        "金额", "金額", "消费", "消費", "余额", "餘額", "人民币", "¥", "￥", "$", "€", "£",
        "ending in", "last 4", "card ", "acct ", "account #", "ref:", "ref ", "order #", "order ",
        "call ", "tel:", "tel ", "usd ", "cny ", "rmb ", "eur ",
    ]

    private static let badSuffixRegex = try! NSRegularExpression(
        pattern: #"^\s*(?:年|月|日|号|號|时|時|点|點|分|分钟|分鐘|秒|小时|小時|天|元|块|塊|万|萬|亿|億|%|℃|°|mb\b|gb\b|kb\b|tb\b|mins?\b|minutes?\b|secs?\b|seconds?\b|hrs?\b|hours?\b|days?\b|px\b|rmb\b|cny\b|usd\b)"#,
        options: .caseInsensitive
    )

    static func extract(from message: AndroidSmsMessage, receivedAt: Date = Date()) -> AndroidSmsCapture {
        let tag = extractSenderTag(from: message.body)
        let code = extractCode(from: message.body)
        return AndroidSmsCapture(
            message: message,
            code: code,
            senderTag: tag,
            receivedAt: receivedAt
        )
    }

    static func extractSenderTag(from body: String) -> String? {
        let ns = body as NSString
        let fullRange = NSRange(location: 0, length: ns.length)
        for regex in [leadingSignatureRegex, trailingSignatureRegex] {
            if let match = regex.firstMatch(in: body, range: fullRange) {
                let raw: String
                if match.range(at: 1).location != NSNotFound {
                    raw = ns.substring(with: match.range(at: 1))
                } else if match.range(at: 2).location != NSNotFound {
                    raw = ns.substring(with: match.range(at: 2))
                } else {
                    continue
                }
                let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                // Don't treat a bracketed code itself (e.g. `[123456]` as sole token) as a brand tag unless body has other text.
                if !cleaned.isEmpty, ns.length > match.range.length + 4 {
                    return cleaned
                }
            }
        }
        return nil
    }

    static func extractCode(from body: String) -> String? {
        let ns = body as NSString
        let fullRange = NSRange(location: 0, length: ns.length)
        guard fullRange.length > 0 else { return nil }

        // 1. Standard WebOTP format: `@domain #123456`
        if let match = webOtpRegex.firstMatch(in: body, range: fullRange),
           match.range(at: 1).location != NSNotFound {
            let candidate = ns.substring(with: match.range(at: 1))
            if candidate.contains(where: \.isNumber) {
                return candidate
            }
        }

        // 2. Confirm the SMS carries verification / OTP intent.
        let keywordRanges = findKeywordRanges(in: body, ns: ns, fullRange: fullRange)
        guard !keywordRanges.isEmpty else { return nil }

        let excludedRanges = findExcludedRanges(in: body, ns: ns, fullRange: fullRange)

        // 3. Tier 1a: Keyword -> Numeric code
        for match in keywordToNumericRegex.matches(in: body, range: fullRange) {
            let codeRange = match.range(at: 1)
            guard codeRange.location != NSNotFound else { continue }
            guard !overlaps(codeRange, excludedRanges) else { continue }
            let raw = ns.substring(with: codeRange)
            if isRejectedByContext(body: ns, codeRange: codeRange, raw: raw, allowKeywordPrefix: true) {
                continue
            }
            return normalizeCode(raw)
        }

        // 4. Tier 1b: Keyword -> Alphanumeric code (must contain >=1 digit and >=1 letter, uppercase)
        for match in keywordToAlphaNumRegex.matches(in: body, range: fullRange) {
            let codeRange = match.range(at: 1)
            guard codeRange.location != NSNotFound else { continue }
            guard !overlaps(codeRange, excludedRanges) else { continue }
            let raw = ns.substring(with: codeRange)
            let hasDigit = raw.contains(where: \.isNumber)
            let hasUpper = raw.contains(where: { $0.isASCII && $0.isUppercase })
            guard hasDigit else { continue }
            if hasUpper {
                if !isRejectedByContext(body: ns, codeRange: codeRange, raw: raw, allowKeywordPrefix: true) {
                    return raw
                }
            }
        }

        // 5. Tier 2: Code -> Keyword
        for match in codeToKeywordRegex.matches(in: body, range: fullRange) {
            let codeRange = match.range(at: 1)
            guard codeRange.location != NSNotFound else { continue }
            guard !overlaps(codeRange, excludedRanges) else { continue }
            let raw = ns.substring(with: codeRange)
            if isRejectedByContext(body: ns, codeRange: codeRange, raw: raw, allowKeywordPrefix: false) {
                continue
            }
            return normalizeCode(raw)
        }

        // 6. Tier 3: Scored fallback across all standalone numeric candidates
        var best: (code: String, score: Int)?
        for match in numericCandidateRegex.matches(in: body, range: fullRange) {
            let codeRange = match.range(at: 1)
            guard codeRange.location != NSNotFound else { continue }
            guard !overlaps(codeRange, excludedRanges) else { continue }
            let raw = ns.substring(with: codeRange)
            if isRejectedByContext(body: ns, codeRange: codeRange, raw: raw, allowKeywordPrefix: false) {
                continue
            }
            let normalized = normalizeCode(raw)
            let score = scoreCandidate(normalized: normalized, codeRange: codeRange, body: ns, keywordRanges: keywordRanges)
            guard score > 0 else { continue }
            if best == nil || score > best!.score {
                best = (normalized, score)
            }
        }
        return best?.code
    }

    private static func findKeywordRanges(in body: String, ns: NSString, fullRange: NSRange) -> [NSRange] {
        var ranges: [NSRange] = []
        for keyword in chineseStrongKeywords {
            var searchLoc = 0
            while searchLoc < ns.length {
                let r = ns.range(of: keyword, options: [], range: NSRange(location: searchLoc, length: ns.length - searchLoc))
                if r.location == NSNotFound { break }
                ranges.append(r)
                searchLoc = r.location + r.length
            }
        }
        for regex in [englishStrongRegex, englishContextualCodeRegex, englishVerifyContextRegex] {
            for match in regex.matches(in: body, range: fullRange) {
                ranges.append(match.range)
            }
        }
        return ranges
    }

    private static func findExcludedRanges(in body: String, ns: NSString, fullRange: NSRange) -> [NSRange] {
        var ranges: [NSRange] = []
        for match in urlRegex.matches(in: body, range: fullRange) {
            ranges.append(match.range)
        }
        // Exclude numbers embedded inside leading/trailing brand signatures like `【12306】` or `[10086]`.
        for regex in [leadingSignatureRegex, trailingSignatureRegex] {
            if let match = regex.firstMatch(in: body, range: fullRange), ns.length > match.range.length + 4 {
                ranges.append(match.range)
            }
        }
        return ranges
    }

    private static func overlaps(_ range: NSRange, _ excluded: [NSRange]) -> Bool {
        for ex in excluded where NSIntersectionRange(range, ex).length > 0 {
            return true
        }
        return false
    }

    private static func normalizeCode(_ raw: String) -> String {
        raw.filter { $0.isNumber || $0.isLetter }
    }

    private static func isRejectedByContext(
        body: NSString,
        codeRange: NSRange,
        raw: String,
        allowKeywordPrefix: Bool
    ) -> Bool {
        // Check characters immediately before & after for time/date/phone separators.
        if codeRange.location > 0 {
            let prevChar = body.substring(with: NSRange(location: codeRange.location - 1, length: 1))
            if prevChar == "/" || prevChar == "@" {
                return true
            }
            if prevChar == ":" && codeRange.location >= 2 {
                // Reject time like `19:50` or `09:30` when digit precedes `:`.
                let beforeColon = body.substring(with: NSRange(location: codeRange.location - 2, length: 1))
                if beforeColon.first?.isNumber == true { return true }
            }
            if prevChar == "-" && codeRange.location >= 2 {
                // Reject date like `2026-1207` or phone like `400-1234` when digit precedes `-`.
                let beforeDash = body.substring(with: NSRange(location: codeRange.location - 2, length: 1))
                if beforeDash.first?.isNumber == true { return true }
            }
        }

        let afterStart = codeRange.location + codeRange.length
        if afterStart < body.length {
            let nextChar = body.substring(with: NSRange(location: afterStart, length: 1))
            if nextChar == ":" || nextChar == "/" {
                if afterStart + 1 < body.length {
                    let afterNext = body.substring(with: NSRange(location: afterStart + 1, length: 1))
                    if afterNext.first?.isNumber == true { return true }
                }
            }
            if nextChar == "-" && afterStart + 1 < body.length {
                let afterNext = body.substring(with: NSRange(location: afterStart + 1, length: 1))
                if afterNext.first?.isNumber == true { return true }
            }
            let suffixLen = min(14, body.length - afterStart)
            let suffix = body.substring(with: NSRange(location: afterStart, length: suffixLen))
            if badSuffixRegex.firstMatch(in: suffix, range: NSRange(location: 0, length: (suffix as NSString).length)) != nil {
                return true
            }
        }

        if !allowKeywordPrefix && codeRange.location > 0 {
            let prefixStart = max(0, codeRange.location - 14)
            let prefix = body.substring(with: NSRange(location: prefixStart, length: codeRange.location - prefixStart)).lowercased()
            // Inspect only the segment after the last sentence/clause boundary.
            let tail = prefix.split(whereSeparator: { "，,。；;！!？?\n".contains($0) }).last.map(String.init) ?? prefix
            for bad in badPrefixPatterns where tail.contains(bad) {
                return true
            }
        }

        return false
    }

    private static func scoreCandidate(
        normalized: String,
        codeRange: NSRange,
        body: NSString,
        keywordRanges: [NSRange]
    ) -> Int {
        var score = 0
        switch normalized.count {
        case 6: score += 40
        case 4: score += 28
        case 5, 8: score += 18
        case 7: score += 12
        default: return 0
        }

        // Distance to nearest verification keyword.
        let codeCenter = codeRange.location + codeRange.length / 2
        let minDistance = keywordRanges.map { kw -> Int in
            if codeRange.location >= kw.location + kw.length {
                return codeRange.location - (kw.location + kw.length)
            } else if kw.location >= codeRange.location + codeRange.length {
                return kw.location - (codeRange.location + codeRange.length)
            } else {
                return abs(codeCenter - (kw.location + kw.length / 2))
            }
        }.min() ?? 999

        if minDistance <= 8 {
            score += 45
        } else if minDistance <= 20 {
            score += 30
        } else if minDistance <= 40 {
            score += 15
        } else if minDistance <= 80 {
            score += 5
        } else {
            score -= 10
        }

        // Bonus if preceded by a clear assignment/input cue.
        if codeRange.location > 0 {
            let prefixStart = max(0, codeRange.location - 12)
            let prefix = body.substring(with: NSRange(location: prefixStart, length: codeRange.location - prefixStart)).lowercased()
            if prefix.hasSuffix(":") || prefix.hasSuffix("：") || prefix.hasSuffix("为") || prefix.hasSuffix("是")
                || prefix.hasSuffix("is ") || prefix.hasSuffix("use ") || prefix.hasSuffix("enter ")
                || prefix.contains("输入") || prefix.contains("填写") || prefix.contains("填入") {
                score += 20
            }
        } else {
            score += 10
        }

        // Mild penalty for 4-digit year numbers (e.g. 2025, 2026) when far from keyword.
        if normalized.count == 4, let year = Int(normalized), (1990...2099).contains(year), minDistance > 12 {
            score -= 35
        }

        return score
    }
}

/// Fallback extractor that reads incoming SMS messages from `dumpsys notification --noredact`
/// on devices where `content://sms/inbox` denies `shell` access (e.g. Android 9 and below).
enum AndroidSmsNotificationExtractor {
    private static let exactPackages: Set<String> = [
        "com.google.android.apps.messaging",
        "com.android.mms",
        "com.android.messaging",
        "com.samsung.android.messaging",
        "com.oneplus.mms",
        "com.coloros.mms",
        "com.oplus.mms",
        "com.vivo.mms",
        "com.huawei.mms",
        "com.hihonor.mms",
        "com.xiaomi.mms",
        "com.miui.mms",
        "com.meizu.mms",
        "com.sonyericsson.conversations",
        "com.motorola.messaging",
        "com.asus.message",
        "com.textra",
    ]

    static func isSmsPackage(_ package: String) -> Bool {
        let pkg = package.lowercased()
        if exactPackages.contains(pkg) { return true }
        return pkg.hasSuffix(".mms") || pkg.hasSuffix(".messaging")
    }

    /// Extracts untruncated SMS bodies from eligible SMS-app notifications.
    static func extractMessages(
        from records: [AndroidNotificationRecord],
        nowMs: Int64
    ) -> [(key: String, message: AndroidSmsMessage)] {
        let eligible = AndroidNotificationTracker.filterEligible(records)
        var results: [(String, AndroidSmsMessage)] = []

        for record in eligible where isSmsPackage(record.package) {
            guard let body = fullBody(of: record) else { continue }
            let sender = AndroidNotificationRecord.cleanInline(record.title)
                ?? AndroidNotificationRecord.cleanInline(record.conversationTitle)
            let msg = AndroidSmsMessage(
                id: nil,
                address: sender,
                dateMs: record.postTime ?? nowMs,
                body: body,
                source: .notification
            )
            results.append((record.key, msg))
        }
        return results
    }

    private static func fullBody(of record: AndroidNotificationRecord) -> String? {
        let candidates: [String?] = [record.bigText, record.text, record.textLines.last]
        for candidate in candidates {
            guard let raw = candidate else { continue }
            let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleaned.isEmpty {
                return cleaned
            }
        }
        return nil
    }
}

/// Deduplicates incoming SMS messages across baseline startup, incremental inbox queries,
/// and notification fallback so old SMS never fire on connect and new SMS fire exactly once.
final class AndroidSmsTracker {
    private var inboxBaselineApplied = false
    private var notificationBaselineApplied = false
    private var baselineStartMs: Int64 = 0
    private var watermarkMs: Int64 = 0
    private var seenInboxIDs: Set<Int64> = []
    private var seenNotificationBodies: [String: String] = [:]
    private var recentBodies: [(normalized: String, atMs: Int64)] = []

    func reset() {
        inboxBaselineApplied = false
        notificationBaselineApplied = false
        baselineStartMs = 0
        watermarkMs = 0
        seenInboxIDs.removeAll()
        seenNotificationBodies.removeAll()
        recentBodies.removeAll()
    }

    var isInboxInitialized: Bool { inboxBaselineApplied }

    /// Watermark timestamp (ms) to use in `--where "date >= <ms>"` queries.
    func querySinceMs(fallbackNowMs: Int64) -> Int64 {
        let anchor = watermarkMs > 0 ? watermarkMs : fallbackNowMs
        return max(0, anchor - 15_000)
    }

    func applyInboxBaseline(deviceNowMs: Int64?, messages: [AndroidSmsMessage]) {
        let maxMsgDate = messages.map(\.dateMs).max() ?? 0
        let nowMs = deviceNowMs ?? max(maxMsgDate, Int64(Date().timeIntervalSince1970 * 1000))
        baselineStartMs = max(0, nowMs - 5_000)
        watermarkMs = max(nowMs, maxMsgDate)
        for msg in messages {
            if let id = msg.id { seenInboxIDs.insert(id) }
            recordBody(msg.body, atMs: nowMs)
        }
        inboxBaselineApplied = true
    }

    func ingestInboxMessages(_ messages: [AndroidSmsMessage], deviceNowMs: Int64?) -> [AndroidSmsMessage] {
        guard inboxBaselineApplied else {
            applyInboxBaseline(deviceNowMs: deviceNowMs, messages: messages)
            return []
        }

        let nowMs = deviceNowMs ?? Int64(Date().timeIntervalSince1970 * 1000)
        pruneRecentBodies(nowMs: nowMs)

        let sorted = messages.sorted { lhs, rhs in
            if lhs.dateMs != rhs.dateMs { return lhs.dateMs < rhs.dateMs }
            return (lhs.id ?? 0) < (rhs.id ?? 0)
        }

        var newlyArrived: [AndroidSmsMessage] = []
        for msg in sorted {
            if msg.dateMs > watermarkMs {
                watermarkMs = msg.dateMs
            }
            if let id = msg.id {
                if seenInboxIDs.contains(id) { continue }
                seenInboxIDs.insert(id)
            }
            if msg.dateMs < baselineStartMs { continue }
            if hasRecentBody(msg.body, nowMs: nowMs) { continue }
            recordBody(msg.body, atMs: nowMs)
            newlyArrived.append(msg)
        }

        if seenInboxIDs.count > 500 {
            // Keep memory bounded while retaining recent IDs.
            let kept = seenInboxIDs.sorted().suffix(250)
            seenInboxIDs = Set(kept)
        }
        return newlyArrived
    }

    func applyNotificationBaseline(_ records: [AndroidNotificationRecord], nowMs: Int64) {
        let items = AndroidSmsNotificationExtractor.extractMessages(from: records, nowMs: nowMs)
        seenNotificationBodies = Dictionary(uniqueKeysWithValues: items.map { ($0.key, Self.normalizeBody($0.message.body)) })
        for item in items {
            recordBody(item.message.body, atMs: nowMs)
        }
        notificationBaselineApplied = true
    }

    func ingestNotifications(_ records: [AndroidNotificationRecord], nowMs: Int64) -> [AndroidSmsMessage] {
        guard notificationBaselineApplied else {
            applyNotificationBaseline(records, nowMs: nowMs)
            return []
        }

        pruneRecentBodies(nowMs: nowMs)
        let items = AndroidSmsNotificationExtractor.extractMessages(from: records, nowMs: nowMs)
        var currentKeys: Set<String> = []
        var newlyArrived: [AndroidSmsMessage] = []

        for (key, msg) in items {
            currentKeys.insert(key)
            let norm = Self.normalizeBody(msg.body)
            let previous = seenNotificationBodies[key]
            seenNotificationBodies[key] = norm
            if previous == norm { continue }
            if hasRecentBody(msg.body, nowMs: nowMs) { continue }
            recordBody(msg.body, atMs: nowMs)
            newlyArrived.append(msg)
        }

        for key in Array(seenNotificationBodies.keys) where !currentKeys.contains(key) {
            seenNotificationBodies.removeValue(forKey: key)
        }
        return newlyArrived
    }

    private func recordBody(_ body: String, atMs: Int64) {
        let norm = Self.normalizeBody(body)
        guard !norm.isEmpty else { return }
        recentBodies.append((norm, atMs))
    }

    private func hasRecentBody(_ body: String, nowMs: Int64) -> Bool {
        let norm = Self.normalizeBody(body)
        guard !norm.isEmpty else { return false }
        return recentBodies.contains { $0.normalized == norm && abs(nowMs - $0.atMs) <= 30_000 }
    }

    private func pruneRecentBodies(nowMs: Int64) {
        recentBodies.removeAll { abs(nowMs - $0.atMs) > 60_000 }
    }

    private static func normalizeBody(_ body: String) -> String {
        body.components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }
}
