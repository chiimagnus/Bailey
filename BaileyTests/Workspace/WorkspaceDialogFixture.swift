import AppKit
import SwiftUI
import XCTest
@testable import Bailey

@MainActor
func mountWorkspaceDialogs<V: View>(_ dialogs: WorkspaceDialogs, in window: NSWindow, content: V) {
    dialogs.attach(to: window)
    window.contentView = NSHostingView(rootView: content.modifier(
        WorkspaceDialogPresentation(dialogs: dialogs, window: { [weak window] in window })
    ))
    window.contentView?.layoutSubtreeIfNeeded()
}

@MainActor
func mountWorkspaceDialogs(_ dialogs: WorkspaceDialogs, in window: NSWindow) {
    mountWorkspaceDialogs(dialogs, in: window, content: Color.clear.frame(width: 500, height: 350))
}

/// Host tests execute the same action used by the SwiftUI button after verifying
/// the real sheet is attached. Physical key dispatch belongs to UI tests.
@MainActor
@discardableResult
func chooseWorkspaceDialog(_ kind: ConfirmationButton.Kind, in window: NSWindow,
                           after previous: NSWindow? = nil) async throws -> NSWindow {
    let dialogs = try XCTUnwrap(WorkspaceDialogs.owner(of: window))
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: .seconds(3))
    repeat {
        if let sheet = window.attachedSheet, sheet !== previous {
            if let action = dialogs.sheet?.actions.first(where: { $0.kind == kind }) {
                action.perform()
                return sheet
            }
            if kind == .confirm, let notice = dialogs.notice {
                dialogs.dismissNotice(notice.id)
                return sheet
            }
        }
        try await Task.sleep(for: .milliseconds(40))
    } while clock.now < deadline
    return try XCTUnwrap(nil, "No \(kind) action attached to the owning fixture window")
}

