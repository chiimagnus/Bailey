import Foundation

nonisolated enum AppIdentity {
    static let bundleIdentifier = Bundle.main.bundleIdentifier ?? "chiimagnus.bailey"
    static let isDevelopment = bundleIdentifier == "chiimagnus.bailey.dev"
    static let displayName = isDevelopment ? "Bailey Dev" : "Bailey"

    static func configDirectory(for bundleIdentifier: String = AppIdentity.bundleIdentifier) -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(bundleIdentifier == "chiimagnus.bailey.dev" ? ".config/bailey-dev" : ".config/bailey",
                                    isDirectory: true)
    }

    static func configURL(for bundleIdentifier: String = AppIdentity.bundleIdentifier) -> URL {
        configDirectory(for: bundleIdentifier).appendingPathComponent("config.toml")
    }

    static var historyDirectory: URL {
        let base = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask
        ).first ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent(isDevelopment ? "bailey-dev" : "bailey",
                                       isDirectory: true)
    }
}
