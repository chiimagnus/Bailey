import AppKit
import QuartzCore
import SwiftUI
import XCTest
@testable import Bailey

@MainActor
func expectedCompactCSVRowHeight(_ size: CGFloat) -> CGFloat {
    let layout = NSLayoutManager()
    let line = max(layout.defaultLineHeight(for: .monospacedSystemFont(ofSize: size, weight: .regular)),
                   layout.defaultLineHeight(for: .systemFont(ofSize: size, weight: .medium)),
                   layout.defaultLineHeight(for: .monospacedSystemFont(ofSize: size * 10 / 11, weight: .regular)))
    return ceil(line + 4 * size / 11 + 1)
}

@MainActor
final class DelimitedGridInteractionTests: XCTestCase {
    private func nativeHeaderRect(_ logicalColumn: Int, in table: DelimitedNativeTable) throws -> NSRect {
        let column = try XCTUnwrap(table.nativeColumn(for: logicalColumn))
        let index = try XCTUnwrap(table.tableColumns.firstIndex { $0 === column })
        return try XCTUnwrap(table.headerView).headerRect(ofColumn: index)
    }

    func testReadableColumnFitClipsEveryFieldToOneLine() async throws {
        let latin = String(repeating: "AbCd", count: 325)
        let cjk = String(repeating: "中文材料", count: 15)
        let prose = String(repeating: "alpha beta ", count: 12)
        let physicalLines = "one\r\n\r\ntwo\r\n"
        let hidden = String(repeating: "invisible", count: 110)
        let original = "Value,ID\r\n\(latin),1\r\n\(cjk),\"2\r\n\(hidden)\"\r\n\(prose),3\r\n\"\(physicalLines)\",4\r\nend,1\r\n"
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".csv")
        try Data(original.utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let file = FileTab(path: url.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        try await file.waitForText()
        file.autoSaveSuspendedForClose = true
        defer { file.retireContent() }
        let window = NSWindow(contentRect: NSRect(x: -800, y: -800, width: 500, height: 440),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: FileViewerView(file: file, rendersOnlyPreview: true))
        window.contentView = host
        window.orderBack(nil)
        let grid = try await self.grid(in: host, showing: latin)
        let table = grid.table
        let longColumn = try XCTUnwrap(table.nativeColumn(for: 0))
        func fit(_ column: NSTableColumn) throws -> CGFloat {
            let index = try XCTUnwrap(table.tableColumns.firstIndex { $0 === column })
            return grid.tableView(table, sizeToFitWidthOfColumn: index)
        }
        let compact = table.rowHeight
        let reading = try fit(longColumn)
        let label = try XCTUnwrap(table.documentView(atColumn: 0, row: 0, makeIfNecessary: false) as? NSTextField)
        let font = try XCTUnwrap(label.font)
        let measure = max(
            (String(repeating: "0", count: 20) as NSString).size(withAttributes: [.font: font]).width,
            (String(repeating: "田", count: 20) as NSString).size(withAttributes: [.font: font]).width)
        let scale = DelimitedCellLayout.scale(for: font.pointSize)
        XCTAssertEqual(reading, ceil(measure + 8 * scale + 1), accuracy: 1)
        XCTAssertEqual(table.documentColumns[0].width, reading, accuracy: 1, "Initial and explicit fit agree")
        longColumn.width = reading
        host.layoutSubtreeIfNeeded()
        for row in 0..<table.numberOfRows {
            XCTAssertEqual(table.rect(ofRow: row).height, compact, "Long Latin, CJK, prose and explicit line breaks are all single-line")
        }
        let short = try XCTUnwrap(table.nativeColumn(for: 1))
        XCTAssertLessThan(try fit(short), reading / 2, "A hidden continuation must not inflate the fitted width")
        func followingCellPixels(row: Int) throws -> Data {
            let cell = try XCTUnwrap(table.documentView(atColumn: 1, row: row, makeIfNecessary: false) as? NSTextField)
            XCTAssertEqual(cell.stringValue, "1")
            let rect = table.documentCellFrame(atColumn: 1, row: row).insetBy(dx: 1, dy: 1)
            XCTAssertTrue(table.visibleRect.contains(rect))
            let bitmap = try XCTUnwrap(table.bitmapImageRepForCachingDisplay(in: rect))
            table.cacheDisplay(in: rect, to: bitmap)
            let background = bitmap.colorAt(x: 0, y: 0)
            XCTAssertTrue((0..<bitmap.pixelsHigh).contains { y in
                (0..<bitmap.pixelsWide).contains { x in bitmap.colorAt(x: x, y: y) != background }
            }, "The short sibling's actual glyph must be painted")
            return try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        }
        XCTAssertEqual(try followingCellPixels(row: 0), try followingCellPixels(row: 4),
                       "Clipped Latin cannot paint over the same short sibling glyph")
        let manual = reading * 2
        longColumn.width = manual
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(table.documentColumns[0].width, manual, accuracy: 1, "Manual width is not capped")
        window.setContentSize(NSSize(width: 110, height: 440))
        host.layoutSubtreeIfNeeded()
        let available = grid.scrollView.contentView.bounds.width
        XCTAssertLessThan(available, reading)
        XCTAssertLessThanOrEqual(try fit(longColumn), available + 1)
        XCTAssertEqual(table.documentColumns[0].width, manual, accuracy: 1)
        table.onEdit(.init(row: 0, column: 0))
        XCTAssertEqual(try XCTUnwrap(grid.activeEditor).string, latin)
        grid.cancelEditing()
        XCTAssertFalse(file.isDirty)
        XCTAssertEqual(try Data(contentsOf: url), Data(original.utf8))
    }

    func testHorizontalRevealKeepsSingleLineRowGeometryStable() async throws {
        let cjk = String(repeating: "中文材料", count: 20)
        let original = "Index,Details\n" + (0..<50).map { "row\($0),\(cjk)\n" }.joined()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".csv")
        try Data(original.utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let file = FileTab(path: url.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        try await file.waitForText()
        defer { file.retireContent() }
        let window = NSWindow(contentRect: NSRect(x: -800, y: -800, width: 380, height: 300),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: FileViewerView(file: file, rendersOnlyPreview: true))
        window.contentView = host
        window.orderBack(nil)
        let grid = try await self.grid(in: host, showing: "row0")
        let table = grid.table
        XCTAssertEqual(table.rect(ofRow: 0).height, table.rowHeight)
        try XCTUnwrap(table.nativeColumn(for: 0)).width = 680
        table.scrollDocumentColumnToVisible(1)
        host.layoutSubtreeIfNeeded()
        try XCTUnwrap(table.nativeColumn(for: 1)).width = 92
        let clip = grid.scrollView.contentView
        let row = 19
        clip.scroll(to: .zero)
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(table.rect(ofRow: 0).height, table.rowHeight)
        clip.scroll(to: CGPoint(x: 0, y: table.rect(ofRow: row).minY + 3))
        grid.scrollView.reflectScrolledClipView(clip)
        XCTAssertFalse(table.documentColumns(in: clip.bounds).contains(1))
        func assertTopRecord() {
            XCTAssertEqual(table.row(at: clip.bounds.origin), row)
            XCTAssertEqual(clip.bounds.minY - table.rect(ofRow: row).minY, 3, accuracy: 1)
        }
        XCTAssertEqual(table.rect(ofRow: row).height, table.rowHeight)
        assertTopRecord()
        let rowRect = table.rect(ofRow: row)
        let headerHeight = try XCTUnwrap(table.headerView).frame.height
        for _ in 0..<12 {
            for column in [1, 0] {
                table.scrollDocumentColumnToVisible(column)
                host.layoutSubtreeIfNeeded()
                await Task.yield()
                XCTAssertEqual(table.rect(ofRow: row), rowRect, "Horizontal reveal cannot reflow a logical row")
                XCTAssertEqual(table.headerView?.frame.height, headerHeight)
                assertTopRecord()
            }
        }
        XCTAssertFalse(table.documentColumns(in: clip.bounds).contains(1))
        XCTAssertEqual(try Data(contentsOf: url), Data(original.utf8))
    }

    func testLocalCSVPreservesPreparedColumnsAndCoordinates() async throws {
        guard let path = ProcessInfo.processInfo.environment["BAILEY_CSV_REAL_SOURCE"] else {
            throw XCTSkip("Set BAILEY_CSV_REAL_SOURCE for read-only local CSV acceptance")
        }
        let original = try Data(contentsOf: URL(fileURLWithPath: path))
        let copy = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".csv")
        try original.write(to: copy)
        defer { try? FileManager.default.removeItem(at: copy) }
        let file = FileTab(path: copy.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        try await file.waitForText()
        defer { file.retireContent() }
        let parsed = try await file.delimitedSnapshot()
        let snapshot = try XCTUnwrap(parsed)
        let first = try XCTUnwrap(snapshot.index.field(record: 1, column: 0)).value(in: snapshot.source as NSString)
        let window = NSWindow(contentRect: NSRect(x: -800, y: -800, width: 600, height: 400),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: FileViewerView(file: file, rendersOnlyPreview: true))
        window.contentView = host
        window.orderBack(nil)
        let grid = try await self.grid(in: host, showing: first)
        let table = grid.table
        XCTAssertEqual(table.documentColumnCount, 15)
        let gutter = try XCTUnwrap(grid.subviews.first { $0.accessibilityIdentifier() == "bailey.csv.records" })
        let gutterFrame = gutter.frame
        for _ in 0..<3 {
            for column in [14, 0] {
                table.scrollDocumentColumnToVisible(column)
                host.layoutSubtreeIfNeeded()
                XCTAssertEqual(gutter.frame, gutterFrame)
                let cell = try XCTUnwrap(table.documentView(atColumn: column, row: 0, makeIfNecessary: false) as? NSTextField)
                let expected = snapshot.index.field(record: 1, column: column)?.value(
                    in: snapshot.source as NSString, limit: DelimitedTableIndex.displayLimit)
                XCTAssertEqual(cell.stringValue, expected)
                XCTAssertEqual(cell.superview?.convert(cell.frame, to: table).minX ?? -1,
                               table.documentCellFrame(atColumn: column, row: 0).minX, accuracy: 1)
            }
        }
        print("CSV_REAL_COLUMNS logical=\(table.documentColumnCount) cachedNative=\(table.tableColumns.count - 2) records=\(table.numberOfRows)")
        XCTAssertEqual(try Data(contentsOf: copy), original)
    }

    func testNativePreparedAreaContainsRealCSVColumnsBeforeHorizontalScroll() async throws {
        let columns = 256
        let header = (0..<columns).map { "C\($0)" }.joined(separator: ",")
        let row = (0..<columns).map { "value\($0)" }.joined(separator: ",")
        let source = header + "\n" + Array(repeating: row, count: 8).joined(separator: "\n")
        let index = try await DelimitedTableIndex.parse(source, preferred: .comma, selected: .comma)
        let projection = try await DelimitedTablePresentation.evaluate(source: source, index: index, configuration: .init())
        let window = NSWindow(contentRect: NSRect(x: -800, y: -800, width: 540, height: 300),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let grid = DelimitedGrid()
        grid.wantsLayer = true // Match the layer-backed SwiftUI App host.
        window.contentView = grid
        window.orderBack(nil)
        defer { grid.detach() }
        await grid.install(.init(index: index, source: source, requestID: "prepared", documentRevision: "prepared"),
                           presentation: projection)?.value
        grid.layoutSubtreeIfNeeded()
        let table = grid.table
        let viewport = grid.scrollView.contentView.bounds
        func pixels() throws -> Data {
            let rect = table.visibleRect
            let bitmap = try XCTUnwrap(table.bitmapImageRepForCachingDisplay(in: rect))
            table.cacheDisplay(in: rect, to: bitmap)
            return try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        }
        let before = try pixels()
        let requested = viewport.union(viewport.offsetBy(dx: viewport.width * 0.8, dy: 0))
        table.prepareContent(in: requested)
        let prepared = table.preparedContentRect.intersection(requested)
        XCTAssertGreaterThan(prepared.maxX, viewport.maxX + viewport.width / 2,
                             "The native pre-render request must really prepare ahead, not just claim it")
        for column in table.documentColumns(in: prepared) {
            XCTAssertNotNil(table.nativeColumn(for: column), "Prepared content cannot contain blank spacer columns")
            let view = try XCTUnwrap(table.documentView(atColumn: column, row: 0, makeIfNecessary: false) as? NSTextField)
            XCTAssertEqual(view.stringValue, "value\(column)")
            let cell = table.documentCellFrame(atColumn: column, row: 0)
            XCTAssertEqual(view.superview?.convert(view.frame, to: table).minX ?? -1, cell.minX, accuracy: 1)
            let native = try XCTUnwrap(table.nativeColumn(for: column))
            let slot = try XCTUnwrap(table.tableColumns.firstIndex { $0 === native })
            XCTAssertEqual(try XCTUnwrap(table.headerView).headerRect(ofColumn: slot).minX, cell.minX, accuracy: 1)
        }
        XCTAssertEqual(try pixels(), before, "Preparing adjacent columns cannot blank, shift or repaint different visible content")
        let count = table.tableColumns.count
        table.prepareContent(in: table.bounds)
        XCTAssertLessThanOrEqual(table.tableColumns.count, count * 2,
                                 "A whole-document preparation request must remain a bounded horizontal cache")
        let future = table.documentColumnRect(columns - 1)
        table.prepareContent(in: NSRect(x: future.minX, y: 0, width: viewport.width, height: viewport.height))
        XCTAssertNil(table.nativeColumn(for: columns - 1), "Unrelated far preparations cannot create a dense bridge of views")
        XCTAssertLessThanOrEqual(table.preparedContentRect.maxX, viewport.maxX + viewport.width)
        NSAnimationContext.beginGrouping()
        NSAnimationContext.current.duration = 1
        NSAnimationContext.current.allowsImplicitAnimation = true
        defer { NSAnimationContext.endGrouping() }
        let scale = window.backingScaleFactor
        let totalWidth = table.documentColumnRect(columns - 1).maxX
        for x in [viewport.width * 4, viewport.width * 0.8,
                  viewport.width * 17 + 0.23, totalWidth - viewport.width,
                  viewport.width * 0.8 + 0.13, 0] {
            let clip = grid.scrollView.contentView
            clip.scroll(to: NSPoint(x: x, y: clip.bounds.minY))
            grid.scrollView.reflectScrolledClipView(clip)
            grid.layoutSubtreeIfNeeded()
            let current = table.visibleRect
            XCTAssertEqual(clip.bounds.minX * scale, (clip.bounds.minX * scale).rounded(), accuracy: 0.0001)
            XCTAssertEqual(clip.bounds.minX, x, accuracy: 0.5 / scale + 0.0001,
                           "Native scrolling may only align to the nearest backing pixel")
            table.prepareContent(in: current.union(current.offsetBy(dx: current.width * 0.8, dy: 0)))
            XCTAssertEqual(table.bounds.width, totalWidth, accuracy: 0.0001,
                           "Virtual column remapping must preserve the entire document width")
            for column in table.documentColumns(in: table.preparedContentRect) {
                let field = try XCTUnwrap(table.documentView(atColumn: column, row: 0, makeIfNecessary: false) as? NSTextField)
                XCTAssertEqual(field.stringValue, "value\(column)", "Reused columns must not display stale-but-populated values")
                let cell = table.documentCellFrame(atColumn: column, row: 0)
                let frame = try XCTUnwrap(field.superview).convert(field.frame, to: table)
                XCTAssertEqual(frame.minX, cell.minX, accuracy: 0.0001)
                XCTAssertEqual(frame.width, cell.width, accuracy: 0.0001)
                let native = try XCTUnwrap(table.nativeColumn(for: column))
                let slot = try XCTUnwrap(table.tableColumns.firstIndex { $0 === native })
                let header = try XCTUnwrap(table.headerView).headerRect(ofColumn: slot)
                XCTAssertEqual(header.minX, cell.minX, accuracy: 0.0001)
                XCTAssertEqual(header.width, cell.width, accuracy: 0.0001)
                XCTAssertEqual(native.title, "C\(column)")
                CATransaction.flush()
                XCTAssertNil(field.layer?.animation(forKey: "position"), "A remapped identity must not fly in from its previous slot")
                XCTAssertNil(field.layer?.animation(forKey: "bounds"))
            }
        }
    }

    func testNativeReadingFitHonorsManualWidthsWithoutReflow() async throws {
        let short = String(repeating: "中文", count: 7)
        let long = String(repeating: "材料", count: 16)
        let mixed = String(repeating: "alpha beta 中文材料 ", count: 8)
        let original = "Description,ID,Latin\n\(short),1,brief\n\(long),2,tiny\n\(mixed),3,small\n"
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".csv")
        try Data(original.utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let file = FileTab(path: url.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        try await file.waitForText()
        defer { file.retireContent() }
        let window = NSWindow(contentRect: NSRect(x: -800, y: -800, width: 620, height: 560),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: FileViewerView(file: file, rendersOnlyPreview: true))
        window.contentView = host
        window.orderBack(nil)
        let grid = try await self.grid(in: host, showing: short)
        let table = grid.table
        let label = try XCTUnwrap(table.documentView(atColumn: 0, row: 0, makeIfNecessary: true) as? NSTextField)
        let font = try XCTUnwrap(label.font)
        let scale = DelimitedCellLayout.scale(for: font.pointSize)
        let compact = table.rowHeight
        let column = try XCTUnwrap(table.nativeColumn(for: 0))
        let native = try XCTUnwrap(table.tableColumns.firstIndex { $0 === column })
        let reading = grid.tableView(table, sizeToFitWidthOfColumn: native)
        let narrow = ceil((String(repeating: "0", count: 20) as NSString).size(withAttributes: [.font: font]).width + 8 * scale + 1)
        let initial = column.width
        XCTAssertEqual(initial, reading, accuracy: 1, "Initial and divider fit share one native width budget")
        XCTAssertGreaterThan(reading, narrow)
        let latin = try XCTUnwrap(table.nativeColumn(for: 2))
        XCTAssertLessThan(latin.width, narrow / 2, "Short Latin cells are not widened to the long-prose cap")
        XCTAssertEqual(label.bounds.width, table.documentCellFrame(atColumn: 0, row: 0).width, accuracy: 0.5)
        let content = try XCTUnwrap(label.cell).drawingRect(forBounds: label.bounds)
        XCTAssertEqual(content.width, label.bounds.width - 8 * scale, accuracy: 0.5,
                       "Native drawing must leave the shared horizontal padding")
        for width in [narrow, reading, narrow] {
            column.width = width
            host.layoutSubtreeIfNeeded()
            XCTAssertLessThanOrEqual(width, grid.scrollView.contentView.bounds.width)
            for row in 0..<table.numberOfRows {
                XCTAssertEqual(table.rect(ofRow: row).height, compact)
            }
        }
        XCTAssertEqual(table.documentColumns[0].width, narrow, accuracy: 1, "A user-narrowed width is never auto-expanded")
        XCTAssertEqual(try Data(contentsOf: url), Data(original.utf8))
    }

    func testHiddenLastOf4096ColumnsNeverChangesRowHeight() async throws {
        let count = 4096
        let detail = String(repeating: "中文材料", count: 12)
        let header = (0..<count).map { "C\($0)" }.joined(separator: ",")
        let line = Array(repeating: "x", count: count - 1).joined(separator: ",") + "," + detail
        let original = header + "\n" + Array(repeating: line, count: 6).joined(separator: "\n")
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".csv")
        try Data(original.utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let file = FileTab(path: url.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        try await file.waitForText()
        defer { file.retireContent() }
        let window = NSWindow(contentRect: NSRect(x: -800, y: -800, width: 540, height: 300),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: FileViewerView(file: file, rendersOnlyPreview: true))
        window.contentView = host
        window.orderBack(nil)
        let grid = try await self.grid(in: host, showing: "x", timeout: .seconds(20))
        let table = grid.table
        XCTAssertNil(table.nativeColumn(for: count - 1))
        let height = table.rowHeight
        XCTAssertEqual(table.rect(ofRow: 0).height, height)
        for _ in 0..<4 {
            for column in [count - 1, 0] {
                table.scrollDocumentColumnToVisible(column)
                host.layoutSubtreeIfNeeded()
                await Task.yield()
                XCTAssertEqual(table.rect(ofRow: 0).height, height)
                let viewport = table.visibleRect
                let budget = table.documentColumns(in: viewport.insetBy(dx: -viewport.width, dy: 0)).count + 4
                XCTAssertLessThanOrEqual(table.tableColumns.count, budget,
                                        "Native overdraw stays within the neighboring viewport budget, never the whole file")
            }
        }
        table.scrollDocumentColumnToVisible(count - 1)
        let wider = table.documentColumns[count - 1].width * 1.5
        try XCTUnwrap(table.nativeColumn(for: count - 1)).width = 60
        try XCTUnwrap(table.nativeColumn(for: count - 1)).width = wider
        table.scrollDocumentColumnToVisible(0)
        XCTAssertEqual(table.rect(ofRow: 0).height, height)
        table.scrollDocumentColumnToVisible(count - 1)
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(table.rect(ofRow: 0).height, height, "Column resizing cannot change vertical geometry")
        let field = try XCTUnwrap(table.documentView(atColumn: count - 1, row: 0, makeIfNecessary: true) as? NSTextField)
        XCTAssertEqual(field.stringValue, detail, "The last column must actually mount and bind its own text")
        grid.detach()
        XCTAssertEqual(table.numberOfRows, 0, "A closed projection is cleared immediately")
        XCTAssertEqual(try Data(contentsOf: url), Data(original.utf8))
    }

    func testHeaderDropKeepsNativeColumnsStillAndCancelsOrCommitsOnlyOnRelease() async throws {
        let original = (0..<20).map { "C\($0)" }.joined(separator: ",") + "\n"
            + (0..<20).map { "v\($0)" }.joined(separator: ",") + "\n"
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".csv")
        try Data(original.utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let file = FileTab(path: url.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        try await file.waitForText()
        file.autoSaveSuspendedForClose = true
        defer { file.retireContent() }
        let window = NSWindow(contentRect: NSRect(x: -800, y: -800, width: 300, height: 200),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: FileViewerView(file: file, rendersOnlyPreview: true))
        window.contentView = host
        window.orderBack(nil)
        let grid = try await self.grid(in: host, showing: "v0")
        let table = grid.table
        let header = try XCTUnwrap(table.headerView)
        let ids = table.documentColumns.map(\.title)
        XCTAssertEqual(ids.count, 20)
        func event(_ type: NSEvent.EventType, at point: CGPoint, modifiers: NSEvent.ModifierFlags = []) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: modifiers,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1))
        }
        func point(_ column: Int, fraction: CGFloat = 0.5) throws -> CGPoint {
            let rect = try nativeHeaderRect(column, in: table)
            return header.convert(CGPoint(x: rect.minX + rect.width * fraction, y: rect.midY), to: nil)
        }
        func assertStill() {
            XCTAssertFalse(table.allowsColumnReordering)
            XCTAssertEqual(table.documentColumns.map(\.title), ids)
            XCTAssertNil(file.delimitedEditTask)
            XCTAssertEqual(file.text, original)
        }
        func gesture(from start: CGPoint, to target: CGPoint, cancel: Bool, hold: Bool = false,
                     modifiers: NSEvent.ModifierFlags = []) throws {
            let down = try event(.leftMouseDown, at: start, modifiers: modifiers)
            var tick = 0
            let timer = Timer(timeInterval: 0.02, repeats: true) { timer in
                let done = MainActor.assumeIsolated {
                    tick += 1
                    assertStill()
                    if tick == 1 {
                        if let drag = try? event(.leftMouseDragged, at: target, modifiers: modifiers) {
                            NSApp.postEvent(drag, atStart: false)
                        }
                        return false
                    }
                    if hold && tick < 12 { return false }
                    if cancel {
                        if let escape = NSEvent.keyEvent(with: .keyDown, location: target, modifierFlags: [],
                            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                            context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
                            isARepeat: false, keyCode: 53) {
                            NSApp.postEvent(escape, atStart: false)
                        }
                    } else if let up = try? event(.leftMouseUp, at: target, modifiers: modifiers) {
                        NSApp.postEvent(up, atStart: false)
                    }
                    return true
                }
                if done { timer.invalidate() }
            }
            RunLoop.main.add(timer, forMode: .eventTracking)
            header.mouseDown(with: down)
            timer.invalidate()
            XCTAssertGreaterThan(tick, 1)
        }
        try gesture(from: point(0), to: point(3, fraction: 0.85), cancel: true)
        assertStill()
        let third = try point(3)
        let outside = CGPoint(x: third.x, y: third.y - 50)
        try gesture(from: point(0), to: outside, cancel: false)
        assertStill()
        try gesture(from: point(0), to: point(0), cancel: false)
        assertStill()
        XCTAssertEqual(table.wholeColumns, IndexSet(integer: 0))
        try gesture(from: point(2), to: point(2), cancel: false, modifiers: .shift)
        assertStill()
        XCTAssertEqual(table.wholeColumns, IndexSet(integersIn: 0..<3))
        let edge = header.convert(CGPoint(x: header.visibleRect.maxX - 2, y: header.visibleRect.midY), to: nil)
        let previousX = grid.scrollView.contentView.bounds.minX
        try gesture(from: point(0), to: edge, cancel: true, hold: true)
        assertStill()
        XCTAssertGreaterThan(grid.scrollView.contentView.bounds.minX, previousX)
        grid.scrollView.contentView.scroll(to: .zero)
        grid.scrollView.reflectScrolledClipView(grid.scrollView.contentView)
        host.layoutSubtreeIfNeeded()
        try gesture(from: point(0), to: point(3, fraction: 0.85), cancel: false)
        XCTAssertEqual(table.documentColumns.map(\.title), ids)
        let task = try XCTUnwrap(file.delimitedEditTask)
        let accepted = await task.value
        XCTAssertTrue(accepted)
        let expectedOrder = [1, 2, 3, 0] + Array(4..<20)
        let expected = expectedOrder.map { "C\($0)" }.joined(separator: ",") + "\n"
            + expectedOrder.map { "v\($0)" }.joined(separator: ",") + "\n"
        XCTAssertEqual(file.text, expected)
        await file.save()
        XCTAssertEqual(try Data(contentsOf: url), Data(expected.utf8))
        file.documentUndoManager.undo()
        XCTAssertEqual(file.text, original)
        XCTAssertFalse(file.documentUndoManager.canUndo)
    }

    func testWideColumnDragCommitsExactBytesInNormalNativeViewport() async throws {
        let columns = 4096, rows = 200
        func document(order: [Int]) -> String {
            order.map { "C\($0)" }.joined(separator: ",") + "\r\n"
                + (0..<rows).map { row in
                    order.map { "\(1000 + row):\(10000 + $0)" }.joined(separator: ",")
                }.joined(separator: "\r\n")
        }
        let original = document(order: Array(0..<columns))
        let expected = document(order: [1, 0] + Array(2..<columns))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".csv")
        try Data(original.utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let file = FileTab(path: url.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        try await file.waitForText()
        file.autoSaveSuspendedForClose = true
        defer { file.retireContent() }
        let window = NSWindow(contentRect: NSRect(x: -800, y: -800, width: 800, height: 500),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: FileViewerView(file: file, rendersOnlyPreview: true))
        window.contentView = host
        window.orderBack(nil)
        defer { window.contentView = nil }
        let started = ContinuousClock.now
        var lastTurn = started
        var longestTurn: Duration = .zero
        let heartbeat = Timer(timeInterval: 0.01, repeats: true) { _ in
            MainActor.assumeIsolated {
                let now = ContinuousClock.now
                longestTurn = max(longestTurn, lastTurn.duration(to: now))
                lastTurn = now
            }
        }
        RunLoop.main.add(heartbeat, forMode: .common)
        defer { heartbeat.invalidate() }
        let grid = try await self.grid(in: host, showing: "1000:10000", timeout: .seconds(30))
        host.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        heartbeat.invalidate()
        longestTurn = max(longestTurn, lastTurn.duration(to: .now))
        print("CSV_COLD_VISIBLE|elapsed=\(started.duration(to: .now))|longestTurn=\(longestTurn)")
        XCTAssertLessThan(longestTurn, .milliseconds(250),
                          "A complete first viewport must not introduce a new, uninterruptible main-thread layout")
        let table = grid.table
        XCTAssertEqual(table.documentColumnCount, columns)
        XCTAssertLessThan(table.numberOfColumns, 64, "AppKit must receive only viewport columns and spacing")
        XCTAssertEqual(table.numberOfRows, rows)
        XCTAssertGreaterThan(table.visibleRect.height, 180)
        XCTAssertTrue(file.canEditDelimited(try XCTUnwrap(file.delimitedTable.parsed)))
        let header = try XCTUnwrap(table.headerView)
        func point(_ column: Int, fraction: CGFloat) throws -> CGPoint {
            let rect = try nativeHeaderRect(column, in: table)
            return header.convert(CGPoint(x: rect.minX + rect.width * fraction, y: rect.midY), to: nil)
        }
        func event(_ type: NSEvent.EventType, at point: CGPoint) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1))
        }
        let start = try point(0, fraction: 0.5), target = try point(1, fraction: 0.85)
        var ticks = 0
        let timer = Timer(timeInterval: 0.02, repeats: true) { timer in
            let done = MainActor.assumeIsolated {
                ticks += 1
                XCTAssertNil(file.delimitedEditTask)
                XCTAssertEqual(table.documentColumns.first?.title, "C0")
                if let mouse = try? event(ticks == 1 ? .leftMouseDragged : .leftMouseUp, at: target) {
                    NSApp.postEvent(mouse, atStart: false)
                }
                return ticks == 2
            }
            if done { timer.invalidate() }
        }
        RunLoop.main.add(timer, forMode: .eventTracking)
        header.mouseDown(with: try event(.leftMouseDown, at: start))
        timer.invalidate()
        XCTAssertEqual(ticks, 2)
        XCTAssertTrue(window.firstResponder === table)
        let edit = try XCTUnwrap(file.delimitedEditTask)
        let accepted = await edit.value
        XCTAssertTrue(accepted)
        XCTAssertTrue(file.text == expected)
        await file.save()
        XCTAssertTrue(try Data(contentsOf: url) == Data(expected.utf8))

        func performDocumentAction(_ action: String) throws {
            let actual = try XCTUnwrap(window.firstResponder)
            let responder = try XCTUnwrap(actual as? DelimitedNativeTable,
                "\(action) would go to \(type(of: actual)), not the visible table")
            XCTAssertTrue(responder === table)
            let selector = NSSelectorFromString(action)
            XCTAssertTrue(table.validateMenuItem(NSMenuItem(title: action, action: selector, keyEquivalent: "")))
            XCTAssertTrue(responder.tryToPerform(selector, with: nil))
        }

        let movedGrid = try await self.grid(in: host, showing: "1000:10001")
        XCTAssertTrue(movedGrid === grid)
        XCTAssertTrue(file.documentUndoManager.canUndo)
        try performDocumentAction("undo:")
        XCTAssertTrue(file.text == original)
        await file.save()
        XCTAssertTrue(try Data(contentsOf: url) == Data(original.utf8))

        let restoredGrid = try await self.grid(in: host, showing: "1000:10000")
        XCTAssertTrue(restoredGrid === grid)
        XCTAssertTrue(file.documentUndoManager.canRedo)
        try performDocumentAction("redo:")
        XCTAssertTrue(file.text == expected)
        await file.save()
        XCTAssertTrue(try Data(contentsOf: url) == Data(expected.utf8))
    }

    func testWideFileViewportRetainsEditingAndExactBytesAcrossScrollingAndResize() async throws {
        let columns = 4096, rows = 200
        let heading = (0..<columns).map { String($0 % 10) }.joined(separator: ",")
        let line = heading + "\r\n"
        let last = "0," + (1..<(columns - 1)).map { String($0 % 10) }.joined(separator: ",") + ",\"last\"\r\n"
        let original = String(repeating: line, count: rows) + last
        let expected = String(repeating: line, count: rows) + last.replacingOccurrences(of: "\"last\"", with: "\"中文,末列\"")
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".csv")
        try Data(original.utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let file = FileTab(path: url.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        try await file.waitForText()
        file.autoSaveSuspendedForClose = true
        defer { file.retireContent() }
        let window = NSWindow(contentRect: NSRect(x: -800, y: -800, width: 800, height: 500),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: FileViewerView(file: file, rendersOnlyPreview: true))
        window.contentView = host
        window.orderBack(nil)
        defer { window.contentView = nil }
        let started = ContinuousClock.now
        let grid = try await self.grid(in: host, showing: "0", timeout: .seconds(30))
        print("CSV_WIDE_FILE_OPEN \(started.duration(to: .now))")
        let table = grid.table
        let snapshot = try XCTUnwrap(file.delimitedTable.parsed)
        XCTAssertTrue(file.canEditDelimited(snapshot))
        XCTAssertEqual(table.numberOfRows, rows)
        XCTAssertEqual(table.documentColumnCount, columns)
        func assertSparse() {
            var cells = 0, realizedRows = 0
            table.enumerateAvailableRowViews { row, _ in
                realizedRows += 1
                cells += row.subviews.filter { $0 is NSTextField }.count
            }
            let viewport = table.visibleRect
            let preparationLimit = viewport.insetBy(dx: -viewport.width, dy: 0).intersection(table.bounds)
            let maximumColumns = table.documentColumns(in: preparationLimit).count + 2
            XCTAssertLessThanOrEqual(table.tableColumns.count, maximumColumns + 2, "Only adjacent preparation columns and two spacers may be attached")
            XCTAssertLessThanOrEqual(cells, realizedRows * maximumColumns)
        }
        let target = DelimitedTablePresentation.Cell(row: rows - 1, column: columns - 1)
        let beforeEnd = DelimitedTablePresentation.Cell(row: target.row, column: target.column - 1)
        XCTAssertNil(table.documentView(atColumn: target.column, row: target.row, makeIfNecessary: false))
        table.select(beforeEnd, reveal: true)
        let right = String(UnicodeScalar(NSRightArrowFunctionKey)!)
        let key = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: right,
            charactersIgnoringModifiers: right, isARepeat: false, keyCode: 124))
        table.keyDown(with: key)
        XCTAssertEqual(table.selection.caret, target)
        table.select(.init(row: target.row, column: 0), reveal: true)
        XCTAssertNil(table.nativeColumn(for: target.column))
        file.delimitedTable.presentFind()
        file.delimitedTable.query = "last"
        let finding = ContinuousClock.now.advanced(by: .seconds(10))
        repeat {
            host.layoutSubtreeIfNeeded()
            if table.selection.caret == target { break }
            try await Task.sleep(for: .milliseconds(10))
        } while ContinuousClock.now < finding
        XCTAssertEqual(table.selection.caret, target, "Find must reveal a field whose native column was not mounted")
        file.delimitedTable.dismissFind()
        host.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        XCTAssertEqual((table.documentView(atColumn: target.column, row: target.row, makeIfNecessary: false) as? NSTextField)?.stringValue, "last")
        assertSparse()
        try XCTUnwrap(table.nativeColumn(for: target.column)).width = 137
        let manualWidth = try XCTUnwrap(file.delimitedTable.columnWidths[target.column])
        table.onEdit(target)
        let editor = try XCTUnwrap(grid.activeEditor)
        XCTAssertEqual(editor.string, "last")
        editor.setMarkedText("zhong", selectedRange: NSRange(location: 5, length: 0),
                             replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
        let clip = grid.scrollView.contentView
        let verticalOrigin = clip.bounds.minY
        clip.scroll(to: NSPoint(x: 0, y: verticalOrigin))
        grid.scrollView.reflectScrolledClipView(clip)
        host.layoutSubtreeIfNeeded()
        XCTAssertFalse(table.nativeColumn(for: target.column) != nil)
        XCTAssertTrue(editor.hasMarkedText())
        XCTAssertTrue(grid.activeEditor === editor)
        XCTAssertTrue(window.firstResponder === editor)
        table.scrollDocumentColumnToVisible(target.column)
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(clip.bounds.minY, verticalOrigin, accuracy: 1,
                       "Moving only between columns must not move the current record out of view")
        XCTAssertTrue(table.documentCellFrame(atColumn: target.column, row: target.row).intersects(table.visibleRect))
        XCTAssertNotNil(table.nativeColumn(for: target.column))
        editor.insertText("中文,末列", replacementRange: NSRange(location: NSNotFound, length: 0))
        let settings = AppSettings.shared
        let oldSize = settings.tableFontSize
        defer { settings.setFontSize(oldSize, for: .table) }
        let newSize = oldSize == 14 ? 16.0 : 14.0
        let resizing = ContinuousClock.now
        settings.setFontSize(newSize, for: .table)
        let deadline = resizing.advanced(by: .seconds(5))
        while (table.documentView(atColumn: target.column, row: target.row, makeIfNecessary: false) as? NSTextField)?
            .font?.pointSize != CGFloat(newSize), ContinuousClock.now < deadline {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(10))
        }
        print("CSV_WIDE_FILE_FONT \(resizing.duration(to: .now))")
        XCTAssertEqual((table.documentView(atColumn: target.column, row: target.row, makeIfNecessary: false) as? NSTextField)?
                       .font?.pointSize, CGFloat(newSize))
        XCTAssertEqual(table.documentColumns[target.column].width,
                       manualWidth * DelimitedCellLayout.scale(for: CGFloat(newSize)), accuracy: 1)
        window.setContentSize(NSSize(width: 900, height: 600))
        host.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        XCTAssertTrue(grid.activeEditor === editor)
        XCTAssertEqual(editor.string, "中文,末列")
        assertSparse()
        editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        let write = try XCTUnwrap(file.delimitedEditTask)
        let accepted = await write.value
        XCTAssertTrue(accepted)
        XCTAssertEqual(file.text, expected)
        await file.save()
        XCTAssertEqual(try Data(contentsOf: url), Data(expected.utf8))
        file.documentUndoManager.undo()
        XCTAssertEqual(file.text, original)
        await file.save()
        XCTAssertEqual(try Data(contentsOf: url), Data(original.utf8))
        file.documentUndoManager.redo()
        XCTAssertEqual(file.text, expected)
        await file.save()
        XCTAssertEqual(try Data(contentsOf: url), Data(expected.utf8))
    }

