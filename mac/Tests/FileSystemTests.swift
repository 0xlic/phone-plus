import Foundation

private func expect(_ condition: @autoclosure () throws -> Bool, _ message: String, file: StaticString = #filePath, line: UInt = #line) {
    do {
        if try !condition() {
            fputs("FAIL \(file):\(line): \(message)\n", stderr)
            exit(1)
        }
    } catch {
        fputs("FAIL \(file):\(line): \(message) (threw \(error))\n", stderr)
        exit(1)
    }
}

private final class MockPhoneBackend: PhoneFileBackend {
    let rootPhonePath = "/storage/emulated/0"
    private let lock = NSLock()
    var files: [String: Data] = [:]
    var dirs: Set<String> = ["/storage/emulated/0", "/storage/emulated/0/DCIM", "/storage/emulated/0/Download"]
    var mtimes: [String: Int64] = [:]
    var sendCount = 0
    var touchedPaths: [String] = []
    var mediaNotified: [String] = []
    var invalidated = false

    init() {
        let now = Int64(Date().timeIntervalSince1970)
        files["/storage/emulated/0/DCIM/sample.txt"] = Data("hello android world!".utf8)
        for d in dirs { mtimes[d] = now }
        mtimes["/storage/emulated/0/DCIM/sample.txt"] = now
    }

    func stat(path: String) throws -> PhoneFileEntry? {
        lock.lock()
        defer { lock.unlock() }
        touchedPaths.append("stat:\(path)")
        if dirs.contains(path) {
            return PhoneFileEntry(name: basename(path), isDirectory: true, mode: 0o755, size: 4096, mtime: mtimes[path] ?? 1000)
        }
        if let data = files[path] {
            return PhoneFileEntry(name: basename(path), isDirectory: false, mode: 0o644, size: UInt64(data.count), mtime: mtimes[path] ?? 1000)
        }
        return nil
    }

    func list(path: String) throws -> [PhoneFileEntry] {
        lock.lock()
        defer { lock.unlock() }
        touchedPaths.append("list:\(path)")
        guard dirs.contains(path) else { throw PhoneFileBackendError.notFound }
        let prefix = path.hasSuffix("/") ? path : path + "/"
        var result: [PhoneFileEntry] = []
        for d in dirs where d.hasPrefix(prefix) {
            let rel = String(d.dropFirst(prefix.count))
            if !rel.isEmpty && !rel.contains("/") {
                result.append(PhoneFileEntry(name: rel, isDirectory: true, mode: 0o755, size: 4096, mtime: mtimes[d] ?? 1000))
            }
        }
        for (f, data) in files where f.hasPrefix(prefix) {
            let rel = String(f.dropFirst(prefix.count))
            if !rel.isEmpty && !rel.contains("/") {
                result.append(PhoneFileEntry(name: rel, isDirectory: false, mode: 0o644, size: UInt64(data.count), mtime: mtimes[f] ?? 1000))
            }
        }
        return result
    }

    func receiveFile(path: String, onChunk: (Data) throws -> Void) throws {
        lock.lock()
        touchedPaths.append("recv:\(path)")
        guard let data = files[path] else {
            lock.unlock()
            throw PhoneFileBackendError.notFound
        }
        lock.unlock()
        // Stream in small chunks to exercise streaming read condition
        var offset = 0
        while offset < data.count {
            let end = min(offset + 5, data.count)
            try onChunk(data.subdata(in: offset..<end))
            offset = end
        }
    }

    func sendFile(from localURL: URL, to remotePath: String, mode: UInt32, mtime: Int64) throws {
        let data = try Data(contentsOf: localURL)
        lock.lock()
        defer { lock.unlock() }
        touchedPaths.append("send:\(remotePath)")
        sendCount += 1
        files[remotePath] = data
        mtimes[remotePath] = mtime
    }

    func mkdir(path: String) throws {
        lock.lock()
        defer { lock.unlock() }
        touchedPaths.append("mkdir:\(path)")
        if dirs.contains(path) || files[path] != nil { throw PhoneFileBackendError.alreadyExists }
        dirs.insert(path)
        mtimes[path] = Int64(Date().timeIntervalSince1970)
    }

    func removeFile(path: String) throws {
        lock.lock()
        defer { lock.unlock() }
        touchedPaths.append("rm:\(path)")
        guard files.removeValue(forKey: path) != nil else { throw PhoneFileBackendError.notFound }
    }

