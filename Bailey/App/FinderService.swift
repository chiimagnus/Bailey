import AppKit
import SwiftUI
import Carbon

/// Provides Bailey's Finder service. The advertised menu item lives in
/// Info.plist; AppKit forwards matching service requests to this object.
@MainActor
final class BaileyApplicationDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation {
    let workspace = WorkspaceApplication(persistence: .restore)
    let menuPresentation = MainMenuPresentation()
    private weak var trackedPresentationMenu: NSMenu?
    private var windowMenuRestorations: [() -> Void] = []
    private var preparingToQuit = false
    private var sidedShortcutMonitor: Any?

    /// Let AppKit finish quitting after edited files and the workspace snapshot settle.
    /// A failed SSH or local save cancels termination and retains the editor.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !preparingToQuit else { return .terminateLater }
        preparingToQuit = true
        Task { @MainActor in
            let saved = await workspace.saveBeforeTermination()
            preparingToQuit = false
            sender.reply(toApplicationShouldTerminate: saved)
        }
        return .terminateLater
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        NSWindow.allowsAutomaticWindowTabbing = false
        NSAppleEventManager.shared().setEventHandler(
            self,
            andSelector: #selector(handleOpenDocuments(_:withReplyEvent:)),
            forEventClass: AEEventClass(kCoreEventClass),
            andEventID: AEEventID(kAEOpenDocuments)
        )
        // AppSettings is first initialized from SwiftUI's App.init(), where
        // NSApp may not exist yet. Reapply the saved override once AppKit is
        // ready, before SwiftUI creates the first window.
        AppSettings.shared.applyAppearance()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        AppSettings.shared.applyAppIcon()
        NSApp.servicesProvider = self
        sidedShortcutMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, NSApp.isActive, NSApp.modalWindow == nil,
                  NSApp.keyWindow?.attachedSheet == nil,
                  !ShortcutKeyboardCapture.CaptureView.isCapturing(in: NSApp.keyWindow) else { return event }
            return self.menuPresentation.performSidedShortcut(event, settings: AppSettings.shared,
                                                              application: self.workspace, in: NSApp.keyWindow) ? nil : event
        }
        NotificationCenter.default.addObserver(
            self, selector: #selector(mainMenuItemAdded(_:)),
            name: NSMenu.didAddItemNotification, object: nil
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(menuDidBeginTracking(_:)),
            name: NSMenu.didBeginTrackingNotification, object: nil
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(menuDidEndTracking(_:)),
            name: NSMenu.didEndTrackingNotification, object: nil
        )
        removeUnusedViewMenu()
        configureEditingMenu()
        configureFileCloseMenu()
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let sidedShortcutMonitor { NSEvent.removeMonitor(sidedShortcutMonitor) }
        sidedShortcutMonitor = nil
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        removeUnusedViewMenu()
        configureEditingMenu()
        configureFileCloseMenu()
        workspace.applicationBecameActive()
    }

    @objc private func menuDidBeginTracking(_ notification: Notification) {
        guard let menu = notification.object as? NSMenu, let mainMenu = NSApp.mainMenu else { return }
        guard menu === mainMenu else { return }
        guard trackedPresentationMenu == nil else { return }
        trackedPresentationMenu = menu
        let owner = NSApp.keyWindow.flatMap { workspace.owner(of: $0) }
        menuPresentation.beginTracking(
            project: owner?.activeTabWorkspace, projects: owner?.displayedProjects ?? [], windowID: owner?.settingsIdentity
        )
        if let windowMenu = NSApp.windowsMenu {
            windowMenuRestorations.append(decorateWindowMenu(windowMenu.items, currentWindow: NSApp.mainWindow ?? NSApp.keyWindow))
        }
        if let tracked = menuPresentation.tracked {
            syncMenuTitles(
                tracked.panels.map(\.title),
                in: mainMenu, path: [WorkspaceMenuTitles.workspace, WorkspaceMenuTitles.tabs]
            )
            syncMenuTitles(
                tracked.projects.map(\.title),
                in: mainMenu, path: [WorkspaceMenuTitles.workspace, WorkspaceMenuTitles.project]
            )
        }
    }

    /// Decorate only AppKit's existing window-list rows, retaining their targets,
    /// native selection state, and menu ordering. Presentation lasts one tracking.
    func decorateWindowMenu(_ items: [NSMenuItem], currentWindow: NSWindow?,
                            spacesEnabled: Bool = AppSettings.shared.spacesEnabled) -> () -> Void {
        var restore: [() -> Void] = []
        for item in items {
            guard let window = item.target as? NSWindow,
                  let owner = workspace.owner(of: window) else { continue }
            let originalTitle = item.attributedTitle
            let originalPlainTitle = item.title
            let title = NSMutableAttributedString()
            let projects = owner.displayedProjects(spacesEnabled: spacesEnabled)
            if projects.isEmpty {
                title.append(NSAttributedString(string: AppIdentity.displayName))
            } else {
                for (index, project) in projects.enumerated() {
                    if index > 0 { title.append(NSAttributedString(string: " · ")) }
                    let attributes: [NSAttributedString.Key: Any] = project.id == owner.selectedProjectID
                        ? [.foregroundColor: NSColor.controlAccentColor] : [:]
                    title.append(NSAttributedString(string: project.name, attributes: attributes))
                }
            }
            item.attributedTitle = title
            restore.append {
                item.attributedTitle = originalTitle
                if originalTitle == nil, item.title != originalPlainTitle { item.title = originalPlainTitle }
            }

            guard spacesEnabled, window === currentWindow,
                  let space = owner.selectedSpace else { continue }
            let originalImage = item.image
            let originalStateImage = item.onStateImage
            item.image = .spaceIcon(space)
            // Keep AppKit selection; the active Space icon replaces the visible checkmark.
            item.onStateImage = NSImage(size: NSSize(width: 1, height: 1))
            restore.append {
                item.image = originalImage
                item.onStateImage = originalStateImage
            }
            if #available(macOS 27.0, *) {
                let visibility = item.preferredImageVisibility
                item.preferredImageVisibility = .visible
                restore.append { item.preferredImageVisibility = visibility }
            }
        }
        return { restore.forEach { $0() } }
    }

    private func syncMenuTitles(_ titles: [String], in mainMenu: NSMenu, path: [String]) {
        guard !titles.isEmpty else { return }
        var submenu = mainMenu
        for name in path {
            guard let child = submenu.items.first(where: { $0.title == name && $0.hasSubmenu })?.submenu
            else { return }
            submenu = child
        }
        guard submenu.items.count > titles.count,
              submenu.items[submenu.items.count - titles.count - 1].isSeparatorItem
        else { return }

        for (native, title) in zip(submenu.items.suffix(titles.count), titles)
        where native.title != title {
            native.title = title
        }
    }

    @objc private func menuDidEndTracking(_ notification: Notification) {
        guard let menu = notification.object as? NSMenu else { return }
        guard menu === trackedPresentationMenu else { return }
        windowMenuRestorations.reversed().forEach { $0() }
        windowMenuRestorations.removeAll()
        trackedPresentationMenu = nil
        menuPresentation.endTracking()
    }

    @objc private func mainMenuItemAdded(_ notification: Notification) {
        guard let menu = notification.object as? NSMenu else { return }
        // SwiftUI may regenerate the native Window list during menu tracking.
        // Decorate the newly inserted window row, never rebuild the system menu.
        if trackedPresentationMenu != nil, menu === NSApp.windowsMenu,
           let index = notification.userInfo?["NSMenuItemIndex"] as? Int,
           let item = menu.item(at: index), item.target is NSWindow {
            windowMenuRestorations.append(decorateWindowMenu([item], currentWindow: NSApp.mainWindow ?? NSApp.keyWindow))
        }
        if menu === NSApp.mainMenu {
            removeUnusedViewMenu()
            configureEditingMenu()
            configureFileCloseMenu()
        } else if menu.supermenu === NSApp.mainMenu,
                  let index = notification.userInfo?["NSMenuItemIndex"] as? Int,
                  let item = menu.item(at: index) {
            if item.target == nil, item.action == #selector(NSWindow.performClose(_:))
                || item.action == Self.nativeCloseAllAction {
                configureFileCloseMenu()
            }
            if !item.isAlternate,
               item.action == #selector(TreeKeyboardView.delete(_:))
                || Self.matches(item, .revealInFinder)
                || Self.editAlternates.contains(where: { group in
                    item.action == group.primary || group.commands.contains { Self.matches(item, $0) }
                }) {
                configureEditingMenu()
            }
        }
    }

    // File keeps the system Close item. AppKit may redraw its stock Alternate
    // as “Close All”, even with a different title and action, so replace only that row.
    private static let nativeCloseAllAction = NSSelectorFromString("closeAll:")

    private func configureFileCloseMenu() {
        let nativeClose = #selector(NSWindow.performClose(_:))
        let close = #selector(closeFromFileMenu(_:))
        guard let file = NSApp.mainMenu?.items.compactMap(\.submenu).first(where: { menu in
            menu.items.contains { ($0.target == nil && $0.action == nativeClose)
                || ($0.target === self && $0.action == close) }
        }) else { return }

        for item in file.items where item.target == nil {
            if item.action == nativeClose {
                item.target = self
                item.action = close
            } else if item.isAlternate, item.action == Self.nativeCloseAllAction {
                let index = file.index(of: item)
                let action = #selector(closeOtherTabsFromFileMenu(_:))
                file.removeItem(at: index)
                guard !file.items.contains(where: { $0.target === self && $0.action == action }) else { continue }
                let alternate = NSMenuItem(title: String(localized: "Close Other Tabs", table: "Interface"),
                                           action: action, keyEquivalent: item.keyEquivalent)
                alternate.keyEquivalentModifierMask = item.keyEquivalentModifierMask
                alternate.isAlternate = true
                alternate.target = self
                file.insertItem(alternate, at: index)
            }
        }
    }

    private var fileMenuCloseWindow: NSWindow? {
        guard NSApp.modalWindow == nil, let window = NSApp.keyWindow,
              window.sheetParent == nil, window.attachedSheet == nil,
              window.styleMask.contains(.closable) else { return nil }
        return window
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        guard let window = fileMenuCloseWindow else { return false }
        if menuItem.action == #selector(closeOtherTabsFromFileMenu(_:)) {
            return workspace.owner(of: window)?.canCloseOtherPanels == true
        }
        return true
    }

    @objc private func closeFromFileMenu(_ sender: NSMenuItem) {
        guard let window = fileMenuCloseWindow else { return }
        if let owner = workspace.owner(of: window) {
            owner.closeActivePanelOrWindow()
        } else {
            window.performClose(sender)
        }
    }

    @objc private func closeOtherTabsFromFileMenu(_ sender: NSMenuItem) {
        guard let window = fileMenuCloseWindow else { return }
        workspace.owner(of: window)?.closeOtherPanels()
    }

    private static let editAlternates: [(primary: Selector, commands: [ShortcutCommand])] = [
        (#selector(TreeKeyboardView.copy(_:)), [.copyAbsolutePath, .copyRelativePath]),
        (#selector(TreeKeyboardView.paste(_:)), [.moveFilesHere]),
        (#selector(TreeKeyboardView.selectAll(_:)), [.deselect])
    ]

    private static func matches(_ item: NSMenuItem, _ command: ShortcutCommand) -> Bool {
        guard let binding = command.defaultBinding,
              item.keyEquivalent == String(binding.key) else { return false }
        var flags: NSEvent.ModifierFlags = []
        if binding.modifiers.contains(.command) { flags.insert(.command) }
        if binding.modifiers.contains(.option) { flags.insert(.option) }
        if binding.modifiers.contains(.shift) { flags.insert(.shift) }
        if binding.modifiers.contains(.control) { flags.insert(.control) }
        return item.keyEquivalentModifierMask == flags
    }

    private func configureEditingMenu() {
        guard let edit = NSApp.mainMenu?.items.compactMap(\.submenu).first(where: { menu in
            menu.items.contains { $0.action == #selector(TreeKeyboardView.copy(_:)) }
                && menu.items.contains { $0.action == #selector(TreeKeyboardView.paste(_:)) }
        }) else { return }

        if let delete = edit.items.first(where: { $0.action == #selector(TreeKeyboardView.delete(_:)) }) {
            let shortcut = String(UnicodeScalar(NSBackspaceCharacter)!)
            if delete.keyEquivalent != shortcut { delete.keyEquivalent = shortcut }
            if !delete.keyEquivalentModifierMask.isEmpty { delete.keyEquivalentModifierMask = [] }
        }

        func place(_ item: NSMenuItem, after preceding: NSMenuItem) {
            guard edit.index(of: item) != edit.index(of: preceding) + 1 else { return }
            edit.removeItem(item)
            edit.insertItem(item, at: edit.index(of: preceding) + 1)
        }

        // Edit's primary rows belong to AppKit. Attach the original SwiftUI
        // actions as adjacent native alternatives, preserving targets and validation.
        for group in Self.editAlternates {
            guard var preceding = edit.items.first(where: { $0.action == group.primary }) else { continue }
            for command in group.commands {
                guard let alternate = edit.items.first(where: { Self.matches($0, command) }) else { continue }
                if !alternate.isAlternate { alternate.isAlternate = true }
                place(alternate, after: preceding)
                preceding = alternate
            }
        }

        if let relative = edit.items.first(where: { Self.matches($0, .copyRelativePath) }),
           let reveal = edit.items.first(where: { Self.matches($0, .revealInFinder) }) {
            place(reveal, after: relative)
        }
    }

    private func removeUnusedViewMenu() {
        guard let menu = NSApp.mainMenu,
              let workspaceIndex = menu.items.firstIndex(where: {
                  $0.title == WorkspaceMenuTitles.workspace
              }), workspaceIndex > 0,
              let viewItem = menu.item(at: workspaceIndex - 1),
              Self.isUnusedViewMenu(viewItem) else { return }
        // SwiftUI inserts View before the first custom command menu.
        menu.removeItem(viewItem)
    }

    static func isUnusedViewMenu(_ item: NSMenuItem) -> Bool {
        guard let menu = item.submenu else { return false }
        let fullScreen = #selector(NSWindow.toggleFullScreen(_:))
        let rows = menu.items.filter { !$0.isSeparatorItem }
        // The stock View menu can be empty once its default groups are replaced.
        let isStockView = ["View", "显示"].contains(item.title) || rows.contains { $0.action == fullScreen }
        return isStockView && rows.allSatisfy {
            $0.action == fullScreen
                || $0.title == String(localized: "Enter Full Screen", table: "Interface")
                || $0.title == String(localized: "Exit Full Screen", table: "Interface")
        }
    }

    /// Receive the entire Finder Apple Event before SwiftUI WindowGroup can
    /// turn one document-open event into an additional workspace window.
    @objc private func handleOpenDocuments(
        _ event: NSAppleEventDescriptor,
        withReplyEvent replyEvent: NSAppleEventDescriptor
    ) {
        let urls = Self.documentURLs(
            from: event.paramDescriptor(forKeyword: keyDirectObject)
        )
        workspace.openExternalFiles(urls)
    }

    static func documentURLs(from fileList: NSAppleEventDescriptor?) -> [URL] {
        guard let fileList, fileList.numberOfItems > 0 else { return [] }
        return (1...fileList.numberOfItems).compactMap {
            fileList.atIndex($0)?.fileURLValue
        }
    }

    /// Opens every directory Finder placed on the service pasteboard as a
    /// project in the active Bailey window.
    @objc func openInBailey(
        _ pasteboard: NSPasteboard,
        userData: String?,
        error: AutoreleasingUnsafeMutablePointer<NSString?>
    ) {
        let directories = Self.directories(from: pasteboard)
        guard !directories.isEmpty else {
            error.pointee = String(localized: "Select one or more folders to open in Bailey.", table: "Settings") as NSString
            return
        }

        NSApp.activate()
        workspace.openDirectories(directories)
    }

    private static func directories(from pasteboard: NSPasteboard) -> [String] {
        let filenamesType = NSPasteboard.PasteboardType("NSFilenamesPboardType")
        var candidates = pasteboard.propertyList(forType: filenamesType) as? [String] ?? []

        if candidates.isEmpty,
           let urls = pasteboard.readObjects(
               forClasses: [NSURL.self],
               options: [.urlReadingFileURLsOnly: true]
           ) as? [URL] {
            candidates = urls.map(\.path)
        }

        if candidates.isEmpty, let text = pasteboard.string(forType: .string) {
            candidates = text.split(whereSeparator: \.isNewline).map(String.init)
        }

        let fileManager = FileManager.default
        var seen = Set<String>()
        return candidates.compactMap { candidate in
            let path: String
            if let url = URL(string: candidate), url.isFileURL {
                path = url.path
            } else {
                path = (candidate as NSString).expandingTildeInPath
            }

            let standardized = URL(
                fileURLWithPath: path,
                isDirectory: true
            ).standardizedFileURL.path
            var isDirectory: ObjCBool = false
            guard fileManager.fileExists(
                atPath: standardized,
                isDirectory: &isDirectory
            ), isDirectory.boolValue, seen.insert(standardized).inserted else {
                return nil
            }
            return standardized
        }
    }
}

extension NSImage {
    static func spaceIcon(_ space: WorkspaceWindowModel.Space) -> NSImage {
        if space.systemIcon == nil, let emoji = menuEmoji(space.icon) { return emoji }
        let symbol = space.systemIcon?.rawValue ?? WorkspaceWindowModel.Space.defaultIcon
        return NSImage(systemSymbolName: symbol, accessibilityDescription: nil) ?? NSImage()
    }

    static func menuEmoji(_ glyph: String) -> NSImage? {
        guard let font = NSFont(name: "AppleColorEmoji", size: 15) else { return nil }
        let emoji = NSAttributedString(string: glyph, attributes: [.font: font])
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { rect in
            let size = emoji.size()
            emoji.draw(at: NSPoint(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2))
            return true
        }
        image.isTemplate = false
        return image
    }
}
