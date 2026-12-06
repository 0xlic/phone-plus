import Foundation

struct AndroidAppLaunch: Equatable {
    let package: String
    let profileID: UUID?

    static func parse(_ url: URL) -> Self? {
        parse(url, prefix: "paneo://launch?package=")
    }

    static func parse(_ url: URL, prefix: String) -> Self? {
        let raw = url.absoluteString
        guard raw.hasPrefix(prefix) else { return nil }
        let fields = raw.dropFirst(prefix.count).components(separatedBy: "&profile=")
        guard fields.count <= 2, isValidPackage(fields[0]) else { return nil }
        if fields.count == 1 { return Self(package: fields[0], profileID: nil) }
        guard let id = UUID(uuidString: fields[1]), id.uuidString.lowercased() == fields[1].lowercased() else { return nil }
        return Self(package: fields[0], profileID: id)
    }

    static func isValidPackage(_ package: String) -> Bool {
        package.utf8.count <= 255 && package.range(of: #"\A[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z][A-Za-z0-9_]*)+\z"#,
                                                  options: .regularExpression) != nil
    }
}

enum ProjectionLaunch: Equatable {
    case screen(UUID)
    case app(AndroidAppLaunch)
    case notification(AndroidAppLaunch)

    var profileID: UUID? {
        switch self {
        case .screen(let id): return id
        case .app(let app), .notification(let app): return app.profileID
        }
    }

    static func parse(_ url: URL) -> Self? {
        if let app = AndroidAppLaunch.parse(url) { return .app(app) }
        if let notified = AndroidAppLaunch.parse(url, prefix: "paneo://notification?package=") {
            return .notification(notified)
        }
        let prefix = "paneo://mirror?profile="
        let raw = url.absoluteString
        guard raw.hasPrefix(prefix) else { return nil }
        let value = raw.dropFirst(prefix.count)
        guard let id = UUID(uuidString: String(value)), id.uuidString.lowercased() == value.lowercased() else { return nil }
        return .screen(id)
    }
}