    func removeDirectory(path: String) throws {
        lock.lock()
        defer { lock.unlock() }
        touchedPaths.append("rmdir:\(path)")
        guard dirs.contains(path) else { throw PhoneFileBackendError.notFound }
        let prefix = path + "/"
        if dirs.contains(where: { $0.hasPrefix(prefix) }) || files.keys.contains(where: { $0.hasPrefix(prefix) }) {
            throw PhoneFileBackendError.notEmpty
        }
        dirs.remove(path)
    }

    func rename(from oldPath: String, to newPath: String) throws {
        lock.lock()
        defer { lock.unlock() }
        touchedPaths.append("mv:\(oldPath)->\(newPath)")
        if let data = files.removeValue(forKey: oldPath) {
            files[newPath] = data
            mtimes[newPath] = mtimes.removeValue(forKey: oldPath) ?? Int64(Date().timeIntervalSince1970)
            return
        }
        if dirs.contains(oldPath) {
            let oldPrefix = oldPath + "/"
            let movingDirs = dirs.filter { $0 == oldPath || $0.hasPrefix(oldPrefix) }
            for d in movingDirs {
                dirs.remove(d)
                let suffix = d == oldPath ? "" : String(d.dropFirst(oldPath.count))
                dirs.insert(newPath + suffix)
            }
            let movingFiles = files.keys.filter { $0.hasPrefix(oldPrefix) }
            for f in movingFiles {
                if let d = files.removeValue(forKey: f) {
                    let suffix = String(f.dropFirst(oldPath.count))
                    files[newPath + suffix] = d
                }
            }
            return
        }
        throw PhoneFileBackendError.notFound
    }

    func setMtime(path: String, mtime: Int64) throws {
        lock.lock()
        defer { lock.unlock() }
        mtimes[path] = mtime
    }

    func storageStats() throws -> PhoneStorageStats {
        PhoneStorageStats(totalBytes: 256 * 1024 * 1024 * 1024, freeBytes: 120 * 1024 * 1024 * 1024)
    }

    func notifyMediaChanged(path: String) {
        lock.lock()
        mediaNotified.append(path)
        lock.unlock()
    }

    func invalidate() {
        lock.lock()
        invalidated = true
        lock.unlock()
    }

    private func basename(_ path: String) -> String {
        path.split(separator: "/").last.map(String.init) ?? ""
    }
}

@main
struct FileSystemTestRunner {
    static func main() throws {
        testADBHelpers()
        try testMetadataFiltering()
        try testFileOperationsAndStaging()
        try testDirectoryRenamePreservesChildHandles()
        try testNFSServerRPCRoundTrip()
        testMountNameSanitization()
        print("All FileSystem tests passed!")
    }

    static func testADBHelpers() {
        expect(ADBSyncClient.parsePort("tcp:5038") == 5038, "parsePort tcp:5038")
        expect(ADBSyncClient.parsePort("tcp:127.0.0.1:5039") == 5039, "parsePort host:port")
        expect(ADBSyncClient.shellEscape("a b'c") == "'a b'\\''c'", "shellEscape single quote")

        let dfOut = """
        Filesystem      1K-blocks     Used Available Use% Mounted on
        /dev/fuse       234567890 10000000 123456789  45% /storage/emulated
        """
        let stats = ADBSyncClient.parseDFKilobytes(dfOut)
        expect(stats?.totalBytes == 234567890 * 1024, "df total bytes")
        expect(stats?.freeBytes == 123456789 * 1024, "df free bytes")

        expect(ADBSyncClient.classifyShellError("rmdir: '/sdcard/x': Directory not empty") == .notEmpty, "classify notEmpty")
        expect(ADBSyncClient.classifyShellError("mv: No such file or directory") == .notFound, "classify notFound")
    }

