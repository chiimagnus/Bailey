import AppKit
import SwiftUI
import XCTest
@testable import Bailey

@MainActor
final class AlertShortcutTests: XCTestCase {
    func testConfirmationContentLeavesTheSurfaceToItsSheet() throws {
        for scheme in [ColorScheme.light, .dark] {
            let renderer = ImageRenderer(content:
                ConfirmationCard(title: "Discard changes?", message: "This action cannot be undone.",
                                 confirmTitle: "Discard", cancel: {}, confirm: {})
                    .environment(\.colorScheme, scheme)
            )
            let image = try XCTUnwrap(renderer.cgImage)
            let bitmap = NSBitmapImageRep(cgImage: image)
            // Sample inside the padding, not the rounded corner or any control.
            let margin = try XCTUnwrap(bitmap.colorAt(x: 5, y: bitmap.pixelsHigh / 2))
            XCTAssertLessThan(margin.alphaComponent, 0.01, "The \(scheme) window must supply its own sheet material")
        }
    }

    func testCancelIgnoresTheWindowAccentWhileConfirmUsesIt() throws {
        for scheme in [ColorScheme.light, .dark] {
            let cancel = ConfirmationButton("Cancel", kind: .cancel) {}
            let confirm = ConfirmationButton("Confirm", kind: .confirm) {}
            XCTAssertEqual(try render(cancel, scheme: scheme, tint: .blue),
                           try render(cancel, scheme: scheme, tint: .green))
            XCTAssertNotEqual(try render(confirm, scheme: scheme, tint: .blue),
                              try render(confirm, scheme: scheme, tint: .green),
                              "The key-window rendering must exercise the accent color")
        }
    }

    func testNormalAndDestructiveRoutesDoNotShareDefaultReturn() {
        let alert = NSAlert()
        let confirm = alert.addButton(withTitle: "Confirm")
        let cancel = alert.addButton(withTitle: "Cancel")
        alert.applyConfirmationKeys()
        XCTAssertTrue(alert.window.defaultButtonCell === confirm.cell as? NSButtonCell)
        XCTAssertEqual(confirm.keyEquivalent, "\r")
        XCTAssertEqual(confirm.keyEquivalentModifierMask, [])
        XCTAssertEqual(cancel.keyEquivalent, "\u{1b}")

        alert.applyPrimaryKeys(destructive: true)
        XCTAssertNil(alert.window.defaultButtonCell)
        XCTAssertEqual(confirm.keyEquivalent, "")
        XCTAssertNil(AlertShortcuts.destructiveButton(in: alert.window, for: returnEvent(window: alert.window)))
        XCTAssertTrue(AlertShortcuts.destructiveButton(
            in: alert.window, for: returnEvent(window: alert.window, modifiers: .command)
        ) === confirm)
        XCTAssertEqual(cancel.keyEquivalentModifierMask, [])
        XCTAssertNotNil(confirm.image)
        XCTAssertNotNil(cancel.image)
    }

    func testSaveAndDiscardUseDifferentReturnKeys() {
        let alert = ProjectCloseConfirmation.alert(title: "Example")
        let buttons = alert.buttons
        XCTAssertTrue(alert.window.defaultButtonCell === buttons[0].cell as? NSButtonCell)
        XCTAssertEqual(buttons[0].keyEquivalent, "\r")
        XCTAssertEqual(buttons[0].keyEquivalentModifierMask, [])
        XCTAssertEqual(buttons[1].keyEquivalent, "")
        XCTAssertTrue(AlertShortcuts.destructiveButton(
            in: alert.window, for: returnEvent(window: alert.window, modifiers: .command)
        ) === buttons[1])
        XCTAssertEqual(buttons[2].keyEquivalent, "\u{1b}")
    }

    func testRiskSelectionRebindsTheSameNativeButtonBothWays() {
        let alert = NSAlert()
        let confirm = alert.addButton(withTitle: "Confirm")
        _ = alert.addButton(withTitle: "Cancel")
        let force = NSButton(checkboxWithTitle: "Force", target: nil, action: nil)
        let policy = AlertRiskSelection(alert: alert, control: force) { force.state == .on }
        defer { withExtendedLifetime(policy) {} }
        XCTAssertEqual(confirm.keyEquivalentModifierMask, [])
        force.performClick(nil)
        XCTAssertNil(alert.window.defaultButtonCell)
        XCTAssertTrue(AlertShortcuts.destructiveButton(
            in: alert.window, for: returnEvent(window: alert.window, modifiers: .command)
        ) === confirm)
        force.performClick(nil)
        XCTAssertTrue(alert.window.defaultButtonCell === confirm.cell as? NSButtonCell)
        XCTAssertEqual(confirm.keyEquivalentModifierMask, [])
        XCTAssertNil(AlertShortcuts.destructiveButton(
            in: alert.window, for: returnEvent(window: alert.window, modifiers: .command)
        ))
    }

    private func render<V: View>(_ view: V, scheme: ColorScheme, tint: Color) throws -> Data {
        let renderer = ImageRenderer(content: view.tint(tint)
            .environment(\.controlActiveState, .key)
            .environment(\.colorScheme, scheme))
        let image = try XCTUnwrap(renderer.cgImage)
        return try XCTUnwrap(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
    }

    private func returnEvent(window: NSWindow, modifiers: NSEvent.ModifierFlags = []) -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
                         timestamp: 0, windowNumber: window.windowNumber, context: nil,
                         characters: "\r", charactersIgnoringModifiers: "\r",
                         isARepeat: false, keyCode: 36)!
    }
}
