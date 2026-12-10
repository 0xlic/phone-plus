import Foundation
import Darwin

// MARK: - Backend abstraction (enables deterministic unit tests without a live device)

struct PhoneFileEntry: Equatable {
    var name: String
    var isDirectory: Bool
    var isSymlink: Bool
    var mode: UInt32
    var size: UInt64
    var mtime: Int64
    var atime: Int64
    var ctime: Int64

    init(
        name: String,
        isDirectory: Bool,
        isSymlink: Bool = false,
        mode: UInt32? = nil,
        size: UInt64 = 0,
        mtime: Int64 = Int64(Date().timeIntervalSince1970),
        atime: Int64? = nil,
        ctime: Int64? = nil
    ) {
        self.name = name
        self.isDirectory = isDirectory
        self.isSymlink = isSymlink
        self.mode = mode ?? (isDirectory ? 0o755 : 0o644)
        self.size = size
        self.mtime = mtime
        self.atime = atime ?? mtime
        self.ctime = ctime ?? mtime
    }
}

struct PhoneStorageStats: Equatable {
    var totalBytes: UInt64
    var freeBytes: UInt64
}

enum PhoneFileBackendError: Error, LocalizedError, Equatable {
    case disconnected
    case notFound
    case alreadyExists
    case notEmpty
    case notDirectory
    case isDirectory
    case permissionDenied
    case ioError(String)

    var errorDescription: String? {
        switch self {
        case .disconnected: return "Phone disconnected"
        case .notFound: return "No such file or directory"
        case .alreadyExists: return "File exists"
        case .notEmpty: return "Directory not empty"
        case .notDirectory: return "Not a directory"
        case .isDirectory: return "Is a directory"
        case .permissionDenied: return "Permission denied"
        case .ioError(let msg): return msg
        }
    }
}

protocol PhoneFileBackend: AnyObject {
    var rootPhonePath: String { get }
    func stat(path: String) throws -> PhoneFileEntry?
    func list(path: String) throws -> [PhoneFileEntry]
    func receiveFile(path: String, onChunk: (Data) throws -> Void) throws
    func sendFile(from localURL: URL, to remotePath: String, mode: UInt32, mtime: Int64) throws
    func mkdir(path: String) throws
    func removeFile(path: String) throws
    func removeDirectory(path: String) throws
    func rename(from oldPath: String, to newPath: String) throws
    func setMtime(path: String, mtime: Int64) throws
    func storageStats() throws -> PhoneStorageStats
    func notifyMediaChanged(path: String)
    func invalidate()
}

// MARK: - Low-level ADB TCP Socket (direct to Paneo's managed ADB server on 127.0.0.1:5038)

final class ADBTCPSocket {
    private var fd: Int32 = -1

    init(host: String = "127.0.0.1", port: UInt16, timeoutSeconds: Int = 15) throws {
        let s = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard s >= 0 else {
            throw PhoneFileBackendError.ioError("socket() failed: \(errno)")
        }
        var noSigPipe: Int32 = 1
        setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        var noDelay: Int32 = 1
        setsockopt(s, IPPROTO_TCP, TCP_NODELAY, &noDelay, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: timeoutSeconds, tv_usec: 0)
        setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(s, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr(host)

        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(s, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if rc != 0 {
            let err = errno
            Darwin.close(s)
            throw PhoneFileBackendError.ioError("connect(\(host):\(port)) failed: \(err)")
        }
        self.fd = s
    }

    deinit { close() }

    func close() {
        if fd >= 0 {
            Darwin.close(fd)
            fd = -1
        }
    }

    func writeAll(_ data: Data) throws {
        guard fd >= 0 else { throw PhoneFileBackendError.disconnected }
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var sent = 0
            while sent < raw.count {
                let n = Darwin.send(fd, base.advanced(by: sent), raw.count - sent, 0)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw PhoneFileBackendError.ioError("send() failed: \(errno)")
                }
                if n == 0 {
                    throw PhoneFileBackendError.disconnected
                }
                sent += n
            }
        }
    }

