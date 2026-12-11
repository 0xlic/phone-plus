import Foundation
import Darwin

// MARK: - XDR Encoding / Decoding (RFC 4506)

struct XDRReader {
    let data: Data
    var offset: Int = 0

    mutating func readUInt32() throws -> UInt32 {
        guard offset + 4 <= data.count else { throw VFSError.inval }
        var v: UInt32 = 0
        _ = withUnsafeMutableBytes(of: &v) { data.copyBytes(to: $0, from: offset..<(offset + 4)) }
        offset += 4
        return UInt32(bigEndian: v)
    }

    mutating func readUInt64() throws -> UInt64 {
        guard offset + 8 <= data.count else { throw VFSError.inval }
        var v: UInt64 = 0
        _ = withUnsafeMutableBytes(of: &v) { data.copyBytes(to: $0, from: offset..<(offset + 8)) }
        offset += 8
        return UInt64(bigEndian: v)
    }

    mutating func readFixed(_ count: Int) throws -> Data {
        guard count >= 0, offset + count <= data.count else { throw VFSError.inval }
        let slice = data.subdata(in: offset..<(offset + count))
        offset += count
        return slice
    }

    mutating func readOpaque() throws -> Data {
        let length = Int(try readUInt32())
        let padded = (length + 3) & ~3
        guard length >= 0, offset + padded <= data.count else { throw VFSError.inval }
        let slice = data.subdata(in: offset..<(offset + length))
        offset += padded
        return slice
    }

    mutating func readString() throws -> String {
        String(decoding: try readOpaque(), as: UTF8.self)
    }

    mutating func readFileHandle() throws -> UInt64 {
        let raw = try readOpaque()
        guard raw.count == 8 else { throw VFSError.stale }
        var v: UInt64 = 0
        _ = withUnsafeMutableBytes(of: &v) { raw.copyBytes(to: $0, from: 0..<8) }
        return UInt64(bigEndian: v)
    }
}

struct XDRWriter {
    var data = Data()

    mutating func writeUInt32(_ value: UInt32) {
        var v = value.bigEndian
        withUnsafeBytes(of: &v) { data.append(contentsOf: $0) }
    }

    mutating func writeUInt64(_ value: UInt64) {
        var v = value.bigEndian
        withUnsafeBytes(of: &v) { data.append(contentsOf: $0) }
    }

    mutating func writeBool(_ value: Bool) {
        writeUInt32(value ? 1 : 0)
    }

    mutating func writeFixed(_ bytes: Data) {
        data.append(bytes)
    }

    mutating func writeOpaque(_ bytes: Data) {
        writeUInt32(UInt32(bytes.count))
        data.append(bytes)
        let pad = (4 - (bytes.count % 4)) % 4
        if pad > 0 { data.append(contentsOf: repeatElement(UInt8(0), count: pad)) }
    }

    mutating func writeString(_ str: String) {
        writeOpaque(Data(str.utf8))
    }

    mutating func writeFileHandle(_ fileId: UInt64) {
        var v = fileId.bigEndian
        let raw = withUnsafeBytes(of: &v) { Data($0) }
        writeOpaque(raw)
    }
}

// MARK: - NFSv3 + MOUNTv3 Loopback TCP Server

final class NFSv3Server {
    private static let mountProgram: UInt32 = 100005
    private static let nfsProgram: UInt32 = 100003

    private static let nfs3OK: UInt32 = 0
    private static let nfs3ErrNoent: UInt32 = 2
    private static let nfs3ErrIO: UInt32 = 5
    private static let nfs3ErrAcces: UInt32 = 13
    private static let nfs3ErrExist: UInt32 = 17
    private static let nfs3ErrNotDir: UInt32 = 20
    private static let nfs3ErrIsDir: UInt32 = 21
    private static let nfs3ErrInval: UInt32 = 22
    private static let nfs3ErrROFS: UInt32 = 30
    private static let nfs3ErrNotEmpty: UInt32 = 66
    private static let nfs3ErrStale: UInt32 = 70
    private static let nfs3ErrNotSupp: UInt32 = 10004

