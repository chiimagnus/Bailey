import AppKit

nonisolated enum AppIconChoice: String, CaseIterable, Identifiable, Sendable {
    case standard = "default"
    case waxSeal = "wax-seal"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .standard: String(localized: "Default", table: "Settings")
        case .waxSeal: String(localized: "Wax Seal", table: "Settings")
        }
    }

    @MainActor func image(in bundle: Bundle = .main) -> NSImage? {
        let name = NSImage.Name(self == .standard ? "AppIcon" : "AppIconWaxSeal")
        return bundle == .main ? NSImage(named: name) : bundle.image(forResource: name)
    }

    static let configurationKey = "app-icon"

    static func configured(in values: [String: TOML.Value]) -> Self {
        values[configurationKey]?.string.flatMap(Self.init(rawValue:)) ?? .standard
    }

    static func notificationName(for bundleIdentifier: String) -> Notification.Name {
        Notification.Name(bundleIdentifier + ".app-icon.changed")
    }

    /// The default remains under macOS appearance control. Both the running
    /// application and the system-hosted Dock tile use the same alternate asset.
    @MainActor func overrideImage(in bundle: Bundle) -> NSImage? {
        self == .standard ? nil : image(in: bundle)
    }

    @MainActor func apply(to tile: NSDockTile, in bundle: Bundle) {
        if let image = overrideImage(in: bundle) {
            let view = tile.contentView as? NSImageView ?? NSImageView(frame: NSRect(origin: .zero, size: tile.size))
            guard view.image !== image else { return }
            view.image = image
            view.imageScaling = .scaleProportionallyUpOrDown
            view.autoresizingMask = [.width, .height]
            if tile.contentView !== view { tile.contentView = view }
        } else {
            guard tile.contentView != nil else { return }
            tile.contentView = nil
        }
        tile.display()
    }
}
