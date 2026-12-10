import Foundation
import Darwin

// MARK: - VFS Types & Metadata Policy

struct VFSAttributes: Equatable {
    var fileId: UInt64
    var isDirectory: Bool
    var isSymlink: Bool
    var mode: UInt32
    var nlink: UInt32
    var size: UInt64
    var atime: Int64
    var mtime: Int64
    var ctime: Int64
}

struct VFSDirEntry: Equatable {
    var name: String
    var attrs: VFSAttributes
}

enum VFSError: Error, Equatable {
    case noent
    case io
    case acces
    case exist
    case notdir
    case isdir
    case inval
    case rofs
    case notempty
    case stale
    case notsupp

    static func from(_ error: Error) -> VFSError {
        if let vfs = error as? VFSError { return vfs }
        if let backend = error as? PhoneFileBackendError {
            switch backend {
            case .disconnected: return .io
            case .notFound: return .noent
            case .alreadyExists: return .exist
            case .notEmpty: return .notempty
            case .notDirectory: return .notdir
            case .isDirectory: return .isdir
            case .permissionDenied: return .acces
            case .ioError: return .io
            }
        }
        return .io
    }
}

enum MacOSMetadataPolicy {
    static let blockedNames: Set<String> = [
        ".Trashes",
        ".Spotlight-V100",
        ".fseventsd",
        ".TemporaryItems",
        ".DocumentRevisions-V100",
        ".PKInstallSandboxManager-SystemSoftware",
        ".VolumeIcon.icns",
    ]

    static let spotlightBlockerName = ".metadata_never_index"

    static func isHardBlocked(_ name: String) -> Bool {
        blockedNames.contains(name)
    }

    static func isVirtualSidecar(_ name: String) -> Bool {
        name == ".DS_Store" || name.hasPrefix("._")
    }
}

// MARK: - PhoneVirtualFS

final class PhoneVirtualFS {
    static let rootFileId: UInt64 = 1
    private static let virtualIdFlag: UInt64 = 1 << 62
    private static let spotlightMarkerId: UInt64 = (1 << 62) | 1
    private static let maxVirtualNodes = 512
    private static let maxVirtualFileBytes = 256 * 1024
    private static let dirCacheTTL: TimeInterval = 2.5
    private static let storageStatsTTL: TimeInterval = 15.0
    private static let readCacheBudgetBytes: UInt64 = 256 * 1024 * 1024

    let backend: PhoneFileBackend
    private let sessionDir: URL
    private let stagingDir: URL
    private let cacheDir: URL

    private let lock = NSRecursiveLock()
    private var closed = false

    // Real phone handle table (fileId <-> normalized virtual path like "/DCIM/Camera")
    private var nextRealId: UInt64 = 2
    private var idToPath: [UInt64: String] = [rootFileId: "/"]
    private var pathToId: [String: UInt64] = ["/": rootFileId]

    // Short-TTL directory listing cache: virtual dir path -> (fetchedAt, [name: PhoneFileEntry])
    private struct DirCacheRecord {
        var fetchedAt: Date
        var entries: [String: PhoneFileEntry]
    }
    private var dirCache: [String: DirCacheRecord] = [:]

    // Cached storage stats
    private var cachedStorageStats: (fetchedAt: Date, stats: PhoneStorageStats)?

    // In-memory macOS virtual metadata sidecars (.DS_Store, ._*)
    private final class VirtualMetaNode {
        let fileId: UInt64
        var path: String
        var data: Data
        var mode: UInt32
        var mtime: Int64
        var lastAccess: Date

        init(fileId: UInt64, path: String, mode: UInt32 = 0o644) {
            self.fileId = fileId
            self.path = path
            self.data = Data()
            self.mode = mode
            self.mtime = Int64(Date().timeIntervalSince1970)
            self.lastAccess = Date()
        }
    }
    private var nextVirtualId: UInt64 = 2
    private var virtualNodesById: [UInt64: VirtualMetaNode] = [:]
    private var virtualPathToId: [String: UInt64] = [:]

    // Write staging for phone files
    private final class StagedFile {
        let fileId: UInt64
        var virtualPath: String
        let localURL: URL
        var mode: UInt32
        var size: UInt64
        var mtime: Int64
        var dirty: Bool
        var existsOnPhone: Bool
        var deferredFlush: DispatchWorkItem?

        init(fileId: UInt64, virtualPath: String, localURL: URL, mode: UInt32, size: UInt64, mtime: Int64, dirty: Bool, existsOnPhone: Bool) {
            self.fileId = fileId
            self.virtualPath = virtualPath
            self.localURL = localURL
            self.mode = mode
            self.size = size
            self.mtime = mtime
            self.dirty = dirty
            self.existsOnPhone = existsOnPhone
        }
    }
    private var stagedById: [UInt64: StagedFile] = [:]
    private let flushQueue = DispatchQueue(label: "paneo.vfs.flush", qos: .userInitiated)

    // Streaming read cache
    private final class ReadCacheEntry {
        let key: String
        let remotePath: String
        let expectedSize: UInt64
        let mtime: Int64
        let localURL: URL
        let condition = NSCondition()
        var downloadedBytes: UInt64 = 0
        var completed = false
        var error: Error?
        var lastAccess = Date()
        var activeReaders = 0

