import Foundation

struct AndroidAppLaunch: Equatable {
    let package: String
    let profileID: UUID?

    static func parse(_ url: URL) -> Self? {
        let prefix = "paneo://launch?package="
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

    var profileID: UUID? {
        switch self {
        case .screen(let id): return id
        case .app(let app): return app.profileID
        }
    }

    static func parse(_ url: URL) -> Self? {
        if let app = AndroidAppLaunch.parse(url) { return .app(app) }
        let prefix = "paneo://mirror?profile="
        let raw = url.absoluteString
        guard raw.hasPrefix(prefix) else { return nil }
        let value = raw.dropFirst(prefix.count)
        guard let id = UUID(uuidString: String(value)), id.uuidString.lowercased() == value.lowercased() else { return nil }
        return .screen(id)
    }
}