@MainActor
final class WorkspaceDialogLifecycleTests: XCTestCase {
    func testNativeSheetBlocksContentHistoryExecutionUntilItEnds() async {
        let application = WorkspaceApplication()
        let manager = application.makeWindow()
        let window = NSWindow(contentRect: .init(x: -2000, y: -2000, width: 500, height: 350),
                              styleMask: [.titled], backing: .buffered, defer: false)
        let sheet = NSWindow(contentRect: .init(x: 0, y: 0, width: 150, height: 90),
                             styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        sheet.isReleasedWhenClosed = false
        manager.attach(to: window)
        defer { window.close() }
        window.orderBack(nil)
        manager.showPanel(.settings)
        manager.settingsPresentation.navigate(to: .git)

        let ended = expectation(description: "The native sheet ends")
        window.beginSheet(sheet) { _ in ended.fulfill() }
        XCTAssertTrue(window.attachedSheet === sheet)
        XCTAssertTrue(manager.canNavigateContent(.back))
        manager.navigateContent(.back)
        XCTAssertEqual(manager.settingsPresentation.selectedPage, .git)
        window.endSheet(sheet)
        await fulfillment(of: [ended], timeout: 3)
        XCTAssertNil(window.attachedSheet)
        manager.navigateContent(.back)
        XCTAssertEqual(manager.settingsPresentation.selectedPage, .general)
    }

    func testSheetResetsInheritedContentTypography() async throws {
        let window = NSWindow(contentRect: .init(x: -2000, y: -2000, width: 600, height: 400),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let dialogs = WorkspaceDialogs()
        dialogs.attach(to: window)
        window.contentView = NSHostingView(rootView: Color.clear
            .modifier(WorkspaceDialogPresentation(dialogs: dialogs, window: { [weak window] in window }))
            .environment(\.font, .system(size: 32))
            .environment(\.panelFontScale, 2))
        window.orderBack(nil)
        defer { dialogs.cancelAll(); window.close() }
        let appeared = expectation(description: "Presented sheet uses system typography")
        dialogs.present { _ in
            PresentationTypographyProbe { font, scale in
                XCTAssertNil(font)
                XCTAssertEqual(scale, 1)
                appeared.fulfill()
            }
        }
        await fulfillment(of: [appeared], timeout: 3)
        XCTAssertNotNil(window.attachedSheet)
    }

    func testQueuedDestructiveActionRechecksItsOwnerAndResolvesOnce() async throws {
        let window = NSWindow(contentRect: .init(x: -2000, y: -2000, width: 100, height: 100),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let dialogs = WorkspaceDialogs()
        dialogs.attach(to: window)
        window.orderFront(nil)
        var outcomes: [String] = []
        var current = true
        let first = dialogs.present(isCurrent: { current }, cancel: { outcomes.append("cancel") }) { _ in
            EmptyView()
        }
        let second = dialogs.inform("Error", "Failure", dismissed: { outcomes.append("notice") })
        XCTAssertEqual(dialogs.sheet?.id, first)
        XCTAssertNil(dialogs.notice)
        dialogs.dismissSheet(first) { outcomes.append("delete") }
        current = false
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(2))
        while outcomes.isEmpty, clock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(outcomes, ["cancel"])
        XCTAssertEqual(dialogs.notice?.id, second)
        dialogs.cancelAll()
        dialogs.dismissSheet(first)
        XCTAssertEqual(outcomes, ["cancel", "notice"])
        XCTAssertNil(WorkspaceDialogs.owner(of: window))
    }

    func testCancelAnUnmountedSheetImmediatelyUnblocksTheNextRequest() {
        let window = NSWindow(contentRect: .init(x: -2000, y: -2000, width: 100, height: 100),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let dialogs = WorkspaceDialogs()
        dialogs.attach(to: window)
        window.orderFront(nil)
        var cancellations = 0
        let first = dialogs.present(cancel: { cancellations += 1 }) { _ in EmptyView() }
        let second = dialogs.present { _ in EmptyView() }
        dialogs.cancel(first)
        XCTAssertEqual(cancellations, 1)
        XCTAssertEqual(dialogs.sheet?.id, second)
        dialogs.dismissSheet(first)
        XCTAssertEqual(dialogs.sheet?.id, second, "A stale disappearance must not resolve the next dialog")
        dialogs.cancelAll()
        XCTAssertEqual(cancellations, 1)
    }

    func testTerminalClipboardOnlyResolvesThePresentedRequest() async throws {
        let terminal = TerminalSession(launchCommand: "exec /bin/sleep 30")
        let window = NSWindow(contentRect: .init(x: -2000, y: -2000, width: 720, height: 520),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let dialogs = WorkspaceDialogs()
        mountWorkspaceDialogs(dialogs, in: window, content: TerminalHostView(session: terminal, isFocused: false))
        window.orderFront(nil)
        window.contentView?.layoutSubtreeIfNeeded()
        defer { dialogs.cancelAll(); terminal.terminate(); window.close() }
        XCTAssertTrue(terminal.surface.window === window)
        var read: [Bool] = []
        var paste: [Bool] = []
        terminal.terminalDidRequestClipboardConfirmation(.init(
            kind: .programRead, contents: "fixture string", resolve: { read.append($0) }
        ))
        terminal.terminalDidRequestClipboardConfirmation(.init(
            kind: .unsafePaste, contents: "synthetic paste", resolve: { paste.append($0) }
        ))
        let readSheet = try await chooseWorkspaceDialog(.cancel, in: window)
        try await chooseWorkspaceDialog(.destructive, in: window, after: readSheet)
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(3))
        while paste.isEmpty, clock.now < deadline { try await Task.sleep(for: .milliseconds(40)) }
        XCTAssertEqual(read, [false])
        XCTAssertEqual(paste, [true])
    }
}

private struct PresentationTypographyProbe: View {
    @Environment(\.font) private var font
    @Environment(\.panelFontScale) private var scale
    let report: (Font?, CGFloat) -> Void

    var body: some View {
        Text("System text").onAppear { report(font, scale) }
    }
}