        init(key: String, remotePath: String, expectedSize: UInt64, mtime: Int64, localURL: URL) {
            self.key = key
            self.remotePath = remotePath
            self.expectedSize = expectedSize
            self.mtime = mtime
            self.localURL = localURL
        }
    }
    private var readCache: [String: ReadCacheEntry] = [:]
    private let readFetchQueue = DispatchQueue(label: "paneo.vfs.read-fetch", qos: .userInitiated, attributes: .concurrent)

    init(backend: PhoneFileBackend, tempRoot: URL? = nil) {
        self.backend = backend
        let base = tempRoot ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        self.sessionDir = base.appendingPathComponent("paneo-vfs-\(UUID().uuidString)", isDirectory: true)
        self.stagingDir = sessionDir.appendingPathComponent("staging", isDirectory: true)
        self.cacheDir = sessionDir.appendingPathComponent("cache", isDirectory: true)
        try? FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
    }

    deinit {
        shutdown()
    }

    func shutdown() {
        lock.lock()
        if closed {
            lock.unlock()
            return
        }
        closed = true
        let pendingStaged = Array(stagedById.values)
        for s in pendingStaged {
            s.deferredFlush?.cancel()
            s.deferredFlush = nil
        }
        stagedById.removeAll()
        let activeReads = Array(readCache.values)
        readCache.removeAll()
        lock.unlock()

        backend.invalidate()
        for entry in activeReads {
            entry.condition.lock()
            if !entry.completed {
                entry.error = VFSError.io
                entry.completed = true
                entry.condition.broadcast()
            }
            entry.condition.unlock()
        }
        try? FileManager.default.removeItem(at: sessionDir)
    }

    private func checkOpen() throws {
        lock.lock()
        let isClosed = closed
        lock.unlock()
        if isClosed { throw VFSError.io }
    }

    // MARK: - Path helpers

    static func normalizeVirtualPath(_ path: String) -> String {
        if path.isEmpty || path == "/" { return "/" }
        var p = path.hasPrefix("/") ? path : "/" + path
        while p.count > 1 && p.hasSuffix("/") { p.removeLast() }
        return p
    }

    static func joinVirtualPath(_ parent: String, _ name: String) -> String {
        if parent == "/" { return "/\(name)" }
        return "\(parent)/\(name)"
    }

    static func parentVirtualPath(_ path: String) -> String {
        if path == "/" { return "/" }
        guard let idx = path.lastIndex(of: "/") else { return "/" }
        return idx == path.startIndex ? "/" : String(path[..<idx])
    }

    static func basename(_ path: String) -> String {
        if path == "/" { return "/" }
        guard let idx = path.lastIndex(of: "/") else { return path }
        return String(path[path.index(after: idx)...])
    }

    func phonePath(for virtualPath: String) -> String {
        let root = backend.rootPhonePath.hasSuffix("/")
            ? String(backend.rootPhonePath.dropLast())
            : backend.rootPhonePath
        if virtualPath == "/" { return root }
        return root + virtualPath
    }

    private func isVirtualId(_ fileId: UInt64) -> Bool {
        (fileId & Self.virtualIdFlag) != 0
    }

    private func fileIdForRealPath(_ path: String) -> UInt64 {
        let norm = Self.normalizeVirtualPath(path)
        lock.lock()
        defer { lock.unlock() }
        if let existing = pathToId[norm] { return existing }
        let id = nextRealId
        nextRealId += 1
        idToPath[id] = norm
        pathToId[norm] = id
        return id
    }

