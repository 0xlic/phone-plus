import Foundation

// Automatic update checks and installation are disabled until phone-plus has its own release channel.
let appVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
