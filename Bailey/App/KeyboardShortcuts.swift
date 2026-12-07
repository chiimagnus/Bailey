import SwiftUI

/// A command's identity describes its effect, not the menu or focus which provides its target.
enum ShortcutCommand: String, CaseIterable {
    case newFile = "new-file"
    case newFolder = "new-folder"

    var title: LocalizedStringResource {
        switch self {
        case .newFile: LocalizedStringResource("New File…", table: "Sidebar")
        case .newFolder: LocalizedStringResource("New Folder…", table: "Sidebar")
        }
    }

    var defaultBinding: ShortcutBinding {
        ShortcutBinding(key: "n", modifiers: self == .newFile ? .command : [.command, .option])
    }

    func supports(_ binding: ShortcutBinding) -> Bool {
        if binding == defaultBinding { return true }
        // While other menus still have fixed bindings, use the audited free
        // letter range, except Look Up (D), Full Screen (F), and Lock Screen (Q).
        return binding.modifiers == [.control, .command]
            && binding.key.isASCII && ("a"..."z").contains(binding.key)
            && !"dfq".contains(binding.key)
    }
}

enum ShortcutBindingError: Error, Equatable {
    case unsupported
    case conflict(ShortcutCommand)
}

/// Stores a logical key and semantic modifiers, not a physical key code or a translated key name.
struct ShortcutBinding: Equatable {
    let key: Character
    let modifiers: EventModifiers

    init(key: Character, modifiers: EventModifiers) {
        let lowercase = key.lowercased()
        self.key = lowercase.count == 1 ? (lowercase.first ?? key) : key
        self.modifiers = modifiers
    }

    init?(configValue: String) {
        var tokens = configValue.lowercased().split(separator: "+", omittingEmptySubsequences: false)
        guard let logicalKey = tokens.popLast(), logicalKey.count == 1, let key = logicalKey.first else {
            return nil
        }
        var modifiers: EventModifiers = []
        for token in tokens {
            guard let flag = Self.modifierNames.first(where: { $0.name == token })?.flag,
                  !modifiers.contains(flag) else { return nil }
            modifiers.insert(flag)
        }
        self.init(key: key, modifiers: modifiers)
    }

    var configValue: String {
        (Self.modifierNames.compactMap { modifiers.contains($0.flag) ? String($0.name) : nil }
            + [String(key)]).joined(separator: "+")
    }

    var keyboardShortcut: KeyboardShortcut {
        KeyboardShortcut(KeyEquivalent(key), modifiers: modifiers, localization: .custom)
    }

    var displayText: String { keyboardShortcut.keycaps.joined() }

    private static let modifierNames: [(flag: EventModifiers, name: Substring)] = [
        (.control, "control"), (.option, "option"), (.shift, "shift"), (.command, "command"),
    ]
}

extension KeyboardShortcut {
    /// Each component may be displayed as its own keycap or joined as plain hint text.
    var keycaps: [String] {
        let modifierOrder: [(EventModifiers, String)] = [(.control, "⌃"), (.option, "⌥"),
                                                          (.shift, "⇧"), (.command, "⌘")]
        let keycap = switch key.character {
        case KeyEquivalent.leftArrow.character: "←"
        case KeyEquivalent.rightArrow.character: "→"
        case KeyEquivalent.upArrow.character: "↑"
        case KeyEquivalent.downArrow.character: "↓"
        case KeyEquivalent.return.character: "↩"
        case KeyEquivalent.escape.character: "⎋"
        case KeyEquivalent.tab.character: "⇥"
        case KeyEquivalent.delete.character: "⌫"
        case KeyEquivalent.deleteForward.character: "⌦"
        case KeyEquivalent.space.character: "␣"
        default: String(key.character).uppercased()
        }
        return modifierOrder.compactMap { modifiers.contains($0.0) ? $0.1 : nil } + [keycap]
    }
}