    private func realPath(for fileId: UInt64) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return idToPath[fileId]
    }

    private func invalidateDirCache(_ dirVirtualPath: String) {
        lock.lock()
        dirCache.removeValue(forKey: Self.normalizeVirtualPath(dirVirtualPath))
        lock.unlock()
    }

    // MARK: - Virtual metadata node helpers

    private func virtualAttrs(for node: VirtualMetaNode) -> VFSAttributes {
        VFSAttributes(
            fileId: node.fileId,
            isDirectory: false,
            isSymlink: false,
            mode: node.mode,
            nlink: 1,
            size: UInt64(node.data.count),
            atime: node.mtime,
            mtime: node.mtime,
            ctime: node.mtime
        )
    }

    private func spotlightMarkerAttrs() -> VFSAttributes {
        let now = Int64(Date().timeIntervalSince1970)
        return VFSAttributes(
            fileId: Self.spotlightMarkerId,
            isDirectory: false,
            isSymlink: false,
            mode: 0o444,
            nlink: 1,
            size: 0,
            atime: now,
            mtime: now,
            ctime: now
        )
    }

    private func createOrResetVirtualMeta(at path: String, exclusive: Bool, mode: UInt32) throws -> VFSAttributes {
        lock.lock()
        defer { lock.unlock() }
        if let existingId = virtualPathToId[path], let existing = virtualNodesById[existingId] {
            if exclusive { throw VFSError.exist }
            existing.data.removeAll(keepingCapacity: true)
            existing.mtime = Int64(Date().timeIntervalSince1970)
            existing.lastAccess = Date()
            return virtualAttrs(for: existing)
        }
        if virtualNodesById.count >= Self.maxVirtualNodes {
            if let oldest = virtualNodesById.values.min(by: { $0.lastAccess < $1.lastAccess }) {
                virtualNodesById.removeValue(forKey: oldest.fileId)
                virtualPathToId.removeValue(forKey: oldest.path)
            }
        }
        let fid = Self.virtualIdFlag | nextVirtualId
        nextVirtualId += 1
        let node = VirtualMetaNode(fileId: fid, path: path, mode: mode == 0 ? 0o644 : (mode & 0o777))
        virtualNodesById[fid] = node
        virtualPathToId[path] = fid
        return virtualAttrs(for: node)
    }

    private func removeVirtualSidecarsUnder(directoryPath: String) {
        let prefix = directoryPath == "/" ? "/" : directoryPath + "/"
        lock.lock()
        let victims = virtualNodesById.values.filter { $0.path.hasPrefix(prefix) }
        for node in victims {
            virtualNodesById.removeValue(forKey: node.fileId)
            virtualPathToId.removeValue(forKey: node.path)
        }
        lock.unlock()
    }

    // MARK: - Directory listing with short TTL

    private func fetchDirectoryEntries(_ dirVirtualPath: String) throws -> [String: PhoneFileEntry] {
        let norm = Self.normalizeVirtualPath(dirVirtualPath)
        lock.lock()
        if let cached = dirCache[norm], Date().timeIntervalSince(cached.fetchedAt) < Self.dirCacheTTL {
            let entries = cached.entries
            lock.unlock()
            return entries
        }
        lock.unlock()

        let list: [PhoneFileEntry]
        do {
            list = try backend.list(path: phonePath(for: norm))
        } catch {
            throw VFSError.from(error)
        }

        var map: [String: PhoneFileEntry] = [:]
        map.reserveCapacity(list.count)
        for item in list {
            if MacOSMetadataPolicy.isHardBlocked(item.name) || MacOSMetadataPolicy.isVirtualSidecar(item.name) {
                continue
            }
            map[item.name] = item
        }

        lock.lock()
        // Overlay staged files in this directory so newly created / modified files are immediately visible
        for staged in stagedById.values {
            if Self.parentVirtualPath(staged.virtualPath) == norm {
                let name = Self.basename(staged.virtualPath)
                map[name] = PhoneFileEntry(
                    name: name,
                    isDirectory: false,
                    mode: staged.mode,
                    size: staged.size,
                    mtime: staged.mtime
                )
            }
        }
        dirCache[norm] = DirCacheRecord(fetchedAt: Date(), entries: map)
        lock.unlock()
        return map
    }

    private func attrs(for fileId: UInt64, entry: PhoneFileEntry) -> VFSAttributes {
        VFSAttributes(
            fileId: fileId,
            isDirectory: entry.isDirectory,
            isSymlink: entry.isSymlink,
            mode: entry.mode,
            nlink: entry.isDirectory ? 2 : 1,
            size: entry.isDirectory ? 4096 : entry.size,
            atime: entry.atime,
            mtime: entry.mtime,
            ctime: entry.ctime
        )
    }

    // MARK: - Core NFSv3 Operations

    func getattr(_ fileId: UInt64) throws -> VFSAttributes {
        try checkOpen()
        if fileId == Self.spotlightMarkerId {
            return spotlightMarkerAttrs()
        }
        if isVirtualId(fileId) {
            lock.lock()
            defer { lock.unlock() }
            guard let node = virtualNodesById[fileId] else { throw VFSError.stale }
            node.lastAccess = Date()
            return virtualAttrs(for: node)
        }
        guard let vpath = realPath(for: fileId) else { throw VFSError.stale }
        if fileId == Self.rootFileId {
            let now = Int64(Date().timeIntervalSince1970)
            if let st = try? backend.stat(path: phonePath(for: "/")) {
                return VFSAttributes(
                    fileId: Self.rootFileId,
                    isDirectory: true,
                    isSymlink: false,
                    mode: 0o755,
                    nlink: 2,
                    size: 4096,
                    atime: st.atime,
                    mtime: st.mtime,
                    ctime: st.ctime
                )
            }
            return VFSAttributes(
                fileId: Self.rootFileId,
                isDirectory: true,
                isSymlink: false,
                mode: 0o755,
                nlink: 2,
                size: 4096,
                atime: now,
                mtime: now,
                ctime: now
            )
        }

        lock.lock()
        if let staged = stagedById[fileId] {
            let attrs = VFSAttributes(
                fileId: fileId,
                isDirectory: false,
                isSymlink: false,
                mode: staged.mode,
                nlink: 1,
                size: staged.size,
                atime: staged.mtime,
                mtime: staged.mtime,
                ctime: staged.mtime
            )
            lock.unlock()
            return attrs
        }
        let parent = Self.parentVirtualPath(vpath)
        let name = Self.basename(vpath)
        if let cached = dirCache[parent],
           Date().timeIntervalSince(cached.fetchedAt) < Self.dirCacheTTL,
           let entry = cached.entries[name] {
            lock.unlock()
            return attrs(for: fileId, entry: entry)
        }
        lock.unlock()

        do {
            guard let entry = try backend.stat(path: phonePath(for: vpath)) else {
                throw VFSError.noent
            }
            return attrs(for: fileId, entry: entry)
        } catch {
            throw VFSError.from(error)
        }
    }

    func lookup(dirFileId: UInt64, name: String) throws -> VFSAttributes {
        try checkOpen()
        guard !isVirtualId(dirFileId), let dirPath = realPath(for: dirFileId) else {
            throw VFSError.stale
        }
        if name == "." { return try getattr(dirFileId) }
        if name == ".." {
            let parentId = fileIdForRealPath(Self.parentVirtualPath(dirPath))
            return try getattr(parentId)
        }
        if dirFileId == Self.rootFileId && name == MacOSMetadataPolicy.spotlightBlockerName {
            return spotlightMarkerAttrs()
        }
        if MacOSMetadataPolicy.isHardBlocked(name) {
            throw VFSError.noent
        }
        let childVirtualPath = Self.joinVirtualPath(dirPath, name)
        if MacOSMetadataPolicy.isVirtualSidecar(name) {
            lock.lock()
            defer { lock.unlock() }
            guard let vid = virtualPathToId[childVirtualPath], let node = virtualNodesById[vid] else {
                throw VFSError.noent
            }
            node.lastAccess = Date()
            return virtualAttrs(for: node)
        }

        // Check staged file first
        lock.lock()
        if let existingId = pathToId[childVirtualPath], let staged = stagedById[existingId] {
            let a = VFSAttributes(
                fileId: existingId,
                isDirectory: false,
                isSymlink: false,
                mode: staged.mode,
                nlink: 1,
                size: staged.size,
                atime: staged.mtime,
                mtime: staged.mtime,
                ctime: staged.mtime
            )
            lock.unlock()
            return a
        }
        lock.unlock()

        let entries = try fetchDirectoryEntries(dirPath)
        if let entry = entries[name] {
            let cid = fileIdForRealPath(childVirtualPath)
            return attrs(for: cid, entry: entry)
        }
        throw VFSError.noent
    }

    func readdir(dirFileId: UInt64) throws -> [VFSDirEntry] {
        try checkOpen()
        guard !isVirtualId(dirFileId), let dirPath = realPath(for: dirFileId) else {
            throw VFSError.stale
        }
        let entries = try fetchDirectoryEntries(dirPath)
        let sortedNames = entries.keys.sorted()
        var out: [VFSDirEntry] = []
        out.reserveCapacity(sortedNames.count + 2)
        let selfAttrs = try getattr(dirFileId)
        let parentId = fileIdForRealPath(Self.parentVirtualPath(dirPath))
        let parentAttrs = parentId == dirFileId ? selfAttrs : (try? getattr(parentId)) ?? selfAttrs
        out.append(VFSDirEntry(name: ".", attrs: selfAttrs))
        out.append(VFSDirEntry(name: "..", attrs: parentAttrs))
        for name in sortedNames {
            guard let entry = entries[name] else { continue }
            let cid = fileIdForRealPath(Self.joinVirtualPath(dirPath, name))
            out.append(VFSDirEntry(name: name, attrs: attrs(for: cid, entry: entry)))
        }
        return out
    }

    func create(dirFileId: UInt64, name: String, exclusive: Bool, mode: UInt32?) throws -> VFSAttributes {
        try checkOpen()
        guard !isVirtualId(dirFileId), let dirPath = realPath(for: dirFileId) else {
            throw VFSError.stale
        }
        if MacOSMetadataPolicy.isHardBlocked(name) || name == MacOSMetadataPolicy.spotlightBlockerName {
            throw VFSError.rofs
        }
        let childPath = Self.joinVirtualPath(dirPath, name)
        if MacOSMetadataPolicy.isVirtualSidecar(name) {
            return try createOrResetVirtualMeta(at: childPath, exclusive: exclusive, mode: mode ?? 0o644)
        }

        let entries = try fetchDirectoryEntries(dirPath)
        let alreadyExists = entries[name] != nil
        if exclusive && alreadyExists {
            throw VFSError.exist
        }

        let fid = fileIdForRealPath(childPath)
        let fileMode: UInt32 = (mode.map { $0 & 0o777 }).flatMap { $0 == 0 ? nil : $0 } ?? 0o644
        let now = Int64(Date().timeIntervalSince1970)
        let localURL = stagingDir.appendingPathComponent("\(fid)-\(UUID().uuidString)")
        FileManager.default.createFile(atPath: localURL.path, contents: Data())

        lock.lock()
        if let old = stagedById[fid] {
            old.deferredFlush?.cancel()
            try? FileManager.default.removeItem(at: old.localURL)
        }
        let staged = StagedFile(
            fileId: fid,
            virtualPath: childPath,
            localURL: localURL,
            mode: fileMode,
            size: 0,
            mtime: now,
            dirty: true,
            existsOnPhone: alreadyExists
        )
        stagedById[fid] = staged
        dirCache.removeValue(forKey: dirPath)
        // Schedule a short deferred flush for 0-byte `touch` files that never receive WRITE/COMMIT
        scheduleDeferredFlush(for: staged)
        lock.unlock()

        return VFSAttributes(
            fileId: fid,
            isDirectory: false,
            isSymlink: false,
            mode: fileMode,
            nlink: 1,
            size: 0,
            atime: now,
            mtime: now,
            ctime: now
        )
    }

    private func scheduleDeferredFlush(for staged: StagedFile) {
        staged.deferredFlush?.cancel()
        let fid = staged.fileId
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            _ = try? self.commit(fid)
        }
        staged.deferredFlush = item
        flushQueue.asyncAfter(deadline: .now() + 0.35, execute: item)
    }

    func setattr(_ fileId: UInt64, size: UInt64?, mtime: Int64?, mode: UInt32?) throws -> VFSAttributes {
        try checkOpen()
        if fileId == Self.spotlightMarkerId { throw VFSError.rofs }
        if isVirtualId(fileId) {
            lock.lock()
            defer { lock.unlock() }
            guard let node = virtualNodesById[fileId] else { throw VFSError.stale }
            if let sz = size {
                let target = min(Int(sz), Self.maxVirtualFileBytes)
                if target < node.data.count {
                    node.data.removeSubrange(target..<node.data.count)
                } else if target > node.data.count {
                    node.data.append(Data(count: target - node.data.count))
                }
            }
            if let m = mtime { node.mtime = m }
            if let md = mode, (md & 0o777) != 0 { node.mode = md & 0o777 }
            node.lastAccess = Date()
            return virtualAttrs(for: node)
        }

        guard let vpath = realPath(for: fileId) else { throw VFSError.stale }
        if let sz = size {
            let staged = try ensureStagedForModification(fileId: fileId, virtualPath: vpath)
            let fd = Darwin.open(staged.localURL.path, O_RDWR)
            guard fd >= 0 else { throw VFSError.io }
            defer { Darwin.close(fd) }
            if ftruncate(fd, off_t(sz)) != 0 { throw VFSError.io }
            lock.lock()
            staged.size = sz
            if let m = mtime { staged.mtime = m }
            if let md = mode, (md & 0o777) != 0 { staged.mode = md & 0o777 }
            staged.dirty = true
            scheduleDeferredFlush(for: staged)
            lock.unlock()
            invalidateDirCache(Self.parentVirtualPath(vpath))
            return try getattr(fileId)
        }

        lock.lock()
        if let staged = stagedById[fileId] {
            if let m = mtime { staged.mtime = m }
            if let md = mode, (md & 0o777) != 0 { staged.mode = md & 0o777 }
            lock.unlock()
            return try getattr(fileId)
        }
        lock.unlock()

        if let m = mtime {
            try? backend.setMtime(path: phonePath(for: vpath), mtime: m)
            invalidateDirCache(Self.parentVirtualPath(vpath))
        }
        return try getattr(fileId)
    }

    private func ensureStagedForModification(fileId: UInt64, virtualPath: String) throws -> StagedFile {
        lock.lock()
        if let existing = stagedById[fileId] {
            lock.unlock()
            return existing
        }
        lock.unlock()

        let remote = phonePath(for: virtualPath)
        let st = try backend.stat(path: remote)
        let localURL = stagingDir.appendingPathComponent("\(fileId)-\(UUID().uuidString)")
        FileManager.default.createFile(atPath: localURL.path, contents: Data())
        if let st, !st.isDirectory, st.size > 0 {
            let fh = try FileHandle(forWritingTo: localURL)
            defer { try? fh.close() }
            try backend.receiveFile(path: remote) { chunk in
                try fh.write(contentsOf: chunk)
            }
        }
        let staged = StagedFile(
            fileId: fileId,
            virtualPath: virtualPath,
            localURL: localURL,
            mode: st?.mode ?? 0o644,
            size: st?.size ?? 0,
            mtime: st?.mtime ?? Int64(Date().timeIntervalSince1970),
            dirty: false,
            existsOnPhone: st != nil
        )
        lock.lock()
        if let race = stagedById[fileId] {
            lock.unlock()
            try? FileManager.default.removeItem(at: localURL)
            return race
        }
        stagedById[fileId] = staged
        lock.unlock()
        return staged
    }

    /// Returns `(writtenCount, committedStable, postAttrs)`
    func write(_ fileId: UInt64, offset: UInt64, data: Data, stable: UInt32) throws -> (UInt32, UInt32, VFSAttributes) {
        try checkOpen()
        if fileId == Self.spotlightMarkerId { throw VFSError.rofs }
        if isVirtualId(fileId) {
            lock.lock()
            defer { lock.unlock() }
            guard let node = virtualNodesById[fileId] else { throw VFSError.stale }
            let start = Int(offset)
            let end = start + data.count
            if end <= Self.maxVirtualFileBytes {
                if end > node.data.count {
                    node.data.append(Data(count: end - node.data.count))
                }
                node.data.replaceSubrange(start..<end, with: data)
            }
            node.mtime = Int64(Date().timeIntervalSince1970)
            node.lastAccess = Date()
            return (UInt32(data.count), 2, virtualAttrs(for: node))
        }

        guard let vpath = realPath(for: fileId) else { throw VFSError.stale }
        let staged = try ensureStagedForModification(fileId: fileId, virtualPath: vpath)

        let fd = Darwin.open(staged.localURL.path, O_RDWR)
        guard fd >= 0 else { throw VFSError.io }
        defer { Darwin.close(fd) }

        var written = 0
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            while written < raw.count {
                let n = Darwin.pwrite(fd, base.advanced(by: written), raw.count - written, off_t(offset) + off_t(written))
                if n < 0 {
                    if errno == EINTR { continue }
                    throw VFSError.io
                }
                written += n
            }
        }

        let newEnd = offset + UInt64(written)
        lock.lock()
        if newEnd > staged.size { staged.size = newEnd }
        staged.mtime = Int64(Date().timeIntervalSince1970)
        staged.dirty = true
        staged.deferredFlush?.cancel()
        staged.deferredFlush = nil
        lock.unlock()

        // If client requested FILE_SYNC (2), push immediately so single-shot writes never wait for COMMIT.
        // If UNSTABLE (0) or DATA_SYNC (1), reply UNSTABLE (0) so macOS kernel sends COMMIT on close().
        if stable == 2 {
            let post = try commit(fileId)
            return (UInt32(written), 2, post)
        } else {
            lock.lock()
            if let s = stagedById[fileId], s.dirty {
                // Safety net in case a client never sends COMMIT after an UNSTABLE write
                scheduleDeferredFlush(for: s)
            }
            lock.unlock()
            let post = try getattr(fileId)
            return (UInt32(written), 0, post)
        }
    }

    @discardableResult
    func commit(_ fileId: UInt64) throws -> VFSAttributes {
        try checkOpen()
        if isVirtualId(fileId) {
            return try getattr(fileId)
        }
        lock.lock()
        guard let staged = stagedById[fileId] else {
            lock.unlock()
            return try getattr(fileId)
        }
        staged.deferredFlush?.cancel()
        staged.deferredFlush = nil
        let shouldSend = staged.dirty
        let localURL = staged.localURL
        let vpath = staged.virtualPath
        let mode = staged.mode
        let mtime = staged.mtime
        let size = staged.size
        lock.unlock()

        if shouldSend {
            let remote = phonePath(for: vpath)
            do {
                try backend.sendFile(from: localURL, to: remote, mode: mode, mtime: mtime)
            } catch {
                throw VFSError.from(error)
            }
            backend.notifyMediaChanged(path: remote)

            // Promote local staging file into ReadCache so immediate preview/re-read is instant
            let cacheKey = "\(remote)|\(size)|\(mtime)"
            let promotedURL = cacheDir.appendingPathComponent("cached-\(UUID().uuidString)")
            let promoted = (try? FileManager.default.moveItem(at: localURL, to: promotedURL)) != nil

            lock.lock()
            if stagedById[fileId] === staged {
                staged.dirty = false
                staged.existsOnPhone = true
                stagedById.removeValue(forKey: fileId)
            }
            if promoted {
                let entry = ReadCacheEntry(key: cacheKey, remotePath: remote, expectedSize: size, mtime: mtime, localURL: promotedURL)
                entry.downloadedBytes = size
                entry.completed = true
                readCache[cacheKey] = entry
                evictReadCacheLocked()
            } else {
                try? FileManager.default.removeItem(at: localURL)
            }
            dirCache.removeValue(forKey: Self.parentVirtualPath(vpath))
            lock.unlock()
        }

        return try getattr(fileId)
    }

    func read(_ fileId: UInt64, offset: UInt64, count: UInt32) throws -> (Data, Bool, VFSAttributes) {
        try checkOpen()
        if fileId == Self.spotlightMarkerId {
            return (Data(), true, spotlightMarkerAttrs())
        }
        if isVirtualId(fileId) {
            lock.lock()
            defer { lock.unlock() }
            guard let node = virtualNodesById[fileId] else { throw VFSError.stale }
            node.lastAccess = Date()
            let total = node.data.count
            let start = min(Int(offset), total)
            let end = min(start + Int(count), total)
            let chunk = node.data.subdata(in: start..<end)
            return (chunk, end >= total, virtualAttrs(for: node))
        }

        guard let vpath = realPath(for: fileId) else { throw VFSError.stale }

        // If staged locally, serve directly from staging file
        lock.lock()
        if let staged = stagedById[fileId] {
            let localURL = staged.localURL
            let totalSize = staged.size
            lock.unlock()
            let chunk = try Self.preadFile(at: localURL, offset: offset, count: Int(count))
            let eof = offset + UInt64(chunk.count) >= totalSize
            return (chunk, eof, try getattr(fileId))
        }
        lock.unlock()

        let fileAttrs = try getattr(fileId)
        if fileAttrs.isDirectory { throw VFSError.isdir }
        if fileAttrs.size == 0 || offset >= fileAttrs.size {
            return (Data(), true, fileAttrs)
        }

        let remote = phonePath(for: vpath)
        let entry = acquireReadCacheEntry(remotePath: remote, expectedSize: fileAttrs.size, mtime: fileAttrs.mtime)
        defer {
            lock.lock()
            entry.activeReaders = max(0, entry.activeReaders - 1)
            entry.lastAccess = Date()
            lock.unlock()
        }

        let wantedEnd = min(fileAttrs.size, offset + UInt64(count))
        entry.condition.lock()
        while !entry.completed && entry.downloadedBytes < wantedEnd && entry.error == nil {
            entry.condition.wait(until: Date().addingTimeInterval(0.5))
            if closed {
                entry.condition.unlock()
                throw VFSError.io
            }
        }
        let readErr = entry.error
        let available = entry.downloadedBytes
        let done = entry.completed
        entry.condition.unlock()

        if let readErr, available <= offset {
            throw VFSError.from(readErr)
        }
        let toRead = Int(min(UInt64(count), available > offset ? (available - offset) : 0))
        let chunk = toRead > 0 ? try Self.preadFile(at: entry.localURL, offset: offset, count: toRead) : Data()
        let eof = done && (offset + UInt64(chunk.count) >= available)
        return (chunk, eof, fileAttrs)
    }

    private func acquireReadCacheEntry(remotePath: String, expectedSize: UInt64, mtime: Int64) -> ReadCacheEntry {
        let key = "\(remotePath)|\(expectedSize)|\(mtime)"
        lock.lock()
        if let existing = readCache[key], existing.error == nil {
            existing.activeReaders += 1
            existing.lastAccess = Date()
            lock.unlock()
            return existing
        }
        let localURL = cacheDir.appendingPathComponent("read-\(UUID().uuidString)")
        FileManager.default.createFile(atPath: localURL.path, contents: Data())
        let entry = ReadCacheEntry(key: key, remotePath: remotePath, expectedSize: expectedSize, mtime: mtime, localURL: localURL)
        entry.activeReaders = 1
        readCache[key] = entry
        evictReadCacheLocked()
        lock.unlock()

        readFetchQueue.async { [weak self] in
            guard let self else { return }
            let fd = Darwin.open(localURL.path, O_WRONLY)
            if fd < 0 {
                entry.condition.lock()
                entry.error = VFSError.io
                entry.completed = true
                entry.condition.broadcast()
                entry.condition.unlock()
                return
            }
            defer { Darwin.close(fd) }
            do {
                var writtenTotal: UInt64 = 0
                try self.backend.receiveFile(path: remotePath) { chunk in
                    var off = 0
                    try chunk.withUnsafeBytes { raw in
                        guard let base = raw.baseAddress else { return }
                        while off < raw.count {
                            let n = Darwin.pwrite(fd, base.advanced(by: off), raw.count - off, off_t(writtenTotal) + off_t(off))
                            if n < 0 {
                                if errno == EINTR { continue }
                                throw VFSError.io
                            }
                            off += n
                        }
                    }
                    writtenTotal += UInt64(off)
                    entry.condition.lock()
                    entry.downloadedBytes = writtenTotal
                    entry.condition.broadcast()
                    entry.condition.unlock()
                }
                entry.condition.lock()
                entry.completed = true
                entry.condition.broadcast()
                entry.condition.unlock()
            } catch {
                entry.condition.lock()
                entry.error = error
                entry.completed = true
                entry.condition.broadcast()
                entry.condition.unlock()
                self.lock.lock()
                if self.readCache[key] === entry {
                    self.readCache.removeValue(forKey: key)
                }
                self.lock.unlock()
            }
        }
        return entry
    }

    private func evictReadCacheLocked() {
        var total: UInt64 = readCache.values.reduce(0) { $0 + $1.downloadedBytes }
        guard total > Self.readCacheBudgetBytes else { return }
        let candidates = readCache.values
            .filter { $0.completed && $0.activeReaders == 0 }
            .sorted { $0.lastAccess < $1.lastAccess }
        for item in candidates {
            if total <= Self.readCacheBudgetBytes { break }
            readCache.removeValue(forKey: item.key)
            total = total > item.downloadedBytes ? (total - item.downloadedBytes) : 0
            try? FileManager.default.removeItem(at: item.localURL)
        }
    }

    private static func preadFile(at url: URL, offset: UInt64, count: Int) throws -> Data {
        if count <= 0 { return Data() }
        let fd = Darwin.open(url.path, O_RDONLY)
        guard fd >= 0 else { throw VFSError.io }
        defer { Darwin.close(fd) }
        var buf = Data(count: count)
        let readBytes: Int = buf.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return 0 }
            var total = 0
            while total < count {
                let n = Darwin.pread(fd, base.advanced(by: total), count - total, off_t(offset) + off_t(total))
                if n < 0 {
                    if errno == EINTR { continue }
                    return -1
                }
                if n == 0 { break }
                total += n
            }
            return total
        }
        if readBytes < 0 { throw VFSError.io }
        if readBytes < count { buf.removeSubrange(readBytes..<count) }
        return buf
    }

    // MARK: - Directory / File Mutations

    func mkdir(dirFileId: UInt64, name: String) throws -> VFSAttributes {
        try checkOpen()
        guard !isVirtualId(dirFileId), let dirPath = realPath(for: dirFileId) else {
            throw VFSError.stale
        }
        if MacOSMetadataPolicy.isHardBlocked(name) || MacOSMetadataPolicy.isVirtualSidecar(name) {
            throw VFSError.rofs
        }
        let childPath = Self.joinVirtualPath(dirPath, name)
        do {
            try backend.mkdir(path: phonePath(for: childPath))
        } catch {
            throw VFSError.from(error)
        }
        invalidateDirCache(dirPath)
        let fid = fileIdForRealPath(childPath)
        return try getattr(fid)
    }

    func remove(dirFileId: UInt64, name: String) throws {
        try checkOpen()
        guard !isVirtualId(dirFileId), let dirPath = realPath(for: dirFileId) else {
            throw VFSError.stale
        }
        if MacOSMetadataPolicy.isHardBlocked(name) || name == MacOSMetadataPolicy.spotlightBlockerName {
            throw VFSError.rofs
        }
        let childPath = Self.joinVirtualPath(dirPath, name)
        if MacOSMetadataPolicy.isVirtualSidecar(name) {
            lock.lock()
            if let vid = virtualPathToId.removeValue(forKey: childPath) {
                virtualNodesById.removeValue(forKey: vid)
            }
            lock.unlock()
            return
        }

        // Remove any local staging and associated virtual AppleDouble sidecar
        let sidecarPath = Self.joinVirtualPath(dirPath, "._\(name)")
        var shouldRemoveOnPhone = true
        lock.lock()
        if let vid = virtualPathToId.removeValue(forKey: sidecarPath) {
            virtualNodesById.removeValue(forKey: vid)
        }
        if let fid = pathToId[childPath], let staged = stagedById.removeValue(forKey: fid) {
            staged.deferredFlush?.cancel()
            try? FileManager.default.removeItem(at: staged.localURL)
            shouldRemoveOnPhone = staged.existsOnPhone
        }
        lock.unlock()

        let remote = phonePath(for: childPath)
        if shouldRemoveOnPhone {
            do {
                try backend.removeFile(path: remote)
            } catch {
                throw VFSError.from(error)
            }
            backend.notifyMediaChanged(path: remote)
        }

        lock.lock()
        if let fid = pathToId.removeValue(forKey: childPath) {
            idToPath.removeValue(forKey: fid)
        }
        dirCache.removeValue(forKey: dirPath)
        // Evict read cache entries for this file
        for (k, v) in readCache where v.remotePath == remote {
            readCache.removeValue(forKey: k)
            if v.activeReaders == 0 { try? FileManager.default.removeItem(at: v.localURL) }
        }
        lock.unlock()
    }

    func rmdir(dirFileId: UInt64, name: String) throws {
        try checkOpen()
        guard !isVirtualId(dirFileId), let dirPath = realPath(for: dirFileId) else {
            throw VFSError.stale
        }
        if MacOSMetadataPolicy.isHardBlocked(name) { throw VFSError.rofs }
        let childPath = Self.joinVirtualPath(dirPath, name)
        do {
            try backend.removeDirectory(path: phonePath(for: childPath))
        } catch {
            throw VFSError.from(error)
        }
        removeVirtualSidecarsUnder(directoryPath: childPath)
        lock.lock()
        if let fid = pathToId.removeValue(forKey: childPath) {
            idToPath.removeValue(forKey: fid)
        }
        dirCache.removeValue(forKey: dirPath)
        dirCache.removeValue(forKey: childPath)
        lock.unlock()
    }

    func rename(fromDirId: UInt64, fromName: String, toDirId: UInt64, toName: String) throws {
        try checkOpen()
        guard !isVirtualId(fromDirId), !isVirtualId(toDirId),
              let fromDir = realPath(for: fromDirId),
              let toDir = realPath(for: toDirId) else {
            throw VFSError.stale
        }
        if MacOSMetadataPolicy.isHardBlocked(toName) || MacOSMetadataPolicy.isHardBlocked(fromName) {
            throw VFSError.rofs
        }
        let oldVPath = Self.joinVirtualPath(fromDir, fromName)
        let newVPath = Self.joinVirtualPath(toDir, toName)

        if MacOSMetadataPolicy.isVirtualSidecar(fromName) || MacOSMetadataPolicy.isVirtualSidecar(toName) {
            lock.lock()
            defer { lock.unlock() }
            if let vid = virtualPathToId.removeValue(forKey: oldVPath), let node = virtualNodesById[vid] {
                if let replaced = virtualPathToId.removeValue(forKey: newVPath) {
                    virtualNodesById.removeValue(forKey: replaced)
                }
                node.path = newVPath
                virtualPathToId[newVPath] = vid
            }
            return
        }

        // Flush dirty staged file first so `mv` on the phone sees the latest bytes
        lock.lock()
        let existingFromId = pathToId[oldVPath]
        let hasDirtyStage = existingFromId.flatMap { stagedById[$0]?.dirty } ?? false
        lock.unlock()
        if let fid = existingFromId, hasDirtyStage {
            try commit(fid)
        }

        let oldRemote = phonePath(for: oldVPath)
        let newRemote = phonePath(for: newVPath)
        do {
            try backend.rename(from: oldRemote, to: newRemote)
        } catch {
            throw VFSError.from(error)
        }
        backend.notifyMediaChanged(path: oldRemote)
        backend.notifyMediaChanged(path: newRemote)

        // Update HandleTable in place so existing NFS FileHandles remain valid (no ESTALE)
        lock.lock()
        let oldPrefix = oldVPath + "/"
        if let replacedId = pathToId.removeValue(forKey: newVPath) {
            idToPath.removeValue(forKey: replacedId)
        }
        var updatedIds: [(UInt64, String, String)] = []
        for (fid, p) in idToPath {
            if p == oldVPath {
                updatedIds.append((fid, p, newVPath))
            } else if p.hasPrefix(oldPrefix) {
                let suffix = p.dropFirst(oldVPath.count)
                updatedIds.append((fid, p, newVPath + suffix))
            }
        }
        for (fid, oldP, newP) in updatedIds {
            pathToId.removeValue(forKey: oldP)
            idToPath[fid] = newP
            pathToId[newP] = fid
            if let staged = stagedById[fid] {
                staged.virtualPath = newP
            }
        }
        dirCache.removeValue(forKey: fromDir)
        dirCache.removeValue(forKey: toDir)
        dirCache.removeValue(forKey: oldVPath)
        dirCache.removeValue(forKey: newVPath)
        lock.unlock()
    }

    func storageStats() throws -> PhoneStorageStats {
        try checkOpen()
        lock.lock()
        if let cached = cachedStorageStats, Date().timeIntervalSince(cached.fetchedAt) < Self.storageStatsTTL {
            lock.unlock()
            return cached.stats
        }
        lock.unlock()
        let stats = (try? backend.storageStats())
            ?? PhoneStorageStats(totalBytes: 64 * 1024 * 1024 * 1024, freeBytes: 32 * 1024 * 1024 * 1024)
        lock.lock()
        cachedStorageStats = (Date(), stats)
        lock.unlock()
        return stats
    }
}
