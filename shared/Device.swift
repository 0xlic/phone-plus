import Foundation

enum PhoneTransport: String, Codable { case wireless, usb }

struct Device: Equatable {
    let serial: String
    let state: String
    var model: String? = nil
    var usbPath: String? = nil
    var transportID: String? = nil
    var isUSB: Bool { usbPath != nil }
    var transport: PhoneTransport { isUSB ? .usb : .wireless }
    var isIPPort: Bool {
        !isUSB && serial.range(of: #"^(?:[0-9.]+|\[[0-9a-fA-F:%._-]+\]):[0-9]+$"#, options: .regularExpression) != nil
    }
    var isWireless: Bool { !isUSB && (isIPPort || serial.contains("._adb-tls-connect.")) }

    func isSameConnection(as other: Device) -> Bool {
        serial == other.serial && transport == other.transport && (!isUSB || transportID == other.transportID)
    }

    static func parseADBListing(_ output: String) -> [Device]? {
        let lines = output.split(whereSeparator: \.isNewline)
        guard let header = lines.firstIndex(where: { $0 == "List of devices attached" }) else { return nil }
        return lines.dropFirst(header + 1).compactMap { line in
            // ADB cannot select a device without a stable serial using scrcpy's -s.
            guard !line.hasPrefix("(no serial number)") else { return nil }
            let fields = line.split(whereSeparator: \.isWhitespace)
            guard fields.count >= 2 else { return nil }
            let metadata = fields.dropFirst(2)
            func value(_ key: String) -> String? {
                metadata.first { $0.hasPrefix(key) && $0.count > key.count }.map { String($0.dropFirst(key.count)) }
            }
            // ADB's USB devpath explicitly identifies physical USB, including
            // unauthorized rows; bare serials can also be emulators or sockets.
            return Device(serial: String(fields[0]), state: String(fields[1]),
                          model: value("model:")?.replacingOccurrences(of: "_", with: "-"),
                          usbPath: value("usb:"), transportID: value("transport_id:"))
        }
    }
}