    static func testMetadataFiltering() throws {
        let backend = MockPhoneBackend()
        let vfs = PhoneVirtualFS(backend: backend)
        defer { vfs.shutdown() }

        // .metadata_never_index exists virtually at root
        let marker = try vfs.lookup(dirFileId: PhoneVirtualFS.rootFileId, name: ".metadata_never_index")
        expect(marker.size == 0 && !marker.isDirectory, "spotlight blocker marker exists")

        // Hard-blocked names fail lookup and create/mkdir
        for blocked in [".Trashes", ".Spotlight-V100", ".fseventsd", ".TemporaryItems"] {
            do {
                _ = try vfs.lookup(dirFileId: PhoneVirtualFS.rootFileId, name: blocked)
                expect(false, "lookup \(blocked) should throw noent")
            } catch let err as VFSError {
                expect(err == .noent, "lookup \(blocked) -> noent")
            }
            do {
                _ = try vfs.mkdir(dirFileId: PhoneVirtualFS.rootFileId, name: blocked)
                expect(false, "mkdir \(blocked) should throw rofs")
            } catch let err as VFSError {
                expect(err == .rofs, "mkdir \(blocked) -> rofs")
            }
        }

        // Virtual sidecars (.DS_Store and ._*) work seamlessly in memory and NEVER hit backend
        let dcim = try vfs.lookup(dirFileId: PhoneVirtualFS.rootFileId, name: "DCIM")
        let beforeTouched = backend.touchedPaths.count
        let ds = try vfs.create(dirFileId: dcim.fileId, name: ".DS_Store", exclusive: false, mode: 0o644)
        let ad = try vfs.create(dirFileId: dcim.fileId, name: "._sample.txt", exclusive: false, mode: 0o644)
        _ = try vfs.write(ds.fileId, offset: 0, data: Data("finder-view-state".utf8), stable: 2)
        _ = try vfs.write(ad.fileId, offset: 0, data: Data([0x00, 0x05, 0x16, 0x07]), stable: 2)
        let (dsRead, dsEof, _) = try vfs.read(ds.fileId, offset: 0, count: 64)
        expect(String(decoding: dsRead, as: UTF8.self) == "finder-view-state" && dsEof, "virtual .DS_Store roundtrip")
        expect(backend.touchedPaths.count == beforeTouched, "virtual metadata never calls backend")
        expect(backend.files.keys.allSatisfy { !$0.contains(".DS_Store") && !$0.contains("._") }, "phone has zero junk files")

        // Virtual sidecars are hidden from readdir
        let entries = try vfs.readdir(dirFileId: dcim.fileId)
        expect(!entries.contains(where: { $0.name == ".DS_Store" || $0.name.hasPrefix("._") }), "readdir hides virtual sidecars")

        // rmdir succeeds on empty phone folder even when Finder wrote .DS_Store inside it
        let tempDir = try vfs.mkdir(dirFileId: PhoneVirtualFS.rootFileId, name: "TempFolder")
        _ = try vfs.create(dirFileId: tempDir.fileId, name: ".DS_Store", exclusive: false, mode: 0o644)
        try vfs.rmdir(dirFileId: PhoneVirtualFS.rootFileId, name: "TempFolder")
        expect(!backend.dirs.contains("/storage/emulated/0/TempFolder"), "rmdir succeeds with virtual .DS_Store inside")
    }

    static func testFileOperationsAndStaging() throws {
        let backend = MockPhoneBackend()
        let vfs = PhoneVirtualFS(backend: backend)
        defer { vfs.shutdown() }

        let dcim = try vfs.lookup(dirFileId: PhoneVirtualFS.rootFileId, name: "DCIM")
        let sample = try vfs.lookup(dirFileId: dcim.fileId, name: "sample.txt")

        // Streaming read across offsets
        let (part1, eof1, _) = try vfs.read(sample.fileId, offset: 0, count: 6)
        let (part2, eof2, _) = try vfs.read(sample.fileId, offset: 6, count: 100)
        expect(String(decoding: part1 + part2, as: UTF8.self) == "hello android world!", "streaming read content")
        expect(!eof1 && eof2, "streaming read eof flags")

        // Create + UNSTABLE writes + COMMIT triggers exactly one backend SEND
        let dl = try vfs.lookup(dirFileId: PhoneVirtualFS.rootFileId, name: "Download")
        let created = try vfs.create(dirFileId: dl.fileId, name: "照片 01.jpg", exclusive: true, mode: 0o644)
        let (w1, c1, _) = try vfs.write(created.fileId, offset: 0, data: Data("chunk1-".utf8), stable: 0)
        let (w2, c2, _) = try vfs.write(created.fileId, offset: 7, data: Data("chunk2".utf8), stable: 0)
        expect(w1 == 7 && c1 == 0 && w2 == 6 && c2 == 0, "UNSTABLE writes reply UNSTABLE")
        expect(backend.sendCount == 0, "no backend send before COMMIT")
        _ = try vfs.commit(created.fileId)
        expect(backend.sendCount == 1, "exactly one backend send on COMMIT")
        expect(backend.files["/storage/emulated/0/Download/照片 01.jpg"] == Data("chunk1-chunk2".utf8), "committed bytes match")
        expect(backend.mediaNotified.contains("/storage/emulated/0/Download/照片 01.jpg"), "media scanner notified for jpg")

        // Rename & move across directories
        try vfs.rename(fromDirId: dl.fileId, fromName: "照片 01.jpg", toDirId: dcim.fileId, toName: "moved.jpg")
        expect(backend.files["/storage/emulated/0/DCIM/moved.jpg"] == Data("chunk1-chunk2".utf8), "file moved across dirs")
        expect(backend.files["/storage/emulated/0/Download/照片 01.jpg"] == nil, "old path gone")

        // Existing FileHandle still works after move (no ESTALE)
        let movedAttrs = try vfs.getattr(created.fileId)
        expect(movedAttrs.size == 13, "moved handle still valid")

        // Delete
        try vfs.remove(dirFileId: dcim.fileId, name: "moved.jpg")
        expect(backend.files["/storage/emulated/0/DCIM/moved.jpg"] == nil, "file removed")
    }

