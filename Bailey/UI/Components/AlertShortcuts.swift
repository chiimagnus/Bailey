import SwiftUI

enum AlertShortcuts {
    static let destructive = KeyboardShortcut(.return, modifiers: .command)
    static let cancel = KeyboardShortcut.cancelAction

    static let destructiveKeys = ["⌘", "↩"]
    static let confirmationKeys = ["↩"]
    static let cancellationKeys = ["esc"]
}
