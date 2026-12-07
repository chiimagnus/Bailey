import AppKit
import SwiftUI

enum AlertShortcuts {
    static let destructive = KeyboardShortcut(.return, modifiers: .command)
    static let confirm = KeyboardShortcut.defaultAction
    static let cancel = KeyboardShortcut.cancelAction

    static let destructiveKeys = ["⌘", "↩"]
    static let confirmationKeys = ["↩"]
    static let cancellationKeys = ["esc"]

    // Setting any AppKit button's keyEquivalent to CR makes it the window's
    // default again, even with a Command mask. Track only the exact alert window.
    private static let destructiveButtons = NSMapTable<NSWindow, NSButton>(keyOptions: .weakMemory,
                                                                           valueOptions: .weakMemory)
    private static let commandReturnMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
        guard let window = event.window ?? NSApp.keyWindow, window === NSApp.keyWindow,
              let button = destructiveButton(in: window, for: event) else { return event }
        if button.isEnabled { button.performClick(nil) }
        return nil
    }

    static func routeDestructive(_ button: NSButton?, in window: NSWindow) {
        if let button {
            destructiveButtons.setObject(button, forKey: window)
            _ = commandReturnMonitor
        } else {
            destructiveButtons.removeObject(forKey: window)
        }
    }

    static func destructiveButton(in window: NSWindow, for event: NSEvent) -> NSButton? {
        guard event.keyCode == 36 || event.keyCode == 76,
              event.modifierFlags.intersection([.command, .option, .shift, .control]) == .command else { return nil }
        return destructiveButtons.object(forKey: window)
    }

    static func badgeImage(keys: [String], destructive: Bool, appearance: NSAppearance) -> NSImage? {
        let scheme: ColorScheme = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? .dark : .light
        let renderer = ImageRenderer(content:
            HStack(spacing: 2) {
                ForEach(keys, id: \.self) { key in ConfirmationKeycap(text: key) }
            }
            .padding(.leading, 4)
            .fixedSize()
            .environment(\.colorScheme, destructive ? .dark : scheme)
        )
        renderer.scale = 2
        return renderer.nsImage
    }
}

extension NSAlert {
    /// Keep native form fields, button order and response codes.
    func applyConfirmationKeys(confirm: Int? = 0, cancel: Int? = 1, destructive: Int? = nil) {
        let window = self.window
        for (index, button) in buttons.enumerated() {
            button.keyEquivalent = ""
            button.keyEquivalentModifierMask = []
            let dangerous = index == destructive
            let keys: [String]
            if dangerous { keys = AlertShortcuts.destructiveKeys }
            else if index == confirm {
                button.keyEquivalent = "\r"
                keys = AlertShortcuts.confirmationKeys
            } else if index == cancel {
                button.keyEquivalent = "\u{1b}"
                keys = AlertShortcuts.cancellationKeys
            } else {
                keys = []
            }
            button.hasDestructiveAction = dangerous
            button.bezelColor = dangerous ? .systemRed : nil
            if !keys.isEmpty {
                button.image = AlertShortcuts.badgeImage(keys: keys, destructive: dangerous,
                                                         appearance: window.effectiveAppearance)
                button.imagePosition = .imageTrailing
            }
        }
        window.defaultButtonCell = confirm.flatMap { buttons[$0].cell as? NSButtonCell }
        AlertShortcuts.routeDestructive(destructive.map { buttons[$0] }, in: window)
    }

    func applyPrimaryKeys(destructive: Bool) {
        if destructive { applyConfirmationKeys(confirm: nil, destructive: 0) }
        else { applyConfirmationKeys() }
    }
}

/// Re-evaluate the same shortcut policy when a native form changes its risk.
@MainActor
final class AlertRiskSelection: NSObject {
    private let alert: NSAlert
    private let isDestructive: () -> Bool

    init(alert: NSAlert, control: NSControl, isDestructive: @escaping () -> Bool) {
        self.alert = alert
        self.isDestructive = isDestructive
        super.init()
        control.target = self
        control.action = #selector(update)
        update()
    }

    @objc private func update() { alert.applyPrimaryKeys(destructive: isDestructive()) }
}