    let vfs: PhoneVirtualFS
    let exportName: String
    private(set) var port: UInt16 = 0
    var onExternalUnmount: (() -> Void)?

    private let uid: UInt32 = getuid()
    private let gid: UInt32 = getgid()
    private let fsid: UInt64 = UInt64.random(in: 1...UInt64.max)
    private let verifier: Data

    private var listenFD: Int32 = -1
    private let stateLock = NSLock()
    private var running = false
    private var clientFDs: Set<Int32> = []
    private let acceptQueue = DispatchQueue(label: "paneo.nfs.accept", qos: .userInitiated)
    private let workerQueue = DispatchQueue(label: "paneo.nfs.worker", qos: .userInitiated, attributes: .concurrent)

    init(vfs: PhoneVirtualFS, exportName: String) {
        self.vfs = vfs
        self.exportName = exportName
        var boot = UInt64(Date().timeIntervalSince1970).bigEndian
        self.verifier = withUnsafeBytes(of: &boot) { Data($0) }
    }

    deinit {
        stop()
    }

    func start() throws -> UInt16 {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw PhoneFileBackendError.ioError("NFS socket() failed: \(errno)")
        }
        var reuse: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        var noSigPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")

        let bindRC = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRC == 0 else {
            let err = errno
            Darwin.close(fd)
            throw PhoneFileBackendError.ioError("NFS bind() failed: \(err)")
        }
        guard Darwin.listen(fd, 32) == 0 else {
            let err = errno
            Darwin.close(fd)
            throw PhoneFileBackendError.ioError("NFS listen() failed: \(err)")
        }

