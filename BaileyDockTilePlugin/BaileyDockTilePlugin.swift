import AppKit

/// Loaded by macOS for a Dock tile, even when Bailey itself is not running.
@MainActor
@objc(BaileyDockTilePlugin)
final class BaileyDockTilePlugin: NSObject, NSDockTilePlugIn {
    private let applicationBundle = Bundle(url: Bundle(for: BaileyDockTilePlugin.self).bundleURL
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent())
    private var tile: NSDockTile?

    func setDockTile(_ dockTile: NSDockTile?) {
        let notifications = DistributedNotificationCenter.default()
        notifications.removeObserver(self)
        tile = dockTile
        guard dockTile != nil, let identifier = applicationBundle?.bundleIdentifier else { return }
        notifications.addObserver(self, selector: #selector(refreshIcon),
                                  name: AppIconChoice.notificationName(for: identifier), object: nil,
                                  suspensionBehavior: .deliverImmediately)
        refreshIcon()
    }

    @objc private func refreshIcon() {
        guard let tile, let bundle = applicationBundle, let identifier = bundle.bundleIdentifier else { return }
        let url = AppIdentity.configURL(for: identifier)
        AppIconChoice.configured(in: TOML.parse(at: url) ?? [:]).apply(to: tile, in: bundle)
    }
}
