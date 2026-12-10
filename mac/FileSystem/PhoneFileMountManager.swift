import AppKit
import Foundation
import Darwin

enum FileMountPreferences {
    static let autoMountKey = "finder.autoMount"

    static func autoMountEnabled(_ defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: autoMountKey) == nil || defaults.bool(forKey: autoMountKey)
    }
}

final class PhoneFileMountManager {
    struct Target: Equatable {
        let profileID: UUID
        let serial: String
        let phoneName: String
        let socketSpec: String
    }

    enum State: Equatable {
        case idle
        case mounting
        case mounted(URL)
        case failed(String)

        var mountedURL: URL? {
            if case .mounted(let url) = self { return url }
            return nil
        }
    }

    static let mountsRootURL: URL = home
        .appendingPathComponent("Library/Application Support/Paneo/Mounts", isDirectory: true)

    private struct ActiveMount {
        let target: Target
        let mountURL: URL
        let server: NFSv3Server
        let backend: ADBSyncClient
    }

    var onStateChange: ((State) -> Void)?

    private let queue = DispatchQueue(label: "paneo.file-mount", qos: .userInitiated)
    private let bonjourHost = LocalBonjourHost(hostname: "Paneo.local")
    private var active: ActiveMount?
    private var userEjectedForConnection: (profileID: UUID, serial: String)?
    private var unmountObserver: NSObjectProtocol?
    private var state: State = .idle

