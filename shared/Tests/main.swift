import Foundation

let profileID = UUID()
let package = "com.example.app"
let launch = "paneo://launch?package=com.example.app"
precondition(AndroidAppLaunch.parse(URL(string: launch)!) == .init(package: package, profileID: nil))
let profileField = "&profile=" + profileID.uuidString.lowercased()
let bound = launch + profileField
precondition(AndroidAppLaunch.parse(URL(string: bound)!) == .init(package: package, profileID: profileID))
let oldLaunch = "phoneplus://launch?package=com.example.app"
for invalid in [launch + "&extra=1", launch + "&profile=no", bound + "&extra=1", bound + "#foo",
                bound + "&profile=" + UUID().uuidString, oldLaunch, oldLaunch + profileField,
                "other://launch?package=com.example.app"] {
    precondition(AndroidAppLaunch.parse(URL(string: invalid)!) == nil, invalid)
}
let screenLaunch = "paneo://mirror?profile="
let screenID = profileID.uuidString.lowercased()
precondition(ProjectionLaunch.parse(URL(string: screenLaunch + screenID)!) == .screen(profileID))
precondition(ProjectionLaunch.parse(URL(string: bound)!) == .app(.init(package: package, profileID: profileID)))
precondition(ProjectionLaunch.parse(URL(string: launch)!) == .app(.init(package: package, profileID: nil)))
for invalid in [screenLaunch, screenLaunch + "no", screenLaunch + screenID + "&package=" + package,
                screenLaunch + screenID + "#fragment", screenLaunch + screenID + profileField] {
    precondition(ProjectionLaunch.parse(URL(string: invalid)!) == nil, invalid)
}

let listing = "List of devices attached\r\nABC device usb:2-1 model:Pixel_8 transport_id:4\r\n192.0.2.7:5555 device transport_id:7\r\n"
let devices = Device.parseADBListing(listing)!
precondition(devices == [
    Device(serial: "ABC", state: "device", model: "Pixel-8", usbPath: "2-1", transportID: "4"),
    Device(serial: "192.0.2.7:5555", state: "device", transportID: "7"),
])
precondition(devices[0].isUSB && devices[1].isWireless)
print("Shared ADB listing and projection URL tests passed.")
