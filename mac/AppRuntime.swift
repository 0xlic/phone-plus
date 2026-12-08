import AppKit

// MARK: - Paths & Logging

let home = FileManager.default.homeDirectoryForCurrentUser
let appName = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "Paneo"
let paneoIconURL = (Bundle.main.object(forInfoDictionaryKey: "CFBundleIconFile") as? String)
    .flatMap { Bundle.main.url(forResource: $0, withExtension: nil) }

// Follow macOS bundle language preferences, with an override for snapshots.
private let translations: [String: String] = {
    let env = ProcessInfo.processInfo.environment
    let language = env["PANEO_LANG"] ?? env["PHONE_PLUS_LANG"] ?? Bundle.main.preferredLocalizations.first
    guard let language, language == "zh-Hans",
          let path = Bundle.main.path(forResource: "App", ofType: "strings", inDirectory: nil, forLocalization: language) else { return [:] }
    return NSDictionary(contentsOfFile: path) as? [String: String] ?? [:]
}()
// Use the English string as both the translation key and the fallback.
func L(_ en: String, _ args: Any...) -> String {
    var s = translations[en] ?? en
    for (i, a) in args.enumerated() { s = s.replacingOccurrences(of: "{\(i)}", with: "\(a)") }
    return s
}
// Keep the existing data and diagnostics paths across the app rename.
let logDirectoryURL = home.appendingPathComponent("Library/Logs/PhonePlus", isDirectory: true)
let logURL = logDirectoryURL.appendingPathComponent("phone-plus.log")
let serverLogURL = logDirectoryURL.appendingPathComponent("phone-plus-server.log")
let supportDir = home.appendingPathComponent("Library/Application Support/phone-plus")
/// Opens the Local Network pane on macOS 13-15; on macOS 27 there is no direct URL so Privacy & Security opens instead (guided by NetworkHelp).
let localNetworkSettings = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocalNetwork")!

func openLogForAppending(_ url: URL) -> FileHandle? {
    do {
        try FileManager.default.createDirectory(at: logDirectoryURL, withIntermediateDirectories: true)
    } catch {
        return nil
    }
    let fd = open(url.path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0o600)
    return fd < 0 ? nil : FileHandle(fileDescriptor: fd, closeOnDealloc: true)
}

func log(_ msg: String) {
    guard let output = openLogForAppending(logURL) else { return }
    let f = DateFormatter()
    f.dateFormat = "yyyy-MM-dd HH:mm:ss"
    try? output.write(contentsOf: Data("\(f.string(from: Date())) \(msg)\n".utf8))
}
