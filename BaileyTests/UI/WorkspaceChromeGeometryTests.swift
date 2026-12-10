import AppKit
import SwiftUI
import XCTest
@testable import Bailey

@MainActor
final class WorkspaceChromeGeometryTests: XCTestCase {
    func testRemoteHeaderGeometryFollowsLiveTypographyInEveryConnectionState() throws {
        let header = RemotePaneHeaderView(frame: .zero)
        let lamp = try XCTUnwrap(header.subviews.first)
        let labels = header.subviews.compactMap { $0 as? NSTextField }
        XCTAssertEqual(labels.count, 2)
        header.workingDirectory = "/fixture/long/project/path"
        for scale in [CGFloat(1), 2, 0.75, 1] {
            header.fontScale = scale
            let states: [RemotePaneHeaderState] = [.connecting(destination: "user@host"), .connected(destination: "user@host"), .disconnected(destination: "user@host")]
            for state in states {
                header.apply(state: state)
                header.frame.size = CGSize(width: 320, height: header.fittingSize.height)
                header.layoutSubtreeIfNeeded()
                let connected = state == .connected(destination: "user@host")
                XCTAssertEqual(lamp.isHidden, !connected)
                XCTAssertEqual(labels[0].font?.pointSize ?? 0, 12 * scale, accuracy: 0.1)
                XCTAssertEqual(labels[1].isHidden, !connected)
                if connected {
                    XCTAssertEqual(lamp.frame.width, 6 * scale, accuracy: 0.5)
                    XCTAssertEqual(lamp.frame.height, 6 * scale, accuracy: 0.5)
                }
            }
        }
        header.apply(state: .local)
        XCTAssertTrue(header.isHidden)
    }

    func testWorkspaceErrorBannerFollowsInterfaceFont() {
        let settings = AppSettings.shared
        let previous = settings.panelFontSize
        defer { settings.panelFontSize = previous }
        for compare in [false, true] {
            func height(_ font: Double) -> CGFloat {
                settings.panelFontSize = font
                let host = NSHostingView(rootView: WorkspaceErrorBanner(message: "Could not save", compare: compare ? {} : nil).frame(width: 700))
                return host.fittingSize.height
            }
            let baseline = height(17)
            XCTAssertLessThan(height(8), baseline)
            XCTAssertGreaterThan(height(32), baseline * 1.4)
        }
    }

    func testMountedRemoteHeadingMeasuresCurrentFontAndDirectory() async throws {
        let destination = "user@host"
        let state = RemotePaneHeaderState.connected(destination: destination)
        let directory = "/fixture/long/path/" + String(repeating: "directory/", count: 12)
        let host = NSHostingView(rootView: RemoteHeadingFixture(state: state, directory: directory, scale: 1))
        host.sizingOptions = []
        let window = NSWindow(contentRect: .init(x: -2000, y: -2000, width: 320, height: 220),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        defer { window.contentView = nil; window.close() }
        func heading(_ view: NSView) -> RemotePaneHeaderView? {
            if let heading = view as? RemotePaneHeaderView { return heading }
            return view.subviews.lazy.compactMap(heading).first
        }
        func settle() async throws {
            for _ in 0..<5 {
                host.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                try await Task.sleep(for: .milliseconds(20))
            }
        }
        try await settle()
        let header = try XCTUnwrap(heading(host))
        let standard = header.bounds.height
        XCTAssertGreaterThan(standard, 20)
        let scales: [CGFloat] = [8.0 / 14, 1, 23.0 / 14, 32.0 / 14, 1]
        for scale in scales {
            for width in [CGFloat(120), 320, 720] {
                window.setContentSize(CGSize(width: width, height: 220))
                host.rootView = RemoteHeadingFixture(state: state, directory: directory, scale: scale)
                try await settle()
                XCTAssertTrue(heading(host) === header)
                XCTAssertEqual(header.bounds.height, header.fittingSize.height, accuracy: 1)
                XCTAssertEqual(header.bounds.width, width, accuracy: 1)
                for label in header.subviews.compactMap({ $0 as? NSTextField }) where !label.isHidden {
                    // AppKit constraints align text fields by alignment rect, not frame.
                    let alignment = label.alignmentRect(forFrame: label.frame)
                    XCTAssertTrue(header.bounds.insetBy(dx: -0.5, dy: -0.5).contains(alignment),
                                  "scale=\(scale) width=\(width) alignment=\(alignment) frame=\(label.frame) header=\(header.bounds)")
                    if let cell = label.cell {
                        let title = label.convert(cell.titleRect(forBounds: label.bounds), to: header)
                        XCTAssertTrue(header.bounds.insetBy(dx: -0.5, dy: -0.5).contains(title),
                                      "Actual native text rect \(title) must stay in \(header.bounds)")
                    }
                }
                let connectedHeight = header.bounds.height
                host.rootView = RemoteHeadingFixture(state: state, directory: nil, scale: scale)
                try await settle()
                XCTAssertTrue(heading(host) === header)
                XCTAssertLessThan(header.bounds.height, connectedHeight)
                host.rootView = RemoteHeadingFixture(state: .disconnected(destination: destination), directory: directory, scale: scale)
                try await settle()
                XCTAssertTrue(heading(host) === header)
                XCTAssertLessThan(header.bounds.height, connectedHeight)
            }
        }
        host.rootView = RemoteHeadingFixture(state: state, directory: directory, scale: 1)
        try await settle()
        XCTAssertEqual(header.bounds.height, standard, accuracy: 1)
    }

    func testReadOnlyAndSheetBannerTypographyRemainIndependent() {
        let settings = AppSettings.shared
        let original = settings.panelFontSize
        defer { settings.panelFontSize = original }
        let message = String(repeating: "Remote file is unavailable. ", count: 20)
        let widths: [CGFloat] = [220, 700]
        for width in widths {
            func size(_ font: Double, readOnly: Bool, sheet: Bool) -> CGSize {
                settings.panelFontSize = font
                let host = NSHostingView(rootView: WorkspaceErrorBanner(message: message, isReadOnly: readOnly,
                                                                         scale: sheet ? 1 : nil).frame(width: width))
                return host.fittingSize
            }
            let standard = size(17, readOnly: false, sheet: true)
            let normal = size(17, readOnly: true, sheet: false)
            for font in [8.0, 13, 23, 32] {
                XCTAssertEqual(size(font, readOnly: false, sheet: true), standard)
                let notice = size(font, readOnly: true, sheet: false)
                XCTAssertEqual(notice.width, width, accuracy: 1)
                if font < 17 { XCTAssertLessThan(notice.height, normal.height) }
                else { XCTAssertGreaterThan(notice.height, normal.height) }
            }
        }
    }
}

private struct RemoteHeadingFixture: View {
    let state: RemotePaneHeaderState
    let directory: String?
    let scale: CGFloat

    var body: some View {
        VStack(spacing: 0) {
            RemotePaneHeaderHost(state: state, directory: directory, fontScale: scale)
            Color.clear.frame(maxHeight: .infinity)
        }
    }
}
