import AppKit
import Darwin
import Foundation
import SwiftUI
import UniformTypeIdentifiers
import XCTest
@testable import Bailey

@MainActor
final class DelimitedTablePresentationTests: XCTestCase {
    func testBulkCSVEditsSaveAfterSwitchOrCloseAndShareUndo() async throws {
        guard let sample = ProcessInfo.processInfo.environment["BAILEY_PREVIEW_ACCEPTANCE_ROOT"] else {
            throw XCTSkip("Set BAILEY_PREVIEW_ACCEPTANCE_ROOT for the exact 100k CSV")
        }
        let original = URL(fileURLWithPath: sample).appendingPathComponent("tables/100000行.csv")
        let raw = try Data(contentsOf: original)
        XCTAssertEqual(raw.count, 6_634_189)
        let phrase = "字面内容"
        let replacement = "不同内容更长"
        let pasted = "粘贴的一格"
        let originalText = String(decoding: raw, as: UTF8.self)
        XCTAssertEqual(originalText.components(separatedBy: "," + phrase + ",").count - 1, 99_900)
        XCTAssertEqual(originalText.components(separatedBy: ",=1+1,").count - 1, 100)
        let replacementBytes = Data(originalText.replacingOccurrences(of: "," + phrase + ",",
                                                                      with: "," + replacement + ",").utf8)
        let pastedField = "," + pasted + ","
        let pasteBytes = Data(originalText.replacingOccurrences(of: "," + phrase + ",", with: pastedField)
            .replacingOccurrences(of: ",=1+1,", with: pastedField).utf8)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let neighborURL = directory.appendingPathComponent("Other.txt")
        try Data("The next editor is available.".utf8).write(to: neighborURL)

        func wait(_ condition: () -> Bool) async throws {
            let end = ContinuousClock.now.advanced(by: .seconds(30))
            while !condition() {
                guard ContinuousClock.now < end else { throw WorkspaceError.timedOut }
                try await Task.sleep(for: .milliseconds(5))
            }
        }

        for action in ["replace", "paste"] {
            let copy = directory.appendingPathComponent(action + ".csv")
            try FileManager.default.copyItem(at: original, to: copy)
            let project = Project(customDirectory: directory.path, layout: .init())
            project.openLocalFile(neighborURL.path)
            let neighbor = try XCTUnwrap(project.selectedTab)
            project.openLocalFile(copy.path)
            let pane = try XCTUnwrap(project.selectedTab)
            guard case .file(let file) = pane.content else { return XCTFail("Missing actual CSV tab") }
            let host = NSHostingView(rootView: AnyView(FileViewerView(file: file).id(pane.id)))
            host.sizingOptions = []
            let window = NSWindow(contentRect: .init(x: -1800, y: -1800, width: 820, height: 460),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.orderBack(nil)
            defer { window.close(); project.terminateAll() }
            func switchToNeighbor() {
                project.selectTab(neighbor.id)
                XCTAssertEqual(project.selectedTabID, neighbor.id)
                guard case .file(let selected) = neighbor.content else { return XCTFail("Missing neighboring source tab") }
                host.rootView = AnyView(FileViewerView(file: selected).id(neighbor.id))
                host.layoutSubtreeIfNeeded()
            }
            try await wait {
                host.layoutSubtreeIfNeeded()
                return file.delimitedTable.grid?.table.numberOfRows == 100_000
                    && file.delimitedTable.parsed?.requestID == file.textPreviewRequestID
            }
            let snapshot = try XCTUnwrap(file.delimitedTable.parsed)
            let grid = try XCTUnwrap(file.delimitedTable.grid)
            let originalStorage = file.nativeTextStorage
            let originalUndo = file.documentUndoManager
            let scope = DelimitedTablePresentation.FieldScope(rows: nil, columns: IndexSet(integer: 4), selection: nil)
            if action == "replace" {
                let accepted = try XCTUnwrap(file.submitDelimitedEdit(
                    .replace(scope, query: phrase, with: replacement, single: nil), using: snapshot
                ))
                XCTAssertTrue(file.hasPendingDelimitedEdit)
                switchToNeighbor()
                let committed = await accepted.value
                XCTAssertTrue(committed)
                XCTAssertTrue(file.nativeTextStorage === originalStorage)
                XCTAssertTrue(file.documentUndoManager === originalUndo)
                XCTAssertEqual(Data(file.text.utf8), replacementBytes)
                await file.save()
                XCTAssertEqual(try Data(contentsOf: copy), replacementBytes)
                XCTAssertFalse(file.isDirty)

                file.documentUndoManager.undo()
                XCTAssertEqual(Data(file.text.utf8), raw)
                await file.save()
                XCTAssertEqual(try Data(contentsOf: copy), raw)
                XCTAssertFalse(file.isDirty)

                file.documentUndoManager.redo()
                XCTAssertEqual(Data(file.text.utf8), replacementBytes)
                await file.save()
                XCTAssertEqual(try Data(contentsOf: copy), replacementBytes)
                XCTAssertFalse(file.isDirty)
                project.close(pane)
            } else {
                grid.table.select(.init(row: 0, column: 4), reveal: true)
                grid.paste(Array(repeating: pasted, count: 100_000).joined(separator: "\n"))
                XCTAssertTrue(file.hasPendingDelimitedEdit)
                switchToNeighbor()
                project.close(pane)
                try await wait { !project.tabs.contains(where: { $0.id == pane.id }) }
                XCTAssertEqual(try Data(contentsOf: copy), pasteBytes)
            }
            XCTAssertFalse(project.tabs.contains(where: { $0.id == pane.id }))
            XCTAssertEqual(project.selectedTabID, neighbor.id)
            XCTAssertEqual(try Data(contentsOf: original), raw)
        }
    }

    func testSmallCSVAndTSVTransactionsKeepLiteralQuotingAndCloseConflicts() async throws {
        for (suffix, separator, edits) in [("csv", ",", 1), ("tsv", "\t", 10)] {
            let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: directory) }
            let url = directory.appending(path: "mixed." + suffix)
            let header = ["key", "note", "tail"].joined(separator: separator) + "\r\n"
            let oldField = "\"old \"\"quoted\"\"\""
            let newField = "\"中文\(separator)🧪\r\n继续 \"\"引用\"\"\""
            let newValue = "中文\(separator)🧪\r\n继续 \"引用\""
            func body(replacing count: Int) -> String {
                header + (0..<12).map { row in
                    let ending = row == 11 ? "" : ["\r\n", "\n", "\r"][row % 3]
                    return [String(row), row < count ? newField : oldField, "untouched"]
                        .joined(separator: separator) + ending
                }.joined()
            }
            let before = body(replacing: 0)
            let expected = body(replacing: edits)
            try Data(before.utf8).write(to: url)
            let project = Project(customDirectory: directory.path, layout: .init())
            project.openLocalFile(url.path)
            let pane = try XCTUnwrap(project.selectedTab)
            guard case .file(let file) = pane.content else { return XCTFail("Expected real file owner") }
            defer { project.terminateAll() }
            try await file.waitForText()
            let loaded = try await file.delimitedSnapshot()
            let snapshot = try XCTUnwrap(loaded)
            let updates = Dictionary(uniqueKeysWithValues: (1...edits).map {
                (DelimitedTablePresentation.Cell(row: $0, column: 1), newValue)
            })
            let accepted = try XCTUnwrap(file.submitDelimitedEdit(.cells(updates), using: snapshot))
            let external = Data(("External" + separator + "kept\n").utf8)
            if suffix == "tsv" {
                try external.write(to: url, options: .atomic)
                project.close(pane)
            }
            let succeeded = await accepted.value
            XCTAssertTrue(succeeded)
            let deadline = ContinuousClock.now.advanced(by: .seconds(8))
            while suffix == "tsv" && (file.autoSaveSuspendedForClose || !file.canCompareSaveConflict) {
                guard ContinuousClock.now < deadline else { throw WorkspaceError.timedOut }
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertEqual(Data(file.text.utf8), Data(expected.utf8))
            if suffix == "tsv" {
                XCTAssertTrue(project.tabs.contains { $0 === pane })
                XCTAssertTrue(file.isDirty)
                XCTAssertTrue(file.canCompareSaveConflict)
                XCTAssertEqual(try Data(contentsOf: url), external)
            } else {
                await file.save()
                XCTAssertEqual(try Data(contentsOf: url), Data(expected.utf8))
                XCTAssertFalse(file.isDirty)
            }
        }
    }