        var boundAddr = sockaddr_in()
        var boundLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &boundAddr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(fd, $0, &boundLen)
            }
        }
        let assignedPort = UInt16(bigEndian: boundAddr.sin_port)

        stateLock.lock()
        listenFD = fd
        port = assignedPort
        running = true
        stateLock.unlock()

        acceptQueue.async { [weak self] in
            self?.acceptLoop(listenFD: fd)
        }
        return assignedPort
    }

    func stop() {
        stateLock.lock()
        if !running && listenFD < 0 {
            stateLock.unlock()
            return
        }
        running = false
        let lfd = listenFD
        listenFD = -1
        let clients = clientFDs
        clientFDs.removeAll()
        stateLock.unlock()

        vfs.shutdown()
        if lfd >= 0 {
            Darwin.shutdown(lfd, SHUT_RDWR)
            Darwin.close(lfd)
        }
        // Only shut down client sockets here to unblock recv(); serveConnection owns the single close(fd).
        for cfd in clients {
            Darwin.shutdown(cfd, SHUT_RDWR)
        }
    }

    private func isRunning() -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return running
    }

    private func acceptLoop(listenFD: Int32) {
        while isRunning() {
            var clientAddr = sockaddr_in()
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            let cfd = withUnsafeMutablePointer(to: &clientAddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.accept(listenFD, $0, &len)
                }
            }
            if cfd < 0 {
                if errno == EINTR { continue }
                break
            }
            var noDelay: Int32 = 1
            setsockopt(cfd, IPPROTO_TCP, TCP_NODELAY, &noDelay, socklen_t(MemoryLayout<Int32>.size))
            var noSigPipe: Int32 = 1
            setsockopt(cfd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

            stateLock.lock()
            if !running {
                stateLock.unlock()
                Darwin.close(cfd)
                break
            }
            clientFDs.insert(cfd)
            stateLock.unlock()

            workerQueue.async { [weak self] in
                self?.serveConnection(fd: cfd)
            }
        }
    }

    private func serveConnection(fd: Int32) {
        let sendLock = NSLock()
        let inFlight = DispatchGroup()
        defer {
            stateLock.lock()
            clientFDs.remove(fd)
            stateLock.unlock()
            inFlight.notify(queue: workerQueue) {
                Darwin.close(fd)
            }
        }

        while isRunning() {
            guard let record = readRMRecord(fd: fd) else { return }
            inFlight.enter()
            workerQueue.async { [weak self] in
                defer { inFlight.leave() }
                guard let self, self.isRunning() else { return }
                guard let reply = self.processRPCCall(record) else { return }
                sendLock.lock()
                _ = self.writeRMRecord(fd: fd, payload: reply)
                sendLock.unlock()
            }
        }
    }

    private func readExact(fd: Int32, count: Int) -> Data? {
        if count == 0 { return Data() }
        var out = Data(count: count)
        let ok: Bool = out.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return false }
            var got = 0
            while got < count {
                let n = Darwin.recv(fd, base.advanced(by: got), count - got, 0)
                if n < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                if n == 0 { return false }
                got += n
            }
            return true
        }
        return ok ? out : nil
    }

    private func readRMRecord(fd: Int32) -> Data? {
        var message = Data()
        while true {
            guard let hdr = readExact(fd: fd, count: 4) else { return nil }
            var val: UInt32 = 0
            _ = withUnsafeMutableBytes(of: &val) { hdr.copyBytes(to: $0, from: 0..<4) }
            let word = UInt32(bigEndian: val)
            let isLast = (word & 0x8000_0000) != 0
            let length = Int(word & 0x7FFF_FFFF)
            guard length <= 4 * 1024 * 1024 else { return nil }
            guard let frag = readExact(fd: fd, count: length) else { return nil }
            message.append(frag)
            if isLast { return message }
        }
    }

    private func writeRMRecord(fd: Int32, payload: Data) -> Bool {
        var header = (UInt32(0x8000_0000) | UInt32(payload.count)).bigEndian
        var framed = withUnsafeBytes(of: &header) { Data($0) }
        framed.append(payload)
        return framed.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return false }
            var sent = 0
            while sent < raw.count {
                let n = Darwin.send(fd, base.advanced(by: sent), raw.count - sent, 0)
                if n < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                if n == 0 { return false }
                sent += n
            }
            return true
        }
    }

    // MARK: - ONC-RPC Dispatch

    func processRPCCall(_ message: Data) -> Data? {
        var r = XDRReader(data: message)
        guard let xid = try? r.readUInt32(),
              let msgType = try? r.readUInt32(),
              msgType == 0,
              (try? r.readUInt32()) != nil,
              let prog = try? r.readUInt32(),
              let vers = try? r.readUInt32(),
              let proc = try? r.readUInt32(),
              (try? r.readUInt32()) != nil,
              (try? r.readOpaque()) != nil,
              (try? r.readUInt32()) != nil,
              (try? r.readOpaque()) != nil else {
            return nil
        }

        var w = XDRWriter()
        w.writeUInt32(xid)
        w.writeUInt32(1) // REPLY
        w.writeUInt32(0) // MSG_ACCEPTED
        w.writeUInt32(0) // AUTH_NULL verf
        w.writeUInt32(0) // verf len

        if prog == Self.mountProgram {
            if vers != 3 {
                w.writeUInt32(2) // PROG_MISMATCH
                w.writeUInt32(3)
                w.writeUInt32(3)
                return w.data
            }
            w.writeUInt32(0) // SUCCESS
            handleMount(proc: proc, reader: &r, writer: &w)
            return w.data
        }

        if prog == Self.nfsProgram {
            if vers != 3 {
                w.writeUInt32(2) // PROG_MISMATCH
                w.writeUInt32(3)
                w.writeUInt32(3)
                return w.data
            }
            w.writeUInt32(0) // SUCCESS
            handleNFS(proc: proc, reader: &r, writer: &w)
            return w.data
        }

        w.writeUInt32(1) // PROG_UNAVAIL
        return w.data
    }

    // MARK: - MOUNT v3

    private func handleMount(proc: UInt32, reader r: inout XDRReader, writer w: inout XDRWriter) {
        switch proc {
        case 0: // NULL
            break
        case 1: // MNT
            _ = try? r.readString()
            w.writeUInt32(0) // MNT3_OK
            w.writeFileHandle(PhoneVirtualFS.rootFileId)
            w.writeUInt32(2) // auth flavors count
            w.writeUInt32(0) // AUTH_NULL
            w.writeUInt32(1) // AUTH_SYS
        case 3: // UMNT
            _ = try? r.readString()
            onExternalUnmount?()
        case 5: // EXPORT
            w.writeBool(true)
            w.writeString("/\(exportName)")
            w.writeBool(false) // groups
            w.writeBool(false) // next export
        default:
            break
        }
    }

    // MARK: - NFS v3

    private func handleNFS(proc: UInt32, reader r: inout XDRReader, writer w: inout XDRWriter) {
        switch proc {
        case 0: // NULL
            break
        case 1: // GETATTR
            do {
                let fid = try r.readFileHandle()
                let attrs = try vfs.getattr(fid)
                w.writeUInt32(Self.nfs3OK)
                writeFattr3(attrs, to: &w)
            } catch {
                w.writeUInt32(nfsErrorCode(error))
            }
        case 2: // SETATTR
            do {
                let fid = try r.readFileHandle()
                let sattr = try readSattr3(&r)
                if try r.readUInt32() != 0 {
                    _ = try r.readUInt32()
                    _ = try r.readUInt32()
                }
                let post = try vfs.setattr(fid, size: sattr.size, mtime: sattr.mtime, mode: sattr.mode)
                w.writeUInt32(Self.nfs3OK)
                writeWccData(post: post, to: &w)
            } catch {
                w.writeUInt32(nfsErrorCode(error))
                writeWccData(post: nil, to: &w)
            }
        case 3: // LOOKUP
            var dirAttrs: VFSAttributes?
            do {
                let dirFid = try r.readFileHandle()
                let name = try r.readString()
                dirAttrs = try? vfs.getattr(dirFid)
                let child = try vfs.lookup(dirFileId: dirFid, name: name)
                w.writeUInt32(Self.nfs3OK)
                w.writeFileHandle(child.fileId)
                writePostOpAttr(child, to: &w)
                writePostOpAttr(dirAttrs, to: &w)
            } catch {
                w.writeUInt32(nfsErrorCode(error))
                writePostOpAttr(dirAttrs, to: &w)
            }
        case 4: // ACCESS
            do {
                let fid = try r.readFileHandle()
                let requested = try r.readUInt32()
                let attrs = try vfs.getattr(fid)
                w.writeUInt32(Self.nfs3OK)
                writePostOpAttr(attrs, to: &w)
                w.writeUInt32(requested)
            } catch {
                w.writeUInt32(nfsErrorCode(error))
                writePostOpAttr(nil, to: &w)
            }
        case 5: // READLINK
            w.writeUInt32(Self.nfs3ErrNotSupp)
            writePostOpAttr(nil, to: &w)
        case 6: // READ
            do {
                let fid = try r.readFileHandle()
                let offset = try r.readUInt64()
                let count = try r.readUInt32()
                let (chunk, eof, attrs) = try vfs.read(fid, offset: offset, count: count)
                w.writeUInt32(Self.nfs3OK)
                writePostOpAttr(attrs, to: &w)
                w.writeUInt32(UInt32(chunk.count))
                w.writeBool(eof)
                w.writeOpaque(chunk)
            } catch {
                w.writeUInt32(nfsErrorCode(error))
                writePostOpAttr(nil, to: &w)
            }
        case 7: // WRITE
            do {
                let fid = try r.readFileHandle()
                let offset = try r.readUInt64()
                let count = try r.readUInt32()
                let stable = try r.readUInt32()
                let payload = try r.readOpaque()
                let slice = payload.count > Int(count) ? payload.prefix(Int(count)) : payload
                let (written, committed, attrs) = try vfs.write(fid, offset: offset, data: Data(slice), stable: stable)
                w.writeUInt32(Self.nfs3OK)
                writeWccData(post: attrs, to: &w)
                w.writeUInt32(written)
                w.writeUInt32(committed)
                w.writeFixed(verifier)
            } catch {
                w.writeUInt32(nfsErrorCode(error))
                writeWccData(post: nil, to: &w)
            }
        case 8: // CREATE
            var dirFid: UInt64 = 0
            do {
                dirFid = try r.readFileHandle()
                let name = try r.readString()
                let how = try r.readUInt32()
                var requestedMode: UInt32?
                if how == 0 || how == 1 {
                    let sattr = try readSattr3(&r)
                    requestedMode = sattr.mode
                } else {
                    _ = try r.readFixed(8) // createverf3
                }
                let exclusive = (how == 1 || how == 2)
                let created = try vfs.create(dirFileId: dirFid, name: name, exclusive: exclusive, mode: requestedMode)
                let dirAttrs = try? vfs.getattr(dirFid)
                w.writeUInt32(Self.nfs3OK)
                w.writeBool(true)
                w.writeFileHandle(created.fileId)
                writePostOpAttr(created, to: &w)
                writeWccData(post: dirAttrs, to: &w)
            } catch {
                w.writeUInt32(nfsErrorCode(error))
                writeWccData(post: try? vfs.getattr(dirFid), to: &w)
            }
        case 9: // MKDIR
            var dirFid: UInt64 = 0
            do {
                dirFid = try r.readFileHandle()
                let name = try r.readString()
                _ = try readSattr3(&r)
                let created = try vfs.mkdir(dirFileId: dirFid, name: name)
                let dirAttrs = try? vfs.getattr(dirFid)
                w.writeUInt32(Self.nfs3OK)
                w.writeBool(true)
                w.writeFileHandle(created.fileId)
                writePostOpAttr(created, to: &w)
                writeWccData(post: dirAttrs, to: &w)
            } catch {
                w.writeUInt32(nfsErrorCode(error))
                writeWccData(post: try? vfs.getattr(dirFid), to: &w)
            }
        case 12: // REMOVE
            var dirFid: UInt64 = 0
            do {
                dirFid = try r.readFileHandle()
                let name = try r.readString()
                try vfs.remove(dirFileId: dirFid, name: name)
                w.writeUInt32(Self.nfs3OK)
                writeWccData(post: try? vfs.getattr(dirFid), to: &w)
            } catch {
                w.writeUInt32(nfsErrorCode(error))
                writeWccData(post: try? vfs.getattr(dirFid), to: &w)
            }
        case 13: // RMDIR
            var dirFid: UInt64 = 0
            do {
                dirFid = try r.readFileHandle()
                let name = try r.readString()
                try vfs.rmdir(dirFileId: dirFid, name: name)
                w.writeUInt32(Self.nfs3OK)
                writeWccData(post: try? vfs.getattr(dirFid), to: &w)
            } catch {
                w.writeUInt32(nfsErrorCode(error))
                writeWccData(post: try? vfs.getattr(dirFid), to: &w)
            }
        case 14: // RENAME
            var fromDir: UInt64 = 0
            var toDir: UInt64 = 0
            do {
                fromDir = try r.readFileHandle()
                let fromName = try r.readString()
                toDir = try r.readFileHandle()
                let toName = try r.readString()
                try vfs.rename(fromDirId: fromDir, fromName: fromName, toDirId: toDir, toName: toName)
                w.writeUInt32(Self.nfs3OK)
                writeWccData(post: try? vfs.getattr(fromDir), to: &w)
                writeWccData(post: try? vfs.getattr(toDir), to: &w)
            } catch {
                w.writeUInt32(nfsErrorCode(error))
                writeWccData(post: try? vfs.getattr(fromDir), to: &w)
                writeWccData(post: try? vfs.getattr(toDir), to: &w)
            }
        case 16, 17: // READDIR / READDIRPLUS
            let isPlus = (proc == 17)
            var dirAttrs: VFSAttributes?
            do {
                let dirFid = try r.readFileHandle()
                let cookie = try r.readUInt64()
                _ = try r.readFixed(8) // cookieverf
                if isPlus { _ = try r.readUInt32() } // dircount
                let maxCount = max(512, Int(try r.readUInt32()))
                dirAttrs = try vfs.getattr(dirFid)
                let entries = try vfs.readdir(dirFileId: dirFid)

                var body = XDRWriter()
                body.writeUInt32(Self.nfs3OK)
                writePostOpAttr(dirAttrs, to: &body)
                body.writeFixed(verifier)

                var eof = true
                for (index, entry) in entries.enumerated() {
                    let entryCookie = UInt64(index + 1)
                    if entryCookie <= cookie { continue }
                    var item = XDRWriter()
                    item.writeBool(true)
                    item.writeUInt64(entry.attrs.fileId)
                    item.writeString(entry.name)
                    item.writeUInt64(entryCookie)
                    if isPlus {
                        writePostOpAttr(entry.attrs, to: &item)
                        item.writeBool(true)
                        item.writeFileHandle(entry.attrs.fileId)
                    }
                    if body.data.count + item.data.count + 8 > maxCount {
                        eof = false
                        break
                    }
                    body.data.append(item.data)
                }
                body.writeBool(false) // no more entries
                body.writeBool(eof)
                w.data.append(body.data)
            } catch {
                w.writeUInt32(nfsErrorCode(error))
                writePostOpAttr(dirAttrs, to: &w)
            }
        case 18: // FSSTAT
            do {
                let fid = try r.readFileHandle()
                let attrs = try? vfs.getattr(fid)
                let stats = try vfs.storageStats()
                w.writeUInt32(Self.nfs3OK)
                writePostOpAttr(attrs, to: &w)
                w.writeUInt64(stats.totalBytes)
                w.writeUInt64(stats.freeBytes)
                w.writeUInt64(stats.freeBytes)
                w.writeUInt64(1_000_000) // tfiles
                w.writeUInt64(999_000)   // ffiles
                w.writeUInt64(999_000)   // afiles
                w.writeUInt32(0)         // invarsec
            } catch {
                w.writeUInt32(nfsErrorCode(error))
                writePostOpAttr(nil, to: &w)
            }
        case 19: // FSINFO
            do {
                let fid = try r.readFileHandle()
                let attrs = try? vfs.getattr(fid)
                w.writeUInt32(Self.nfs3OK)
                writePostOpAttr(attrs, to: &w)
                w.writeUInt32(65536) // rtmax
                w.writeUInt32(65536) // rtpref
                w.writeUInt32(4096)  // rtmult
                w.writeUInt32(65536) // wtmax
                w.writeUInt32(65536) // wtpref
                w.writeUInt32(4096)  // wtmult
                w.writeUInt32(65536) // dtpref
                w.writeUInt64(1 << 40) // maxfilesize (1 TiB)
                w.writeUInt32(1)     // time_delta sec
                w.writeUInt32(0)     // time_delta nsec
                w.writeUInt32(0x1B)  // FSF3_LINK | SYMLINK | HOMOGENEOUS | CANSETTIME
            } catch {
                w.writeUInt32(nfsErrorCode(error))
                writePostOpAttr(nil, to: &w)
            }
        case 20: // PATHCONF
            do {
                let fid = try r.readFileHandle()
                let attrs = try? vfs.getattr(fid)
                w.writeUInt32(Self.nfs3OK)
                writePostOpAttr(attrs, to: &w)
                w.writeUInt32(255) // linkmax
                w.writeUInt32(255) // name_max
                w.writeBool(true)  // no_trunc
                w.writeBool(true)  // chown_restricted
                w.writeBool(false) // case_insensitive
                w.writeBool(true)  // case_preserving
            } catch {
                w.writeUInt32(nfsErrorCode(error))
                writePostOpAttr(nil, to: &w)
            }
        case 21: // COMMIT
            do {
                let fid = try r.readFileHandle()
                _ = try r.readUInt64() // offset
                _ = try r.readUInt32() // count
                let attrs = try vfs.commit(fid)
                w.writeUInt32(Self.nfs3OK)
                writeWccData(post: attrs, to: &w)
                w.writeFixed(verifier)
            } catch {
                w.writeUInt32(nfsErrorCode(error))
                writeWccData(post: nil, to: &w)
            }
        default:
            w.writeUInt32(Self.nfs3ErrNotSupp)
        }
    }

    // MARK: - XDR Struct Helpers

    private struct Sattr3 {
        var mode: UInt32?
        var size: UInt64?
        var mtime: Int64?
    }

    private func readSattr3(_ r: inout XDRReader) throws -> Sattr3 {
        var s = Sattr3()
        if try r.readUInt32() != 0 { s.mode = try r.readUInt32() }
        if try r.readUInt32() != 0 { _ = try r.readUInt32() } // uid
        if try r.readUInt32() != 0 { _ = try r.readUInt32() } // gid
        if try r.readUInt32() != 0 { s.size = try r.readUInt64() }
        let atimeHow = try r.readUInt32()
        if atimeHow == 2 {
            _ = try r.readUInt32()
            _ = try r.readUInt32()
        }
        let mtimeHow = try r.readUInt32()
        if mtimeHow == 1 {
            s.mtime = Int64(Date().timeIntervalSince1970)
        } else if mtimeHow == 2 {
            s.mtime = Int64(try r.readUInt32())
            _ = try r.readUInt32()
        }
        return s
    }

    private func writeFattr3(_ a: VFSAttributes, to w: inout XDRWriter) {
        let ftype: UInt32 = a.isDirectory ? 2 : (a.isSymlink ? 5 : 1)
        w.writeUInt32(ftype)
        w.writeUInt32(a.mode & 0o777)
        w.writeUInt32(a.nlink)
        w.writeUInt32(uid)
        w.writeUInt32(gid)
        w.writeUInt64(a.size)
        w.writeUInt64(a.size) // used
        w.writeUInt32(0) // rdev specdata1
        w.writeUInt32(0) // rdev specdata2
        w.writeUInt64(fsid)
        w.writeUInt64(a.fileId)
        w.writeUInt32(UInt32(clamping: max(0, a.atime)))
        w.writeUInt32(0)
        w.writeUInt32(UInt32(clamping: max(0, a.mtime)))
        w.writeUInt32(0)
        w.writeUInt32(UInt32(clamping: max(0, a.ctime)))
        w.writeUInt32(0)
    }

    private func writePostOpAttr(_ a: VFSAttributes?, to w: inout XDRWriter) {
        if let a {
            w.writeBool(true)
            writeFattr3(a, to: &w)
        } else {
            w.writeBool(false)
        }
    }

    private func writeWccData(post: VFSAttributes?, to w: inout XDRWriter) {
        w.writeBool(false) // pre_op_attr omitted
        writePostOpAttr(post, to: &w)
    }

    private func nfsErrorCode(_ error: Error) -> UInt32 {
        switch VFSError.from(error) {
        case .noent: return Self.nfs3ErrNoent
        case .io: return Self.nfs3ErrIO
        case .acces: return Self.nfs3ErrAcces
        case .exist: return Self.nfs3ErrExist
        case .notdir: return Self.nfs3ErrNotDir
        case .isdir: return Self.nfs3ErrIsDir
        case .inval: return Self.nfs3ErrInval
        case .rofs: return Self.nfs3ErrROFS
        case .notempty: return Self.nfs3ErrNotEmpty
        case .stale: return Self.nfs3ErrStale
        case .notsupp: return Self.nfs3ErrNotSupp
        }
    }
}