    func testLiveTableFontResizePreservesGridProjectionSelectionAndDraft() async throws {
        let original = "Name,Value,Note,材料,加载方式,备注\r\n"
            + "Alpha,old,one,天然页岩,SHPB 单轴动态压缩,baseline\n"
            + "Beta,2,two,泥页岩,循环冲击,á😀\n"
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".csv")
        try Data(original.utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let file = FileTab(path: url.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        try await file.waitForText()
        file.autoSaveSuspendedForClose = true
        defer { file.retireContent() }
        let settings = AppSettings.shared
        let oldSize = settings.tableFontSize
        defer { settings.setFontSize(oldSize, for: .table) }
        settings.setFontSize(11, for: .table)
        let window = NSWindow(contentRect: NSRect(x: -800, y: -800, width: 600, height: 300),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: FileViewerView(file: file))
        window.contentView = host
        window.orderBack(nil)
        let grid = try await self.grid(in: host, showing: "Alpha")
        let table = grid.table
        let first = try XCTUnwrap(table.documentView(atColumn: 0, row: 0, makeIfNecessary: true) as? NSTextField)
        XCTAssertEqual(first.font?.pointSize, 11)
        XCTAssertTrue((17...21).contains(table.rowHeight), "Default rows must be compact but not clip the font")
        func assertFits(_ field: NSTextField, size: CGFloat) throws {
            let cell = try XCTUnwrap(field.cell)
            let font = try XCTUnwrap(field.font)
            let intrinsicText = (field.stringValue as NSString).size(withAttributes: [.font: font])
            let rect = cell.drawingRect(forBounds: field.bounds)
            XCTAssertEqual(rect.minX - field.bounds.minX, 4 * size / 11, accuracy: 0.5)
            XCTAssertEqual(field.bounds.maxX - rect.maxX, 4 * size / 11, accuracy: 0.5)
            XCTAssertGreaterThanOrEqual(rect.width + 1, intrinsicText.width, field.stringValue)
            XCTAssertGreaterThanOrEqual(rect.height + 1, intrinsicText.height, field.stringValue)
        }
        for row in 0..<table.numberOfRows {
            for column in 0..<table.documentColumnCount {
                let field = try XCTUnwrap(table.documentView(atColumn: column, row: row, makeIfNecessary: true) as? NSTextField)
                try assertFits(field, size: 11)
            }
        }
        XCTAssertEqual(table.rowHeight, expectedCompactCSVRowHeight(11))
        let width = table.documentColumns[0].width
        let contentWidth = ("Alpha" as NSString).size(withAttributes: [.font: NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)]).width
        XCTAssertEqual(width, ceil(contentWidth + 9))
        table.select(.init(row: 0, column: 0))
        table.select(.init(row: 1, column: 1), extending: true)
        let selection = table.selection
        let revision = file.textPreviewRequestID
        let parsed = file.delimitedTable.parsed?.requestID
        func resize(_ size: Double) async throws {
            settings.setFontSize(size, for: .table)
            let deadline = ContinuousClock.now.advanced(by: .seconds(3))
            while ContinuousClock.now < deadline {
                host.layoutSubtreeIfNeeded()
                if let field = table.documentView(atColumn: 0, row: 0, makeIfNecessary: false) as? NSTextField,
                   field.font?.pointSize == CGFloat(size) { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            let field = try XCTUnwrap(table.documentView(atColumn: 0, row: 0, makeIfNecessary: true) as? NSTextField)
            XCTAssertEqual(field.font?.pointSize, CGFloat(size))
            let scale = CGFloat(size / 11)
            XCTAssertEqual(table.rowHeight, expectedCompactCSVRowHeight(CGFloat(size)))
            let expectedWidth = ("Alpha" as NSString).size(withAttributes: [.font: NSFont.monospacedSystemFont(ofSize: CGFloat(size), weight: .regular)]).width
            XCTAssertEqual(table.documentColumns[0].width, ceil(expectedWidth + 8 * scale + 1))
            try assertFits(field, size: CGFloat(size))
            XCTAssertTrue(file.delimitedTable.grid === grid)
            XCTAssertTrue(grid.table === table)
            XCTAssertEqual(file.textPreviewRequestID, revision)
            XCTAssertEqual(file.delimitedTable.parsed?.requestID, parsed)
            XCTAssertEqual(file.text, original)
            XCTAssertFalse(file.documentUndoManager.canUndo)
        }
        for size in [18.0, 8, 32, 11] {
            try await resize(size)
            XCTAssertEqual(table.selection, selection)
        }
        XCTAssertTrue(window.makeFirstResponder(table))
        table.onEdit(.init(row: 0, column: 1))
        let editor = try XCTUnwrap(grid.activeEditor)
        let overlay = try XCTUnwrap(editor.enclosingScrollView)
        XCTAssertTrue(overlay.superview === grid)
        XCTAssertEqual(editor.textContainer?.lineFragmentPadding, 0)
        XCTAssertEqual(editor.textContainerInset, NSSize(width: 4, height: 2))
        let cellRect = grid.convert(table.documentCellFrame(atColumn: 1, row: 0), from: table)
        XCTAssertEqual(overlay.frame.minX, cellRect.minX, accuracy: 1)
        XCTAssertEqual(overlay.frame.maxY, cellRect.maxY, accuracy: 1)
        editor.setMarkedText("zhong", selectedRange: NSRange(location: 5, length: 0),
                             replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
        XCTAssertTrue(editor.hasMarkedText())
        try await resize(20)
        XCTAssertTrue(editor.hasMarkedText())
        XCTAssertTrue(window.firstResponder === editor)
        XCTAssertTrue(file.hasPendingDelimitedEdit)
        editor.insertText("中文", replacementRange: NSRange(location: NSNotFound, length: 0))
        editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        await file.save()
        XCTAssertEqual(try Data(contentsOf: url), Data(original.replacingOccurrences(of: "old", with: "中文").utf8))
        file.documentUndoManager.undo()
        XCTAssertEqual(file.text, original)
    }

    func testSingleLineRowsAndExpandingInlineEditorRetainPhysicalFields() async throws {
        let original = "编号,\"文本\r\n完整表头\",值\r\n001,含\tTab 字段,1\n002,\"包含\r\n换行\",=1+1\r\n003,中文🛰️11,11131\n004,包含,0\r\n"
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".csv")
        try Data(original.utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let file = FileTab(path: url.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        try await file.waitForText()
        file.autoSaveSuspendedForClose = true
        defer { file.retireContent() }
        let window = NSWindow(contentRect: NSRect(x: -800, y: -800, width: 650, height: 250),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: FileViewerView(file: file, rendersOnlyPreview: true))
        window.contentView = host
        window.orderBack(nil)
        let grid = try await self.grid(in: host, showing: "001")
        let table = grid.table
        XCTAssertEqual(table.rect(ofRow: 0).height, table.rowHeight)
        XCTAssertEqual(table.rect(ofRow: 1).height, table.rowHeight, "An embedded CRLF does not grow a displayed row")
        XCTAssertEqual(table.rect(ofRow: 2).height, table.rowHeight)
        XCTAssertEqual(table.headerView?.frame.height, table.rowHeight, "A multiline title is also single-line")
        func textPixels(row: Int) throws -> Data {
            let rect = table.documentCellFrame(atColumn: 1, row: row).insetBy(dx: 1, dy: 1)
            XCTAssertTrue(table.visibleRect.contains(rect))
            let bitmap = try XCTUnwrap(table.bitmapImageRepForCachingDisplay(in: rect))
            table.cacheDisplay(in: rect, to: bitmap)
            let background = bitmap.colorAt(x: 0, y: 0)
            XCTAssertTrue((0..<bitmap.pixelsHigh).contains { y in
                (0..<bitmap.pixelsWide).contains { x in bitmap.colorAt(x: x, y: y) != background }
            }, "The visible first line must not render blank")
            return try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        }
        XCTAssertEqual(try textPixels(row: 1), try textPixels(row: 3),
                       "An embedded continuation must not change the first-line pixels")
        let multiline = try XCTUnwrap(table.documentView(atColumn: 1, row: 1, makeIfNecessary: true) as? NSTextField)
        XCTAssertEqual(multiline.stringValue, "包含\r\n换行")
        table.onEdit(.init(row: 1, column: 1))
        XCTAssertEqual(try XCTUnwrap(grid.activeEditor).string, "包含\r\n换行")
        grid.cancelEditing()
        let widths = table.documentColumns.map(\.width)
        table.onEdit(.init(row: 0, column: 0))
        let editor = try XCTUnwrap(grid.activeEditor)
        let overlay = try XCTUnwrap(editor.enclosingScrollView)
        let initial = overlay.frame
        let replacement = "编号" + String(repeating: "extended ", count: 8)
        editor.insertText(replacement, replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
        XCTAssertGreaterThan(overlay.frame.width, initial.width)
        XCTAssertEqual(overlay.frame.minX, initial.minX, accuracy: 1)
        XCTAssertEqual(overlay.frame.maxY, initial.maxY, accuracy: 1)
        XCTAssertTrue(grid.bounds.contains(overlay.frame))
        XCTAssertEqual(table.documentColumns.map(\.width), widths)
        editor.doCommand(by: #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)))
        editor.insertText("第二行", replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertGreaterThan(overlay.frame.height, initial.height)
        XCTAssertTrue(editor.window === window)
        XCTAssertTrue(grid.activeEditor === editor)
        XCTAssertEqual(file.text, original)
        editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        XCTAssertNil(grid.activeEditor)
        await file.save()
        let expected = original.replacingOccurrences(of: "001,", with: "\"\(replacement)\n第二行\",")
        XCTAssertEqual(try Data(contentsOf: url), Data(expected.utf8))
        file.documentUndoManager.undo()
        XCTAssertEqual(file.text, original)
    }

    func testPreviewModeTransitionDoesNotSplitOrUnmountMarkedCSVInput() async throws {
        let original = "Name,Value\r\nItem,old\n"
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".csv")
        try Data(original.utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let project = Project(customDirectory: url.deletingLastPathComponent().path, layout: .init())
        project.openLocalFile(url.path)
        let tab = try XCTUnwrap(project.tabs.first)
        guard case .file(let file) = tab.content else { return XCTFail("Expected CSV file") }
        try await file.waitForText()
        file.autoSaveSuspendedForClose = true
        defer { file.retireContent() }
        let window = NSWindow(contentRect: NSRect(x: -800, y: -800, width: 500, height: 260),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: FileViewerView(file: file))
        window.contentView = host
        window.orderBack(nil)

        let storage = file.nativeTextStorage
        let grid = try await self.grid(in: host, showing: "Item")
        XCTAssertTrue(window.makeFirstResponder(grid.table))
        grid.table.onEdit(.init(row: 0, column: 1))
        let editor = try XCTUnwrap(grid.activeEditor)
        editor.setMarkedText("zhong", selectedRange: NSRange(location: 5, length: 0),
                             replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
        XCTAssertTrue(editor.hasMarkedText())
        XCTAssertTrue(file.hasPendingDelimitedEdit)

        project.setFilePreviewMode(.sideBySide, for: tab)
        XCTAssertEqual(project.filePreviewMode(for: tab), .preview)
        XCTAssertNil(project.dock.group(containing: .filePreview(tab.id)))
        XCTAssertTrue(file.showsFilePreview)
        XCTAssertTrue(editor.hasMarkedText())
        XCTAssertTrue(window.firstResponder === editor)
        XCTAssertEqual(file.text, original)
        XCTAssertEqual(try Data(contentsOf: url), Data(original.utf8))

        editor.insertText("中文", replacementRange: NSRange(location: NSNotFound, length: 0))
        editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        await file.save()
        XCTAssertEqual(try Data(contentsOf: url), Data("Name,Value\r\nItem,中文\n".utf8))
        project.setFilePreviewMode(.sideBySide, for: tab)
        XCTAssertEqual(project.filePreviewMode(for: tab), .sideBySide)
        XCTAssertFalse(file.showsFilePreview)
        XCTAssertNotNil(project.dock.group(containing: .filePreview(tab.id)))
        XCTAssertTrue(file.nativeTextStorage === storage)
        XCTAssertEqual(project.tabs.count, 1)

        host.rootView = FileViewerView(file: file, rendersOnlyPreview: true)
        let companion = try await self.grid(in: host, showing: "Item")
        XCTAssertTrue(window.makeFirstResponder(companion.table))
        companion.table.onEdit(.init(row: 0, column: 1))
        let secondEditor = try XCTUnwrap(companion.activeEditor)
        secondEditor.setMarkedText("xin", selectedRange: NSRange(location: 3, length: 0),
                                  replacementRange: NSRange(location: 0, length: secondEditor.string.utf16.count))
        XCTAssertTrue(secondEditor.hasMarkedText())
        project.setFilePreviewMode(.source, for: tab)
        XCTAssertEqual(project.filePreviewMode(for: tab), .sideBySide)
        XCTAssertNotNil(project.dock.group(containing: .filePreview(tab.id)))
        XCTAssertTrue(secondEditor.hasMarkedText())

        project.closePanels([.filePreview(tab.id)])
        XCTAssertEqual(project.filePreviewMode(for: tab), .sideBySide)
        XCTAssertNotNil(project.dock.group(containing: .filePreview(tab.id)))
        XCTAssertTrue(secondEditor.hasMarkedText())
        XCTAssertTrue(window.firstResponder === secondEditor)
        XCTAssertEqual(try Data(contentsOf: url), Data("Name,Value\r\nItem,中文\n".utf8))

        secondEditor.insertText("新", replacementRange: NSRange(location: NSNotFound, length: 0))
        secondEditor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        await file.save()
        XCTAssertEqual(try Data(contentsOf: url), Data("Name,Value\r\nItem,新\n".utf8))
        let previewGroup = try XCTUnwrap(project.dock.group(containing: .filePreview(tab.id)))
        project.closePanels([.filePreview(tab.id)])
        XCTAssertEqual(project.filePreviewMode(for: tab), .source)
        XCTAssertNil(project.dock.group(containing: .filePreview(tab.id)))
        let blank = try XCTUnwrap(project.tabs.first(where: { $0.content.isBlank }))
        XCTAssertEqual(project.dock.root.group(id: previewGroup.id)?.items, [.tab(blank.id)])
        XCTAssertTrue(file.nativeTextStorage === storage)
        file.documentUndoManager.undo()
        XCTAssertEqual(file.text, "Name,Value\r\nItem,中文\n")
        await file.save()
        XCTAssertEqual(try Data(contentsOf: url), Data("Name,Value\r\nItem,中文\n".utf8))
    }

    func testOpeningWideTableLetsQueuedTabSwitchAndCloseRetireTheNativeInstall() async throws {
        let fixtures: [(columns: Int, suffix: String, delimiter: String, separator: DelimitedTableIndex.Separator)] =
            [(512, "csv", ",", .comma), (512, "tsv", "\t", .tab), (4096, "csv", ",", .comma)]
        for (columns, suffix, delimiter, separator) in fixtures {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            let url = directory.appendingPathComponent("wide.\(suffix)")
            let neighborURL = directory.appendingPathComponent("neighbor.txt")
            let rows = 200
            let original = (0..<columns).map { "Column \($0)" }.joined(separator: delimiter) + "\r\n"
                + (0..<rows).map { row in
                    (0..<columns).map { "\(1000 + row):\(10000 + $0)" }.joined(separator: delimiter) + "\r\n"
                }.joined()
            let bytes = Data(original.utf8)
            try bytes.write(to: url)
            try Data("Keep working here.".utf8).write(to: neighborURL)
            let project = Project(customDirectory: directory.path, layout: .init())
            project.openLocalFile(neighborURL.path)
            let neighbor = try XCTUnwrap(project.selectedTab)
            project.openLocalFile(url.path)
            let wide = try XCTUnwrap(project.selectedTab)
            guard case .file(let file) = wide.content else { return XCTFail("Expected CSV file") }
            defer { project.terminateAll() }
            try await file.waitForText()
            let snapshot = try await file.delimitedSnapshot()
            let current = try XCTUnwrap(snapshot)
            let display = try await DelimitedTablePresentation.evaluate(
                source: current.source, index: current.index, configuration: .init()
            )
            XCTAssertEqual(display.rows.count, rows)
            XCTAssertEqual(current.index.columnCount, columns)
            XCTAssertEqual(current.index.separator, separator)
            file.delimitedTable.accept(current)

            let window = NSWindow(contentRect: NSRect(x: -800, y: -800, width: 800, height: 500),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let grid = DelimitedGrid()
            grid.file = file
            window.contentView = grid
            window.orderBack(nil)
            defer {
                grid.detach()
                window.contentView = nil
                window.close()
            }

            // Queue real Dock model actions in the next event turn before the
            // native mount, with parsing and disk access off the clock.
            let started = ContinuousClock.now
            let preparation = try XCTUnwrap(grid.install(current, presentation: display))
            let (delay, finished, columnsAtClose) = await withCheckedContinuation { continuation in
                DispatchQueue.main.async {
                    let delay = started.duration(to: .now)
                    let finished = grid.acceptsProjection(display.id)
                    let columnsAtClose = grid.table.numberOfColumns
                    project.selectTab(neighbor.id)
                    XCTAssertEqual(project.selectedTabID, neighbor.id)
                    project.close(wide)
                    XCTAssertEqual(project.tabs.map(\.id), [neighbor.id])
                    continuation.resume(returning: (delay, finished, columnsAtClose))
                }
            }
            print("CSV_COLD_MOUNT_EVENT|format=\(suffix)|columns=\(columns)|delay=\(delay)|published=\(finished)|nativeColumns=\(columnsAtClose)")
            XCTAssertFalse(finished, "Selection and close must not wait for column preparation")
            XCTAssertTrue(preparation.isCancelled)
            await preparation.value
            XCTAssertNil(file.delimitedTable.parsed)
            XCTAssertEqual(grid.table.numberOfRows, 0)
            XCTAssertFalse(grid.acceptsProjection(display.id))
            // Keep the retired grid mounted to catch an enqueued callback
            // installing old rows instead of actually stopping work.
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertEqual(grid.table.numberOfRows, 0)
            XCTAssertEqual(grid.table.numberOfColumns, columnsAtClose)
            XCTAssertEqual(try Data(contentsOf: url), bytes)
        }
    }

    func testClosingFileRetiresRetainedNativeGridBeforeSwiftUIUnmount() async throws {
        let original = "Name,Value\n" + String(repeating: "Item,42\n", count: 100_000)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".csv")
        let bytes = Data(original.utf8)
        try bytes.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let project = Project(customDirectory: url.deletingLastPathComponent().path, layout: .init())
        project.openLocalFile(url.path)
        let tab = try XCTUnwrap(project.tabs.first)
        guard case .file(let file) = tab.content else { return XCTFail("Expected CSV file") }
        try await file.waitForText()
        defer { project.terminateAll() }
        let window = NSWindow(contentRect: NSRect(x: -800, y: -800, width: 500, height: 260),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: FileViewerView(file: file))
        window.contentView = host
        window.orderBack(nil)
        let grid = try await self.grid(in: host, showing: "Item")
        XCTAssertEqual(grid.table.numberOfRows, 100_000)
        XCTAssertNotNil(file.delimitedTable.parsed)
        grid.table.select(.init(row: 99_999, column: 1), reveal: true)
        XCTAssertEqual(grid.table.selection.caret, .init(row: 99_999, column: 1))

        let oldStorage = file.nativeTextStorage
        project.close(tab)
        XCTAssertTrue(project.tabs.isEmpty)
        XCTAssertNil(file.delimitedTable.parsed)
        XCTAssertNil(file.nativeDocument)
        XCTAssertEqual(oldStorage.length, 0)
        XCTAssertEqual(grid.table.numberOfRows, 0, "A retained native view must release the retired projection synchronously")
        XCTAssertEqual(grid.table.documentColumnCount, 0)
        XCTAssertEqual(grid.table.numberOfColumns, 0)
        XCTAssertTrue(grid.table.selection.blocks.isEmpty)
        XCTAssertNil(grid.table.selection.caret)
        XCTAssertEqual(try Data(contentsOf: url), bytes)
    }

    func testDisplayChangesRejectStaleNativePasteBeforeSwiftUIUpdates() async throws {
        let original = "Name,Value\r\nBeta,old\nAlpha,keep"
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".csv")
        try Data(original.utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let file = FileTab(path: url.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        try await file.waitForText()
        file.autoSaveSuspendedForClose = true
        defer { file.retireContent() }
        let window = NSWindow(contentRect: NSRect(x: -800, y: -800, width: 300, height: 170),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: FileViewerView(file: file, rendersOnlyPreview: true))
        window.contentView = host
        window.orderBack(nil)

        let grid = try await self.grid(in: host, showing: "Beta")
        let controls = file.delimitedTable
        let target = DelimitedTablePresentation.Cell(row: 0, column: 1)
        grid.table.select(target, reveal: true)
        controls.configuration.sort = [.init(column: 0, ascending: true)]
        grid.paste("stale sort")
        XCTAssertFalse(file.hasPendingDelimitedEdit)
        if let stale = file.delimitedEditTask {
            _ = await stale.value
            XCTFail("An old display accepted a paste and changed the physical row: \(file.text)")
            return
        }

        let sorted = try await self.grid(in: host, showing: "Alpha")
        XCTAssertTrue(sorted === grid)
        grid.table.select(target)
        controls.configuration.filters[0] = "Beta"
        grid.paste("stale filter")
        XCTAssertFalse(file.hasPendingDelimitedEdit)
        _ = try await self.grid(in: host, showing: "Beta")
        grid.table.select(target)
        controls.configuration.filters.removeAll()
        controls.configuration.sort.removeAll()
        grid.paste("stale reset")
        XCTAssertFalse(file.hasPendingDelimitedEdit)
        _ = try await self.grid(in: host, showing: "Beta")
        grid.table.select(target)
        let converted = original.replacingOccurrences(of: ",", with: ";")
        file.nativeTextStorage.replaceCharacters(in: NSRange(location: 0, length: file.nativeTextStorage.length), with: converted)
        grid.paste("stale delimiter")
        XCTAssertFalse(file.hasPendingDelimitedEdit)
        XCTAssertEqual(file.text, converted)
        let next = try await file.delimitedSnapshot()
        XCTAssertEqual(next?.index.separator, .semicolon)
        XCTAssertFalse(file.documentUndoManager.canUndo)
        XCTAssertEqual(try Data(contentsOf: url), Data(original.utf8))
    }

    func testFixedRecordGutterSelectsPhysicalRecordsAcrossSortAndBothScrollAxes() async throws {
        let header = "Name,Value,Notes,Tail\r\n"
        let first = "Zulu,old,\"quoted\nline\",unchanged payload wider than the narrow viewport\r\n"
        let others = (0..<36).map { "Row \($0),value,notes,tail\n" }.joined()
        let original = header + first + others
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".csv")
        try Data(original.utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let file = FileTab(path: url.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        try await file.waitForText()
        file.autoSaveSuspendedForClose = true
        defer { file.retireContent() }
        let window = NSWindow(contentRect: NSRect(x: -800, y: -800, width: 260, height: 160),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: FileViewerView(file: file, rendersOnlyPreview: true))
        window.contentView = host
        window.orderBack(nil)
        let grid = try await self.grid(in: host, showing: "Zulu")
        let gutter = try XCTUnwrap(grid.subviews.first { $0.accessibilityIdentifier() == "bailey.csv.records" })
        let headerView = try XCTUnwrap(grid.table.headerView)
        let scale = DelimitedCellLayout.scale(for: CGFloat(AppSettings.shared.tableFontSize))
        for width: CGFloat in [920, 480, 360, 260, 220, 150, 260] {
            window.setContentSize(NSSize(width: width, height: 160))
            host.layoutSubtreeIfNeeded()
            let nativeHeader = headerView.convert(headerView.bounds, to: nil)
            XCTAssertEqual(nativeHeader.height, expectedCompactCSVRowHeight(CGFloat(AppSettings.shared.tableFontSize)))
            let numberWidth = ("00" as NSString).size(withAttributes: [.font: NSFont.monospacedSystemFont(ofSize: 10 * scale, weight: .regular)]).width
            XCTAssertEqual(gutter.frame.width, ceil(numberWidth + 8 * scale))
            XCTAssertLessThan(gutter.frame.width, max(46, ceil(numberWidth) + 20))
            XCTAssertEqual(grid.scrollView.frame.minX, gutter.frame.maxX)
            XCTAssertEqual(grid.scrollView.frame.maxX, grid.bounds.maxX)
        }
        let frame = gutter.frame

        func buttons() -> [NSAccessibilityElement] {
            (gutter.accessibilityChildren() ?? []).compactMap { $0 as? NSAccessibilityElement }
        }
        func record(_ number: Int) throws -> NSAccessibilityElement {
            try XCTUnwrap(buttons().first { $0.accessibilityLabel() == String(localized: "Record \(number)", table: "Editor") })
        }
        let oldAnchor = try record(2)
        XCTAssertTrue(oldAnchor.accessibilityPerformPress())
        XCTAssertEqual(grid.table.selection.rows, IndexSet(integer: 0))
        XCTAssertEqual(grid.table.selection.columns, IndexSet(integersIn: 0..<4))
        XCTAssertTrue(try record(2).isAccessibilitySelected())
        let all = try XCTUnwrap(buttons().first)
        XCTAssertTrue(all.accessibilityPerformPress())
        XCTAssertEqual(grid.table.selection.rows.count, 37)
        XCTAssertTrue(oldAnchor.accessibilityPerformPress())
        grid.table.selectRecord(2, modifiers: .shift)
        grid.table.selectRecord(4, modifiers: .command)
        XCTAssertEqual(grid.table.selection.rows, IndexSet([0, 1, 2, 4]))
        XCTAssertTrue(oldAnchor.accessibilityPerformPress())

        let column = try XCTUnwrap(grid.table.nativeColumn(for: 0))
        let nativeIndex = try XCTUnwrap(grid.table.tableColumns.firstIndex { $0 === column })
        let columnHeader = headerView.headerRect(ofColumn: nativeIndex)
        let center = headerView.convert(NSPoint(x: columnHeader.midX, y: columnHeader.midY), to: nil)
        func headerEvent(_ type: NSEvent.EventType) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: center, modifierFlags: [],
                                            timestamp: ProcessInfo.processInfo.systemUptime,
                                            windowNumber: window.windowNumber, context: nil,
                                            eventNumber: 0, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1))
        }
        let down = try headerEvent(.leftMouseDown)
        // Enter the real header's tracking path so selection uses this click's modifiers.
        NSApp.postEvent(try headerEvent(.leftMouseUp), atStart: true)
        headerView.mouseDown(with: down)
        XCTAssertTrue(window.firstResponder === grid.table)
        XCTAssertTrue(file.delimitedTable.configuration.sort.isEmpty)
        XCTAssertEqual(grid.table.selection.columns, IndexSet(integer: 0))
        XCTAssertEqual(grid.table.selection.rows.count, 37)
        XCTAssertTrue(oldAnchor.accessibilityPerformPress())
        let position = headerView.convert(NSPoint(x: 30, y: headerView.bounds.midY), to: nil)
        let click = try XCTUnwrap(NSEvent.mouseEvent(with: .rightMouseDown, location: position, modifierFlags: [],
                                                    timestamp: 0, windowNumber: window.windowNumber,
                                                    context: nil, eventNumber: 0, clickCount: 1, pressure: 0))
        let menu = try XCTUnwrap(headerView.menu(for: click))
        let sort = try XCTUnwrap(menu.item(withTitle: String(localized: "Sort Ascending", table: "Editor")))
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(sort.action), to: sort.target, from: sort))
        _ = try await self.grid(in: host, showing: "Row 0")
        XCTAssertEqual(grid.table.selection.caret?.row, 36)
        XCTAssertFalse(oldAnchor.accessibilityPerformPress(), "An AX element from the old projection must be inert")
        XCTAssertEqual(try XCTUnwrap(buttons()[1].accessibilityLabel()), String(localized: "Record \(3)", table: "Editor"))

        grid.table.scrollDocumentColumnToVisible(3)
        grid.table.scrollRowToVisible(36)
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(gutter.frame, frame)
        XCTAssertGreaterThan(grid.scrollView.contentView.bounds.minX, 0)
        XCTAssertGreaterThan(grid.scrollView.contentView.bounds.minY, 0)
        let anchor = try record(2)
        XCTAssertTrue(anchor.accessibilityPerformPress())
        XCTAssertEqual(grid.table.selection.caret?.row, 36)
        let clip = grid.scrollView.contentView
        let rowFrame = grid.table.convert(grid.table.rect(ofRow: 36), to: nil)
        let expectedFrame = rowFrame.intersection(clip.convert(clip.bounds, to: nil))
        let actualFrame = window.convertFromScreen(anchor.accessibilityFrame())
        XCTAssertFalse(expectedFrame.isEmpty)
        XCTAssertEqual(actualFrame.midY, expectedFrame.midY, accuracy: 1)
        XCTAssertEqual(actualFrame.height, expectedFrame.height, accuracy: 1)

        grid.table.select(.init(row: 36, column: 1), reveal: true)
        grid.paste("semi;colon")
        let write = try XCTUnwrap(file.delimitedEditTask)
        let accepted = await write.value
        XCTAssertTrue(accepted)
        let next = try await file.delimitedSnapshot()
        XCTAssertEqual(next?.index.separator, .comma)
        await file.save()
        let edited = header + first.replacingOccurrences(of: "Zulu,old", with: "Zulu,semi;colon") + others
        XCTAssertEqual(try Data(contentsOf: url), Data(edited.utf8))
        file.documentUndoManager.undo()
        XCTAssertEqual(file.text, original)
    }

    func testColumnMenuInsertsAcrossHiddenRecordsAndKeepsColumnSettings() async throws {
        let original = "Name,Group\r\nShown,keep\nHidden,\"other\"\rLast,keep"
        let expected = "Name,,Group\r\nShown,,keep\nHidden,,\"other\"\rLast,,keep"
        func bytes(_ source: String) -> Data { Data([0xef, 0xbb, 0xbf]) + Data(source.utf8) }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".csv")
        try bytes(original).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let file = FileTab(path: url.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        try await file.waitForText()
        file.autoSaveSuspendedForClose = true
        defer { file.retireContent() }
        file.delimitedTable.configuration.filters[1] = "keep"
        let window = NSWindow(contentRect: NSRect(x: -800, y: -800, width: 350, height: 210),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: FileViewerView(file: file, rendersOnlyPreview: true))
        window.contentView = host
        window.orderBack(nil)
        let grid = try await self.grid(in: host, showing: "Shown")
        XCTAssertEqual(grid.table.numberOfRows, 2)
        try XCTUnwrap(grid.table.nativeColumn(for: 1)).width = 190
        let header = try XCTUnwrap(grid.table.headerView)
        let origin = header.convert(NSPoint(x: 25, y: header.bounds.midY), to: nil)
        let click = try XCTUnwrap(NSEvent.mouseEvent(with: .rightMouseDown, location: origin, modifierFlags: [],
                                                    timestamp: 0, windowNumber: window.windowNumber,
                                                    context: nil, eventNumber: 0, clickCount: 1, pressure: 0))
        let menu = try XCTUnwrap(header.menu(for: click))
        XCTAssertNotNil(menu.item(withTitle: String(localized: "Delete Column", table: "Editor")))
        XCTAssertFalse(menu.items.contains { $0.title == "Changes All Records" || $0.title == "作用于全部记录" })
        let insertion = try XCTUnwrap(menu.item(withTitle: String(localized: "Insert Column Right", table: "Editor")))
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(insertion.action), to: insertion.target, from: insertion))
        let task = try XCTUnwrap(file.delimitedEditTask)
        let inserted = await task.value
        XCTAssertTrue(inserted)
        XCTAssertEqual(file.delimitedTable.configuration.filters, [2: "keep"])
        XCTAssertEqual(try XCTUnwrap(file.delimitedTable.columnWidths[2]),
                       190 / DelimitedCellLayout.scale(for: CGFloat(AppSettings.shared.tableFontSize)), accuracy: 0.01)
        await file.save()
        XCTAssertEqual(try Data(contentsOf: url), bytes(expected))
        file.documentUndoManager.undo()
        XCTAssertEqual(file.text, original)
        XCTAssertFalse(file.documentUndoManager.canUndo)
        file.documentUndoManager.redo()
        XCTAssertEqual(file.text, expected)
        XCTAssertEqual(try Data(contentsOf: url), bytes(expected))
    }

    func testNativeColumnDragCommitsOnePhysicalOrderAndRemapsSelectionAndSettings() async throws {
        let original = "Name,Group,Value,Tail\r\nA,keep,1,\"one\"\nB,other,2,\rC,keep,3,x"
        let expected = "Group,Name,Value,Tail\r\nkeep,A,1,\"one\"\nother,B,2,\rkeep,C,3,x"
        func bytes(_ value: String) -> Data { Data([0xef, 0xbb, 0xbf]) + Data(value.utf8) }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".csv")
        try bytes(original).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let file = FileTab(path: url.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        try await file.waitForText()
        file.autoSaveSuspendedForClose = true
        defer { file.retireContent() }
        let controls = file.delimitedTable
        controls.configuration = .init(filters: [1: "keep"], sort: [.init(column: 2, ascending: false)])
        let window = NSWindow(contentRect: NSRect(x: -800, y: -800, width: 500, height: 240),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: FileViewerView(file: file, rendersOnlyPreview: true))
        window.contentView = host
        window.orderBack(nil)
        let grid = try await self.grid(in: host, showing: "C")
        let table = grid.table
        let ids = ["Name", "Group", "Value", "Tail"]
        XCTAssertEqual(table.numberOfRows, 2)
        try XCTUnwrap(table.nativeColumn(for: 1)).width = 190
        let width = try XCTUnwrap(controls.columnWidths[1])
        table.selectColumn(1, modifiers: [])
        XCTAssertFalse(table.allowsColumnReordering)

        // Tracking keeps the displayed and physical field orders identical.
        XCTAssertTrue(grid.trackColumnReorder(from: 1) { isCurrent in
            XCTAssertTrue(isCurrent())
            XCTAssertFalse(table.allowsColumnReordering)
            XCTAssertEqual(table.documentColumns.map(\.title), ids)
            XCTAssertNil(file.delimitedEditTask)
            XCTAssertEqual(file.text, original)
            return 0
        })
        XCTAssertFalse(table.allowsColumnReordering)
        XCTAssertEqual(table.documentColumns.map(\.title), ids)
        let task = try XCTUnwrap(file.delimitedEditTask)
        let accepted = await task.value
        XCTAssertTrue(accepted)
        XCTAssertEqual(file.text, expected)
        XCTAssertEqual(controls.configuration.filters, [0: "keep"])
        XCTAssertEqual(controls.configuration.sort, [.init(column: 2, ascending: false)])
        XCTAssertEqual(controls.columnWidths[0], width)
        XCTAssertNil(controls.columnWidths[1])
        let updated = try await self.grid(in: host, showing: "keep")
        XCTAssertTrue(updated === grid)
        XCTAssertEqual(table.documentColumns.map(\.title), ["Group", "Name", "Value", "Tail"])
        XCTAssertEqual(table.numberOfRows, 2)
        XCTAssertEqual(table.wholeColumns, IndexSet(integer: 0))
        XCTAssertEqual((table.documentView(atColumn: 1, row: 0, makeIfNecessary: true) as? NSTextField)?.stringValue, "C")
        await file.save()
        XCTAssertEqual(try Data(contentsOf: url), bytes(expected))
        file.documentUndoManager.undo()
        XCTAssertEqual(file.text, original)
        XCTAssertFalse(file.documentUndoManager.canUndo)
        await file.save()
        XCTAssertEqual(try Data(contentsOf: url), bytes(original))
        file.documentUndoManager.redo()
        XCTAssertEqual(file.text, expected)
        await file.save()
        XCTAssertEqual(try Data(contentsOf: url), bytes(expected))
    }

    func testColumnDragCancelsWhenProjectionChangesOrInputIsActive() async throws {
        let original = "A,B,C\nfirst,second,third\n"
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".csv")
        try Data(original.utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let file = FileTab(path: url.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        try await file.waitForText()
        file.autoSaveSuspendedForClose = true
        defer { file.retireContent() }
        let window = NSWindow(contentRect: NSRect(x: -800, y: -800, width: 400, height: 200),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: FileViewerView(file: file, rendersOnlyPreview: true))
        window.contentView = host
        window.orderBack(nil)
        let grid = try await self.grid(in: host, showing: "first")
        let table = grid.table
        // Returning to the original position produces no edit or Undo.
        XCTAssertTrue(grid.trackColumnReorder(from: 0) { _ in 0 })
        XCTAssertTrue(grid.trackColumnReorder(from: 0) { _ in nil })
        XCTAssertNil(file.delimitedEditTask)
        XCTAssertFalse(file.documentUndoManager.canUndo)

        let snapshot = try XCTUnwrap(file.delimitedTable.parsed)
        let configuration = DelimitedTablePresentation.Configuration(sort: [.init(column: 1, ascending: true)])
        let projection = try await DelimitedTablePresentation.evaluate(
            source: snapshot.source, index: snapshot.index, configuration: configuration
        )
        XCTAssertTrue(grid.trackColumnReorder(from: 0) { isCurrent in
            XCTAssertTrue(isCurrent())
            file.delimitedTable.configuration = configuration
            grid.install(snapshot, presentation: projection)
            XCTAssertFalse(isCurrent())
            return 2
        })
        XCTAssertEqual(table.documentColumns.map(\.title), ["A", "B", "C"])
        XCTAssertNil(file.delimitedEditTask)
        XCTAssertFalse(file.isDirty)
        XCTAssertFalse(file.documentUndoManager.canUndo)

        XCTAssertTrue(window.makeFirstResponder(table))
        table.onEdit(.init(row: 0, column: 1))
        let editor = try XCTUnwrap(grid.activeEditor)
        XCTAssertFalse(grid.trackColumnReorder(from: 0) { _ in
            XCTFail("Active input must not begin a column drag")
            return 2
        })
        XCTAssertTrue(grid.activeEditor === editor)
        grid.cancelEditing()
        XCTAssertEqual(file.text, original)
        XCTAssertEqual(try Data(contentsOf: url), Data(original.utf8))
    }

    func testOneDeleteColumnMenuUsesTheRightClickedSelection() async throws {
        let original = "Name,Group,Value,Tail\r\nA,keep,1,x\nB,other,2,y\n"
        let cases: [(selection: [Int], clicked: Int, expected: String)] = [
            ([], 2, "Name,Group,Tail\r\nA,keep,x\nB,other,y\n"),
            ([0, 2], 2, "Group,Tail\r\nkeep,x\nother,y\n"),
            ([0, 2], 3, "Name,Group,Value\r\nA,keep,1\nB,other,2\n"),
            ([0, 1, 2, 3], 1, original)
        ]
        for scenario in cases {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".csv")
            try Data(original.utf8).write(to: url)
            defer { try? FileManager.default.removeItem(at: url) }
            let file = FileTab(path: url.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
            try await file.waitForText()
            file.autoSaveSuspendedForClose = true
            defer { file.retireContent() }
            file.delimitedTable.configuration.filters[1] = "keep"
            let window = NSWindow(contentRect: NSRect(x: -800, y: -800, width: 500, height: 240),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            let host = NSHostingView(rootView: FileViewerView(file: file, rendersOnlyPreview: true))
            window.contentView = host
            window.orderBack(nil)
            let grid = try await self.grid(in: host, showing: "A")
            XCTAssertEqual(grid.table.numberOfRows, 1)
            for (offset, column) in scenario.selection.enumerated() {
                grid.table.selectColumn(column, modifiers: offset == 0 ? [] : .command)
            }
            let header = try XCTUnwrap(grid.table.headerView)
            let rect = try nativeHeaderRect(scenario.clicked, in: grid.table)
            let click = try XCTUnwrap(NSEvent.mouseEvent(with: .rightMouseDown,
                location: header.convert(NSPoint(x: rect.midX, y: rect.midY), to: nil),
                modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                eventNumber: 0, clickCount: 1, pressure: 0))
            let menu = try XCTUnwrap(header.menu(for: click))
            let deletions = menu.items.filter {
                $0.action.map(NSStringFromSelector)?.hasPrefix("delete") == true
            }
            if scenario.expected == original {
                XCTAssertTrue(deletions.isEmpty, "Cannot delete every column")
                XCTAssertFalse(file.hasPendingDelimitedEdit)
                continue
            }
            XCTAssertEqual(deletions.count, 1)
            let deletion = try XCTUnwrap(menu.item(withTitle: String(localized: "Delete Column", table: "Editor")))
            XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(deletion.action), to: deletion.target, from: deletion))
            let edited = await file.delimitedEditTask?.value
            XCTAssertEqual(edited, true)
            XCTAssertEqual(file.text, scenario.expected)
            await file.save()
            XCTAssertEqual(try Data(contentsOf: url), Data(scenario.expected.utf8))
            file.documentUndoManager.undo()
            XCTAssertEqual(file.text, original)
            XCTAssertFalse(file.documentUndoManager.canUndo)
        }
    }

    func testConsecutiveStructuralUndosPreserveMountedColumnAndRecordIdentity() async throws {
        let columns = 36
        let records = ["Header"] + (0..<60).map { String($0) }
        let original = records.map { row in
            (0..<columns).map { "\(row):\($0)" }.joined(separator: ",")
        }.joined(separator: "\n") + "\n"
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".csv")
        try Data(original.utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let file = FileTab(path: url.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        try await file.waitForText()
        file.autoSaveSuspendedForClose = true
        defer { file.retireContent() }
        let window = NSWindow(contentRect: NSRect(x: -800, y: -800, width: 360, height: 220),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let obsoleteGrid = DelimitedGrid()
        obsoleteGrid.file = file
        let grid = DelimitedGrid()
        grid.file = file
        window.contentView = grid
        window.orderBack(nil)
        defer { grid.detach() }

        func publish() async throws -> FileTab.DelimitedSnapshot {
            let parsed = try await file.delimitedSnapshot()
            let snapshot = try XCTUnwrap(parsed)
            file.delimitedTable.accept(snapshot)
            let projection = try await DelimitedTablePresentation.evaluate(
                source: snapshot.source, index: snapshot.index, configuration: file.delimitedTable.configuration
            )
            await grid.install(snapshot, presentation: projection)?.value
            grid.layoutSubtreeIfNeeded()
            XCTAssertTrue(grid.table.acceptsGridActions())
            return snapshot
        }
        func apply(_ change: DelimitedTableMutation.Change, from snapshot: FileTab.DelimitedSnapshot) async throws {
            let transaction = try XCTUnwrap(file.submitDelimitedEdit(change, using: snapshot))
            let accepted = await transaction.value
            XCTAssertTrue(accepted)
        }
        let start = try await publish()
        let table = grid.table
        let clip = grid.scrollView.contentView
        let column = 20
        let row = 25
        clip.scroll(to: NSPoint(x: table.documentColumnRect(column).minX + 4, y: table.rect(ofRow: row).minY + 3))
        grid.scrollView.reflectScrolledClipView(clip)
        func assertViewport(column: Int, row: Int, message: String) {
            XCTAssertEqual(table.documentColumn(at: clip.bounds.minX), column, message)
            XCTAssertEqual(clip.bounds.minX - table.documentColumnRect(column).minX, 4, accuracy: 1, message)
            XCTAssertEqual(table.row(at: clip.bounds.origin), row, message)
            XCTAssertEqual(clip.bounds.minY - table.rect(ofRow: row).minY, 3, accuracy: 1, message)
        }
        assertViewport(column: column, row: row, message: "Test must start far right and below the first row")
        file.delimitedTable.columnWidths[6] = 123
        func deleteColumn(_ column: Int) -> DelimitedTableMutation.Change {
            .columns((0..<columns).filter { $0 != column }.map(Optional.some))
        }

        // Intentionally do not publish the intermediate snapshot. The old grid is still visible
        // when undo restores the exact transaction, so the deleted anchor remains meaningful.
        try await apply(deleteColumn(column), from: start)
        XCTAssertEqual(table.documentColumns[column].title, "Header:\(column)")
        file.documentUndoManager.undo()
        let restored = try await publish()
        XCTAssertEqual(restored.source, original)
        assertViewport(column: column, row: row, message: "Unpublished deletion followed by Undo is an identity transition")

        // Both revisions now publish. Undoing the second returns the first transaction's content
        // at a new counter revision, not the revision captured when the first was registered.
        try await apply(deleteColumn(4), from: restored)
        obsoleteGrid.detach()
        let afterColumn = try await publish()
        assertViewport(column: column - 1, row: row, message: "Deleting a previous column retains the logical leading column")
        try await apply(.deleteRows([3]), from: afterColumn)
        _ = try await publish()
        assertViewport(column: column - 1, row: row - 1, message: "Deleting a previous record retains the logical top row")
        file.documentUndoManager.undo()
        _ = try await publish()
        assertViewport(column: column - 1, row: row, message: "Undo the second registered transaction")
        file.documentUndoManager.undo()
        _ = try await publish()
        assertViewport(column: column, row: row, message: "Undo the preceding registered transaction")
        XCTAssertEqual(file.delimitedTable.columnWidths[6], 123)
        XCTAssertEqual(table.documentColumns[column].title, "Header:\(column)")
        await file.save()
        XCTAssertEqual(try Data(contentsOf: url), Data(original.utf8))

        file.delimitedTable.configuration.filters[0] = ":"
        let filtered = try await publish()
        clip.scroll(to: NSPoint(x: table.documentColumnRect(column).minX + 4, y: table.rect(ofRow: row).minY + 3))
        grid.scrollView.reflectScrolledClipView(clip)
        try await apply(.cells([.init(row: 5, column: 0): "hidden", .init(row: row + 1, column: 0): "hidden"]),
                        from: filtered)
        _ = try await publish()
        XCTAssertEqual(table.row(at: clip.bounds.origin), row - 1, "Use the next visible record, not the old display index")
        XCTAssertEqual(clip.bounds.minY, table.rect(ofRow: row - 1).minY, accuracy: 1)
        XCTAssertEqual(table.documentColumn(at: clip.bounds.minX), column)
    }

    func testWideColumnDeleteKeepsNativeViewportThroughUndoAndRedo() async throws {
        try await assertWideDelimitedMutationKeepsViewport(ext: "csv", separator: ",")
    }

    func testWideTSVStructuralEditsKeepNativeViewportAndTabs() async throws {
        try await assertWideDelimitedMutationKeepsViewport(ext: "tsv", separator: "\t")
    }

    private func assertWideDelimitedMutationKeepsViewport(ext: String, separator: String) async throws {
        let headers = (0..<120).map { "Column-\($0)" }
        var records = [headers]
        records += (0..<100).map { row in headers.indices.map { "\(row):\($0)" } }
        records[54][79] = "\"53:79\r\n中文\(separator)继续\""
        func serialize(_ rows: [[String]]) -> String {
            rows.map { $0.joined(separator: separator) }.joined(separator: "\n") + "\n"
        }
        let original = serialize(records)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + "." + ext)
        try Data(original.utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let file = FileTab(path: url.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        try await file.waitForText()
        file.autoSaveSuspendedForClose = true
        defer { file.retireContent() }
        let window = NSWindow(contentRect: NSRect(x: -800, y: -800, width: 430, height: 240),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: FileViewerView(file: file, rendersOnlyPreview: true))
        window.contentView = host
        window.orderBack(nil)

        let grid = try await grid(in: host, showing: "0:0")
        let table = grid.table
        let clip = grid.scrollView.contentView
        let x = table.documentColumnRect(79).minX + 4
        let y = table.rect(ofRow: 53).minY + 3
        clip.scroll(to: NSPoint(x: x, y: y))
        grid.scrollView.reflectScrolledClipView(clip)
        window.makeFirstResponder(table)
        XCTAssertGreaterThan(clip.bounds.minX, 3000)
        XCTAssertGreaterThan(clip.bounds.minY, 500)
        XCTAssertEqual(table.rect(ofRow: 53).height, table.rowHeight)

        let header = try XCTUnwrap(table.headerView)
        func event(in view: NSView, at point: NSPoint) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: .rightMouseDown, location: view.convert(point, to: nil),
                modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                eventNumber: 0, clickCount: 1, pressure: 0))
        }
        func apply(_ action: NSMenuItem) async throws {
            XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(action.action), to: action.target, from: action))
            let accepted = await file.delimitedEditTask?.value
            XCTAssertEqual(accepted, true)
        }
        func deleteColumn(_ column: Int) async throws {
            let rect = try nativeHeaderRect(column, in: table)
            let menu = try XCTUnwrap(header.menu(for: event(in: header, at: NSPoint(x: rect.midX, y: rect.midY))))
            let deletion = try XCTUnwrap(menu.item(withTitle: String(localized: "Delete Column", table: "Editor")))
            try await apply(deletion)
        }

        func waitForSize(columns: Int, rows: Int = 100) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(8))
            while !table.acceptsGridActions() || table.documentColumnCount != columns || table.numberOfRows != rows {
                guard ContinuousClock.now < deadline else { XCTFail("Table projection did not publish"); return }
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertTrue(file.delimitedTable.grid === grid)
        }

        try await deleteColumn(80)
        func waitForColumns(_ count: Int) async throws {
            try await waitForSize(columns: count)
            XCTAssertEqual(table.documentColumn(at: clip.bounds.minX + 1), 79)
            XCTAssertEqual(clip.bounds.minX - table.documentColumnRect(79).minX, 4, accuracy: 1)
            XCTAssertEqual(table.row(at: clip.bounds.origin), 53)
            XCTAssertEqual(clip.bounds.minY - table.rect(ofRow: 53).minY, 3, accuracy: 1)
        }
        try await waitForColumns(119)
        XCTAssertEqual(table.documentColumns[80].title, headers[81])
        file.documentUndoManager.undo()
        try await waitForColumns(120)
        XCTAssertEqual(table.documentColumns[80].title, headers[80])
        XCTAssertEqual(file.text, original)
        file.documentUndoManager.redo()
        try await waitForColumns(119)
        XCTAssertEqual(table.documentColumns[80].title, headers[81])

        file.documentUndoManager.undo()
        file.documentUndoManager.redo()
        try await waitForColumns(119)

        // When the anchor itself is deleted, keep the next surviving column in view.
        try await deleteColumn(79)
        try await waitForSize(columns: 118)
        XCTAssertEqual(table.documentColumns[79].title, headers[81])
        XCTAssertEqual(clip.bounds.minX, table.documentColumnRect(79).minX, accuracy: 1)
        XCTAssertEqual(table.row(at: clip.bounds.origin), 53)
        file.documentUndoManager.undo()
        try await waitForSize(columns: 119)
        XCTAssertEqual(table.documentColumns[80].title, headers[81])
        XCTAssertEqual(clip.bounds.minX, table.documentColumnRect(80).minX, accuracy: 1)

        // The right edge has no new column to fill the deleted column's room.
        // Clamp against the FINAL extent, not the zero-row intermediate geometry.
        table.scrollDocumentColumnToVisible(118)
        try await deleteColumn(118)
        try await waitForSize(columns: 118)
        let rightmost = table.documentColumnRect(117).maxX - clip.bounds.width
        XCTAssertGreaterThan(rightmost, 3000)
        XCTAssertEqual(clip.bounds.minX, rightmost, accuracy: 1)
        XCTAssertEqual(table.row(at: clip.bounds.origin), 53)
        XCTAssertEqual(clip.bounds.minY - table.rect(ofRow: 53).minY, 3, accuracy: 1)

        let rightEdge = clip.bounds.minX
        let gutter = try XCTUnwrap(grid.subviews.first { $0.accessibilityIdentifier() == "bailey.csv.records" })
        let row = table.row(at: clip.bounds.origin)
        table.selectRecord(row, modifiers: [])
        let rect = table.convert(table.rect(ofRow: row), to: gutter)
        let rowMenu = try XCTUnwrap(gutter.menu(for: event(in: gutter,
            at: NSPoint(x: gutter.bounds.midX, y: rect.midY))))
        try await apply(XCTUnwrap(rowMenu.item(withTitle: String(localized: "Delete Rows", table: "Editor"))))
        try await waitForSize(columns: 118, rows: 99)
        XCTAssertEqual(clip.bounds.minX, rightEdge, accuracy: 1)
        XCTAssertEqual(table.row(at: clip.bounds.origin), row)
        let column = table.documentColumn(at: clip.bounds.minX + 3) + 1
        let title = table.documentColumns[column].title
        let cell = table.documentView(atColumn: column, row: row, makeIfNecessary: true) as? NSTextField
        XCTAssertEqual(cell?.stringValue, "\(row + 1):\(try XCTUnwrap(headers.firstIndex(of: title)))")
        records.remove(at: row + 1)
        let expected = serialize(records.map { fields in
            fields.enumerated().filter { $0.offset != 80 && $0.offset != 119 }.map(\.element)
        })
        await file.save()
        XCTAssertEqual(try Data(contentsOf: url), Data(expected.utf8))
    }