    static func testDirectoryRenamePreservesChildHandles() throws {
        let backend = MockPhoneBackend()
        let vfs = PhoneVirtualFS(backend: backend)
        defer { vfs.shutdown() }

        let dcim = try vfs.lookup(dirFileId: PhoneVirtualFS.rootFileId, name: "DCIM")
        let sample = try vfs.lookup(dirFileId: dcim.fileId, name: "sample.txt")

        try vfs.rename(fromDirId: PhoneVirtualFS.rootFileId, fromName: "DCIM", toDirId: PhoneVirtualFS.rootFileId, toName: "Photos")
        let (data, _, _) = try vfs.read(sample.fileId, offset: 0, count: 64)
        expect(String(decoding: data, as: UTF8.self) == "hello android world!", "child handle survives parent dir rename")
    }

    static func testNFSServerRPCRoundTrip() throws {
        let backend = MockPhoneBackend()
        let vfs = PhoneVirtualFS(backend: backend)
        let server = NFSv3Server(vfs: vfs, exportName: "Test Phone")
        let port = try server.start()
        defer { server.stop() }
        expect(port > 0, "NFS server bound ephemeral port")

        // Direct RPC dispatch check for MOUNT MNT + NFS FSSTAT
        var mntCall = XDRWriter()
        mntCall.writeUInt32(42)      // xid
        mntCall.writeUInt32(0)       // CALL
        mntCall.writeUInt32(2)       // RPC v2
        mntCall.writeUInt32(100005)  // MOUNT
        mntCall.writeUInt32(3)       // v3
        mntCall.writeUInt32(1)       // MNT
        mntCall.writeUInt32(0); mntCall.writeOpaque(Data()) // cred
        mntCall.writeUInt32(0); mntCall.writeOpaque(Data()) // verf
        mntCall.writeString("/Test Phone")

        guard let replyData = server.processRPCCall(mntCall.data) else {
            expect(false, "MNT reply nil")
            return
        }
        var r = XDRReader(data: replyData)
        expect(try r.readUInt32() == 42, "reply xid")
        expect(try r.readUInt32() == 1, "reply msg_type")
        expect(try r.readUInt32() == 0, "MSG_ACCEPTED")
        expect(try r.readUInt32() == 0 && r.readOpaque().isEmpty, "verf")
        expect(try r.readUInt32() == 0, "SUCCESS")
        expect(try r.readUInt32() == 0, "MNT3_OK")
        expect(try r.readFileHandle() == PhoneVirtualFS.rootFileId, "root file handle")
    }

    static func testMountNameSanitization() {
        expect(PhoneFileMountManager.sanitizedMountName("vivo X100") == "vivo X100", "keeps spaces")
        expect(PhoneFileMountManager.sanitizedMountName("我的/手机:1") == "我的-手机-1", "sanitizes slashes and colons")
        expect(PhoneFileMountManager.sanitizedMountName("  ..  ") == "Android Phone", "fallback for dot names")
        expect(FileMountPreferences.autoMountEnabled(UserDefaults(suiteName: "paneo.test.\(UUID().uuidString)")!) == true, "autoMount defaults to true")
    }
}
