import AppKit

enum AppIconChoice: String, CaseIterable, Identifiable {
    case standard = "default"
    case waxSeal = "wax-seal"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .standard: String(localized: "Default", table: "Settings")
        case .waxSeal: String(localized: "Wax Seal", table: "Settings")
        }
    }

    func image(in bundle: Bundle = .main) -> NSImage? {
        bundle.image(forResource: NSImage.Name(self == .standard ? "AppIcon" : "AppIconWaxSeal"))
    }

    static func configured(in values: [String: TOML.Value]) -> Self {
        values["app-icon"]?.string.flatMap(Self.init(rawValue:)) ?? .standard
    }

    static func notificationName(for bundleIdentifier: String) -> Notification.Name {
        Notification.Name(bundleIdentifier + ".app-icon.changed")
    }

    /// The default remains under macOS appearance control. Both the running
    /// application and the system-hosted Dock tile use the same alternate asset.
    func overrideImage(in bundle: Bundle) -> NSImage? {
        self == .standard ? nil : image(in: bundle)
    }

    func apply(to tile: NSDockTile, in bundle: Bundle) {
        if let image = overrideImage(in: bundle) {
            let view = NSImageView(frame: NSRect(origin: .zero, size: tile.size))
            view.image = image
            view.imageScaling = .scaleProportionallyUpOrDown
            view.autoresizingMask = [.width, .height]
            tile.contentView = view
        } else {
            tile.contentView = nil
        }
        tile.display()
    }
}