    func testProductionGridFirstCellSeparatesFileReadIndexAndNativeDisplay() async throws {
        guard let root = ProcessInfo.processInfo.environment["BAILEY_PREVIEW_ACCEPTANCE_ROOT"] else {
            throw XCTSkip("Set BAILEY_PREVIEW_ACCEPTANCE_ROOT for boundary and 100k-row fixture acceptance")
        }
        let small = FileManager.default.temporaryDirectory.appending(path: "\(UUID()).csv")
        try Data("name,value\r\nsmall,12\r\n".utf8).write(to: small)
        defer { try? FileManager.default.removeItem(at: small) }
        let cases: [(URL, Int?)] = [(small, 1),
            (URL(fileURLWithPath: root).appending(path: "边界测试/刚好小于32MiB.csv"), 1),
            (URL(fileURLWithPath: root).appending(path: "tables/100000行.csv"), nil)]
        let clock = ContinuousClock()
        for (url, expectedRows) in cases {
            let begin = clock.now
            let data = try Data(contentsOf: url)
            let disk = clock.now
            let decoded = try await TextFileEncoding.decode(data, path: url.path,
                backend: LocalWorkspaceBackend.shared, override: nil).get()
            let decode = clock.now
            XCTAssertTrue(decoded.preservesOriginalBytes)
            let reencode = clock.now
            let baseline = WorkspaceFileVersion(data: data)
            let stamped = clock.now
            let automatic = try await DelimitedTableIndex.parse(decoded.text, preferred: .comma)
            let parsed = clock.now
            let known = try await DelimitedTableIndex.parse(decoded.text, preferred: .comma, selected: automatic.separator)
            let selected = clock.now
            let projection = try await DelimitedTablePresentation.evaluate(source: decoded.text, index: automatic,
                                                                          configuration: .init())
            let projected = clock.now
            XCTAssertEqual(automatic.records.count, known.records.count)
            XCTAssertNil(automatic.issue)
            XCTAssertFalse(automatic.hasAmbiguousSeparator)
            if let expectedRows { XCTAssertEqual(projection.rows.count, expectedRows) }
            print("GRID stages \(url.lastPathComponent) bytes \(data.count): disk \(begin.duration(to: disk)); decode \(disk.duration(to: decode)); byte round-trip \(decode.duration(to: reencode)); fingerprint \(reencode.duration(to: stamped)); auto-index \(stamped.duration(to: parsed)); known separator index \(parsed.duration(to: selected)); display projection \(selected.duration(to: projected))")

            let file = FileTab(path: url.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
            let host = NSHostingView(rootView: AnyView(FileViewerView(file: file)))
            let window = NSWindow(contentRect: .init(x: -2000, y: -2000, width: 820, height: 460),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close(); file.retireContent() }
            let start = clock.now
            window.contentView = host
            func waitForCell() async throws -> (ContinuousClock.Instant, ContinuousClock.Instant, String) {
                var ready: ContinuousClock.Instant?, indexed: ContinuousClock.Instant?
                let deadline = clock.now.advanced(by: .seconds(30))
                while clock.now < deadline {
                    host.layoutSubtreeIfNeeded()
                    if case .text = file.content, ready == nil { ready = clock.now }
                    if file.delimitedTable.parsed != nil, indexed == nil { indexed = clock.now }
                    if let grid = file.delimitedTable.grid, grid.table.numberOfRows > 0,
                       let cell = grid.table.documentView(atColumn: 1, row: 0, makeIfNecessary: true),
                       let field = (cell as? NSTextField) ?? cell.subviews.compactMap({ $0 as? NSTextField }).first {
                        window.displayIfNeeded()
                        return (try XCTUnwrap(ready), try XCTUnwrap(indexed), field.stringValue)
                    }
                    try await Task.sleep(for: .milliseconds(5))
                }
                throw WorkspaceError.timedOut
            }
            let first = try await waitForCell(), painted = clock.now
            XCTAssertEqual(file.delimitedTable.grid?.table.numberOfRows, projection.rows.count)
            let projectedField = try XCTUnwrap(automatic.field(record: projection.rows[0], column: 1))
            XCTAssertEqual(first.2, projectedField.value(in: decoded.text as NSString, limit: DelimitedTableIndex.displayLimit))
            host.rootView = AnyView(Color.clear)
            host.layoutSubtreeIfNeeded()
            let warm = clock.now
            host.rootView = AnyView(FileViewerView(file: file))
            let again = try await waitForCell(), warmPainted = clock.now
            XCTAssertEqual(again.2, first.2)
            XCTAssertEqual(WorkspaceFileVersion(data: try Data(contentsOf: url)), baseline)
            XCTAssertFalse(file.isDirty)

            let native = file.nativeTextStorage
            let undo = file.documentUndoManager
            let revision = file.fileContentRevision
            let refresh = clock.now
            file.reloadFromDiskIfClean()
            try await file.waitForText()
            let refreshed = clock.now
            XCTAssertTrue(file.nativeTextStorage === native, "Matching original bytes must not replace native text")
            XCTAssertTrue(file.documentUndoManager === undo)
            XCTAssertEqual(file.fileContentRevision, revision)
            print("GRID same-byte refresh \(url.lastPathComponent): \(refresh.duration(to: refreshed))")
            if let value = ProcessInfo.processInfo.environment["BAILEY_UNCHANGED_RELOAD_BUDGET_MS"],
               let budget = Double(value), data.count == (32 << 20) - 1 {
                XCTAssertLessThan(refresh.duration(to: refreshed), .milliseconds(budget),
                                  "Opt-in machine budget for refreshing unchanged source bytes")
            }
            if let value = ProcessInfo.processInfo.environment["BAILEY_GRID_READY_BUDGET_MS"],
               let budget = Double(value), data.count == (32 << 20) - 1 {
                XCTAssertLessThan(start.duration(to: first.0), .milliseconds(budget),
                                  "Opt-in machine budget for file-ready before table parsing")
            }
            if let value = ProcessInfo.processInfo.environment["BAILEY_GRID_INDEX_BUDGET_MS"],
               let budget = Double(value), data.count == (32 << 20) - 1 {
                XCTAssertLessThan(stamped.duration(to: parsed), .milliseconds(budget),
                                  "Opt-in machine budget for automatic delimiter indexing")
            }
            if let value = ProcessInfo.processInfo.environment["BAILEY_GRID_FIRST_CELL_BUDGET_MS"],
               let budget = Double(value), data.count == (32 << 20) - 1 {
                XCTAssertLessThan(start.duration(to: painted), .milliseconds(budget),
                                  "Opt-in machine budget for a real native grid cell")
            }
            print("GRID first cell \(url.lastPathComponent): file-ready \(start.duration(to: first.0)); until-index \(first.0.duration(to: first.1)); native grid \(first.1.duration(to: painted)); total \(start.duration(to: painted)); retained-tab return \(warm.duration(to: warmPainted))")
        }
    }

    func testSingleCellNativeEditDoesNotRebindUnrelatedCells() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "single-cell-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        func fixture(rows: Int, columns: Int) -> Data {
            var csv = (0..<columns).map { "C\($0)" }.joined(separator: ",") + "\r\n"
            for row in 0..<rows {
                csv += (0..<columns).map { "\(row):\($0)" }.joined(separator: ",") + "\r\n"
            }
            return Data(csv.utf8)
        }
        var cases = [("small", fixture(rows: 30, columns: 12), 30, 3)]
        if let sample = ProcessInfo.processInfo.environment["BAILEY_PREVIEW_ACCEPTANCE_ROOT"] {
            let tall = URL(fileURLWithPath: sample).appending(path: "tables/100000行.csv")
            cases += [("100k", try Data(contentsOf: tall), 100_000, 3),
                      ("wide", fixture(rows: 120, columns: 512), 120, 250)]
        }
        for (label, bytes, rowCount, column) in cases {
            let path = root.appending(path: label + ".csv")
            try bytes.write(to: path)
            let file = FileTab(path: path.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
            file.autoSaveSuspendedForClose = true
            defer { file.retireContent() }
            let host = NSHostingView(rootView: FileViewerView(file: file, rendersOnlyPreview: true))
            let window = NSWindow(contentRect: .init(x: -1800, y: -1800, width: 720, height: 350),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.orderBack(nil)
            defer { window.close() }
            func waitForGrid(_ condition: (DelimitedGrid) -> Bool) async throws -> DelimitedGrid {
                let deadline = ContinuousClock.now.advanced(by: .seconds(8))
                repeat {
                    host.layoutSubtreeIfNeeded(); window.displayIfNeeded()
                    if let grid = file.delimitedTable.grid, condition(grid) { return grid }
                    try await Task.sleep(for: .milliseconds(5))
                } while ContinuousClock.now < deadline
                throw WorkspaceError.timedOut
            }
            let grid = try await waitForGrid { $0.table.numberOfRows == rowCount }
            let row = rowCount / 2, untouchedColumn = column - 1
            let cell = DelimitedTablePresentation.Cell(row: row, column: column)
            grid.table.select(cell, reveal: true)
            host.layoutSubtreeIfNeeded(); window.displayIfNeeded()
            let origin = grid.scrollView.contentView.bounds.origin
            let peer = try XCTUnwrap(grid.table.documentView(atColumn: untouchedColumn, row: row, makeIfNecessary: false)
                                      as? NSTextField)
            let untouchedValue = peer.stringValue
            let marker = "original native view has not been rebound"
            let before = try XCTUnwrap(file.delimitedTable.parsed)
            let field = try XCTUnwrap(before.index.field(record: row + 1, column: column))
            let original = field.value(in: before.source as NSString)
            let chosen = "已改"
            let quoted = field.source.length > 0 && (before.source as NSString).character(at: field.source.location) == 34
            let expected = (before.source as NSString).replacingCharacters(
                in: field.source, with: DelimitedTableMutation.escape(chosen, separator: before.index.separator, quoted: quoted))
            func visible(_ text: String, revision old: String) async throws {
                _ = try await waitForGrid {
                    $0.table.window === window &&
                    file.delimitedTable.parsed?.requestID == file.textPreviewRequestID &&
                    file.textPreviewRequestID != old && !file.hasPendingDelimitedEdit &&
                    ($0.table.documentView(atColumn: column, row: row, makeIfNecessary: false) as? NSTextField)?.stringValue == text
                }
                XCTAssertTrue(file.delimitedTable.grid === grid)
                XCTAssertEqual(grid.table.numberOfRows, rowCount)
                XCTAssertEqual(grid.table.selection.caret, cell)
                XCTAssertEqual(grid.scrollView.contentView.bounds.minX, origin.x, accuracy: 1, label)
                XCTAssertEqual(grid.scrollView.contentView.bounds.minY, origin.y, accuracy: 1, label)
                XCTAssertTrue(window.firstResponder === grid.table)
                let after = grid.table.documentView(atColumn: untouchedColumn, row: row, makeIfNecessary: false) as? NSTextField
                XCTAssertTrue(after === peer, "\(label): retain the unaffected realized cell")
                XCTAssertEqual(after?.stringValue, marker, "\(label): do not rebind an unaffected realized cell")
            }
            XCTAssertTrue(window.makeFirstResponder(grid.table))
            grid.table.onEdit(cell)
            let editor = try XCTUnwrap(grid.activeEditor)
            editor.insertText(chosen, replacementRange: editor.selectedRange())
            peer.stringValue = marker
            let started = ContinuousClock.now
            print("CSV_EDIT_RECEIPT START \(label) \(rowCount)x\(grid.table.documentColumnCount)")
            editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
            try await visible(chosen, revision: before.requestID)
            print("CSV_EDIT_RECEIPT COMMITTED \(label) \(started.duration(to: .now))")
            let edited = file.textPreviewRequestID
            file.documentUndoManager.undo()
            try await visible(original, revision: edited)
            XCTAssertFalse(file.isDirty)
            let undone = file.textPreviewRequestID
            file.documentUndoManager.redo()
            try await visible(chosen, revision: undone)
            XCTAssertTrue(file.isDirty)
            await file.save()
            XCTAssertEqual(try Data(contentsOf: path), Data(expected.utf8))
            peer.stringValue = untouchedValue
            print("CSV_EDIT_RECEIPT END \(label)")
        }
    }

    func testSingleCellProjectsChangedSortFilterWithoutChangingRowHeightOrOtherColumnWidth() async throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "\(UUID()).csv")
        let original = "id,value,note\r\nA,1,one\r\nB,2,two\r\nC,3,three\r\n"
        try Data(original.utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let file = FileTab(path: url.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        file.autoSaveSuspendedForClose = true
        defer { file.retireContent() }
        let host = NSHostingView(rootView: FileViewerView(file: file, rendersOnlyPreview: true))
        let window = NSWindow(contentRect: .init(x: -1700, y: -1700, width: 720, height: 350),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        defer { window.close() }

        func value(_ grid: DelimitedGrid, _ row: Int, _ column: Int) -> String? {
            (grid.table.documentView(atColumn: column, row: row, makeIfNecessary: false) as? NSTextField)?.stringValue
        }
        func wait(sourceFile: StaticString = #filePath, line: UInt = #line,
                  _ condition: (DelimitedGrid) -> Bool) async throws -> DelimitedGrid {
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            repeat {
                host.layoutSubtreeIfNeeded(); window.displayIfNeeded()
                if let grid = file.delimitedTable.grid, !file.hasPendingDelimitedEdit, condition(grid) { return grid }
                try await Task.sleep(for: .milliseconds(5))
            } while ContinuousClock.now < deadline
            XCTFail("Timed out waiting for the native CSV state (search index: \(String(describing: file.delimitedTable.matchPosition)))",
                    file: sourceFile, line: line)
            throw WorkspaceError.timedOut
        }

        let sort = [DelimitedTablePresentation.Sort(column: 1, ascending: true)]
        file.delimitedTable.configuration.sort = sort
        let grid = try await wait { $0.table.numberOfRows == 3 && value($0, 2, 0) == "C" }
        let pinnedWidth = grid.table.documentColumns[0].width + 44
        try XCTUnwrap(grid.table.nativeColumn(for: 0)).width = pinnedWidth
        func edit(_ text: String, row: Int, column: Int) throws {
            grid.table.onEdit(.init(row: row, column: column))
            let editor = try XCTUnwrap(grid.activeEditor)
            editor.insertText(text, replacementRange: editor.selectedRange())
            editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        }
        try edit("9", row: 1, column: 1)
        _ = try await wait { value($0, 1, 0) == "C" && value($0, 2, 0) == "B" &&
            value($0, 2, 1) == "9" }
        XCTAssertEqual(grid.table.selection.caret, .init(row: 2, column: 1), "Selection follows the physical record")
        XCTAssertTrue(window.firstResponder === grid.table)
        file.documentUndoManager.undo()
        _ = try await wait { value($0, 1, 0) == "B" && value($0, 1, 1) == "2" }
        XCTAssertEqual(file.delimitedTable.configuration.sort, sort)
        XCTAssertEqual(grid.table.selection.caret, .init(row: 1, column: 1))
        file.documentUndoManager.redo()
        _ = try await wait { value($0, 2, 0) == "B" && value($0, 2, 1) == "9" }

        file.delimitedTable.configuration.filters[0] = "B"
        _ = try await wait { $0.table.numberOfRows == 1 && value($0, 0, 0) == "B" }
        try edit("Z", row: 0, column: 0)
        _ = try await wait { $0.table.numberOfRows == 0 }
        XCTAssertNil(grid.table.selection.caret)
        file.documentUndoManager.undo()
        _ = try await wait { $0.table.numberOfRows == 1 && value($0, 0, 0) == "B" }
        XCTAssertEqual(file.delimitedTable.configuration.filters, [0: "B"])

        file.delimitedTable.configuration = .init()
        _ = try await wait { $0.table.numberOfRows == 3 && value($0, 0, 2) == "one" }
        let baseHeight = grid.table.rect(ofRow: 0).height
        let baseWidth = grid.table.documentColumns[2].width
        let multiline = "A considerably wider sampled field\r\n第二行"
        try edit(multiline, row: 0, column: 2)
        _ = try await wait { value($0, 0, 2) == multiline }
        XCTAssertEqual(grid.table.rect(ofRow: 0).height, baseHeight, accuracy: 1)
        XCTAssertEqual(grid.table.documentColumns[2].width, baseWidth, accuracy: 1,
                       "Editing changes the field, not its row height or automatic column width")
        XCTAssertEqual(grid.table.documentColumns[0].width, pinnedWidth)
        file.documentUndoManager.undo()
        _ = try await wait { value($0, 0, 2) == "one" }
        XCTAssertEqual(grid.table.rect(ofRow: 0).height, baseHeight, accuracy: 1)
        XCTAssertEqual(grid.table.documentColumns[2].width, baseWidth, accuracy: 1)
        file.documentUndoManager.redo()
        _ = try await wait { value($0, 0, 2) == multiline }
        XCTAssertEqual(grid.table.rect(ofRow: 0).height, baseHeight, accuracy: 1)
        XCTAssertEqual(grid.table.documentColumns[2].width, baseWidth, accuracy: 1)

        let settings = AppSettings.shared
        let startingSize = settings.tableFontSize
        let zoom = startingSize == 18 ? 24.0 : 18.0
        defer { settings.setFontSize(startingSize, for: .table) }
        func shownFont(_ grid: DelimitedGrid) -> CGFloat? {
            (grid.table.documentView(atColumn: 0, row: 0, makeIfNecessary: false) as? NSTextField)?.font?.pointSize
        }
        settings.setFontSize(zoom, for: .table)
        _ = try await wait { shownFont($0) == CGFloat(zoom) }
        XCTAssertEqual(grid.table.documentColumns[0].width, pinnedWidth * CGFloat(zoom / startingSize), accuracy: 1)
        settings.setFontSize(startingSize, for: .table)
        _ = try await wait { shownFont($0) == CGFloat(startingSize) }
        XCTAssertEqual(grid.table.documentColumns[0].width, pinnedWidth, accuracy: 1)

        let controls = file.delimitedTable
        controls.presentFind()
        controls.query = "第二行"
        _ = try await wait { controls.matchPosition == 0 && $0.selectedFieldValue() == nil }
        try edit("does not match", row: 0, column: 2)
        _ = try await wait { value($0, 0, 2) == "does not match" }
        _ = try await wait { controls.matchPosition == nil && $0.selectedFieldValue() == "does not match" }
        file.documentUndoManager.undo()
        _ = try await wait { value($0, 0, 2) == multiline && controls.matchPosition == 0
            && $0.selectedFieldValue() == nil }
        file.documentUndoManager.redo()
        _ = try await wait { value($0, 0, 2) == "does not match" && controls.matchPosition == nil
            && $0.selectedFieldValue() == "does not match" }
        file.documentUndoManager.undo()
        _ = try await wait { value($0, 0, 2) == multiline && controls.matchPosition == 0
            && $0.selectedFieldValue() == nil }
        controls.dismissFind()
        await file.save()
        let expected = "id,value,note\r\nA,1,\"\(multiline)\"\r\nB,9,two\r\nC,3,three\r\n"
        XCTAssertEqual(try Data(contentsOf: url), Data(expected.utf8))
    }

    func testDecodeByteProofAgreesWithStrictWriterWithoutWeakeningEncodingOrNULRules() async throws {
        let content = "a,b\r\n👋🏽,e\u{301}\n\u{FEFF},tail"
        let plain = Data(content.utf8), prefix = Data([0xef, 0xbb, 0xbf])
        let rejected = [Data([0xc0, 0x80]), Data([0xef, 0xbf]), Data("x,\u{0}y".utf8),
                        Data([0xff, 0xfe, 0x00, 0x00])]
        var fixtures: [(Data, TextFileEncoding?)] = rejected.map { ($0, nil) }
        fixtures += [(Data(), nil), (plain, nil), (Data([0x21]) + plain, .utf8)]
        for count in 1...3 {
            let bytes = (0..<count).reduce(plain) { payload, _ in prefix + payload }
            fixtures += [(bytes, nil), (bytes, .utf8), (bytes, .utf8BOM)]
        }
        for (encoding, sample) in [
            (TextFileEncoding.utf16LEBOM, content), (.utf16BEBOM, content),
            (.gbk, "行,值\r\n"), (.gb18030, "行,值\r\n"),
            (.shiftJIS, "日本語,値\n"), (.latin1, "é,é\r"), (.windows1252, "€,è\n")
        ] {
            fixtures.append((try XCTUnwrap(encoding.encoded(sample)), encoding))
        }
        let missingSignature = await TextFileEncoding.decode(plain, path: "source.csv",
            backend: LocalWorkspaceBackend.shared, override: .utf8BOM)
        guard case .failure(.invalidContents(TextFileEncoding.utf8BOM.name)) = missingSignature else {
            return XCTFail("An explicit BOM encoding must not accept a missing signature")
        }
        for (bytes, chosen) in fixtures {
            // A Data slice with a nonzero start index must obey the same BOM and
            // exact-byte rules as an independently allocated buffer.
            for input in [bytes, (Data([0x21]) + bytes).dropFirst()] {
                switch await TextFileEncoding.decode(input, path: "source.csv", backend: LocalWorkspaceBackend.shared,
                                                     override: chosen) {
                case .success(let doc):
                    XCTAssertFalse(rejected.contains(input))
                    XCTAssertEqual(doc.preservesOriginalBytes, doc.encoding.encoded(doc.text) == bytes)
                case .failure:
                    XCTAssertTrue(rejected.contains(input))
                }
            }
        }
    }

    func testFirstRecordAlwaysRemainsHeader() async throws {
        for separator in DelimitedTableIndex.Separator.allCases {
            let delimiter = String(UnicodeScalar(separator.rawValue)!)
            for (source, rows) in [("", [] as [Int]), ("needle", []), ("needle\nneedle\nother", [1, 2])] {
                let index = try await DelimitedTableIndex.parse(source, preferred: separator, selected: separator)
                let display = try await DelimitedTablePresentation.evaluate(source: source, index: index, configuration: .init())
                XCTAssertEqual(Array(display.rows), rows)
                let scope = DelimitedTablePresentation.FieldScope(rows: nil, columns: IndexSet(integer: 0), selection: nil)
                XCTAssertFalse(scope.contains(.init(row: 0, column: 0), in: index))
                let matches = try await DelimitedTablePresentation.countOccurrences("needle", in: scope, source: source, index: index)
                XCTAssertEqual(matches, rows.isEmpty ? 0 : 1)
                let changes = try await DelimitedTableMutation.prepare(.replace(scope, query: "needle", with: "changed", single: nil), source: source, index: index, encoding: .utf8).replacements
                let edited = NSMutableString(string: source)
                for change in changes { edited.replaceCharacters(in: change.range, with: change.new) }
                XCTAssertEqual(edited as String, rows.isEmpty ? source : "needle\nchanged\nother")
            }
            let source = ["Name", "Value"].joined(separator: delimiter)
            let index = try await DelimitedTableIndex.parse(source, preferred: separator, selected: separator)
            let display = try await DelimitedTablePresentation.evaluate(source: source, index: index, configuration: .init(sort: [.init(column: 0, ascending: false)]))
            XCTAssertTrue(display.rows.isEmpty)
        }
    }

    func testMatchIndexFindsInsertionPointInDisplayOrder() async throws {
        let source = "A,B,C\nneedle,x,needle\nx,x,needle\nneedle,x,x"
        let index = try await DelimitedTableIndex.parse(source, preferred: .comma, selected: .comma)
        let display = try await DelimitedTablePresentation.evaluate(source: source, index: index, configuration: .init())
        let matches = try await display.find("needle", source: source, index: index)
        XCTAssertEqual(Array(matches), [.init(row: 0, column: 0), .init(row: 0, column: 2),
                                 .init(row: 1, column: 2), .init(row: 2, column: 0)])
        for row in 0...3 {
            for column in 0...3 {
                let caret = DelimitedTablePresentation.Cell(row: row, column: column)
                let expected = matches.firstIndex { ($0.row, $0.column) >= (row, column) } ?? matches.count
                XCTAssertEqual(matches.index(atOrAfter: caret), expected)
                XCTAssertEqual(DelimitedTablePresentation.Matches().index(atOrAfter: caret), 0)
            }
        }
    }

    func testFindIndexesTheLastDisplayedColumnWithoutAliasingTheNextRow() async throws {
        let width = DelimitedTableIndex.maximumColumns + 1
        let head = (0..<width).map { "C\($0)" }.joined(separator: ",")
        func row(column: Int) -> String {
            (0..<width).map { ($0 == column || $0 == width - 1) ? "needle" : "x" }
                .joined(separator: ",")
        }
        let source = [head, row(column: width - 2), row(column: 0)].joined(separator: "\n")
        let index = try await DelimitedTableIndex.parse(source, preferred: .comma, selected: .comma)
        XCTAssertNil(index.issue)
        XCTAssertEqual(index.columnCount, width)
        let presentation = try await DelimitedTablePresentation.evaluate(source: source, index: index,
                                                                         configuration: .init())
        let matches = try await presentation.find("needle", source: source, index: index)
        XCTAssertEqual(Array(matches), [.init(row: 0, column: width - 2), .init(row: 1, column: 0)])
        XCTAssertEqual(matches.index(atOrAfter: .init(row: 0, column: width - 1)), 1)
        XCTAssertEqual(matches.index(atOrAfter: .init(row: 1, column: -1)), 1)
        XCTAssertEqual(matches.index(atOrAfter: .init(row: 1, column: 1)), 2)
        XCTAssertEqual(matches.index(atOrAfter: .init(row: 0, column: Int.max)), 1)
        XCTAssertEqual(matches.index(atOrAfter: .init(row: Int.min, column: Int.max)), 0)
        XCTAssertEqual(matches.index(atOrAfter: .init(row: Int.max, column: Int.min)), 2)
    }

    func testFindIndexUsesUnsignedCoordinatesPastTheSignedBoundary() async throws {
        let upperRow = (Int(Int32.max) + 1) / DelimitedTableIndex.maximumColumns
        let source = "Value\n" + String(repeating: "x\n", count: upperRow) + "needle\n"
        let index = try await DelimitedTableIndex.parse(source, preferred: .comma, selected: .comma)
        XCTAssertNil(index.issue)
        let presentation = try await DelimitedTablePresentation.evaluate(source: source, index: index,
                                                                         configuration: .init())
        let matches = try await presentation.find("needle", source: source, index: index)
        XCTAssertEqual(Array(matches), [.init(row: upperRow, column: 0)])
        XCTAssertEqual(matches.index(atOrAfter: .init(row: upperRow, column: 1)), 1)
    }

    func testEmptyFindQueryDoesNotMatchEmptyFieldsAcrossDelimiters() async throws {
        for separator in DelimitedTableIndex.Separator.allCases {
            let delimiter = String(UnicodeScalar(separator.rawValue)!)
            let source = ["Name,Value,Note", "Shown,,needle", "Hidden,\"\",needle", "Shown,7,other", "Shown,\"open"]
                .map { $0.replacingOccurrences(of: ",", with: delimiter) }.joined(separator: "\n")
            let index = try await DelimitedTableIndex.parse(source, preferred: separator, selected: separator)
            XCTAssertNotNil(index.issue)
            let active = try await DelimitedTablePresentation.evaluate(
                source: source, index: index, configuration: .init(filters: [0: "Shown"]))
            let empty = try await active.find("", source: source, index: index)
            XCTAssertTrue(empty.isEmpty)
            let matches = try await active.find("needle", source: source, index: index)
            XCTAssertEqual(Array(matches), [.init(row: 0, column: 2)])
        }
    }

    func testLiteralFieldSearchPreservesUnicodeAndFieldRelativeOffsets() async throws {
        let lines = [
            ["Name", "Target", "Other"],
            ["front", "Straße, then \"Straße\"\né", "中文👩🏾‍💻"],
            ["plain", "Straße e\u{301} STRASSE", "\u{301}éb"],
            ["boundary", "cross", "tail"],
            ["last", "ab\u{fe0f}é", "é"],
        ]
        func encode(_ field: String) -> String {
            guard field.contains(",") || field.contains("\"") || field.contains("\n")
            else { return field }
            return "\"" + field.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }
        let contents = lines.map { $0.map(encode).joined(separator: ",") }.joined(separator: "\r\n")
        let source = (NSMutableString(string: contents).copy() as! NSString) as String
        let index = try await DelimitedTableIndex.parse(source, preferred: .comma, selected: .comma)
        XCTAssertNil(index.issue)
        let presentation = try await DelimitedTablePresentation.evaluate(source: source, index: index,
                                                                         configuration: .init())
        let scope = DelimitedTablePresentation.FieldScope(rows: presentation.rows,
            columns: IndexSet(integersIn: 0..<index.columnCount), selection: nil)
        for query in ["é", "e\u{301}", "Straße", "STRASSE", "\"", "中文", "👩🏾‍💻", "cross,tail", "tail\r\nlast", "\u{301}"] {
            var cells: [DelimitedTablePresentation.Cell] = []
            var occurrences: [DelimitedTablePresentation.Occurrence] = []
            for (offset, row) in lines.dropFirst().enumerated() {
                for (column, field) in row.enumerated() {
                    let value = field as NSString
                    var start = 0
                    var foundCell = false
                    while start < value.length {
                        let range = value.range(of: query, options: [.caseInsensitive, .diacriticInsensitive],
                                                range: NSRange(location: start, length: value.length - start))
                        guard range.location != NSNotFound, range.length > 0 else { break }
                        if !foundCell { cells.append(.init(row: offset, column: column)); foundCell = true }
                        occurrences.append(.init(cell: .init(row: offset + 1, column: column), range: range))
                        start = NSMaxRange(range)
                    }
                }
            }
            let found = try await presentation.find(query, source: source, index: index)
            XCTAssertEqual(Array(found), cells, query)
            let count = try await DelimitedTablePresentation.countOccurrences(query, in: scope, source: source, index: index)
            XCTAssertEqual(count, occurrences.count, query)
            guard let firstCell = cells.first,
                  let first = occurrences.first else { continue }
            let next = try await presentation.nextVisibleOccurrence(query, from: found,
                at: firstCell, after: nil, selection: nil, source: source, index: index)
            XCTAssertEqual(next, first, query)
            if occurrences.count > 1 {
                let following = try await presentation.nextVisibleOccurrence(query, from: found,
                    at: firstCell, after: next, selection: nil, source: source, index: index)
                XCTAssertEqual(following, occurrences[1], query)
            }
        }
    }

    func testVisibleReplacementCountReusesHitsWithoutOmittingRepeatedOccurrences() async throws {
        let source = "Name,Flag,Value\r\nC,Shown,\"Éé\"\"É\"\r\n"
            + "B,Hidden,EEEEEE\r\nA,Shown,é e\u{301}\r\nD,Shown,no match"
        let index = try await DelimitedTableIndex.parse(source, preferred: .comma, selected: .comma)
        let display = try await DelimitedTablePresentation.evaluate(source: source, index: index,
            configuration: .init(filters: [1: "Shown"], sort: [.init(column: 0, ascending: true)]))
        XCTAssertEqual(Array(display.rows), [3, 1, 4])
        let columns = IndexSet(integersIn: 0..<index.columnCount)
        let visible = DelimitedTablePresentation.FieldScope(rows: display.rows, columns: columns, selection: nil)
        let total = DelimitedTablePresentation.FieldScope(rows: nil, columns: columns, selection: nil)
        let matches = try await display.find("é", source: source, index: index)
        XCTAssertEqual(Array(matches), [.init(row: 0, column: 2), .init(row: 1, column: 2)])
        let counted = try await display.countVisibleOccurrences("é", in: matches, source: source, index: index)
        let scanned = try await DelimitedTablePresentation.countOccurrences("é", in: visible, source: source, index: index)
        let all = try await DelimitedTablePresentation.countOccurrences("é", in: total, source: source, index: index)
        XCTAssertEqual(counted, 5)
        XCTAssertEqual(counted, scanned)
        XCTAssertGreaterThan(all, counted)
        let empty = try await display.find("not-in-document", source: source, index: index)
        let emptyCount = try await display.countVisibleOccurrences("not-in-document", in: empty,
                                                                   source: source, index: index)
        XCTAssertEqual(emptyCount, 0)
    }

    func testMountedCSVReplacementCountStaysWithCurrentVisibleSearch() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".csv")
        try Data("Name,Value\nAlpha,café café\nBeta,CAFÉ\n".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let file = FileTab(path: url.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        try await file.waitForText()
        defer { file.retireContent() }
        let controls = file.delimitedTable
        let parsed = try await file.delimitedSnapshot()
        XCTAssertTrue(file.canEditDelimited(try XCTUnwrap(parsed)))
        let window = NSWindow(contentRect: .init(x: -800, y: -800, width: 680, height: 480),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: CSVTableView(file: file, canFocus: { false }, onFocused: {}))
        host.frame = window.contentView?.bounds ?? .zero
        window.contentView = host
        window.orderFront(nil)
        let pid = ProcessInfo.processInfo.processIdentifier
        let nativeAX = await Task.detached {
            var windows: CFTypeRef?
            return AXUIElementCopyAttributeValue(AXUIElementCreateApplication(pid),
                                                 kAXWindowsAttribute as CFString, &windows).rawValue
        }.value
        XCTAssertEqual(nativeAX, AXError.success.rawValue)
        defer { window.contentView = nil; window.close() }

        func matchCountLabel(in node: NSObject, visited: inout Set<ObjectIdentifier>) -> String? {
            guard visited.insert(ObjectIdentifier(node)).inserted else { return nil }
            func attribute(_ name: String) -> Any? {
                node.responds(to: NSSelectorFromString(name)) ? node.value(forKey: name) : nil
            }
            let name = attribute("accessibilityIdentifier") as? String ?? ""
            let label = attribute("accessibilityLabel") as? String ?? ""
            let value = attribute("accessibilityValue") as? String ?? ""
            if name == "bailey.csv.replace-match-count" {
                return value.isEmpty ? label : value
            }
            let children = (attribute("accessibilityChildrenInNavigationOrder") as? [NSObject] ?? [])
                + (attribute("accessibilityChildren") as? [NSObject] ?? []) + ((node as? NSView)?.subviews ?? [])
            for child in children {
                if let found = matchCountLabel(in: child, visited: &visited) { return found }
            }
            return nil
        }
        func waitFor(_ stage: String, _ condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            repeat {
                host.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                if condition() { return }
                try await Task.sleep(for: .milliseconds(20))
            } while .now < deadline
            XCTFail("Timed out: \(stage); selection \(String(describing: controls.matchPosition)), rows \(controls.grid?.table.numberOfRows ?? -1)")
            throw CocoaError(.userCancelled)
        }
        func shows(_ count: Int) -> Bool {
            var visited = Set<ObjectIdentifier>()
            let value = matchCountLabel(in: host, visited: &visited)
                ?? matchCountLabel(in: window, visited: &visited)
            return value == String(localized: "Matches: \(count)", table: "Editor", bundle: Bundle(for: FileTab.self))
        }
        try await waitFor("initial grid") { controls.grid?.table.numberOfRows == 2 }
        controls.presentFind()
        controls.query = "cafe"
        try await waitFor("accepted Find selection") { controls.matchPosition != nil } // Ensure the completed Find is available.
        controls.showsReplace = true
        try await waitFor("unfiltered count 3") { shows(3) }
        controls.configuration.filters[0] = "Alpha" // Same query, invalidates the accepted projection.
        try await waitFor("filtered count 2") { controls.grid?.table.numberOfRows == 1 && shows(2) }
        controls.query = "not in this file"
        try await waitFor("changed query count 0") { controls.matchPosition == nil && shows(0) }
    }

    func testLiteralReplaceUsesNonOverlappingOccurrencesAndPinnedFields() async throws {
        let original = "Name,Left,Keep,Right\r\nShown,Café CAFÉ,\" K \",\"left\r\nright\"\n"
            + "Hidden,CAFÉ,do not touch,CAFÉ\rShown,Cafe,wider,\"Cafe\u{301}\""
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".csv")
        try Data(original.utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let file = FileTab(path: url.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        try await file.waitForText()
        file.autoSaveSuspendedForClose = true
        defer { file.retireContent() }
        let parsed = try await file.delimitedSnapshot()
        let snapshot = try XCTUnwrap(parsed)
        let presentation = try await DelimitedTablePresentation.evaluate(
            source: original, index: snapshot.index, configuration: .init(filters: [0: "Shown"]))
        XCTAssertEqual(Array(presentation.rows), [1, 3])
        var selected = DelimitedTablePresentation.Selection()
        selected.select(.init(row: 0, column: 1))
        selected.select(.init(row: 1, column: 3), adding: true)
        selected.select(.init(row: 1, column: 3), adding: true)
        let columns = IndexSet(integersIn: 0..<4)
        let selection = DelimitedTablePresentation.FieldScope(rows: presentation.rows,
                                                               columns: columns, selection: selected)
        let visible = DelimitedTablePresentation.FieldScope(rows: presentation.rows,
                                                             columns: columns, selection: nil)
        let all = DelimitedTablePresentation.FieldScope(rows: nil, columns: columns, selection: nil)
        for (scope, expected) in [(selection, 3), (visible, 4), (all, 6)] {
            let count = try await DelimitedTablePresentation.countOccurrences("cafe", in: scope, source: original, index: snapshot.index)
            XCTAssertEqual(count, expected)
        }
        let matches = try await presentation.find("cafe", source: original, index: snapshot.index)
        let first = try await presentation.nextVisibleOccurrence("cafe", from: matches, at: .init(row: 0, column: 1),
                                                                  after: nil, selection: selected, source: original, index: snapshot.index)
        let hit = try XCTUnwrap(first)
        XCTAssertEqual(hit.cell, .init(row: 1, column: 1))
        XCTAssertEqual(hit.range, NSRange(location: 0, length: 4))
        let next = try await presentation.nextVisibleOccurrence("cafe", from: matches, at: .init(row: 0, column: 1),
                                                                 after: hit, selection: selected, source: original, index: snapshot.index)
        XCTAssertEqual(next?.range, NSRange(location: 5, length: 4))
        try await requireDelimitedEdit(file, .replace(selection, query: "cafe", with: "", single: hit), using: snapshot)
        XCTAssertEqual(file.text, original.replacingOccurrences(of: "Café CAFÉ", with: " CAFÉ"))
        file.documentUndoManager.undo()
        XCTAssertEqual(Data(file.text.utf8), Data(original.utf8))
        let refreshed = try await file.delimitedSnapshot()
        try await requireDelimitedEdit(file, .replace(selection, query: "cafe", with: "café!", single: nil), using: XCTUnwrap(refreshed))
        let expected = original.replacingOccurrences(of: "Café CAFÉ", with: "café! café!")
            .replacingOccurrences(of: "\"Cafe\u{301}\"", with: "\"café!\"")
        await file.save()
        XCTAssertEqual(try Data(contentsOf: url), Data(expected.utf8))
        file.documentUndoManager.undo()
        XCTAssertEqual(Data(file.text.utf8), Data(original.utf8))
        XCTAssertFalse(file.documentUndoManager.canUndo)
        file.documentUndoManager.redo()
        XCTAssertEqual(Data(file.text.utf8), Data(expected.utf8))
    }

    func testSingleReplaceUsesCurrentCellAfterManuallyMovingAwayFromPreviousOccurrence() async throws {
        let original = "Name,Value\nA,café café\nB,café\nC,café\n"
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".csv")
        try Data(original.utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let file = FileTab(path: url.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        try await file.waitForText()
        file.autoSaveSuspendedForClose = true
        defer { file.retireContent() }
        let firstLoad = try await file.delimitedSnapshot()
        let first = try XCTUnwrap(firstLoad)
        let scope = DelimitedTablePresentation.FieldScope(rows: nil,
                                                           columns: IndexSet(integer: 1), selection: nil)
        let initial = DelimitedTablePresentation.Occurrence(cell: .init(row: 1, column: 1),
                                                            range: NSRange(location: 0, length: 4))
        try await requireDelimitedEdit(file, .replace(scope, query: "cafe", with: "café!", single: initial), using: first)
        let afterFirst = "Name,Value\nA,café! café\nB,café\nC,café\n"
        XCTAssertEqual(file.text, afterFirst)
        let load = try await file.delimitedSnapshot()
        let snapshot = try XCTUnwrap(load)
        let active = try await DelimitedTablePresentation.evaluate(source: snapshot.source, index: snapshot.index,
                                                                    configuration: .init())
        let matches = try await active.find("cafe", source: snapshot.source, index: snapshot.index)
        let previous = DelimitedTablePresentation.Occurrence(cell: initial.cell, range: NSRange(location: 0, length: 5))
        let continued = try await active.nextVisibleOccurrence("cafe", from: matches, at: .init(row: 0, column: 1),
                                                                after: previous, selection: nil, source: snapshot.source, index: snapshot.index)
        XCTAssertEqual(continued?.cell, initial.cell)
        XCTAssertEqual(continued?.range, NSRange(location: 6, length: 4))
        let moved = try await active.nextVisibleOccurrence("cafe", from: matches, at: .init(row: 2, column: 1),
                                                            after: previous, selection: nil, source: snapshot.source, index: snapshot.index)
        let hit = try XCTUnwrap(moved)
        XCTAssertEqual(hit.cell, .init(row: 3, column: 1))
        XCTAssertEqual(hit.range, NSRange(location: 0, length: 4))
        try await requireDelimitedEdit(file, .replace(scope, query: "cafe", with: "done", single: hit), using: snapshot)
        let expected = "Name,Value\nA,café! café\nB,café\nC,done\n"
        await file.save()
        XCTAssertEqual(try Data(contentsOf: url), Data(expected.utf8))
        file.documentUndoManager.undo()
        XCTAssertEqual(file.text, afterFirst)
        await file.save()
        XCTAssertEqual(try Data(contentsOf: url), Data(afterFirst.utf8))
    }

    func testLargeClearUsesOneUndoAndLeavesTheOtherFieldsAndDiskIntactUntilSave() async throws {
        let rows = 100_000
        let original = "Keep,Value\r\n" + String(repeating: "\"001\",a\n", count: rows)
        let expected = "Keep,Value\r\n" + String(repeating: "\"001\",\n", count: rows)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".csv")
        try Data(original.utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let file = FileTab(path: url.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        try await file.waitForText()
        file.autoSaveSuspendedForClose = true
        defer { file.retireContent() }
        let parsed = try await file.delimitedSnapshot()
        let snapshot = try XCTUnwrap(parsed)
        let target = DelimitedTablePresentation.FieldScope(rows: nil, columns: IndexSet(integer: 1), selection: nil)
        let started = ContinuousClock.now
        try await requireDelimitedEdit(file, .clear(target), using: snapshot)
        let applied = ContinuousClock.now
        XCTAssertEqual(file.text, expected)
        XCTAssertEqual(try Data(contentsOf: url), Data(original.utf8))
        file.documentUndoManager.undo()
        XCTAssertEqual(file.text, original)
        XCTAssertFalse(file.documentUndoManager.canUndo)
        file.documentUndoManager.redo()
        XCTAssertEqual(file.text, expected)
        print("CSV_BATCH rows=\(rows) prepare_apply=\(started.duration(to: applied)) undo_redo=\(applied.duration(to: .now))")
        await file.save()
        XCTAssertEqual(try Data(contentsOf: url), Data(expected.utf8))
    }

    func testClearingAFieldPreservesRowsAndUneditedBytes() async throws {
        let cases = [
            ("text", 0, 0, "\"\""), ("head\r\nold", 1, 0, "head\r\n\"\""),
            ("head\rvalue\ntail", 1, 0, "head\r\"\"\ntail"),
            ("head\r\nvalue\n", 1, 0, "head\r\n\n"), ("head\nvalue\r", 1, 0, "head\n\r"),
            ("head\n\"value\"\n", 1, 0, "head\n\"\"\n"),
            ("x,y\r\n1,value", 1, 1, "x,y\r\n1,"),
        ]
        for (original, row, column, expected) in cases {
            let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".csv")
            try Data(original.utf8).write(to: path)
            defer { try? FileManager.default.removeItem(at: path) }
            let file = FileTab(path: path.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
            try await file.waitForText()
            file.autoSaveSuspendedForClose = true
            defer { file.retireContent() }
            let loaded = try await file.delimitedSnapshot()
            let snapshot = try XCTUnwrap(loaded)
            try await requireDelimitedEdit(file, .cells([.init(row: row, column: column): ""]), using: snapshot)
            let refreshed = try await file.delimitedSnapshot()
            XCTAssertEqual(refreshed?.index.records.count, snapshot.index.records.count, original.debugDescription)
            XCTAssertEqual(Data(file.text.utf8), Data(expected.utf8))
            file.documentUndoManager.undo()
            XCTAssertEqual(Data(file.text.utf8), Data(original.utf8))
            XCTAssertFalse(file.isDirty)
            file.documentUndoManager.redo()
            await file.save()
            XCTAssertEqual(try Data(contentsOf: path), Data(expected.utf8))
        }
    }

    func testDeletingRowsCannotFuseTheLineEndingsOfSurvivingRecords() async throws {
        let original = "head\rA\nB\n\nmid\rC\n\nend"
        let expected = "head\r\"\"\nmid\r\"\"\nend"
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".csv")
        try Data(original.utf8).write(to: path)
        defer { try? FileManager.default.removeItem(at: path) }
        let file = FileTab(path: path.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        try await file.waitForText()
        file.autoSaveSuspendedForClose = true
        defer { file.retireContent() }
        let loaded = try await file.delimitedSnapshot()
        try await requireDelimitedEdit(file, .deleteRows([1, 2, 5]), using: try XCTUnwrap(loaded))
        let refreshed = try await file.delimitedSnapshot()
        XCTAssertEqual(refreshed?.index.records.count, 5)
        XCTAssertEqual(file.text, expected)
        file.documentUndoManager.undo()
        XCTAssertEqual(file.text, original)
        XCTAssertFalse(file.isDirty)
        file.documentUndoManager.redo()
        await file.save()
        XCTAssertEqual(try Data(contentsOf: path), Data(expected.utf8))
    }

    func testCopyPasteIncludesFinalEmptySingleColumnRecord() async throws {
        let source = "One,Keep\nnew,other\n,untouched\n"
        let index = try await DelimitedTableIndex.parse(source, preferred: .comma)
        let view = try await DelimitedTablePresentation.evaluate(source: source, index: index, configuration: .init())
        for onlyEmpty in [false, true] {
            var selection = DelimitedTablePresentation.Selection()
            selection.select(.init(row: onlyEmpty ? 1 : 0, column: 0))
            selection.select(.init(row: 1, column: 0), extending: true)
            let copy = try await view.copy(selection, source: source, index: index)
            let clipboard = try XCTUnwrap(copy)

            let original = "first\tkeep\nlast\tkeep"
            let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".tsv")
            try Data(original.utf8).write(to: path)
            defer { try? FileManager.default.removeItem(at: path) }
            let file = FileTab(path: path.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
            try await file.waitForText()
            file.autoSaveSuspendedForClose = true
            defer { file.retireContent() }
            let loaded = try await file.delimitedSnapshot()
            try await requireDelimitedEdit(file, .paste(clipboard, rows: .indexed([0, 1]),
                                                origin: .init(row: onlyEmpty ? 1 : 0, column: 0), columns: 2),
                                         using: try XCTUnwrap(loaded))
            await file.save()
            XCTAssertEqual(try Data(contentsOf: path), Data(((onlyEmpty ? "first" : "new") + "\tkeep\n\tkeep").utf8))
            file.documentUndoManager.undo()
            XCTAssertEqual(file.text, original)
        }
    }

    func testNativeGridEditingAndPasteUsePhysicalRecordsAndOneUndoStack() async throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".csv")
        let original = "Name,Group,Value\r\nItem 10,g,\"old\"\r\nItem 2,g,old\r\nOther,h,unchanged"
        let bytes = Data(original.utf8)
        try bytes.write(to: path)
        defer { try? FileManager.default.removeItem(at: path) }
        let file = FileTab(path: path.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        try await file.waitForText()
        file.autoSaveSuspendedForClose = true
        defer { file.retireContent() }
        let controls = file.delimitedTable
        controls.configuration.sort = [.init(column: 0, ascending: true)]
        controls.configuration.filters = [1: "g"]
        let grid = DelimitedGrid()

        grid.file = file
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 600, height: 350),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = grid
        window.orderBack(nil)
        defer { grid.detach(); window.close() }

        func refresh() async throws {
            let result = try await file.delimitedSnapshot()
            let snapshot = try XCTUnwrap(result)
            let projection = try await DelimitedTablePresentation.evaluate(
                source: snapshot.source, index: snapshot.index, configuration: controls.configuration
            )
            await grid.install(snapshot, presentation: projection)?.value
            grid.layoutSubtreeIfNeeded()
        }
        func waitUntil(_ condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while !condition(), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertTrue(condition())
        }
        try await refresh()
        XCTAssertTrue(grid.table.undoManager === file.documentUndoManager)
        XCTAssertEqual(grid.table.numberOfRows, 2)
        let cell = DelimitedTablePresentation.Cell(row: 0, column: 1)
        grid.table.select(cell, reveal: true)
        grid.paste("g\t\"青🧪\nline\"\r\ng\t\"a\"\"b\"")
        try await waitUntil { file.text.contains("青🧪") }
        let expected = "Name,Group,Value\r\nItem 10,g,\"a\"\"b\"\r\nItem 2,g,\"青🧪\nline\"\r\nOther,h,unchanged"
        XCTAssertEqual(file.text, expected)
        XCTAssertEqual(try Data(contentsOf: path), bytes)
        try await refresh()
        XCTAssertEqual(grid.table.selection.caret, cell)
        // An invalid clipboard cannot change a subset of the destination.
        grid.paste("x\ty\nragged")
        try await waitUntil { controls.editError != nil }
        XCTAssertEqual(file.text, expected)
        file.documentUndoManager.undo()
        XCTAssertEqual(file.text, original)
        XCTAssertFalse(file.isDirty)
        file.documentUndoManager.redo()
        XCTAssertEqual(file.text, expected)
        try await refresh()
        grid.table.select(.init(row: 0, column: 2), reveal: true)
        grid.table.onEdit(.init(row: 0, column: 2))
        let field = try XCTUnwrap(grid.table.documentView(atColumn: 2, row: 0, makeIfNecessary: true) as? NSTextField)
        XCTAssertFalse(field.isEditable)
        XCTAssertEqual(field.stringValue, "青🧪\nline")
        let fieldEditor = try XCTUnwrap(grid.activeEditor)
        XCTAssertEqual(fieldEditor.string, "青🧪\nline")
        fieldEditor.insertText("discarded draft", replacementRange: NSRange(location: 0, length: fieldEditor.string.utf16.count))
        fieldEditor.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        XCTAssertEqual(file.text, expected)
        XCTAssertFalse(field.isEditable)
        XCTAssertNil(grid.activeEditor)
        grid.table.onEdit(.init(row: 0, column: 2))
        let nextEditor = try XCTUnwrap(grid.activeEditor)
        nextEditor.insertText("edited,field", replacementRange: NSRange(location: 0, length: nextEditor.string.utf16.count))
        grid.finishEditing()
        try await waitUntil { file.text.contains("\"edited,field\"") }
        XCTAssertEqual(file.text, expected.replacingOccurrences(of: "\"青🧪\nline\"", with: "\"edited,field\""))
        file.documentUndoManager.undo()
        XCTAssertEqual(file.text, expected)
        file.documentUndoManager.undo()
        XCTAssertEqual(file.text, original)
        XCTAssertFalse(file.isDirty)
        XCTAssertNil(file.editorView)
    }

    func testFocusedNativeGridReceivesStandardUndoAndRedoActions() async throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".csv")
        let original = "Name,Value\r\nItem,old\n"
        try Data(original.utf8).write(to: path)
        defer { try? FileManager.default.removeItem(at: path) }
        let file = FileTab(path: path.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        try await file.waitForText()
        file.autoSaveSuspendedForClose = true
        defer { file.retireContent() }
        let grid = DelimitedGrid()

        grid.file = file
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 500, height: 260),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let container = NSView(frame: window.contentView!.bounds)
        grid.frame = container.bounds
        let other = NSTextField(frame: CGRect(x: 0, y: 0, width: 60, height: 20))
        container.addSubview(grid)
        container.addSubview(other)
        window.contentView = container
        window.orderBack(nil)
        defer { grid.detach(); window.close() }
        func refresh() async throws {
            let loaded = try await file.delimitedSnapshot()
            let snapshot = try XCTUnwrap(loaded)
            let presentation = try await DelimitedTablePresentation.evaluate(
                source: snapshot.source, index: snapshot.index, configuration: file.delimitedTable.configuration)
            await grid.install(snapshot, presentation: presentation)?.value
            grid.layoutSubtreeIfNeeded()
        }
        try await refresh()
        grid.table.onEdit(.init(row: 0, column: 1))
        let editor = try XCTUnwrap(grid.activeEditor)
        editor.insertText("a,b", replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
        XCTAssertTrue(window.makeFirstResponder(grid.table))
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while file.hasPendingDelimitedEdit, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let edited = "Name,Value\r\nItem,\"a,b\"\n"
        XCTAssertEqual(file.text, edited)
        XCTAssertTrue(file.documentUndoManager.canUndo)
        try await refresh()
        XCTAssertTrue(window.makeFirstResponder(grid.table))

        let undo = NSSelectorFromString("undo:")
        let redo = NSSelectorFromString("redo:")
        let undoItem = NSMenuItem(title: "Undo", action: undo, keyEquivalent: "z")
        let redoItem = NSMenuItem(title: "Redo", action: redo, keyEquivalent: "Z")
        XCTAssertTrue(grid.table.responds(to: undo), "The focused table must implement the native menu action")
        XCTAssertTrue(grid.table.responds(to: redo))
        guard let validator = grid.table as? NSMenuItemValidation,
              grid.table.responds(to: undo), grid.table.responds(to: redo) else {
            return XCTFail("Standard Edit menu has no valid native responder")
        }
        XCTAssertTrue(validator.validateMenuItem(undoItem))
        XCTAssertFalse(validator.validateMenuItem(redoItem))
        _ = grid.table.perform(undo, with: undoItem)
        XCTAssertEqual(file.text, original)
        XCTAssertFalse(file.isDirty)
        XCTAssertFalse(validator.validateMenuItem(undoItem))
        XCTAssertTrue(validator.validateMenuItem(redoItem))
        _ = grid.table.perform(redo, with: redoItem)
        XCTAssertEqual(file.text, edited)
        XCTAssertTrue(file.isDirty)
        XCTAssertTrue(window.makeFirstResponder(other))
        XCTAssertFalse(validator.validateMenuItem(undoItem))
        _ = grid.table.perform(undo, with: undoItem)
        XCTAssertEqual(file.text, edited, "A different native text responder must own the command")
        XCTAssertEqual(try Data(contentsOf: path), Data(original.utf8))
        XCTAssertNil(file.editorView)
    }

    func testMountedCSVGridRepaintsWithoutReplacingSelectionOrInput() async throws {
        let settings = AppSettings.shared
        let previousPreviewPreference = settings[keepLight: .table]
        defer { settings[keepLight: .table] = previousPreviewPreference }
        settings[keepLight: .table] = false
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".csv")
        let original = "sample_id,material,confining_MPa,strain_rate_s-1,peak_MPa,notes\n"
            + "F-001,shale,0,82.4,116.3,baseline\n"
            + "F-002,shale,5,95.8,132.5,\"axial, lateral\"\n"
            + "F-003,shale,10,118.5,147.1,\"interrupted\nloading\""
        try Data(original.utf8).write(to: path)
        defer { try? FileManager.default.removeItem(at: path) }
        let file = FileTab(path: path.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        try await file.waitForText()
        file.autoSaveSuspendedForClose = true
        defer { file.retireContent() }
        let previousLight = Theme.terminal(dark: false).name
        let previousDark = Theme.terminal(dark: true).name
        defer { Theme.reloadSelection(light: previousLight, dark: previousDark) }
        Theme.reloadSelection(light: "Rose Pine Dawn", dark: "Dracula")
        let frame = CGRect(x: -950, y: -950, width: 920, height: 300)
        let window = NSWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.appearance = NSAppearance(named: .aqua)
        let hosted = NSHostingView(rootView: FileViewerView(file: file, rendersOnlyPreview: true))
        window.contentView = hosted
        window.orderBack(nil)

        func mountedGrid(_ view: NSView) -> DelimitedGrid? {
            if let grid = view as? DelimitedGrid { return grid }
            return view.subviews.lazy.compactMap { mountedGrid($0) }.first
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        while mountedGrid(hosted)?.table.numberOfRows != 3, ContinuousClock.now < deadline {
            hosted.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(10))
        }
        let grid = try XCTUnwrap(mountedGrid(hosted))
        XCTAssertEqual(grid.table.numberOfRows, 3)
        let scale = DelimitedCellLayout.scale(for: CGFloat(AppSettings.shared.tableFontSize))
        XCTAssertEqual(grid.table.rowHeight, expectedCompactCSVRowHeight(CGFloat(AppSettings.shared.tableFontSize)))
        XCTAssertEqual(grid.table.headerView?.bounds.height, grid.table.rowHeight)
        XCTAssertLessThan(grid.table.documentColumns[0].width, 110 * scale)
        let font = NSFont.monospacedSystemFont(ofSize: CGFloat(AppSettings.shared.tableFontSize), weight: .regular)
        let longest = ("axial, lateral" as NSString).size(withAttributes: [.font: font]).width
        XCTAssertEqual(grid.table.documentColumns[5].width, ceil(longest + 8 * scale + 1))
        let notes = try XCTUnwrap(grid.table.documentView(atColumn: 5, row: 2, makeIfNecessary: true) as? NSTextField)
        XCTAssertEqual(notes.stringValue, "interrupted\nloading")
        XCTAssertEqual(grid.table.rect(ofRow: 2).height, grid.table.rect(ofRow: 1).height)
        let selected = DelimitedTablePresentation.Cell(row: 0, column: 4)
        grid.table.select(selected, reveal: true)
        try XCTUnwrap(grid.table.nativeColumn(for: 4)).width = 194
        grid.table.onEdit(selected)
        let editor = try XCTUnwrap(grid.activeEditor)
        editor.setMarkedText("zhong", selectedRange: NSRange(location: 5, length: 0),
                             replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
        let revision = file.textPreviewRequestID
        let marked = editor.markedRange()
        let selectedRange = editor.selectedRange()
        let origin = grid.scrollView.contentView.bounds.origin

        func capture(expected: NSColor, name: String) throws {
            hosted.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            let bitmap = try XCTUnwrap(grid.bitmapImageRepForCachingDisplay(in: grid.bounds))
            grid.cacheDisplay(in: grid.bounds, to: bitmap)
            let reference = try XCTUnwrap(expected.usingColorSpace(bitmap.colorSpace))
            func matchesCanvas(x: Int, y: Int) -> Bool {
                guard let color = bitmap.colorAt(x: x, y: y) else { return false }
                return max(abs(color.redComponent - reference.redComponent),
                           abs(color.greenComponent - reference.greenComponent),
                           abs(color.blueComponent - reference.blueComponent)) < 0.025
            }
            let canvasCount = stride(from: 4, to: bitmap.pixelsHigh - 4, by: 8).filter {
                matchesCanvas(x: bitmap.pixelsWide / 2, y: $0)
            }.count
            XCTAssertGreaterThan(canvasCount, bitmap.pixelsHigh / 16, name)
            // The fixed axes, including their unused space, must use the data canvas.
            let header = try XCTUnwrap(grid.table.headerView)
            let headerRect = grid.convert(header.bounds, from: header).intersection(grid.bounds)
            XCTAssertGreaterThan(headerRect.height, 4)
            let headerY = Int((grid.bounds.maxY - headerRect.maxY + 2) * CGFloat(bitmap.pixelsHigh) / grid.bounds.height)
            let headerSamples = Array(stride(from: 4, to: bitmap.pixelsWide - 4, by: 8))
            let matchingHeader = headerSamples.filter { matchesCanvas(x: $0, y: headerY) }.count
            XCTAssertGreaterThan(Double(matchingHeader) / Double(headerSamples.count), 0.8, "\(name): header background")
            let lastColumn = grid.table.documentColumnRect(grid.table.documentColumnCount - 1)
            let documentEnd = grid.convert(lastColumn, from: grid.table).maxX
            XCTAssertLessThan(documentEnd, headerRect.maxX)
            let unusedHeaderX = Int((documentEnd + headerRect.maxX) / 2
                * CGFloat(bitmap.pixelsWide) / grid.bounds.width)
            XCTAssertTrue(matchesCanvas(x: unusedHeaderX, y: headerY), "\(name): unused header background")
            let gutterX = Int(1.5 * CGFloat(bitmap.pixelsWide) / grid.bounds.width)
            let gutterSamples = Array(stride(from: 4, to: bitmap.pixelsHigh - 4, by: 4))
            let matchingGutter = gutterSamples.filter { matchesCanvas(x: gutterX, y: $0) }.count
            XCTAssertGreaterThan(Double(matchingGutter) / Double(gutterSamples.count), 0.8, "\(name): row-number background")
            let attachment = XCTAttachment(data: try XCTUnwrap(bitmap.representation(using: .png, properties: [:])),
                                           uniformTypeIdentifier: UTType.png.identifier)
            attachment.name = "CSV Native - \(name)"
            attachment.lifetime = .keepAlways
            add(attachment)
        }

        for (dark, names) in [(false, Theme.commonLightThemes), (true, Theme.commonDarkThemes)] {
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            for name in names.map(\.name) {
                Theme.reloadSelection(light: dark ? "Rose Pine Dawn" : name, dark: dark ? name : "Dracula")
                let expected = Theme.terminal(dark: dark).backgroundNSColor
                let repaint = ContinuousClock.now.advanced(by: .milliseconds(120))
                while grid.scrollView.backgroundColor != expected, ContinuousClock.now < repaint {
                    hosted.layoutSubtreeIfNeeded()
                    try await Task.sleep(for: .milliseconds(5))
                }
                XCTAssertEqual(grid.scrollView.backgroundColor, expected, name)
                XCTAssertEqual(grid.table.backgroundColor, expected, name)
                XCTAssertTrue(mountedGrid(hosted) === grid)
                XCTAssertTrue(grid.activeEditor === editor)
                XCTAssertEqual(editor.string, "zhong")
                XCTAssertEqual(editor.markedRange(), marked)
                XCTAssertEqual(editor.selectedRange(), selectedRange)
                XCTAssertTrue(window.firstResponder === editor)
                XCTAssertEqual(grid.table.selection.caret, selected)
                XCTAssertEqual(grid.table.documentColumns[4].width, 194)
                XCTAssertEqual(grid.scrollView.contentView.bounds.origin, origin)
                XCTAssertEqual(file.textPreviewRequestID, revision)
                if name == Theme.defaultLightThemeName || name == "Dracula" { try capture(expected: expected, name: name) }
            }
        }
        for dark in [false, true] {
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            for keepLight in [true, false] {
                settings[keepLight: .table] = keepLight
                let expected = keepLight ? Theme.defaultLightDefinition.backgroundNSColor
                    : Theme.terminal(dark: dark).backgroundNSColor
                let deadline = ContinuousClock.now.advanced(by: .seconds(4))
                while grid.scrollView.backgroundColor != expected, ContinuousClock.now < deadline {
                    hosted.layoutSubtreeIfNeeded()
                    try await Task.sleep(for: .milliseconds(10))
                }
                XCTAssertEqual(grid.scrollView.backgroundColor, expected)
                XCTAssertTrue(mountedGrid(hosted) === grid)
                XCTAssertTrue(grid.activeEditor === editor)
                XCTAssertEqual(editor.markedRange(), marked)
                XCTAssertEqual(editor.selectedRange(), selectedRange)
                XCTAssertEqual(grid.table.selection.caret, selected)
                XCTAssertEqual(grid.scrollView.contentView.bounds.origin, origin)
                XCTAssertEqual(file.textPreviewRequestID, revision)
                try capture(expected: expected, name: "Forced light=\(keepLight), dark=\(dark)")
            }
        }
        grid.cancelEditing()
        XCTAssertFalse(file.isDirty)
        XCTAssertFalse(file.documentUndoManager.canUndo)
        XCTAssertEqual(try Data(contentsOf: path), Data(original.utf8))
    }

    func testFiniteDecimalHighlightsDoNotConvertLiteralValues() {
        for value in ["0", "-0", "0.0e-800", "00047", "+.5", "3.", "-9.12E-304", "5e-324"] {
            XCTAssertNotNil(DelimitedTablePresentation.finiteNumber(value), value)
        }
        for value in ["", " ", " 0", "0x1p2", "NaN", "+inf", "1e309", "1e-500", "2e", "1,000", "2026-11-26"] {
            XCTAssertNil(DelimitedTablePresentation.finiteNumber(value), value)
        }
    }

    func testMountedCSVGridRetainsKeyboardFocusAcrossEditUndoRedo() async throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".csv")
        let original = "Name,Value\r\nItem,old\n"
        let edited = "Name,Value\r\nItem,中文\n"
        try Data(original.utf8).write(to: path)
        defer { try? FileManager.default.removeItem(at: path) }
        let file = FileTab(path: path.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        try await file.waitForText()
        file.autoSaveSuspendedForClose = true
        defer { file.retireContent() }
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 500, height: 260),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let container = NSView(frame: window.contentView!.bounds)
        let hosted = NSHostingView(rootView: CSVTableView(file: file, canFocus: { true },
                                                         onFocused: {}))
        hosted.frame = CGRect(x: 0, y: 30, width: 500, height: 230)
        let other = NSTextField(frame: CGRect(x: 0, y: 0, width: 100, height: 24))
        container.addSubview(hosted)
        container.addSubview(other)
        window.contentView = container
        window.orderBack(nil)
        defer { window.close() }

        func mountedGrid(_ view: NSView) -> DelimitedGrid? {
            if let grid = view as? DelimitedGrid { return grid }
            return view.subviews.lazy.compactMap { mountedGrid($0) }.first
        }
        func gridShowing(_ value: String, column: Int = 1) async throws -> DelimitedGrid {
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            repeat {
                hosted.layoutSubtreeIfNeeded()
                if let grid = mountedGrid(hosted), grid.table.numberOfRows == 1,
                   let field = grid.table.documentView(atColumn: column, row: 0, makeIfNecessary: true) as? NSTextField,
                   field.stringValue == value, !file.hasPendingDelimitedEdit {
                    return grid
                }
                try await Task.sleep(for: .milliseconds(10))
            } while ContinuousClock.now < deadline
            XCTFail("Hosted grid did not display expected value: \(value)")
            return try XCTUnwrap(mountedGrid(hosted))
        }
        let grid = try await gridShowing("old")
        XCTAssertTrue(window.makeFirstResponder(grid.table))
        grid.table.onEdit(.init(row: 0, column: 1))
        let editor = try XCTUnwrap(grid.activeEditor)
        editor.setMarkedText("zhong", selectedRange: NSRange(location: 5, length: 0),
                             replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
        XCTAssertTrue(editor.hasMarkedText())
        XCTAssertFalse(grid.textView(editor, doCommandBy: #selector(NSResponder.insertNewline(_:))))
        XCTAssertTrue(window.firstResponder === editor)
        XCTAssertEqual(file.text, original)
        editor.insertText("中文", replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertFalse(editor.hasMarkedText())
        editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        let afterEdit = try await gridShowing("中文")
        XCTAssertEqual(file.text, edited)
        XCTAssertTrue(afterEdit === grid, "A new document revision must not replace the native table")
        XCTAssertTrue(window.firstResponder === grid.table, "Return must leave the table as first responder")
        guard afterEdit === grid, window.firstResponder === grid.table else { return }

        let undo = NSSelectorFromString("undo:")
        let redo = NSSelectorFromString("redo:")
        XCTAssertTrue(window.firstResponder?.tryToPerform(undo, with: nil) == true)
        let afterUndo = try await gridShowing("old")
        XCTAssertEqual(file.text, original)
        XCTAssertFalse(file.isDirty)
        XCTAssertTrue(afterUndo === grid)
        XCTAssertTrue(window.firstResponder === grid.table)
        XCTAssertTrue(window.firstResponder?.tryToPerform(redo, with: nil) == true)
        let afterRedo = try await gridShowing("中文")
        XCTAssertTrue(afterRedo === grid)
        XCTAssertTrue(window.firstResponder === grid.table)
        XCTAssertEqual(file.text, edited)
        XCTAssertTrue(file.isDirty)
        XCTAssertEqual(try Data(contentsOf: path), Data(original.utf8))

        XCTAssertTrue(window.makeFirstResponder(other))
        let otherResponder = window.firstResponder
        file.documentUndoManager.undo()
        let afterExternalUndo = try await gridShowing("old")
        XCTAssertTrue(afterExternalUndo === grid)
        XCTAssertTrue(window.firstResponder === otherResponder, "Refreshing a background table must not steal focus")
        XCTAssertEqual(file.text, original)
        file.documentUndoManager.redo()
        _ = try await gridShowing("中文")
        await file.save()
        XCTAssertEqual(try Data(contentsOf: path), Data(edited.utf8))

        // Native field submission must still navigate using the current
        // projection, including unchanged and cancelled edits.
        XCTAssertTrue(window.makeFirstResponder(grid.table))
        func begin(_ column: Int) throws -> NSTextView {
            grid.table.onEdit(.init(row: 0, column: column))
            return try XCTUnwrap(grid.activeEditor)
        }
        let nameEditor = try begin(0)
        nameEditor.insertText("Row", replacementRange: NSRange(location: 0, length: nameEditor.string.utf16.count))
        nameEditor.doCommand(by: #selector(NSResponder.insertTab(_:)))
        let afterTab = try await gridShowing("Row", column: 0)
        XCTAssertTrue(afterTab === grid)
        XCTAssertTrue(window.firstResponder === grid.table)
        XCTAssertEqual(grid.table.selection.caret, .init(row: 0, column: 1))
        let valueEditor = try begin(1)
        valueEditor.insertText("新值", replacementRange: NSRange(location: 0, length: valueEditor.string.utf16.count))
        valueEditor.doCommand(by: #selector(NSResponder.insertBacktab(_:)))
        let afterBacktab = try await gridShowing("新值")
        XCTAssertTrue(afterBacktab === grid)
        XCTAssertTrue(window.firstResponder === grid.table)
        XCTAssertEqual(grid.table.selection.caret, .init(row: 0, column: 0))
        let unchanged = try begin(0)
        unchanged.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        XCTAssertFalse(file.hasPendingDelimitedEdit)
        XCTAssertTrue(window.firstResponder === grid.table)
        let cancelled = try begin(1)
        cancelled.insertText("discard", replacementRange: NSRange(location: 0, length: cancelled.string.utf16.count))
        cancelled.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        XCTAssertFalse(file.hasPendingDelimitedEdit)
        XCTAssertTrue(window.firstResponder === grid.table)
        XCTAssertEqual(file.text, "Name,Value\r\nRow,新值\n")

        let blurred = try begin(1)
        blurred.insertText("blur", replacementRange: NSRange(location: 0, length: blurred.string.utf16.count))
        XCTAssertTrue(window.makeFirstResponder(other))
        let blurredResponder = window.firstResponder
        let afterBlur = try await gridShowing("blur")
        XCTAssertTrue(afterBlur === grid)
        XCTAssertTrue(window.firstResponder === blurredResponder)
        XCTAssertEqual(file.text, "Name,Value\r\nRow,blur\n")
        XCTAssertEqual(try Data(contentsOf: path), Data(edited.utf8))
        await file.save()
        XCTAssertEqual(try Data(contentsOf: path), Data("Name,Value\r\nRow,blur\n".utf8))

        file.replaceFixtureText("")
        let emptyDeadline = ContinuousClock.now.advanced(by: .seconds(5))
        while grid.table.numberOfRows != 0, ContinuousClock.now < emptyDeadline {
            hosted.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(mountedGrid(hosted) === grid)
        XCTAssertEqual(grid.table.numberOfRows, 0)
        XCTAssertNil(grid.table.selection.caret)
        XCTAssertNil(grid.selectedFieldValue())
        grid.paste("must not edit an obsolete row")
        XCTAssertEqual(file.text, "")
        XCTAssertTrue(window.firstResponder === blurredResponder)
        file.replaceFixtureText("Name,Value\r\nRow,blur\n")
        let afterEmpty = try await gridShowing("blur")
        XCTAssertTrue(afterEmpty === grid)
        XCTAssertFalse(file.isDirty)
    }

    func testMountedGridRemainsEditableAfterPublishingTheSameTextRevision() async throws {
        for conversion in [nil, TextFileEncoding.utf16LEBOM] {
            let path = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".csv")
            let original = "Name,Value\r\nItem,old\n"
            try XCTUnwrap(TextFileEncoding.utf8BOM.encoded(original)).write(to: path)
            defer { try? FileManager.default.removeItem(at: path) }
            let file = FileTab(path: path.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
            try await file.waitForText()
            defer { file.retireContent() }
            let loaded = try await file.delimitedSnapshot()
            try await requireDelimitedEdit(file, .cells([.init(row: 1, column: 1): "first"]), using: XCTUnwrap(loaded))
            let current = try await file.delimitedSnapshot()
            let snapshot = try XCTUnwrap(current)
            let presentation = try await DelimitedTablePresentation.evaluate(
                source: snapshot.source, index: snapshot.index, configuration: file.delimitedTable.configuration)
            let grid = DelimitedGrid()

            grid.file = file
            let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 500, height: 260),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = grid
            window.orderBack(nil)
            defer { grid.detach(); window.close() }
            await grid.install(snapshot, presentation: presentation)?.value
            grid.layoutSubtreeIfNeeded()
            await file.save(as: conversion)
            XCTAssertFalse(file.isDirty)
            XCTAssertEqual(file.textPreviewRequestID, snapshot.requestID)
            XCTAssertTrue(file.canEditDelimited(snapshot), "Publishing a baseline must not invalidate the same source index")
            grid.table.onEdit(.init(row: 0, column: 1))
            guard let editor = grid.activeEditor else {
                XCTFail("The same mounted cell must remain editable after Save")
                continue
            }
            editor.insertText("中文", replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
            await file.save()
            let expected = "Name,Value\r\nItem,中文\n"
            XCTAssertEqual(file.text, expected)
            XCTAssertEqual(try Data(contentsOf: path), try XCTUnwrap((conversion ?? .utf8BOM).encoded(expected)))
        }
    }

    func testAcceptedGridEditsSurviveImmediateUnmountAndSave() async throws {
        for paste in [false, true] {
            let path = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".csv")
            let original = "Name,Value\r\nItem 10,old\r\nItem 2,old\n"
            func bytes(_ text: String) -> Data { Data([0xef, 0xbb, 0xbf]) + Data(text.utf8) }
            try bytes(original).write(to: path)
            defer { try? FileManager.default.removeItem(at: path) }
            let file = FileTab(path: path.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
            try await file.waitForText()
            defer { file.retireContent() }
            let controls = file.delimitedTable
            controls.configuration.sort = [.init(column: 0, ascending: true)]
            let grid = DelimitedGrid()

            grid.file = file
            let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 500, height: 260),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = grid
            window.orderBack(nil)
            defer { grid.detach(); window.close() }
            let loaded = try await file.delimitedSnapshot()
            let snapshot = try XCTUnwrap(loaded)
            let presentation = try await DelimitedTablePresentation.evaluate(
                source: snapshot.source, index: snapshot.index, configuration: controls.configuration)
            await grid.install(snapshot, presentation: presentation)?.value
            grid.layoutSubtreeIfNeeded()
            let cell = DelimitedTablePresentation.Cell(row: 0, column: 1)
            grid.table.select(cell, reveal: true)
            if paste {
                grid.paste("\"中文,值\"")
            } else {
                grid.table.onEdit(cell)
                let editor = try XCTUnwrap(grid.activeEditor)
                editor.setMarkedText("zhong", selectedRange: NSRange(location: 5, length: 0), replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
                XCTAssertTrue(editor.hasMarkedText())
                editor.insertText("中文,值", replacementRange: NSRange(location: NSNotFound, length: 0))
                XCTAssertFalse(editor.hasMarkedText())
                XCTAssertTrue(window.makeFirstResponder(grid.table))
            }
            // No run-loop delay between the user committing input and leaving
            // the table. Preparation/encoding has not had a chance to finish.
            XCTAssertEqual(file.text, original)
            grid.detach()
            file.setFilePreview(false)
            await file.save()
            let expected = "Name,Value\r\nItem 10,old\r\nItem 2,\"中文,值\"\n"
            XCTAssertEqual(file.text, expected, "paste=\(paste)")
            XCTAssertEqual(try Data(contentsOf: path), bytes(expected), "paste=\(paste)")
            XCTAssertFalse(file.isDirty)
            XCTAssertTrue(file.documentUndoManager.canUndo)
            file.documentUndoManager.undo()
            XCTAssertEqual(file.text, original)
            file.documentUndoManager.redo()
            XCTAssertEqual(file.text, expected)
        }
    }

    func testActiveNativeGridFieldIsIncludedInSaveAndProjectClose() async throws {
        for close in [false, true] {
            let path = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".csv")
            let original = "Name,Value\r\nItem,old\n"
            try Data(original.utf8).write(to: path)
            defer { try? FileManager.default.removeItem(at: path) }
            let project = Project(customDirectory: path.deletingLastPathComponent().path, layout: .init())
            project.openLocalFile(path.path)
            let tab = try XCTUnwrap(project.selectedTab)
            guard case .file(let file) = tab.content else { return XCTFail("Expected actual file") }
            try await file.waitForText()
            defer { project.terminateAll() }
            let controls = file.delimitedTable
            let grid = DelimitedGrid()

            grid.file = file
            let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 500, height: 260),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = grid
            window.orderBack(nil)
            defer { grid.detach(); window.close() }
            let loaded = try await file.delimitedSnapshot()
            let snapshot = try XCTUnwrap(loaded)
            let presentation = try await DelimitedTablePresentation.evaluate(
                source: snapshot.source, index: snapshot.index, configuration: controls.configuration)
            await grid.install(snapshot, presentation: presentation)?.value
            grid.layoutSubtreeIfNeeded()
            grid.table.onEdit(.init(row: 0, column: 1))
            let editor = try XCTUnwrap(grid.activeEditor)
            editor.insertText("新值🧪", replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
            XCTAssertTrue(editor.isEditable)
            XCTAssertEqual(file.text, original)
            // The native field still owns first responder when the user invokes
            // Save or closes the file tab through the project's real entry point.
            if close {
                project.close(tab)
                let deadline = ContinuousClock.now.advanced(by: .seconds(8))
                while project.tabs.contains(where: { $0 === tab }), ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(20))
                }
                XCTAssertFalse(project.tabs.contains(where: { $0 === tab }))
            } else {
                await file.save()
                XCTAssertEqual(file.text, "Name,Value\r\nItem,新值🧪\n")
                XCTAssertTrue(file.documentUndoManager.canUndo)
            }
            XCTAssertEqual(try Data(contentsOf: path), Data("Name,Value\r\nItem,新值🧪\n".utf8), "close=\(close)")
        }
    }

    func testProjectionDoesNotFilterRowsUsingColumnsAbsentFromTheNewIndex() async throws {
        let source = "Name;Value\nItem;42\nOther;2"
        let index = try await DelimitedTableIndex.parse(source, preferred: .comma, selected: .semicolon)
        let stale = DelimitedTablePresentation.Configuration(
            filters: [2: "unavailable"], sort: [.init(column: 2, ascending: true)]
        )
        let result = try await DelimitedTablePresentation.evaluate(source: source, index: index, configuration: stale)
        XCTAssertEqual(Array(result.rows), [1, 2])
    }

    func testAcceptedColumnLayoutClearsOnlySettingsForDifferentFields() async throws {
        let controls = DelimitedTableControls()
        let original = try await DelimitedTableIndex.parse("A,B,C\n1,2,3", preferred: .comma)
        controls.accept(.init(index: original, source: "A,B,C\n1,2,3", requestID: "original", documentRevision: "original"))
        controls.configuration.filters = [0: "1", 2: "3"]
        controls.configuration.sort = [.init(column: 2, ascending: true)]
        let narrower = try await DelimitedTableIndex.parse("A,B\n1,2", preferred: .comma)
        controls.acceptEdit(.init(.columns([0, 1])), from: .init(source: "original"),
                            to: .init(source: "narrower"), documentRevision: "narrower",
                            positions: ("original", "narrower"))
        controls.accept(.init(index: narrower, source: "A,B\n1,2", requestID: "narrower", documentRevision: "narrower"))
        XCTAssertEqual(controls.configuration.filters, [0: "1"])
        XCTAssertTrue(controls.configuration.sort.isEmpty)
        let different = try await DelimitedTableIndex.parse("A;B\n1;2", preferred: .comma)
        controls.accept(.init(index: different, source: "A;B\n1;2", requestID: "delimiter", documentRevision: "delimiter"))
        XCTAssertTrue(controls.configuration.filters.isEmpty)
    }

    func testRepeatedNativeTableMountsClearRowsAndSelectionInBothAppearances() async throws {
        let text = "Name,Value\nApple,1\nBanana,2\n"
        let index = try await DelimitedTableIndex.parse(text, preferred: .comma)
        let presentation = try await DelimitedTablePresentation.evaluate(
            source: text, index: index, configuration: .init()
        )
        let viewport = CGRect(x: 0, y: 0, width: 460, height: 280)
        let window = NSWindow(contentRect: viewport, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        var before = rusage()
        XCTAssertEqual(getrusage(RUSAGE_SELF, &before), 0)
        let started = ContinuousClock.now
        for serial in 0..<100 {
            let grid = DelimitedGrid()
            let installation = autoreleasepool {
                window.appearance = NSAppearance(named: serial.isMultiple(of: 2) ? .aqua : .darkAqua)
                window.contentView = grid
                return grid.install(.init(index: index, source: text, requestID: String(serial),
                                          documentRevision: String(serial)), presentation: presentation)
            }
            await installation?.value
            try autoreleasepool {
                grid.layoutSubtreeIfNeeded()
                grid.table.select(.init(row: 1, column: 1), reveal: true)
                let cell = try XCTUnwrap(grid.table.documentView(atColumn: 1, row: 1, makeIfNecessary: true) as? NSTextField)
                XCTAssertEqual(cell.stringValue, "2")
                XCTAssertTrue(cell.isAccessibilitySelected())
                grid.detach()
                XCTAssertEqual(grid.table.numberOfRows, 0)
                XCTAssertTrue(grid.table.selection.blocks.isEmpty)
                window.contentView = nil
            }
        }
        var after = rusage()
        XCTAssertEqual(getrusage(RUSAGE_SELF, &after), 0)
        print("CSV_TABLE_MOUNTS count=100 elapsed=\(started.duration(to: .now)) maxrss_before=\(before.ru_maxrss) maxrss_after=\(after.ru_maxrss)")
    }

    func testWideTableRealizesOnlyViewportCellsAcrossBothScrollAxes() async throws {
        let fixtures = [(200, 512), (200, 4096), (100_000, 8)]
        for (rows, count) in fixtures {
            let source = (0..<count).map { "C\($0)" }.joined(separator: ",") + "\n"
                + (0..<rows).map { row in
                    (0..<count).map { column in "\(row):\(column)" }.joined(separator: ",")
                }.joined(separator: "\n")
            let index = try await DelimitedTableIndex.parse(source, preferred: .comma, selected: .comma)
            let presentation = try await DelimitedTablePresentation.evaluate(source: source, index: index, configuration: .init())
            let window = NSWindow(contentRect: CGRect(x: -800, y: -800, width: 800, height: 500),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            let grid = DelimitedGrid()
            window.contentView = grid
            window.orderBack(nil)
            defer { grid.detach(); window.contentView = nil }
            func memory() -> (footprint: Double, resident: Double) {
                var info = task_vm_info_data_t()
                var size = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
                let result = withUnsafeMutablePointer(to: &info) { pointer in
                    pointer.withMemoryRebound(to: integer_t.self, capacity: Int(size)) {
                        task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &size)
                    }
                }
                XCTAssertEqual(result, KERN_SUCCESS)
                return (Double(info.phys_footprint) / 1_048_576, Double(info.resident_size) / 1_048_576)
            }
            let baseline = memory()
            let started = ContinuousClock.now
            await grid.install(.init(index: index, source: source, requestID: "wide", documentRevision: "wide"),
                               presentation: presentation)?.value
            func check(row: Int, column: Int) throws {
                try autoreleasepool {
                    grid.layoutSubtreeIfNeeded()
                    grid.table.layoutSubtreeIfNeeded()
                    window.displayIfNeeded()
                    let table = grid.table
                    let visibleColumns = table.documentColumns(in: table.visibleRect)
                    var realizedRows = 0, realizedCells = 0
                    table.enumerateAvailableRowViews { rowView, _ in
                        realizedRows += 1
                        realizedCells += rowView.subviews.filter { $0 is NSTextField }.count
                    }
                    let visibleRows = table.rows(in: table.visibleRect)
                    let measured = memory()
                    print("CSV_VIEWPORT|\(rows)|\(count)|\(row)|\(column)|\(visibleColumns.count)|\(realizedRows)|\(realizedCells)|\(measured.footprint-baseline.footprint)|\(measured.resident-baseline.resident)|\(started.duration(to: .now))")
                    let viewport = table.visibleRect
                    let preparationLimit = viewport.insetBy(dx: -viewport.width, dy: 0).intersection(table.bounds)
                    let maximumColumns = table.documentColumns(in: preparationLimit).count + 2
                    XCTAssertLessThanOrEqual(table.tableColumns.count, maximumColumns + 2,
                                             "Only adjacent preparation columns and two spacers may be attached")
                    XCTAssertLessThanOrEqual(realizedCells, realizedRows * maximumColumns,
                                             "Horizontal virtualization must bound native cells by the viewport and its adjacent preparation area")
                    XCTAssertGreaterThanOrEqual(table.bounds.maxY, table.rect(ofRow: table.numberOfRows - 1).maxY,
                                                "Resizing the viewport must not shorten the document")
                    let targetRect = table.documentCellFrame(atColumn: column, row: row)
                    XCTAssertTrue(targetRect.intersects(table.visibleRect), "Target \(targetRect) not in viewport \(table.visibleRect)")
                    for r in visibleRows.location..<(visibleRows.location + visibleRows.length) {
                        for c in visibleColumns {
                            let cell = try XCTUnwrap(table.documentView(atColumn: c, row: r, makeIfNecessary: false) as? NSTextField)
                            XCTAssertEqual(cell.stringValue, "\(r):\(c)")
                            XCTAssertEqual(cell.isAccessibilitySelected(), table.selection.contains(.init(row: r, column: c)))
                        }
                    }
                }
            }
            try check(row: 0, column: 0)
            let cold = memory()
            XCTAssertLessThan(cold.footprint - baseline.footprint, 150, "Viewport must not allocate a dense matrix of views")
            let firstSlots = Set(grid.table.documentColumns(in: grid.table.visibleRect).compactMap {
                grid.table.nativeColumn(for: $0).map(ObjectIdentifier.init)
            })
            let jumps = [(rows - 1, count - 1), (0, count / 2), (rows / 2, 0), (0, 0)]
            for (row, column) in jumps {
                grid.table.select(.init(row: row, column: column), reveal: true)
                try check(row: row, column: column)
                if count >= 512 && column == count - 1 {
                    let lastSlots = Set(grid.table.documentColumns(in: grid.table.visibleRect).compactMap {
                        grid.table.nativeColumn(for: $0).map(ObjectIdentifier.init)
                    })
                    XCTAssertFalse(firstSlots.isDisjoint(with: lastSlots),
                                   "A disjoint visible range must reuse native column slots")
                }
            }
            var durations: [Double] = []
            for repeatIndex in 0..<32 {
                let row = repeatIndex * (rows - 1) / 31
                let column = (31 - repeatIndex) * (count - 1) / 31
                try autoreleasepool {
                    let start = DispatchTime.now().uptimeNanoseconds
                    grid.table.select(.init(row: row, column: column), reveal: true)
                    grid.layoutSubtreeIfNeeded()
                    grid.table.layoutSubtreeIfNeeded()
                    window.displayIfNeeded()
                    durations.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000)
                    try check(row: row, column: column)
                }
            }
            let sorted = durations.sorted()
            print("CSV_VIEWPORT_HOT|\(rows)|\(count)|32|median=\(sorted[16])ms|p95=\(sorted[30])ms|max=\(sorted[31])ms|footprintDelta=\(memory().footprint-cold.footprint)")
            let clip = grid.scrollView.contentView
            for horizontal in [true, false] {
                clip.scroll(to: .zero)
                grid.scrollView.reflectScrolledClipView(clip)
                grid.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                if horizontal && grid.table.bounds.width <= clip.bounds.width { continue }
                var samples: [Double] = []
                for _ in 0..<32 {
                    try autoreleasepool {
                        let origin = clip.bounds.origin
                        let step = horizontal ? NSPoint(x: 12, y: 0) : NSPoint(x: 0, y: grid.table.rowHeight)
                        let requested = NSRect(x: origin.x + step.x, y: origin.y + step.y,
                                               width: clip.bounds.width, height: clip.bounds.height)
                        let next = clip.constrainBoundsRect(requested).origin
                        XCTAssertNotEqual(next, origin)
                        let start = DispatchTime.now().uptimeNanoseconds
                        clip.scroll(to: next)
                        grid.scrollView.reflectScrolledClipView(clip)
                        grid.layoutSubtreeIfNeeded()
                        grid.table.layoutSubtreeIfNeeded()
                        window.displayIfNeeded()
                        samples.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000)
                        let rect = grid.table.visibleRect
                        let row = grid.table.rows(in: rect).location
                        let column = try XCTUnwrap(grid.table.documentColumns(in: rect).first {
                            grid.table.documentColumnRect($0).intersects(rect)
                        })
                        try check(row: row, column: column)
                    }
                }
                let times = samples.sorted()
                print("CSV_VIEWPORT_SCROLL|\(rows)|\(count)|\(horizontal ? "horizontal" : "vertical")|32|median=\(times[16])ms|p95=\(times[30])ms|max=\(times[31])ms")
            }
            for size in [NSSize(width: 300, height: 180), NSSize(width: 1200, height: 850), NSSize(width: 800, height: 500)] {
                window.setContentSize(size)
                // A window resize is completed before the next user event.
                grid.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                grid.table.select(.init(row: rows - 1, column: count - 1), reveal: true)
                try check(row: rows - 1, column: count - 1)
            }
            grid.detach()
            grid.layoutSubtreeIfNeeded()
            XCTAssertEqual(grid.table.numberOfRows, 0)
            var remainingCells = 0
            grid.table.enumerateAvailableRowViews { rowView, _ in
                remainingCells += rowView.subviews.filter { $0 is NSTextField }.count
            }
            XCTAssertEqual(remainingCells, 0)
        }
    }

    func testNativeGridVirtualizesTallAndWideTablesAndCanReachTheirLastCells() async throws {
        let viewport = CGRect(x: 0, y: 0, width: 480, height: 330)
        let window = NSWindow(contentRect: viewport, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let grid = DelimitedGrid()
        window.contentView = grid
        let tall = "Name,Value\n" + (0..<100_000).map { "Row \($0),\($0)\n" }.joined()
        let widths = [1, 2501, 4095, 4096, 4097, 2, 4096, 1]
        let fixtures = [(tall, 99_999, 1, "99999")] + widths.map { width in
            let wide = (0..<width).map { "column \($0)" }.joined(separator: ",") + "\n"
                + (0..<width).map { "cell \($0)" }.joined(separator: ",")
            let last = min(width, DelimitedTableIndex.maximumColumns) - 1
            return (wide, 0, last, "cell \(last)")
        }
        for (source, row, column, expected) in fixtures {
            let index = try await DelimitedTableIndex.parse(source, preferred: .comma)
            let presentation = try await DelimitedTablePresentation.evaluate(
                source: source, index: index, configuration: .init()
            )
            let started = ContinuousClock.now
            await grid.install(.init(index: index, source: source, requestID: String(index.columnCount),
                                     documentRevision: String(index.columnCount)),
                               presentation: presentation)?.value
            grid.layoutSubtreeIfNeeded()
            grid.table.select(.init(row: row, column: column), reveal: true)
            grid.layoutSubtreeIfNeeded()
            XCTAssertTrue(grid.table.documentCellFrame(atColumn: column, row: row).intersects(grid.table.visibleRect))
            let field = try XCTUnwrap(grid.table.documentView(atColumn: column, row: row, makeIfNecessary: true) as? NSTextField)
            XCTAssertEqual(field.stringValue, expected)
            XCTAssertEqual(grid.table.documentColumnCount, min(index.columnCount, DelimitedTableIndex.maximumColumns))
            let lastColumn = grid.table.documentColumnCount - 1
            let lastRect = grid.table.documentColumnRect(lastColumn)
            let width = grid.table.documentColumns.reduce(CGFloat.zero) { $0 + $1.width }
            XCTAssertEqual(lastRect.maxX, width, accuracy: 1)
            let nativeLast = try XCTUnwrap(grid.table.tableColumns.firstIndex {
                $0 === grid.table.nativeColumn(for: lastColumn)
            })
            XCTAssertEqual(grid.table.headerView?.headerRect(ofColumn: nativeLast).maxX ?? -1, width, accuracy: 1)
            XCTAssertGreaterThanOrEqual(grid.table.bounds.maxX + 1, width)
            let nativeDocumentColumns = (0..<grid.table.documentColumnCount)
                .compactMap { grid.table.nativeColumn(for: $0) }
            XCTAssertEqual(grid.table.accessibilityColumns()?.count, nativeDocumentColumns.count,
                           "Native spacer columns must not become accessibility targets")
            print("CSV_GRID rows=\(presentation.rows.count) columns=\(index.columnCount) last=\(column) elapsed=\(started.duration(to: .now))")
            XCTAssertTrue(field.isAccessibilitySelected())
            var realizedRows = 0
            grid.table.enumerateAvailableRowViews { _, _ in realizedRows += 1 }
            XCTAssertLessThan(realizedRows, 100)
        }
        grid.detach()
        XCTAssertEqual(grid.table.numberOfRows, 0)
    }

    func testConsecutiveCSVRowsKeepPhysicalScopeAndSelectionThroughFilterChanges() async throws {
        let source = "Name,Group\r\nZ,other\r\nA,keep\r\nB,keep\r\nC,other\r\nD,keep-and-hide"
        let index = try await DelimitedTableIndex.parse(source, preferred: .comma, selected: .comma)
        let all = try await DelimitedTablePresentation.evaluate(source: source, index: index, configuration: .init())
        let identical = try await DelimitedTablePresentation.evaluate(
            source: source, index: index, configuration: .init(filters: [1: "", 90: "invalid column"])
        )
        guard case .consecutive(let allRecords) = all.rows else { return XCTFail("Natural order needs no row array") }
        XCTAssertEqual(allRecords, 1..<6)
        XCTAssertEqual(identical.rows, all.rows)
        let tied = "Name,Group\nA,x\nB,x\nC,x"
        let tiedIndex = try await DelimitedTableIndex.parse(tied, preferred: .comma, selected: .comma)
        let alreadySorted = try await DelimitedTablePresentation.evaluate(
            source: tied, index: tiedIndex, configuration: .init(sort: [.init(column: 1, ascending: true)])
        )
        guard case .consecutive(let unchanged) = alreadySorted.rows else { return XCTFail("Stable equal keys keep natural order") }
        XCTAssertEqual(unchanged, 1..<4)

        let contiguous = DelimitedTablePresentation.Rows.consecutive(2..<4)
        XCTAssertEqual(contiguous, .indexed([2, 3]))
        XCTAssertEqual(contiguous.firstIndex(of: 3), 1)
        XCTAssertNil(contiguous.firstIndex(of: 4))
        let scope = DelimitedTablePresentation.FieldScope(rows: contiguous, columns: IndexSet(integer: 0), selection: nil)
        XCTAssertFalse(scope.contains(.init(row: 1, column: 0), in: index))
        XCTAssertTrue(scope.contains(.init(row: 3, column: 0), in: index))
        let filtered = try await DelimitedTablePresentation.evaluate(
            source: source, index: index, configuration: .init(filters: [1: "keep"])
        )
        XCTAssertEqual(Array(filtered.rows), [2, 3, 5])
        var selection = DelimitedTablePresentation.Selection()
        selection.select(.init(row: 1, column: 0), rows: 1..<4)
        selection.remapRows(from: all.rows, to: contiguous)
        XCTAssertEqual(selection.caret, .init(row: 0, column: 0))
        XCTAssertEqual(selection.rows, IndexSet(integersIn: 0..<2))
        selection.remapRows(from: contiguous, to: filtered.rows)
        XCTAssertEqual(selection.rows, IndexSet(integersIn: 0..<2))
        selection.remapRows(from: filtered.rows, to: all.rows)
        XCTAssertEqual(selection.rows, IndexSet(integersIn: 1..<3))
    }

    func testSortedAndFilteredRowsRetainSourceIdentityAndFindQuotedCells() async throws {
        let source = "Name,Group,Value\r\nItem 10,Équipe,blue\r\nItem 2,equipe,\"blue\r\nred\"\r\nItem 3,Other,blue\r\n"
        let index = try await DelimitedTableIndex.parse(source, preferred: .comma)
        let configuration = DelimitedTablePresentation.Configuration(
            filters: [1: "equipe", 2: "blue"], sort: [.init(column: 0, ascending: true)]
        )
        let ordered = try await DelimitedTablePresentation.evaluate(
            source: source, index: index, configuration: configuration
        )
        XCTAssertEqual(Array(ordered.rows), [2, 1])
        let matches = try await ordered.find("red", source: source, index: index)
        XCTAssertEqual(Array(matches), [.init(row: 0, column: 2)])
        let original = source as NSString
        XCTAssertEqual(original.substring(with: index.records[2].source),
                       "Item 2,equipe,\"blue\r\nred\"\r\n")
        let reset = try await DelimitedTablePresentation.evaluate(
            source: source, index: index, configuration: .init()
        )
        XCTAssertEqual(Array(reset.rows), [1, 2, 3])
    }

    func testCopyUsesSelectedCellsInDisplayOrderWithoutLosingQuotesOrLineBreaks() async throws {
        let source = "Name,Text,Value\r\nB,\"a\"\"b\r\nc\",20\r\nA,one,10"
        let index = try await DelimitedTableIndex.parse(source, preferred: .comma)
        let ordered = try await DelimitedTablePresentation.evaluate(
            source: source, index: index, configuration: .init(sort: [.init(column: 0, ascending: true)])
        )
        var selection = DelimitedTablePresentation.Selection()
        selection.select(.init(row: 0, column: 0))
        selection.select(.init(row: 1, column: 1), adding: true)
        let copied = try await ordered.copy(selection, source: source, index: index)
        XCTAssertEqual(copied, "A\t\n\t\"a\"\"b\r\nc\"")
        selection.select(.init(row: 0, column: 1))
        selection.select(.init(row: 1, column: 2), extending: true)
        let rectangle = try await ordered.copy(selection, source: source, index: index)
        XCTAssertEqual(rectangle, "one\t10\n\"a\"\"b\r\nc\"\t20")
    }

    func testLargeDisplayEvaluatesOnDemandAndCanceledSearchHasNoResult() async throws {
        let source = "Name,Group\n" + (0..<100_000).map { "Item \($0),\($0 % 2)\n" }.joined()
        let index = try await DelimitedTableIndex.parse(source, preferred: .comma)
        let display = try await DelimitedTablePresentation.evaluate(
            source: source, index: index,
            configuration: .init(filters: [1: "1"], sort: [.init(column: 0, ascending: false)])
        )
        XCTAssertEqual(display.rows.count, 50_000)
        XCTAssertEqual(display.rows.first, 100_000)
        XCTAssertEqual(display.rows.last, 2)
        let search = Task { try await display.find("Item", source: source, index: index) }
        search.cancel()
        do {
            _ = try await search.value
            XCTFail("Canceled view search must not publish matches")
        } catch is CancellationError {}
    }
}