    func readExact(_ count: Int) throws -> Data {
        guard fd >= 0 else { throw PhoneFileBackendError.disconnected }
        if count == 0 { return Data() }
        var out = Data(count: count)
        try out.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return }
            var received = 0
            while received < count {
                let n = Darwin.recv(fd, base.advanced(by: received), count - received, 0)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw PhoneFileBackendError.ioError("recv() failed: \(errno)")
                }
                if n == 0 {
                    throw PhoneFileBackendError.disconnected
                }
                received += n
            }
        }
        return out
    }

    func readUntilEOF(maxBytes: Int = 4 * 1024 * 1024) throws -> Data {
        guard fd >= 0 else { throw PhoneFileBackendError.disconnected }
        var out = Data()
        var buf = [UInt8](repeating: 0, count: 16384)
        while out.count < maxBytes {
            let n = buf.withUnsafeMutableBytes { raw in
                Darwin.recv(fd, raw.baseAddress!, raw.count, 0)
            }
            if n < 0 {
                if errno == EINTR { continue }
                throw PhoneFileBackendError.ioError("recv() failed: \(errno)")
            }
            if n == 0 { break }
            out.append(contentsOf: buf[0..<n])
        }
        return out
    }

    func sendADBCommand(_ command: String) throws {
        let payload = Data(command.utf8)
        let header = String(format: "%04x", payload.count)
        var frame = Data(header.utf8)
        frame.append(payload)
        try writeAll(frame)
        let status = try readExact(4)
        let statusStr = String(decoding: status, as: UTF8.self)
        if statusStr == "OKAY" { return }
        if statusStr == "FAIL" {
            let lenHex = String(decoding: try readExact(4), as: UTF8.self)
            let len = Int(lenHex, radix: 16) ?? 0
            let msg = len > 0 ? String(decoding: try readExact(len), as: UTF8.self) : "ADB command failed"
            if msg.localizedCaseInsensitiveContains("not found") || msg.localizedCaseInsensitiveContains("offline") {
                throw PhoneFileBackendError.disconnected
            }
            throw PhoneFileBackendError.ioError(msg)
        }
        throw PhoneFileBackendError.ioError("Unexpected ADB response: \(statusStr)")
    }
}

// MARK: - Little-Endian Helpers for ADB Sync Protocol

private extension Data {
    mutating func appendLE(_ value: UInt32) {
        var v = value.littleEndian
        Swift.withUnsafeBytes(of: &v) { append(contentsOf: $0) }
    }

    func readUInt32LE(at offset: Int) -> UInt32 {
        var v: UInt32 = 0
        _ = Swift.withUnsafeMutableBytes(of: &v) { copyBytes(to: $0, from: offset..<(offset + 4)) }
        return UInt32(littleEndian: v)
    }

    func readUInt64LE(at offset: Int) -> UInt64 {
        var v: UInt64 = 0
        _ = Swift.withUnsafeMutableBytes(of: &v) { copyBytes(to: $0, from: offset..<(offset + 8)) }
        return UInt64(littleEndian: v)
    }

    func readInt64LE(at offset: Int) -> Int64 {
        Int64(bitPattern: readUInt64LE(at: offset))
    }
}

// MARK: - ADBSyncClient

final class ADBSyncClient: PhoneFileBackend {
    static let defaultPort: UInt16 = 5038
    static let syncChunkSize = 64 * 1024

    let serial: String
    let port: UInt16
    private(set) var rootPhonePath: String

    private let stateLock = NSLock()
    private var invalidated = false
    private var supportsV2 = true
    private let mediaQueue = DispatchQueue(label: "paneo.adb.media-scan", qos: .utility)

    init(serial: String, socketSpec: String = Reviver.socket, rootPhonePath: String = "/storage/emulated/0") {
        self.serial = serial
        self.port = Self.parsePort(socketSpec) ?? Self.defaultPort
        self.rootPhonePath = rootPhonePath
    }