    init() {
        unmountObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didUnmountNotification,
            object: nil,
            queue: nil
        ) { [weak self] notification in
            guard let url = notification.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL else { return }
            self?.handleExternalUnmount(url: url)
        }
    }

    deinit {
        if let observer = unmountObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
        stopSynchronously()
    }

    static func sanitizedMountName(_ name: String) -> String {
        let cleaned = name
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .replacingOccurrences(of: "\0", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.isEmpty || cleaned == "." || cleaned == ".." || cleaned.hasPrefix(".") {
            return "Android Phone"
        }
        return cleaned
    }

    func cleanupOrphanMounts() {
        queue.async { [weak self] in
            self?.cleanupOrphanMountsLocked()
        }
    }

    func sync(target: Target?, autoMount: Bool) {
        queue.async { [weak self] in
            guard let self else { return }
            guard let target else {
                self.userEjectedForConnection = nil
                self.unmountActiveLocked()
                self.bonjourHost.stop()
                self.publish(.idle)
                return
            }

            if let ejected = self.userEjectedForConnection,
               ejected.profileID != target.profileID || ejected.serial != target.serial {
                self.userEjectedForConnection = nil
            }

            if let current = self.active, current.target == target, Self.isMountPoint(current.mountURL) {
                if !autoMount {
                    self.unmountActiveLocked()
                    self.bonjourHost.stop()
                    self.publish(.idle)
                }
                return
            }

            guard autoMount else {
                self.unmountActiveLocked()
                self.bonjourHost.stop()
                self.publish(.idle)
                return
            }

            if let ejected = self.userEjectedForConnection,
               ejected.profileID == target.profileID && ejected.serial == target.serial {
                return
            }

            self.mountLocked(target: target, openAfter: false)
        }
    }

    func openInFinder(target: Target, completion: ((Result<URL, Error>) -> Void)? = nil) {
        queue.async { [weak self] in
            guard let self else { return }
            self.userEjectedForConnection = nil
            if let current = self.active, current.target == target, Self.isMountPoint(current.mountURL) {
                let url = current.mountURL
                DispatchQueue.main.async {
                    NSWorkspace.shared.open(url)
                    completion?(.success(url))
                }
                return
            }
            let result = self.mountLocked(target: target, openAfter: true)
            if let completion {
                DispatchQueue.main.async { completion(result) }
            }
        }
    }

    func unmount() {
        queue.async { [weak self] in
            guard let self else { return }
            if let current = self.active {
                self.userEjectedForConnection = (current.target.profileID, current.target.serial)
            }
            self.unmountActiveLocked()
            self.bonjourHost.stop()
            self.publish(.idle)
        }
    }

    func stopSynchronously() {
        queue.sync {
            self.userEjectedForConnection = nil
            self.unmountActiveLocked()
            self.bonjourHost.stop()
            self.state = .idle
        }
    }

    // MARK: - Internal Mount Lifecycle (queue-confined)

    @discardableResult
    private func mountLocked(target: Target, openAfter: Bool) -> Result<URL, Error> {
        unmountActiveLocked()
        publish(.mounting)

        let mountName = Self.sanitizedMountName(target.phoneName)
        let mountURL = Self.mountsRootURL.appendingPathComponent(mountName, isDirectory: true)

        do {
            try FileManager.default.createDirectory(at: Self.mountsRootURL, withIntermediateDirectories: true)
            if Self.isMountPoint(mountURL) {
                _ = run("/sbin/umount", ["-f", mountURL.path], timeout: 5)
            }
            try FileManager.default.createDirectory(at: mountURL, withIntermediateDirectories: true)
        } catch {
            log("File mount: failed to prepare mount directory \(mountURL.path): \(error)")
            publish(.failed(error.localizedDescription))
            return .failure(error)
        }

        // Resolve device storage root (/storage/emulated/0 preferred, fallback /sdcard)
        let probe = ADBSyncClient(serial: target.serial, socketSpec: target.socketSpec, rootPhonePath: "/storage/emulated/0")
        let rootPath: String
        if (try? probe.stat(path: "/storage/emulated/0"))?.isDirectory == true {
            rootPath = "/storage/emulated/0"
        } else {
            rootPath = "/sdcard"
        }

        let backend = ADBSyncClient(serial: target.serial, socketSpec: target.socketSpec, rootPhonePath: rootPath)
        let vfs = PhoneVirtualFS(backend: backend)
        let server = NFSv3Server(vfs: vfs, exportName: mountName)

        let port: UInt16
        do {
            port = try server.start()
        } catch {
            vfs.shutdown()
            log("File mount: failed to start local NFSv3 server: \(error)")
            publish(.failed(error.localizedDescription))
            return .failure(error)
        }

        let host = bonjourHost.start() ? bonjourHost.hostname : "127.0.0.1"
        let opts = "vers=3,tcp,nolocks,soft,intr,timeo=10,retrans=2,port=\(port),mountport=\(port),rsize=65536,wsize=65536"
        let spec = "\(host):/\(mountName)"
        let mountResult = run("/sbin/mount_nfs", ["-o", opts, spec, mountURL.path], timeout: 10)
        guard mountResult.code == 0 else {
            server.stop()
            try? FileManager.default.removeItem(at: mountURL)
            let message = mountResult.out.isEmpty ? "mount_nfs exited with code \(mountResult.code)" : mountResult.out
            log("File mount: mount_nfs failed for \(spec): \(message)")
            publish(.failed(message))
            return .failure(PhoneFileBackendError.ioError(message))
        }

        server.onExternalUnmount = { [weak self] in
            self?.queue.asyncAfter(deadline: .now() + 0.8) { [weak self] in
                guard let self, !Self.isMountPoint(mountURL) else { return }
                self.handleExternalUnmount(url: mountURL)
            }
        }

        active = ActiveMount(target: target, mountURL: mountURL, server: server, backend: backend)
        log("File mount: mounted \(spec) -> \(mountURL.path) (root=\(rootPath), port=\(port))")
        publish(.mounted(mountURL))

        if openAfter {
            DispatchQueue.main.async {
                NSWorkspace.shared.open(mountURL)
            }
        }
        return .success(mountURL)
    }

    private func unmountActiveLocked() {
        guard let current = active else { return }
        active = nil
        current.server.onExternalUnmount = nil
        current.backend.invalidate()

        if Self.isMountPoint(current.mountURL) {
            let normal = run("/sbin/umount", [current.mountURL.path], timeout: 4)
            if normal.code != 0 && Self.isMountPoint(current.mountURL) {
                _ = run("/sbin/umount", ["-f", current.mountURL.path], timeout: 5)
            }
        }
        current.server.stop()
        if !Self.isMountPoint(current.mountURL) {
            try? FileManager.default.removeItem(at: current.mountURL)
        }
        log("File mount: unmounted \(current.mountURL.path)")
    }

    private func handleExternalUnmount(url: URL) {
        queue.async { [weak self] in
            guard let self, let current = self.active else { return }
            let targetPath = url.standardizedFileURL.path
            let activePath = current.mountURL.standardizedFileURL.path
            guard targetPath == activePath else { return }
            self.userEjectedForConnection = (current.target.profileID, current.target.serial)
            self.active = nil
            current.server.onExternalUnmount = nil
            current.server.stop()
            if !Self.isMountPoint(current.mountURL) {
                try? FileManager.default.removeItem(at: current.mountURL)
            }
            self.bonjourHost.stop()
            log("File mount: external eject detected for \(activePath)")
            self.publish(.idle)
        }
    }

    private func cleanupOrphanMountsLocked() {
        let rootPath = Self.mountsRootURL.standardizedFileURL.path
        let mounted = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil, options: []) ?? []
        for url in mounted {
            let p = url.standardizedFileURL.path
            if p.hasPrefix(rootPath + "/") {
                log("File mount: cleaning orphan mount \(p)")
                _ = run("/sbin/umount", ["-f", p], timeout: 5)
            }
        }
        if let children = try? FileManager.default.contentsOfDirectory(at: Self.mountsRootURL, includingPropertiesForKeys: nil) {
            for child in children where !Self.isMountPoint(child) {
                try? FileManager.default.removeItem(at: child)
            }
        }
    }

    private func publish(_ next: State) {
        guard state != next else { return }
        state = next
        DispatchQueue.main.async { [weak self] in
            self?.onStateChange?(next)
        }
    }

    static func isMountPoint(_ url: URL) -> Bool {
        var childStat = stat()
        var parentStat = stat()
        guard stat(url.path, &childStat) == 0 else { return false }
        guard stat(url.deletingLastPathComponent().path, &parentStat) == 0 else { return false }
        return childStat.st_dev != parentStat.st_dev
    }
}
