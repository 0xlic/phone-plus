import Foundation
import IOKit
import IOKit.usb

final class USBDeviceMonitor {
    private let queue = DispatchQueue(label: "paneo.usb-monitor")
    private var port: IONotificationPortRef?
    private var attachedIterator: io_iterator_t = 0
    private var detachedIterator: io_iterator_t = 0
    private var serialsByRegistryID: [UInt64: String] = [:]
    private let onEvent: (_ attached: Set<String>, _ added: [String], _ removed: [String]) -> Void

    init(onEvent: @escaping (_ attached: Set<String>, _ added: [String], _ removed: [String]) -> Void) {
        self.onEvent = onEvent
    }

    var currentSerials: Set<String> { queue.sync { Set(serialsByRegistryID.values) } }

    func start() {
        queue.sync {
            guard port == nil, let port = IONotificationPortCreate(kIOMainPortDefault) else { return }
            self.port = port
            IONotificationPortSetDispatchQueue(port, queue)
            let refcon = Unmanaged.passUnretained(self).toOpaque()
            if let match = IOServiceMatching("IOUSBHostDevice") {
                let status = IOServiceAddMatchingNotification(port, kIOFirstMatchNotification, match, { refcon, iterator in
                    guard let refcon else { return }
                    Unmanaged<USBDeviceMonitor>.fromOpaque(refcon).takeUnretainedValue().drainAttached(iterator, notify: true)
                }, refcon, &attachedIterator)
                if status == KERN_SUCCESS {
                    drainAttached(attachedIterator, notify: false)
                }
            }
            if let match = IOServiceMatching("IOUSBHostDevice") {
                let status = IOServiceAddMatchingNotification(port, kIOTerminatedNotification, match, { refcon, iterator in
                    guard let refcon else { return }
                    Unmanaged<USBDeviceMonitor>.fromOpaque(refcon).takeUnretainedValue().drainDetached(iterator, notify: true)
                }, refcon, &detachedIterator)
                if status == KERN_SUCCESS {
                    drainDetached(detachedIterator, notify: false)
                }
            }
        }
    }

    func stop() {
        queue.sync {
            if attachedIterator != 0 { IOObjectRelease(attachedIterator); attachedIterator = 0 }
            if detachedIterator != 0 { IOObjectRelease(detachedIterator); detachedIterator = 0 }
            if let port { IONotificationPortDestroy(port); self.port = nil }
            serialsByRegistryID.removeAll()
        }
    }

    deinit { stop() }

    private static func entryID(of service: io_object_t) -> UInt64? {
        var id: UInt64 = 0
        return IORegistryEntryGetRegistryEntryID(service, &id) == KERN_SUCCESS ? id : nil
    }

    private static func serialNumber(of service: io_object_t) -> String? {
        for key in ["USB Serial Number", "kUSBSerialNumberString"] {
            if let value = IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? String {
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { return trimmed }
            }
        }
        return nil
    }

    private func drainAttached(_ iterator: io_iterator_t, notify: Bool) {
        var added: [String] = []
        while true {
            let service = IOIteratorNext(iterator)
            guard service != 0 else { break }
            defer { IOObjectRelease(service) }
            guard let id = Self.entryID(of: service), let serial = Self.serialNumber(of: service) else { continue }
            serialsByRegistryID[id] = serial
            if notify { added.append(serial) }
        }
        if notify, !added.isEmpty {
            let snapshot = Set(serialsByRegistryID.values)
            DispatchQueue.main.async { [onEvent] in onEvent(snapshot, added, []) }
        }
    }

    private func drainDetached(_ iterator: io_iterator_t, notify: Bool) {
        var removed: [String] = []
        while true {
            let service = IOIteratorNext(iterator)
            guard service != 0 else { break }
            defer { IOObjectRelease(service) }
            guard let id = Self.entryID(of: service) else { continue }
            if let serial = serialsByRegistryID.removeValue(forKey: id), notify {
                removed.append(serial)
            }
        }
        if notify, !removed.isEmpty {
            let snapshot = Set(serialsByRegistryID.values)
            DispatchQueue.main.async { [onEvent] in onEvent(snapshot, [], removed) }
        }
    }
}