    func testRowStructureMenusBelongToRecordGutter() async throws {
        let original = "Name,Group\nA,keep\nB,other\nC,keep\n"
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".csv")
        try Data(original.utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let file = FileTab(path: url.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        try await file.waitForText()
        file.autoSaveSuspendedForClose = true
        defer { file.retireContent() }
        let window = NSWindow(contentRect: NSRect(x: -800, y: -800, width: 500, height: 240),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: FileViewerView(file: file, rendersOnlyPreview: true))
        window.contentView = host
        window.orderBack(nil)
        let grid = try await self.grid(in: host, showing: "A")
        let table = grid.table
        let gutter = try XCTUnwrap(grid.subviews.first { $0.accessibilityIdentifier() == "bailey.csv.records" })
        func event(in view: NSView, at point: NSPoint) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: .rightMouseDown, location: view.convert(point, to: nil),
                modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                eventNumber: 0, clickCount: 1, pressure: 0))
        }
        func rowMenu(_ row: Int) throws -> NSMenu {
            let rect = table.convert(table.rect(ofRow: row), to: gutter)
            return try XCTUnwrap(gutter.menu(for: event(in: gutter, at: NSPoint(x: gutter.bounds.midX, y: rect.midY))))
        }
        table.selectRecord(0, modifiers: [])
        table.select(.init(row: 1, column: 1), adding: true)
        let rect = table.documentCellFrame(atColumn: 1, row: 1)
        XCTAssertNil(try table.menu(for: event(in: table, at: NSPoint(x: rect.midX, y: rect.midY))))
        let menu = try rowMenu(0)
        XCTAssertEqual(menu.items.count, 2)
        XCTAssertNotNil(menu.item(withTitle: String(localized: "Insert Row After", table: "Editor")))
        let deletion = try XCTUnwrap(menu.item(withTitle: String(localized: "Delete Rows", table: "Editor")))
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(deletion.action), to: deletion.target, from: deletion))
        let deleted = await file.delimitedEditTask?.value
        XCTAssertEqual(deleted, true)
        XCTAssertEqual(file.text, "Name,Group\nB,other\nC,keep\n", "Partially selected rows must not be deleted")
        await file.save()
        XCTAssertEqual(try Data(contentsOf: url), Data(file.text.utf8))
        _ = try await self.grid(in: host, showing: "B")
        file.documentUndoManager.undo()
        XCTAssertEqual(file.text, original)
        await file.save()
        XCTAssertEqual(try Data(contentsOf: url), Data(original.utf8))
        _ = try await self.grid(in: host, showing: "A")
        file.delimitedTable.configuration.filters[0] = "missing"
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !table.acceptsGridActions() || table.numberOfRows != 0 {
            guard ContinuousClock.now < deadline else { XCTFail("Empty projection did not update"); return }
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(10))
        }
        let header = try XCTUnwrap(table.headerView)
        let headerRect = header.convert(header.bounds, to: gutter)
        let emptyMenu = try XCTUnwrap(gutter.menu(for: event(in: gutter,
            at: NSPoint(x: gutter.bounds.midX, y: headerRect.midY))))
        XCTAssertEqual(emptyMenu.items.count, 1)
        let insert = try XCTUnwrap(emptyMenu.item(withTitle: String(localized: "Insert Row", table: "Editor")))
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(insert.action), to: insert.target, from: insert))
        let inserted = await file.delimitedEditTask?.value
        XCTAssertEqual(inserted, true)
        XCTAssertEqual(file.text, original + ",\n")
    }

    func testFilterAndSortMarkersShareColumnWidthsAndNativeDrawing() async throws {
        let original = "Name,Group,Tail\nA,keep,x\nB,other,y\n"
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".csv")
        try Data(original.utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let file = FileTab(path: url.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        try await file.waitForText()
        defer { file.retireContent() }
        let window = NSWindow(contentRect: NSRect(x: -800, y: -800, width: 500, height: 240),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: FileViewerView(file: file, rendersOnlyPreview: true))
        window.contentView = host
        window.orderBack(nil)
        let grid = try await self.grid(in: host, showing: "A")
        let table = grid.table
        let header = try XCTUnwrap(table.headerView)
        let controls = file.delimitedTable
        let scale = DelimitedCellLayout.scale(for: CGFloat(AppSettings.shared.tableFontSize))
        let base = table.documentColumns[0].width
        let tailWidth = table.documentColumns[2].width
        try XCTUnwrap(table.nativeColumn(for: 1)).width = 137

        func update(_ configuration: DelimitedTablePresentation.Configuration, rows: Int) async throws {
            controls.configuration = configuration
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while !table.acceptsGridActions() || table.numberOfRows != rows {
                guard ContinuousClock.now < deadline else { XCTFail("Projection did not update"); return }
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(10))
            }
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            XCTAssertEqual(table.documentColumns[1].width, 137, accuracy: 1)
            XCTAssertEqual(table.documentColumns[2].width, tailWidth, accuracy: 1)
        }

        func markers() throws -> [Data] {
            let bitmap = try XCTUnwrap(header.bitmapImageRepForCachingDisplay(in: header.bounds))
            header.cacheDisplay(in: header.bounds, to: bitmap)
            let rect = try nativeHeaderRect(1, in: table)
            let pixelScale = CGFloat(bitmap.pixelsWide) / header.bounds.width
            return try (0..<2).map { slot in
                let right = rect.maxX - 4 * scale - CGFloat(slot) * 11 * scale
                let left = right - 10 * scale
                let image = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil,
                    pixelsWide: max(1, Int((right - left) * pixelScale)), pixelsHigh: bitmap.pixelsHigh,
                    bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                    bytesPerRow: 0, bitsPerPixel: 0))
                let start = Int((left - header.bounds.minX) * pixelScale)
                for y in 0..<image.pixelsHigh {
                    for x in 0..<image.pixelsWide {
                        if let color = bitmap.colorAt(x: start + x, y: y) { image.setColor(color, atX: x, y: y) }
                    }
                }
                return try XCTUnwrap(image.representation(using: .png, properties: [:]))
            }
        }

        let blank = try markers()
        try await update(.init(filters: [0: "A", 1: "keep"]), rows: 1)
        let filterWidth = table.documentColumns[0].width
        XCTAssertGreaterThan(filterWidth, base)
        let filtered = try markers()
        XCTAssertNotEqual(filtered[0], blank[0], "The active filter must draw in the right marker slot")
        XCTAssertEqual(filtered[1], blank[1])
        try await update(.init(filters: [0: "A", 1: "keep"],
                               sort: [.init(column: 0, ascending: true), .init(column: 1, ascending: true)]), rows: 1)
        XCTAssertGreaterThan(table.documentColumns[0].width, filterWidth)
        let both = try markers()
        XCTAssertNotEqual(both[0], filtered[0], "Sorting has its own marker")
        XCTAssertNotEqual(both[1], blank[1], "Filtering remains visible alongside sorting")
        try await update(.init(filters: [0: "missing", 1: "keep"]), rows: 0)
        XCTAssertEqual(try markers(), filtered, "Zero matching records must not hide the filter")
        try await update(.init(), rows: 2)
        XCTAssertEqual(try markers(), blank)
        XCTAssertEqual(table.documentColumns[0].width, base, accuracy: 1)
        XCTAssertEqual(file.text, original)
        XCTAssertFalse(file.documentUndoManager.canUndo)
        XCTAssertEqual(try Data(contentsOf: url), Data(original.utf8))
    }

    func testInlineHeaderEditingAndAutomaticColumnWidthsUseTheSameDocument() async throws {
        let original = "A,B,C\r\n1,2,3\n4,5,6\n"
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".csv")
        try Data(original.utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let file = FileTab(path: url.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        try await file.waitForText()
        file.autoSaveSuspendedForClose = true
        defer { file.retireContent() }
        let window = NSWindow(contentRect: NSRect(x: -800, y: -800, width: 500, height: 220),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: FileViewerView(file: file, rendersOnlyPreview: true))
        window.contentView = host
        window.orderBack(nil)
        let grid = try await self.grid(in: host, showing: "1")
        let table = grid.table
        let header = try XCTUnwrap(table.headerView)
        let narrow = table.documentColumns[0].width
        let scale = DelimitedCellLayout.scale(for: CGFloat(AppSettings.shared.tableFontSize))
        XCTAssertLessThan(narrow, 60 * scale)
        try XCTUnwrap(table.nativeColumn(for: 1)).width = 137
        func begin() throws -> NSTextView {
            let rect = try nativeHeaderRect(0, in: table)
            let point = header.convert(NSPoint(x: rect.midX, y: header.bounds.midY), to: nil)
            let menuEvent = try XCTUnwrap(NSEvent.mouseEvent(with: .rightMouseDown, location: point, modifierFlags: [],
                                                            timestamp: 0, windowNumber: window.windowNumber,
                                                            context: nil, eventNumber: 0, clickCount: 1, pressure: 0))
            let menu = try XCTUnwrap(header.menu(for: menuEvent))
            for action in ["renameHeaderItem:", "chooseDelimiter:", "fitColumnWidth:", "toggleHeader:"] {
                XCTAssertFalse(menu.items.contains { $0.action.map(NSStringFromSelector) == action })
            }
            XCTAssertFalse(menu.items.contains { $0.submenu != nil })
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: [],
                                                        timestamp: 0, windowNumber: window.windowNumber,
                                                        context: nil, eventNumber: 0, clickCount: 2, pressure: 1))
            header.mouseDown(with: event)
            let editor = try XCTUnwrap(grid.activeEditor)
            let input = try XCTUnwrap(editor.enclosingScrollView)
            XCTAssertTrue(window.firstResponder === editor)
            XCTAssertTrue(file.hasPendingDelimitedEdit)
            let cell = grid.convert(rect, from: header)
            XCTAssertEqual(input.frame.minX, cell.minX, accuracy: 1)
            XCTAssertEqual(input.frame.maxY, cell.maxY, accuracy: 1)
            XCTAssertTrue(input.superview === grid)
            XCTAssertEqual(editor.textContainer?.lineFragmentPadding, 0)
            XCTAssertEqual(editor.textContainerInset.width, 4 * scale, accuracy: 0.01)
            XCTAssertEqual(editor.textContainerInset.height, 2 * scale, accuracy: 0.01)
            return editor
        }
        func waitForHeader(_ title: String) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while ContinuousClock.now < deadline {
                host.layoutSubtreeIfNeeded()
                if table.documentColumns[0].title == title, !file.hasPendingDelimitedEdit { return }
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertEqual(table.documentColumns[0].title, title)
            XCTAssertFalse(file.hasPendingDelimitedEdit)
        }
        let cancelled = try begin()
        cancelled.insertText("cancelled", replacementRange: NSRange(location: 0, length: cancelled.string.utf16.count))
        cancelled.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        XCTAssertEqual(file.text, original)
        XCTAssertFalse(file.hasPendingDelimitedEdit)
        XCTAssertFalse(file.documentUndoManager.canUndo)
        let title = "Strain rate " + String(repeating: "W", count: 48)
        let editor = try begin()
        editor.setMarkedText("zhong", selectedRange: NSRange(location: 5, length: 0),
                             replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
        XCTAssertTrue(editor.hasMarkedText())
        await file.save()
        XCTAssertTrue(file.hasPendingDelimitedEdit)
        XCTAssertEqual(try Data(contentsOf: url), Data(original.utf8))
        editor.insertText(title, replacementRange: NSRange(location: NSNotFound, length: 0))
        editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        await file.save()
        try await waitForHeader(title)
        XCTAssertEqual(try Data(contentsOf: url), Data((title + String(original.dropFirst())).utf8))
        XCTAssertEqual(table.documentColumns[0].width, narrow, accuracy: 1)
        XCTAssertEqual(table.documentColumns[1].width, 137, accuracy: 1)
        XCTAssertTrue(grid.table === table)
        file.documentUndoManager.undo()
        try await waitForHeader("A")
        XCTAssertEqual(file.text, original)
        XCTAssertEqual(table.documentColumns[0].width, narrow, accuracy: 1)
        await file.save()
        XCTAssertEqual(try Data(contentsOf: url), Data(original.utf8))

        try XCTUnwrap(table.nativeColumn(for: 1)).width = 137
        let unrelatedWidth = table.documentColumns[2].width
        file.delimitedTable.configuration.sort = [.init(column: 0, ascending: true)]
        let sortDeadline = ContinuousClock.now.advanced(by: .seconds(5))
        while table.nativeColumn(for: 0)?.headerCell.accessibilitySortDirection() != .ascending,
              ContinuousClock.now < sortDeadline {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(table.documentColumns[1].width, 137, accuracy: 1)
        XCTAssertEqual(table.documentColumns[2].width, unrelatedWidth, accuracy: 1)
        file.delimitedTable.configuration.sort.removeAll()
        let resetDeadline = ContinuousClock.now.advanced(by: .seconds(5))
        while table.nativeColumn(for: 0)?.headerCell.accessibilitySortDirection() != .unknown,
              ContinuousClock.now < resetDeadline {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(table.documentColumns[0].width, narrow, accuracy: 1)
        let initial = try await file.delimitedSnapshot()
        let snapshot = try XCTUnwrap(initial)
        let value = String(repeating: "x", count: 62)
        try await requireDelimitedEdit(file, .cells([.init(row: 1, column: 2): value]), using: snapshot)
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        func visibleValue() -> String? {
            (table.documentView(atColumn: 2, row: 0, makeIfNecessary: false) as? NSTextField)?.stringValue
        }
        while visibleValue() != value, ContinuousClock.now < deadline {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(visibleValue(), value)
        XCTAssertEqual(table.documentColumns[2].width, unrelatedWidth, accuracy: 1)
        XCTAssertEqual(table.documentColumns[0].width, narrow, accuracy: 1)
    }

    func testNativeHeaderEditorKeepsFullRawValueAndRetainsUnrepresentableInput() async throws {
        for encoding in [TextFileEncoding.utf8BOM, .latin1] {
            let title = String(repeating: "long ", count: 850) + "A\rB\nC\r\nD"
            let original = "\"\(title)\",Value\r\nItem,old\n"
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".csv")
            let baseline = try XCTUnwrap(encoding.encoded(original))
            try baseline.write(to: url)
            defer { try? FileManager.default.removeItem(at: url) }
            let file = FileTab(path: url.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
            file.reopen(using: encoding)
            try await file.waitForText()
            file.autoSaveSuspendedForClose = true
            defer { file.retireContent() }
            let window = NSWindow(contentRect: NSRect(x: -800, y: -800, width: 330, height: 210),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            let host = NSHostingView(rootView: FileViewerView(file: file))
            window.contentView = host
            window.orderBack(nil)
            let grid = try await self.grid(in: host, showing: "Item")
            let header = try XCTUnwrap(grid.table.headerView)
            let origin = header.convert(NSPoint(x: 25, y: header.bounds.midY), to: nil)
            let click = try XCTUnwrap(NSEvent.mouseEvent(with: .rightMouseDown, location: origin, modifierFlags: [],
                                                        timestamp: 0, windowNumber: window.windowNumber,
                                                        context: nil, eventNumber: 0, clickCount: 1, pressure: 0))
            let menu = try XCTUnwrap(header.menu(for: click))
            XCTAssertFalse(menu.items.contains { $0.title == "Rename Header…" })
            let double = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: origin, modifierFlags: [],
                                                        timestamp: 0, windowNumber: window.windowNumber,
                                                        context: nil, eventNumber: 0, clickCount: 2, pressure: 1))
            header.mouseDown(with: double)

            let native = try XCTUnwrap(grid.activeEditor)
            XCTAssertEqual(Data(native.string.utf8), Data(title.utf8))
            let end = NSRange(location: native.string.utf16.count, length: 0)
            native.setMarkedText("zhong", selectedRange: NSRange(location: 5, length: 0), replacementRange: end)
            await file.save()
            XCTAssertTrue(native.hasMarkedText())
            XCTAssertTrue(file.hasPendingDelimitedEdit)
            XCTAssertEqual(try Data(contentsOf: url), baseline)
            native.insertText("中文", replacementRange: NSRange(location: NSNotFound, length: 0))
            await file.save()
            if encoding == .latin1 {
                XCTAssertEqual(file.delimitedDraft?.value, title + "中文")
                XCTAssertTrue(file.hasPendingDelimitedEdit)
                XCTAssertFalse(file.documentUndoManager.canUndo)
                XCTAssertEqual(try Data(contentsOf: url), baseline)
                file.setFilePreview(false)
                XCTAssertEqual(file.delimitedDraft?.value, title + "中文")
                file.discardDelimitedDraft()
                XCTAssertFalse(file.hasPendingDelimitedEdit)
            } else {
                XCTAssertEqual(try Data(contentsOf: url), encoding.encoded("\"\(title)中文\",Value\r\nItem,old\n"))
                XCTAssertFalse(file.hasPendingDelimitedEdit)
                let deadline = ContinuousClock.now.advanced(by: .seconds(4))
                while file.delimitedTable.pendingSelection != nil, ContinuousClock.now < deadline {
                    host.layoutSubtreeIfNeeded()
                    try await Task.sleep(for: .milliseconds(10))
                }
                XCTAssertEqual(grid.table.wholeColumns, IndexSet(integer: 0))
                file.documentUndoManager.undo()
                XCTAssertEqual(Data(file.text.utf8), Data(original.utf8))
            }
        }
    }

    func testGridOpensWholeLongAndMultilineFieldsAndKeepsReadOnlyValuesCopyable() async throws {
        let previousLight = Theme.terminal(dark: false).name
        let previousDark = Theme.terminal(dark: true).name
        defer { Theme.reloadSelection(light: previousLight, dark: previousDark) }
        for (value, multiline, readOnly) in [
            (String(repeating: "a", count: 4093) + "🧪", false, false),
            (String(repeating: "a", count: 4094) + "🧪", false, false),
            (String(repeating: "a", count: 4095) + "🧪", false, false),
            (String(repeating: "字", count: 18_000), false, false),
            ("e\u{301}\rA\nB\r\nC", true, false),
            ("read-only\r\ncomplete", true, true),
            ("read-only short", false, true),
        ] {
            let raw = multiline ? "\"\(value)\"" : value
            let original = "Name,Value\r\nItem,\(raw)\n" + (readOnly ? "Bad,\"open" : "")
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".csv")
            try Data(original.utf8).write(to: url)
            defer { try? FileManager.default.removeItem(at: url) }
            let file = FileTab(path: url.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
            try await file.waitForText()
            file.autoSaveSuspendedForClose = true
            defer { file.retireContent() }
            let window = NSWindow(contentRect: NSRect(x: -800, y: -800, width: 220, height: 155),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: .aqua)
            defer { window.close() }
            let host = NSHostingView(rootView: FileViewerView(file: file))
            window.contentView = host
            window.orderBack(nil)
            Theme.reloadSelection(light: Theme.defaultLightThemeName, dark: previousDark)
            let grid = try await self.grid(in: host, showing: "Item")
            grid.table.onEdit(.init(row: 0, column: 1))

            let editor = try XCTUnwrap(grid.activeEditor)
            XCTAssertEqual(Data(editor.string.utf8), Data(value.utf8))
            XCTAssertEqual(editor.isEditable, !readOnly)
            XCTAssertTrue(editor.isSelectable)
            XCTAssertTrue(editor.enclosingScrollView?.superview === grid)
            XCTAssertTrue(editor.window === window)
            if readOnly {
                XCTAssertFalse(file.hasPendingDelimitedEdit)
                editor.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
                XCTAssertEqual(try Data(contentsOf: url), Data(original.utf8))
                continue
            }
            editor.setSelectedRange(NSRange(location: editor.string.utf16.count, length: 0))
            editor.doCommand(by: #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)))
            editor.insertText("新增", replacementRange: NSRange(location: NSNotFound, length: 0))
            let typed = value + "\n新增"
            XCTAssertEqual(Data(editor.string.utf8), Data(typed.utf8))
            let selection = editor.selectedRange()
            let initialBackground = editor.backgroundColor
            Theme.reloadSelection(light: "Rose Pine Dawn", dark: previousDark)
            let deadline = ContinuousClock.now.advanced(by: .seconds(2))
            while editor.backgroundColor == initialBackground, ContinuousClock.now < deadline {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertNotEqual(editor.backgroundColor, initialBackground)
            XCTAssertTrue(grid.activeEditor === editor)
            XCTAssertEqual(editor.selectedRange(), selection)
            XCTAssertEqual(file.text, original)
            await file.save()
            let expected = "Name,Value\r\nItem,\"\(typed)\"\n"
            XCTAssertEqual(try Data(contentsOf: url), Data(expected.utf8))
            file.documentUndoManager.undo()
            XCTAssertEqual(Data(file.text.utf8), Data(original.utf8))
        }
    }

    func testDeleteClearsOnlySelectedVisibleFieldsInOneNativeUndoStep() async throws {
        let original = "Name,Keep,Note\r\nItem,g,\"old\"\nHidden,h,untouched\rLast,g,stay"
        let expected = "Name,Keep,Note\r\n,g,\"\"\nHidden,h,untouched\rLast,g,stay"
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".csv")
        try Data(original.utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let file = FileTab(path: url.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        try await file.waitForText()
        file.autoSaveSuspendedForClose = true
        defer { file.retireContent() }
        file.delimitedTable.configuration.filters[1] = "g"
        let window = NSWindow(contentRect: NSRect(x: -800, y: -800, width: 420, height: 190),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: FileViewerView(file: file))
        window.contentView = host
        window.orderBack(nil)
        let grid = try await self.grid(in: host, showing: "Item")
        XCTAssertEqual(grid.table.numberOfRows, 2)
        XCTAssertTrue(window.makeFirstResponder(grid.table))
        grid.table.select(.init(row: 0, column: 0))
        grid.table.select(.init(row: 0, column: 2), adding: true)
        grid.table.select(.init(row: 0, column: 2), adding: true)
        let key = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                                 timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                                 characters: "\u{7f}", charactersIgnoringModifiers: "\u{7f}",
                                                 isARepeat: false, keyCode: 51))
        grid.table.keyDown(with: key)
        let task = try XCTUnwrap(file.delimitedEditTask)
        let accepted = await task.value
        XCTAssertTrue(accepted)
        await file.save()
        XCTAssertEqual(try Data(contentsOf: url), Data(expected.utf8))
        file.documentUndoManager.undo()
        XCTAssertEqual(file.text, original)
        XCTAssertFalse(file.documentUndoManager.canUndo)
        file.documentUndoManager.redo()
        XCTAssertEqual(file.text, expected)
    }

    func testFindMenuAndLocalReplacementTargetOnlyTheCurrentWritableCSV() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let valid = root.appendingPathComponent("valid.csv")
        let malformed = root.appendingPathComponent("malformed.csv")
        try Data("Name,Value\nItem,café CAFÉ\n".utf8).write(to: valid)
        try Data("Name,Value\nOther,readable\nBad,\"open".utf8).write(to: malformed)
        let application = WorkspaceApplication()
        let manager = application.makeWindow()
        defer { manager.windowClosed() }
        manager.addLocalFolders([root])
        manager.openFile(valid.path)
        let project = try XCTUnwrap(manager.selectedProject)
        let first = try XCTUnwrap(project.selectedTab)
        guard case .file(let file) = first.content else { return XCTFail("Expected CSV FileTab") }
        try await file.waitForText()
        let window = NSWindow(contentRect: NSRect(x: -800, y: -800, width: 320, height: 190),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: AnyView(FileViewerView(file: file, canFocus: { false })))
        window.contentView = host
        manager.attach(to: window)
        window.orderBack(nil)
        _ = try await grid(in: host, showing: "Item")
        XCTAssertTrue(manager.canFind)
        manager.showFind()
        XCTAssertTrue(file.delimitedTable.showsFind)
        // The replacement toggle belongs to the local Find widget.
        file.delimitedTable.showsReplace = true
        XCTAssertTrue(file.delimitedTable.showsReplace)
        file.delimitedTable.query = "cafe"
        func editableFields(in view: NSView) -> Int {
            if let field = view as? NSTextField, field.isEditable, !field.isHiddenOrHasHiddenAncestor { return 1 }
            return view.subviews.reduce(0) { $0 + editableFields(in: $1) }
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        while editableFields(in: host) < 2, ContinuousClock.now < deadline {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertGreaterThanOrEqual(editableFields(in: host), 2)
        manager.openFile(malformed.path)
        let second = try XCTUnwrap(project.selectedTab)
        guard case .file(let readOnly) = second.content else { return XCTFail("Expected CSV FileTab") }
        try await readOnly.waitForText()
        host.rootView = AnyView(FileViewerView(file: readOnly, canFocus: { false }).id(readOnly.id))
        _ = try await grid(in: host, showing: "Other")
        XCTAssertTrue(manager.canFind)
        let snapshot = try XCTUnwrap(readOnly.delimitedTable.parsed)
        XCTAssertFalse(readOnly.canEditDelimited(snapshot))
        manager.showFind()
        XCTAssertTrue(readOnly.delimitedTable.showsFind)
        XCTAssertFalse(readOnly.delimitedTable.showsReplace)
        XCTAssertEqual(file.delimitedTable.query, "cafe")
    }

    func testRepeatedFindSeedsNewCSVCellRatherThanAutomaticMatch() async throws {
        let original = "Name,Value\nAlpha,needle suffix\nBeta,other\nGamma,中文👋"
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".csv")
        try Data(original.utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let file = FileTab(path: url.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        try await file.waitForText()
        defer { file.retireContent() }
        let window = NSWindow(contentRect: NSRect(x: -800, y: -800, width: 600, height: 340),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: FileViewerView(file: file, canFocus: { false }, rendersOnlyPreview: true))
        window.contentView = host
        window.orderBack(nil)
        let grid = try await self.grid(in: host, showing: "Alpha")
        let controls = file.delimitedTable
        typealias Cell = DelimitedTablePresentation.Cell
        XCTAssertTrue(window.makeFirstResponder(grid.table))
        grid.table.select(Cell(row: 0, column: 0))
        controls.presentFind()
        XCTAssertEqual(controls.query, "Alpha")
        controls.query = "needle"
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while grid.table.selection.caret != Cell(row: 0, column: 1), ContinuousClock.now < deadline {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(grid.table.selection.caret, Cell(row: 0, column: 1))
        controls.presentFind()
        XCTAssertEqual(controls.query, "needle", "The full matching cell must not replace a substring query")
        grid.table.select(Cell(row: 1, column: 1))
        controls.presentFind()
        XCTAssertEqual(controls.query, "other")
        grid.table.select(Cell(row: 2, column: 1))
        controls.presentFind()
        XCTAssertEqual(controls.query, "中文👋")
        grid.table.select(Cell(row: 1, column: 1), extending: true)
        controls.presentFind()
        XCTAssertEqual(controls.query, "中文👋")
        grid.table.clearSelection()
        controls.presentFind()
        XCTAssertEqual(controls.query, "中文👋")
        grid.table.select(Cell(row: 0, column: 0))
        controls.dismissFind()
        controls.presentFind()
        XCTAssertEqual(controls.query, "Alpha")
        grid.table.onEdit(Cell(row: 0, column: 1))
        let cellEditor = try XCTUnwrap(grid.activeEditor)
        cellEditor.setSelectedRange((cellEditor.string as NSString).range(of: "suffix"))
        controls.presentFind()
        XCTAssertEqual(controls.query, "suffix", "Inline cell editing seeds the selected text, not the whole cell")
        grid.cancelEditing()
        XCTAssertFalse(file.isDirty)
        XCTAssertEqual(try Data(contentsOf: url), Data(original.utf8))
    }

    func testHiddenFindPreservesSelectionAndNavigationStartsAtActualCaret() async throws {
        let original = "Name,Value\nAlpha,needle\nBeta,other\nGamma,needle"
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".csv")
        try Data(original.utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let file = FileTab(path: url.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        try await file.waitForText()
        defer { file.retireContent() }
        let window = NSWindow(contentRect: NSRect(x: -800, y: -800, width: 320, height: 210),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: FileViewerView(file: file, rendersOnlyPreview: true))
        window.contentView = host
        window.orderBack(nil)
        let grid = try await self.grid(in: host, showing: "Alpha")
        let controls = file.delimitedTable
        typealias Cell = DelimitedTablePresentation.Cell
        func expectCaret(_ expected: Cell) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(2))
            while grid.table.selection.caret != expected, ContinuousClock.now < deadline {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertEqual(grid.table.selection.caret, expected)
        }
        controls.query = "needle"
        controls.presentFind()
        try await expectCaret(.init(row: 0, column: 1))
        controls.dismissFind()
        let selected = Cell(row: 1, column: 0)
        grid.table.select(selected, reveal: true)
        controls.configuration.sort = [.init(column: 0, ascending: false)]
        let sorted = try await self.grid(in: host, showing: "Gamma")
        XCTAssertTrue(sorted === grid)
        let settle = ContinuousClock.now.advanced(by: .milliseconds(500))
        while ContinuousClock.now < settle {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(10))
            guard grid.table.selection.caret == selected else {
                XCTFail("Hidden Find stole the user's selection after sorting")
                break
            }
        }
        XCTAssertEqual(grid.table.selection.caret, selected)
        controls.presentFind()
        XCTAssertEqual(controls.query, "Beta", "Reopening Find uses the current selected cell")
        controls.query = "needle"
        try await expectCaret(.init(row: 2, column: 1))
        controls.navigateFind(forward: false)
        try await expectCaret(.init(row: 0, column: 1))
        grid.table.select(selected, reveal: true)
        controls.navigateFind(forward: false)
        try await expectCaret(.init(row: 0, column: 1))
        controls.navigateFind(forward: false)
        try await expectCaret(.init(row: 2, column: 1))
        controls.navigateFind(forward: true)
        try await expectCaret(.init(row: 0, column: 1))
        controls.dismissFind()
        XCTAssertFalse(controls.showsFind)
        XCTAssertFalse(file.isDirty)
        XCTAssertFalse(file.documentUndoManager.canUndo)
        XCTAssertEqual(try Data(contentsOf: url), Data(original.utf8))
    }

    func testReadOnlyGridRetainsColumnControlsAndLiteralFindWithoutStatistics() async throws {
        let original = "Name,Value\r\nItem,\nOther,7\nThird,\"\"\nBad,\"open"
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".csv")
        try Data(original.utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let file = FileTab(path: url.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        try await file.waitForText()
        defer { file.retireContent() }
        let window = NSWindow(contentRect: NSRect(x: -800, y: -800, width: 360, height: 360),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: FileViewerView(file: file))
        window.contentView = host
        window.orderBack(nil)
        let grid = try await self.grid(in: host, showing: "Item")
        XCTAssertEqual(grid.table.numberOfRows, 3)
        grid.table.select(.init(row: 0, column: 1))
        grid.table.select(.init(row: 2, column: 1), extending: true)
        let cell = grid.table.documentCellFrame(atColumn: 1, row: 0)
        let point = grid.table.convert(NSPoint(x: cell.midX, y: cell.midY), to: nil)
        let click = try XCTUnwrap(NSEvent.mouseEvent(with: .rightMouseDown, location: point, modifierFlags: [],
                                                    timestamp: 0, windowNumber: window.windowNumber,
                                                    context: nil, eventNumber: 0, clickCount: 1, pressure: 0))
        XCTAssertNil(grid.table.menu(for: click), "A read-only body has no editing menu")
        let header = try XCTUnwrap(grid.table.headerView)
        let rect = try nativeHeaderRect(1, in: grid.table)
        let headerPoint = header.convert(NSPoint(x: rect.midX, y: rect.midY), to: nil)
        let headerClick = try XCTUnwrap(NSEvent.mouseEvent(with: .rightMouseDown, location: headerPoint, modifierFlags: [],
                                                          timestamp: 0, windowNumber: window.windowNumber,
                                                          context: nil, eventNumber: 0, clickCount: 1, pressure: 0))
        let menu = try XCTUnwrap(header.menu(for: headerClick))
        XCTAssertFalse(menu.items.contains { $0.action.map(NSStringFromSelector) == "columnStatistics:" })
        XCTAssertNotNil(menu.item(withTitle: String(localized: "Sort Ascending", table: "Editor")))
        XCTAssertNotNil(menu.item(withTitle: String(localized: "Filter Column…", table: "Editor")))
        XCTAssertNil(menu.item(withTitle: String(localized: "Insert Column Left", table: "Editor")))
        XCTAssertFalse(grid.trackColumnReorder(from: 0) { _ in
            XCTFail("Read-only content must not begin a column drag")
            return 1
        })
        XCTAssertFalse(grid.table.allowsColumnReordering)
        XCTAssertNil(file.delimitedEditTask)

        let pid = ProcessInfo.processInfo.processIdentifier
        let access = await Task.detached {
            var windows: CFTypeRef?
            return AXUIElementCopyAttributeValue(AXUIElementCreateApplication(pid), kAXWindowsAttribute as CFString,
                                                  &windows).rawValue
        }.value
        XCTAssertEqual(access, AXError.success.rawValue)
        func attribute(_ element: NSObject, _ key: String) -> Any? {
            guard element.responds(to: NSSelectorFromString(key)) else { return nil }
            return element.value(forKey: key)
        }
        func descendants(_ element: NSObject) -> [NSObject] {
            let children = attribute(element, "accessibilityChildrenInNavigationOrder") as? [NSObject]
                ?? attribute(element, "accessibilityChildren") as? [NSObject] ?? []
            return [element] + children.flatMap(descendants)
        }
        func elements() -> [NSObject] {
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            return (host.accessibilityChildren() as? [NSObject] ?? []).flatMap(descendants)
        }
        func label(_ element: NSObject) -> String? {
            attribute(element, "accessibilityLabel") as? String
        }
        let controls = file.delimitedTable
        controls.presentFind()
        let expectedCount = String(localized: "\("1") of \(1)", table: "Editor")
        func matchCountIsPublished(_ count: String) -> Bool {
            elements().contains {
                attribute($0, "accessibilityIdentifier") as? String == "bailey.find.count"
                    && (attribute($0, "accessibilityValue") as? String == count || label($0) == count)
            }
        }
        XCTAssertTrue(file.delimitedTable.showsFind)
        controls.query = "Other"
        let literalDeadline = ContinuousClock.now.advanced(by: .seconds(5))
        while grid.table.selection.caret != .init(row: 1, column: 0) {
            guard ContinuousClock.now < literalDeadline else { break }
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(grid.table.selection.caret, .init(row: 1, column: 0))
        let compactDeadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !matchCountIsPublished(expectedCount), ContinuousClock.now < compactDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(matchCountIsPublished(expectedCount), "The compact default width retains the count")
        window.setContentSize(NSSize(width: 290, height: 360))
        let narrowDeadline = ContinuousClock.now.advanced(by: .seconds(5))
        while matchCountIsPublished(expectedCount), ContinuousClock.now < narrowDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(matchCountIsPublished(expectedCount), "A narrow pane hides the count without changing navigation")
        window.setContentSize(NSSize(width: 600, height: 360))
        let expandedDeadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !matchCountIsPublished(expectedCount), ContinuousClock.now < expandedDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(matchCountIsPublished(expectedCount))
        controls.query = ""
        let clearedDeadline = ContinuousClock.now.advanced(by: .seconds(5))
        while matchCountIsPublished(expectedCount), ContinuousClock.now < clearedDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(matchCountIsPublished(expectedCount), "An empty literal query must clear the previous result")
        XCTAssertNil(controls.matchPosition)

        XCTAssertFalse(file.hasPendingDelimitedEdit)
        XCTAssertFalse(file.isDirty)
        XCTAssertFalse(file.documentUndoManager.canUndo)
        await file.save()
        XCTAssertEqual(try Data(contentsOf: url), Data(original.utf8))
    }

    private func grid(in host: NSView, showing value: String, timeout: Duration = .seconds(5)) async throws -> DelimitedGrid {
        func find(_ view: NSView) -> DelimitedGrid? {
            if let grid = view as? DelimitedGrid { return grid }
            return view.subviews.lazy.compactMap { find($0) }.first
        }
        let deadline = ContinuousClock.now.advanced(by: timeout)
        repeat {
            host.layoutSubtreeIfNeeded()
            if let grid = find(host), grid.table.numberOfRows > 0,
               let field = grid.table.documentView(atColumn: 0, row: 0, makeIfNecessary: true) as? NSTextField,
               field.stringValue == value { return grid }
            try await Task.sleep(for: .milliseconds(10))
        } while ContinuousClock.now < deadline
        let grid = find(host)
        let parsed = grid?.file?.delimitedTable.parsed
        let actual = grid?.table.documentView(atColumn: 0, row: 0, makeIfNecessary: false) as? NSTextField
        let detail = "grid=\(grid != nil), parsed=\(parsed?.index.records.count.description ?? "nil"), "
            + "rows=\(grid?.table.numberOfRows ?? -1), columns=\(grid?.table.documentColumnCount ?? -1), "
            + "current=\(grid?.table.acceptsGridActions() ?? false), cell=\(actual?.stringValue ?? "nil"), "
            + "viewport=\(String(describing: grid?.scrollView.contentView.bounds)), "
            + "hidden=\(String(describing: grid?.scrollView.isHidden))"
        throw NSError(domain: "BaileyTests.DelimitedGridInteraction", code: 1, userInfo: [
            NSLocalizedDescriptionKey: "Native CSV grid did not show \(value): \(detail)"
        ])
    }
}
