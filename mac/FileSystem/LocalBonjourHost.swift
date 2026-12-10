import Foundation
import Darwin
import dnssd

/// Registers a loopback-only mDNS A record (`Paneo.local -> 127.0.0.1`) so Finder displays
/// "Paneo" instead of "127.0.0.1" in the Locations sidebar without touching `/etc/hosts`
/// or broadcasting on the local network.
final class LocalBonjourHost {
    let hostname: String
    private let queue = DispatchQueue(label: "paneo.bonjour.localhost")
    private var sdRef: DNSServiceRef?
    private var recordRef: DNSRecordRef?
    private var source: DispatchSourceRead?

    init(hostname: String = "Paneo.local") {
        self.hostname = hostname
    }

    deinit {
        stop()
    }

    @discardableResult
    func start() -> Bool {
        queue.sync {
            if sdRef != nil { return true }
            var ref: DNSServiceRef?
            guard DNSServiceCreateConnection(&ref) == kDNSServiceErr_NoError, let connection = ref else {
                return false
            }
            var addr = in_addr(s_addr: inet_addr("127.0.0.1"))
            var rec: DNSRecordRef?
            let err = DNSServiceRegisterRecord(
                connection,
                &rec,
                DNSServiceFlags(kDNSServiceFlagsShared),
                UInt32(kDNSServiceInterfaceIndexLocalOnly),
                hostname,
                UInt16(kDNSServiceType_A),
                UInt16(kDNSServiceClass_IN),
                UInt16(MemoryLayout<in_addr>.size),
                &addr,
                120,
                { _, _, _, _, _ in },
                nil
            )
            guard err == kDNSServiceErr_NoError else {
                DNSServiceRefDeallocate(connection)
                return false
            }

            let sock = DNSServiceRefSockFD(connection)
            if sock >= 0 {
                var pfd = pollfd(fd: sock, events: Int16(POLLIN), revents: 0)
                if poll(&pfd, 1, 500) > 0 {
                    DNSServiceProcessResult(connection)
                }
                let src = DispatchSource.makeReadSource(fileDescriptor: sock, queue: queue)
                src.setEventHandler { [weak self] in
                    guard let self, let active = self.sdRef else { return }
                    if DNSServiceProcessResult(active) != kDNSServiceErr_NoError {
                        self.teardownLocked()
                    }
                }
                src.setCancelHandler {
                    DNSServiceRefDeallocate(connection)
                }
                src.resume()
                self.source = src
            }
            self.sdRef = connection
            self.recordRef = rec
            return Self.canResolveLoopback(hostname)
        }
    }

    func stop() {
        queue.sync {
            teardownLocked()
        }
    }

    private func teardownLocked() {
        let activeSource = source
        source = nil
        let ref = sdRef
        sdRef = nil
        recordRef = nil
        if let activeSource {
            activeSource.cancel()
        } else if let ref {
            DNSServiceRefDeallocate(ref)
        }
    }

    private static func canResolveLoopback(_ host: String) -> Bool {
        var hints = addrinfo()
        hints.ai_family = AF_INET
        hints.ai_socktype = SOCK_STREAM
        var res: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &res) == 0, let first = res else { return false }
        defer { freeaddrinfo(res) }
        let sin = first.pointee.ai_addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
        return sin.sin_addr.s_addr == inet_addr("127.0.0.1")
    }
}