    static func parsePort(_ socketSpec: String) -> UInt16? {
        if let colon = socketSpec.lastIndex(of: ":"),
           let port = UInt16(socketSpec[socketSpec.index(after: colon)...]),
           port > 0 {
            return port
        }
        return nil
    }

    static func shellEscape(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    func invalidate() {
        stateLock.lock()
        invalidated = true
        stateLock.unlock()
    }

    private func ensureAlive() throws {
        stateLock.lock()
        let dead = invalidated
        stateLock.unlock()
        if dead { throw PhoneFileBackendError.disconnected }
    }

    private func openSyncSocket(timeoutSeconds: Int = 20) throws -> ADBTCPSocket {
        try ensureAlive()
        let sock = try ADBTCPSocket(port: port, timeoutSeconds: timeoutSeconds)
        do {
            try sock.sendADBCommand("host:transport:\(serial)")
            try sock.sendADBCommand("sync:")
            return sock
        } catch {
            sock.close()
            throw error
        }
    }

    private func runShell(_ command: String, timeoutSeconds: Int = 15) throws -> (code: Int, output: String) {
        try ensureAlive()
        let sentinel = "__PANEO_RC__"
        let wrapped = "\(command); printf '\\n\(sentinel)%d' $?"
        let sock = try ADBTCPSocket(port: port, timeoutSeconds: timeoutSeconds)
        defer { sock.close() }
        try sock.sendADBCommand("host:transport:\(serial)")
        try sock.sendADBCommand("shell:\(wrapped)")
        let raw = try sock.readUntilEOF()
        let text = String(decoding: raw, as: UTF8.self)
        guard let range = text.range(of: sentinel, options: .backwards) else {
            return (0, text.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        let body = String(text[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        let rcText = String(text[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        let code = Int(rcText) ?? -1
        return (code, body)
    }

    private func sendSyncRequest(_ sock: ADBTCPSocket, id: String, path: String) throws {
        let pathData = Data(path.utf8)
        var req = Data(id.utf8)
        req.appendLE(UInt32(pathData.count))
        req.append(pathData)
        try sock.writeAll(req)
    }

    private func readSyncFailMessage(_ sock: ADBTCPSocket) throws -> String {
        let lenData = try sock.readExact(4)
        let len = Int(lenData.readUInt32LE(at: 0))
        guard len > 0 && len < 65536 else { return "ADB sync failed" }
        return String(decoding: try sock.readExact(len), as: UTF8.self)
    }

    private func isV2Enabled() -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return supportsV2
    }

    private func disableV2() {
        stateLock.lock()
        supportsV2 = false
        stateLock.unlock()
    }

    // MARK: - Stat

    func stat(path: String) throws -> PhoneFileEntry? {
        if isV2Enabled() {
            do {
                return try statV2(path: path)
            } catch let err as PhoneFileBackendError {
                if case .ioError(let msg) = err,
                   msg.localizedCaseInsensitiveContains("unknown") || msg.localizedCaseInsensitiveContains("unsupported") {
                    disableV2()
                } else {
                    throw err
                }
            }
        }
        return try statV1(path: path)
    }

    private func statV2(path: String) throws -> PhoneFileEntry? {
        let sock = try openSyncSocket()
        defer { sock.close() }
        try sendSyncRequest(sock, id: "STA2", path: path)
        let idStr = String(decoding: try sock.readExact(4), as: UTF8.self)
        if idStr == "FAIL" {
            let msg = try readSyncFailMessage(sock)
            throw PhoneFileBackendError.ioError(msg)
        }
        guard idStr == "STA2" else {
            throw PhoneFileBackendError.ioError("Unexpected STA2 response: \(idStr)")
        }
        let body = try sock.readExact(68)
        let errCode = body.readUInt32LE(at: 0)
        let mode = body.readUInt32LE(at: 20)
        if errCode != 0 || mode == 0 { return nil }
        let size = body.readUInt64LE(at: 36)
        let atime = body.readInt64LE(at: 44)
        let mtime = body.readInt64LE(at: 52)
        let ctime = body.readInt64LE(at: 60)
        return Self.makeEntry(name: Self.basename(path), mode: mode, size: size, atime: atime, mtime: mtime, ctime: ctime)
    }

    private func statV1(path: String) throws -> PhoneFileEntry? {
        let sock = try openSyncSocket()
        defer { sock.close() }
        try sendSyncRequest(sock, id: "STAT", path: path)
        let idStr = String(decoding: try sock.readExact(4), as: UTF8.self)
        if idStr == "FAIL" {
            let msg = try readSyncFailMessage(sock)
            throw PhoneFileBackendError.ioError(msg)
        }
        guard idStr == "STAT" else {
            throw PhoneFileBackendError.ioError("Unexpected STAT response: \(idStr)")
        }
        let body = try sock.readExact(12)
        let mode = body.readUInt32LE(at: 0)
        let size = UInt64(body.readUInt32LE(at: 4))
        let mtime = Int64(body.readUInt32LE(at: 8))
        if mode == 0 && size == 0 && mtime == 0 { return nil }
        return Self.makeEntry(name: Self.basename(path), mode: mode, size: size, atime: mtime, mtime: mtime, ctime: mtime)
    }

    // MARK: - List

    func list(path: String) throws -> [PhoneFileEntry] {
        if isV2Enabled() {
            do {
                return try listV2(path: path)
            } catch let err as PhoneFileBackendError {
                if case .ioError(let msg) = err,
                   msg.localizedCaseInsensitiveContains("unknown") || msg.localizedCaseInsensitiveContains("unsupported") {
                    disableV2()
                } else {
                    throw err
                }
            }
        }
        return try listV1(path: path)
    }

    private func listV2(path: String) throws -> [PhoneFileEntry] {
        let sock = try openSyncSocket(timeoutSeconds: 30)
        defer { sock.close() }
        try sendSyncRequest(sock, id: "LIS2", path: path)
        var entries: [PhoneFileEntry] = []
        while true {
            let idStr = String(decoding: try sock.readExact(4), as: UTF8.self)
            if idStr == "FAIL" {
                let msg = try readSyncFailMessage(sock)
                throw PhoneFileBackendError.ioError(msg)
            }
            if idStr == "DONE" {
                _ = try sock.readExact(72)
                break
            }
            guard idStr == "DNT2" else {
                throw PhoneFileBackendError.ioError("Unexpected LIS2 response: \(idStr)")
            }
            let body = try sock.readExact(72)
            let errCode = body.readUInt32LE(at: 0)
            let mode = body.readUInt32LE(at: 20)
            let size = body.readUInt64LE(at: 36)
            let atime = body.readInt64LE(at: 44)
            let mtime = body.readInt64LE(at: 52)
            let ctime = body.readInt64LE(at: 60)
            let nameLen = Int(body.readUInt32LE(at: 68))
            let name = String(decoding: try sock.readExact(nameLen), as: UTF8.self)
            if name == "." || name == ".." || errCode != 0 || mode == 0 { continue }
            entries.append(Self.makeEntry(name: name, mode: mode, size: size, atime: atime, mtime: mtime, ctime: ctime))
        }
        return entries
    }

    private func listV1(path: String) throws -> [PhoneFileEntry] {
        let sock = try openSyncSocket(timeoutSeconds: 30)
        defer { sock.close() }
        try sendSyncRequest(sock, id: "LIST", path: path)
        var entries: [PhoneFileEntry] = []
        while true {
            let idStr = String(decoding: try sock.readExact(4), as: UTF8.self)
            if idStr == "FAIL" {
                let msg = try readSyncFailMessage(sock)
                throw PhoneFileBackendError.ioError(msg)
            }
            if idStr == "DONE" {
                _ = try sock.readExact(16)
                break
            }
            guard idStr == "DENT" else {
                throw PhoneFileBackendError.ioError("Unexpected LIST response: \(idStr)")
            }
            let body = try sock.readExact(16)
            let mode = body.readUInt32LE(at: 0)
            let size = UInt64(body.readUInt32LE(at: 4))
            let mtime = Int64(body.readUInt32LE(at: 8))
            let nameLen = Int(body.readUInt32LE(at: 12))
            let name = String(decoding: try sock.readExact(nameLen), as: UTF8.self)
            if name == "." || name == ".." || mode == 0 { continue }
            entries.append(Self.makeEntry(name: name, mode: mode, size: size, atime: mtime, mtime: mtime, ctime: mtime))
        }
        return entries
    }

    // MARK: - Receive / Send

    func receiveFile(path: String, onChunk: (Data) throws -> Void) throws {
        let sock = try openSyncSocket(timeoutSeconds: 60)
        defer { sock.close() }
        try sendSyncRequest(sock, id: "RECV", path: path)
        while true {
            let header = try sock.readExact(8)
            let idStr = String(decoding: header[0..<4], as: UTF8.self)
            let len = Int(header.readUInt32LE(at: 4))
            if idStr == "DATA" {
                let chunk = try sock.readExact(len)
                try onChunk(chunk)
            } else if idStr == "DONE" {
                break
            } else if idStr == "FAIL" {
                let msg = len > 0 ? String(decoding: try sock.readExact(len), as: UTF8.self) : "RECV failed"
                if msg.localizedCaseInsensitiveContains("no such file") {
                    throw PhoneFileBackendError.notFound
                }
                throw PhoneFileBackendError.ioError(msg)
            } else {
                throw PhoneFileBackendError.ioError("Unexpected RECV token: \(idStr)")
            }
        }
    }

    func sendFile(from localURL: URL, to remotePath: String, mode: UInt32, mtime: Int64) throws {
        let handle = try FileHandle(forReadingFrom: localURL)
        defer { try? handle.close() }

        let sock = try openSyncSocket(timeoutSeconds: 60)
        defer { sock.close() }

        let perm = (mode & 0o777) == 0 ? UInt32(0o644) : (mode & 0o777)
        let fullMode = UInt32(S_IFREG) | perm
        try sendSyncRequest(sock, id: "SEND", path: "\(remotePath),\(fullMode)")

        while true {
            try ensureAlive()
            let chunk = try handle.read(upToCount: Self.syncChunkSize) ?? Data()
            if chunk.isEmpty { break }
            var frame = Data("DATA".utf8)
            frame.appendLE(UInt32(chunk.count))
            frame.append(chunk)
            try sock.writeAll(frame)
        }

        let safeMtime = UInt32(clamping: max(0, mtime))
        var doneFrame = Data("DONE".utf8)
        doneFrame.appendLE(safeMtime)
        try sock.writeAll(doneFrame)

        let replyHeader = try sock.readExact(8)
        let idStr = String(decoding: replyHeader[0..<4], as: UTF8.self)
        let len = Int(replyHeader.readUInt32LE(at: 4))
        if idStr == "OKAY" { return }
        if idStr == "FAIL" {
            let msg = len > 0 ? String(decoding: try sock.readExact(len), as: UTF8.self) : "SEND failed"
            throw PhoneFileBackendError.ioError(msg)
        }
        throw PhoneFileBackendError.ioError("Unexpected SEND reply: \(idStr)")
    }

    // MARK: - Shell mutations & storage stats

    func mkdir(path: String) throws {
        let result = try runShell("mkdir -- \(Self.shellEscape(path))")
        if result.code != 0 {
            throw Self.classifyShellError(result.output)
        }
    }

    func removeFile(path: String) throws {
        let result = try runShell("rm -f -- \(Self.shellEscape(path))")
        if result.code != 0 {
            throw Self.classifyShellError(result.output)
        }
    }

    func removeDirectory(path: String) throws {
        let result = try runShell("rmdir -- \(Self.shellEscape(path))")
        if result.code != 0 {
            throw Self.classifyShellError(result.output)
        }
    }

    func rename(from oldPath: String, to newPath: String) throws {
        let result = try runShell("mv -- \(Self.shellEscape(oldPath)) \(Self.shellEscape(newPath))")
        if result.code != 0 {
            throw Self.classifyShellError(result.output)
        }
    }

    func setMtime(path: String, mtime: Int64) throws {
        guard mtime > 0 else { return }
        _ = try? runShell("touch -d @\(mtime) -- \(Self.shellEscape(path))")
    }

    func storageStats() throws -> PhoneStorageStats {
        let result = try runShell("df -k \(Self.shellEscape(rootPhonePath))")
        if let parsed = Self.parseDFKilobytes(result.output) {
            return parsed
        }
        return PhoneStorageStats(totalBytes: 64 * 1024 * 1024 * 1024, freeBytes: 32 * 1024 * 1024 * 1024)
    }

    func notifyMediaChanged(path: String) {
        let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
        let mediaExtensions: Set<String> = [
            "jpg", "jpeg", "png", "gif", "webp", "heic", "heif", "dng", "bmp",
            "mp4", "mov", "mkv", "webm", "3gp", "avi",
            "mp3", "m4a", "flac", "wav", "ogg", "aac",
        ]
        guard mediaExtensions.contains(ext) else { return }
        mediaQueue.async { [weak self] in
            guard let self else { return }
            let encoded = path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? path
            let uri = "file://\(encoded)"
            _ = try? self.runShell(
                "am broadcast -a android.intent.action.MEDIA_SCANNER_SCAN_FILE -d \(Self.shellEscape(uri)) >/dev/null 2>&1",
                timeoutSeconds: 5
            )
        }
    }

    // MARK: - Helpers

    static func parseDFKilobytes(_ output: String) -> PhoneStorageStats? {
        let lines = output.split(whereSeparator: \.isNewline).map(String.init)
        guard lines.count >= 2 else { return nil }
        for line in lines.dropFirst().reversed() {
            let cols = line.split(whereSeparator: \.isWhitespace).map(String.init)
            guard cols.count >= 4 else { continue }
            // Columns: Filesystem, 1K-blocks, Used, Available, Use%, Mounted on
            if let totalKB = UInt64(cols[1]), let availKB = UInt64(cols[3]), totalKB > 0 {
                return PhoneStorageStats(totalBytes: totalKB * 1024, freeBytes: availKB * 1024)
            }
        }
        return nil
    }

    static func classifyShellError(_ output: String) -> PhoneFileBackendError {
        let lower = output.lowercased()
        if lower.contains("no such file") { return .notFound }
        if lower.contains("file exists") { return .alreadyExists }
        if lower.contains("not empty") { return .notEmpty }
        if lower.contains("not a directory") { return .notDirectory }
        if lower.contains("is a directory") { return .isDirectory }
        if lower.contains("permission denied") || lower.contains("operation not permitted") {
            return .permissionDenied
        }
        return .ioError(output.isEmpty ? "ADB shell command failed" : output)
    }

    private static func basename(_ path: String) -> String {
        if path == "/" { return "/" }
        let trimmed = path.hasSuffix("/") ? String(path.dropLast()) : path
        return trimmed.split(separator: "/").last.map(String.init) ?? ""
    }

    private static func makeEntry(
        name: String,
        mode: UInt32,
        size: UInt64,
        atime: Int64,
        mtime: Int64,
        ctime: Int64
    ) -> PhoneFileEntry {
        let typeBits = mode & UInt32(S_IFMT)
        let isDir = typeBits == UInt32(S_IFDIR)
        let isLink = typeBits == UInt32(S_IFLNK)
        let perm = (mode & 0o777) == 0 ? (isDir ? UInt32(0o755) : UInt32(0o644)) : (mode & 0o777)
        return PhoneFileEntry(
            name: name,
            isDirectory: isDir,
            isSymlink: isLink,
            mode: perm,
            size: size,
            mtime: mtime,
            atime: atime,
            ctime: ctime
        )
    }
}
