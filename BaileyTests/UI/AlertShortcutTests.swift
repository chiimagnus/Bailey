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

    func testSwiftUIConfirmationKeysMatchTheirVisibleKeycaps() throws {
        let expectations: [(ConfirmationButton.Kind, KeyEquivalent, EventModifiers, [String])] = [
            (.cancel, .escape, [], ["esc"]),
            (.confirm, .return, [], ["↩"]),
            (.destructive, .return, .command, ["⌘", "↩"])
        ]
        for (kind, key, modifiers, keycaps) in expectations {
            let shortcut = try XCTUnwrap(kind.shortcut)
            XCTAssertEqual(shortcut.key.character, key.character)
            XCTAssertEqual(shortcut.modifiers, modifiers)
            XCTAssertEqual(kind.keycaps, keycaps)
        }
        XCTAssertNil(ConfirmationButton.Kind.secondary.shortcut)
        XCTAssertTrue(ConfirmationButton.Kind.secondary.keycaps.isEmpty)
    }

    private func render<V: View>(_ view: V, scheme: ColorScheme, tint: Color) throws -> Data {
        let renderer = ImageRenderer(content: view.tint(tint)
            .environment(\.controlActiveState, .key)
            .environment(\.colorScheme, scheme))
        let image = try XCTUnwrap(renderer.cgImage)
        return try XCTUnwrap(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
    }
}
