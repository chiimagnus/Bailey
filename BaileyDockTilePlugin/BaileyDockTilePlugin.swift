import AppKit

/// Loaded by macOS for a Dock tile, even when Bailey itself is not running.
@MainActor
@objc(BaileyDockTilePlugin)
final class BaileyDockTilePlugin: NSObject, NSDockTilePlugIn {
    private let applicationBundle = Bundle(url: Bundle(for: BaileyDockTilePlugin.self).bundleURL
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent())
    private var tile: NSDockTile?
    private var refreshTask: Task<Void, Never>?

    func setDockTile(_ dockTile: NSDockTile?) {
        let notifications = DistributedNotificationCenter.default()
        notifications.removeObserver(self)
        refreshTask?.cancel()
        refreshTask = nil
        tile = dockTile
        guard dockTile != nil, let identifier = applicationBundle?.bundleIdentifier else { return }
        notifications.addObserver(self, selector: #selector(refreshIcon),
                                  name: AppIconChoice.notificationName(for: identifier), object: nil,
                                  suspensionBehavior: .deliverImmediately)
        refreshIcon()
    }

    @objc private func refreshIcon() {
        guard let tile, let bundle = applicationBundle, let identifier = bundle.bundleIdentifier else { return }
        refreshTask?.cancel()
        let url = AppIdentity.configURL(for: identifier)
        refreshTask = Task {
            guard let choice = await Self.readIcon(at: url), !Task.isCancelled else { return }
            choice.apply(to: tile, in: bundle)
        }
    }

    @concurrent private static func readIcon(at url: URL) async -> AppIconChoice? {
        guard !Task.isCancelled else { return nil }
        let values = TOML.parse(at: url, matching: AppIconChoice.configurationKey) ?? [:]
        return Task.isCancelled ? nil : AppIconChoice.configured(in: values)
    }
}
