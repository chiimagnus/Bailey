import AppKit
import Darwin
import Foundation
import ImageIO
import Observation
import SwiftUI
import UniformTypeIdentifiers
import XCTest
import TreeSitterClient
@testable import Bailey

// Test setup uses the tab's real native storage and dirty-state reconciliation.
@MainActor
extension FileTab {
    var nativeTextStorage: NSTextStorage { acceptedTextDocument.storage }
    var nativeContentStorage: SourceContentStorage { acceptedTextDocument.contentStorage }
    var documentUndoManager: UndoManager { acceptedTextDocument.undoManager }

    func replaceFixtureText(_ text: String) {
        nativeTextStorage.setAttributedString(NSAttributedString(string: text))
        nativeTextChangedWithoutReplacement()
        refreshDirtyState()
    }
}

@MainActor
extension SourceTextEditor {
    init(file: FileTab, font: NSFont, palette: EditorPalette, wrapLines: Bool,
         longLineDisplayWidth: LongLineDisplayWidth = .standard,
         isFocused: Bool = true, canFocus: @escaping () -> Bool = { true },
         onFocused: @escaping () -> Void = {}, resourceDirectory: String? = nil,
         onMarkdownNavigation: ((MarkdownNavigation) async -> Bool)? = nil,
         onFileHistory: (() -> Void)? = nil) {
        self.init(file: file, document: file.acceptedTextDocument, font: font, palette: palette,
                  wrapLines: wrapLines, longLineDisplayWidth: longLineDisplayWidth,
                  isFocused: isFocused, canFocus: canFocus, onFocused: onFocused,
                  resourceDirectory: resourceDirectory, onMarkdownNavigation: onMarkdownNavigation,
                  onFileHistory: onFileHistory)
    }
}

private actor EditorWorkspaceFixture: WorkspaceBackend {
    enum Rejection: Error { case simulated }

    private struct PendingWrite {
        let path: String
        let data: Data
        let expected: WorkspaceFileVersion?
        let finish: CheckedContinuation<Void, Error>
    }

    private var files: [String: Data]
    private var writing: PendingWrite?
    private var reading: [CheckedContinuation<Data, Error>] = []
    private var nextReadPaused = false
    private var windowsCodePage = 936
    private(set) var readCount = 0
    private(set) var lastReadLimit: Int?
    private(set) var writingPath: String?
    private(set) var readingPath: String?
    var pendingReadCount: Int { reading.count }

    private let reportsRegularFiles: Bool

    init(path: String, contents: Data, reportsRegularFiles: Bool = false) {
        files = [path: contents]
        self.reportsRegularFiles = reportsRegularFiles
    }

    func pauseOneRead() { nextReadPaused = true }
    func changeWindowsCodePage(to value: Int) { windowsCodePage = value }
    func finishRead(with data: Data? = nil) {
        guard !reading.isEmpty else { return }
        let continuation = reading.removeFirst()
        if reading.isEmpty { readingPath = nil }
        if let data { continuation.resume(returning: data) }
        else { continuation.resume(throwing: Rejection.simulated) }
    }
    func finishWrite(failing: Bool = false, transportTimedOut: Bool = false) {
        guard let pending = writing else { return }
        writing = nil
        writingPath = nil
        if failing {
            if transportTimedOut { pending.finish.resume(throwing: WorkspaceError.timedOut) }
            else { pending.finish.resume(throwing: Rejection.simulated) }
        } else if let expected = pending.expected,
                  !(files[pending.path].map(expected.matches) ?? false) {
            pending.finish.resume(throwing: WorkspaceError.changedExternally)
        } else {
            files[pending.path] = pending.data
            if transportTimedOut { pending.finish.resume(throwing: WorkspaceError.timedOut) }
            else { pending.finish.resume() }
        }
    }
    func data(at path: String) -> Data? { files[path] }
    func replace(path: String, with data: Data) { files[path] = data }

    func read(path: String, maxBytes: Int) async throws -> Data {
        readCount += 1
        lastReadLimit = maxBytes
        guard let data = files[path] else { throw WorkspaceError.notFound }
        guard data.count <= maxBytes else { throw WorkspaceError.tooLarge }
        if nextReadPaused {
            nextReadPaused = false
            readingPath = path
            return try await withCheckedThrowingContinuation { reading.append($0) }
        }
        return data
    }
    func write(path: String, data: Data) async throws {
        try await stageWrite(path: path, data: data, expected: nil)
    }
    func write(path: String, data: Data, ifUnchanged version: WorkspaceFileVersion) async throws {
        guard files[path].map(version.matches) ?? false else {
            throw WorkspaceError.changedExternally
        }
        try await stageWrite(path: path, data: data, expected: version)
    }
    private func stageWrite(path: String, data: Data,
                            expected: WorkspaceFileVersion?) async throws {
        try await withCheckedThrowingContinuation { continuation in
            writingPath = path
            writing = PendingWrite(path: path, data: data, expected: expected,
                                   finish: continuation)
        }
    }

    func list(directory: String) async throws -> [WorkspaceEntry] { [] }
    func stat(path: String) async throws -> WorkspaceStat? {
        guard reportsRegularFiles, let bytes = files[path] else { return nil }
        return WorkspaceStat(isRegular: true, isDirectory: false, isSymlink: false,
                             size: bytes.count, mtime: .distantPast)
    }
    func readSymlinkDestination(path: String) async throws -> String? { nil }
    func createFile(path: String) async throws { throw WorkspaceError.notFound }
    func createDirectory(path: String) async throws { throw WorkspaceError.notFound }
    func copy(from: String, to: String) async throws { throw WorkspaceError.notFound }
    func rename(from: String, to: String) async throws {
        guard let data = files.removeValue(forKey: from) else { throw WorkspaceError.notFound }
        files[to] = data
    }
    func delete(paths: [String]) async throws { throw WorkspaceError.notFound }
    func run(argv: [String], cwd: String?, env: [String: String]?, stdin: Data?, timeout: TimeInterval?) async throws -> WorkspaceRunResult {
        if argv.first == "powershell.exe" {
            return WorkspaceRunResult(status: 0, stdout: Data("\(windowsCodePage)\n".utf8), stderr: Data())
        }
        throw WorkspaceError.notFound
    }
}

@MainActor
private func waitForFileTabState(_ condition: () async -> Bool) async throws {
    let deadline = Date().addingTimeInterval(5)
    while !(await condition()) {
        guard Date() < deadline else { return XCTFail("Editor operation did not settle") }
        try await Task.sleep(for: .milliseconds(10))
    }
}

/// The independent process neither observes nor participates in Bailey's publication lock.
nonisolated func publishIndependentFile(_ source: URL, to path: String, replacing: Bool) throws {
    guard FileManager.default.fileExists(atPath: source.path) else { return }
    let writer = Process()
    writer.executableURL = URL(fileURLWithPath: "/bin/sh")
    writer.arguments = ["-c", replacing ? "mv -f \"$1\" \"$2\"" : "cat \"$1\" > \"$2\" && rm \"$1\"", "_",
                        source.path, path]
    try writer.run()
    writer.waitUntilExit()
    guard writer.terminationStatus == 0 else { throw CocoaError(.fileWriteUnknown) }
}

@MainActor
final class FileTabPersistenceTests: XCTestCase {
    @MainActor private lazy var workspaceApplication = WorkspaceApplication()

    func testDocumentWrappingDoesNotAffectCodeAndKeepsMountedSource() async throws {
        let settings = AppSettings.shared
        let previousWrap = settings.editorWrapMode
        defer { settings.editorWrapMode = previousWrap }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = String(repeating: "word 中文 👋 ", count: 80) + "\r\n"
        for (name, expectedWrap) in [("README.md", true), ("source.swift", false)] {
            settings.editorWrapMode = .documents
            let path = root.appendingPathComponent(name)
            try Data(source.utf8).write(to: path)
            let file = FileTab(path: path.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
            try await file.waitForText()
            XCTAssertEqual(file.preparedLineWidths == nil, expectedWrap, name)
            if file.canPreviewFile { XCTAssertTrue(file.setFilePreview(false)) }
            file.autoSaveSuspendedForClose = true
            let host = NSHostingView(rootView: FileViewerView(file: file, isFocused: false))
            let window = NSWindow(contentRect: NSRect(x: -900, y: -900, width: 500, height: 300),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.orderFront(nil)
            defer { window.contentView = nil; window.close(); file.retireContent() }
            try await waitForFileTabState {
                host.layoutSubtreeIfNeeded()
                return file.textView != nil
            }
            let editor = try XCTUnwrap(file.textView)
            XCTAssertEqual(editor.wrapsAtViewport, expectedWrap, name)
            let selection = NSRange(location: 5, length: 7)
            editor.setSelectedRange(selection)
            for (mode, wraps) in [(EditorWrapMode.all, true), (.off, false), (.documents, expectedWrap)] {
                settings.editorWrapMode = mode
                try await waitForFileTabState {
                    host.layoutSubtreeIfNeeded()
                    return editor.wrapsAtViewport == wraps
                }
                XCTAssertTrue(file.textView === editor)
                XCTAssertEqual(editor.selectedRange(), selection)
                XCTAssertEqual(editor.string, source)
            }
            XCTAssertFalse(file.isDirty)
            XCTAssertEqual(try Data(contentsOf: path), Data(source.utf8))
        }
    }

    func testDocumentWrapFollowsRenamesAndDirtyNativeEditorsInIndependentWindows() async throws {
        let settings = AppSettings.shared
        let previous = settings.editorWrapMode
        settings.editorWrapMode = .documents
        defer { settings.editorWrapMode = previous }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = String(repeating: "word 中文 👩🏽‍💻 é مرحبا\t ", count: 200) + "\r\nlast\n"
        let bytes = Data(source.utf8)
        let localPath = root.appendingPathComponent("说明.TXT")
        let renamed = root.appendingPathComponent("source.swift")
        let remotePath = "/workspace/remote source.swift"
        let remoteRenamed = "/workspace/说明.txt"
        try bytes.write(to: localPath)
        let backend = EditorWorkspaceFixture(path: remotePath, contents: bytes)
        let files = [
            FileTab(path: localPath.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil),
            FileTab(path: remotePath, backend: backend, workspaceIdentity: nil)
        ]
        defer { files.forEach { $0.retireContent() } }
        var hosts = [NSHostingView<FileViewerView>]()
        var windows = [NSWindow]()
        defer { for window in windows { window.contentView = nil; window.close() } }
        for (index, file) in files.enumerated() {
            try await file.waitForText()
            file.autoSaveSuspendedForClose = true
            let host = NSHostingView(rootView: FileViewerView(file: file, isFocused: false))
            let window = NSWindow(contentRect: NSRect(x: -900, y: -900, width: 520 + CGFloat(index) * 160, height: 300),
                                  styleMask: [.titled, .resizable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.orderFront(nil)
            hosts.append(host)
            windows.append(window)
            try await waitForFileTabState {
                host.layoutSubtreeIfNeeded()
                return file.textView != nil
            }
        }
        let editors = try files.map { try XCTUnwrap($0.textView) }
        let selection = NSRange(location: 7, length: 0)
        func verify(_ expected: [Bool]) async throws {
            try await waitForFileTabState {
                hosts.forEach { $0.layoutSubtreeIfNeeded() }
                return editors.enumerated().allSatisfy { index, editor in
                    guard editor.wrapsAtViewport == expected[index],
                          let viewport = editor.enclosingScrollView?.contentView.bounds.width,
                          let width = editor.textContainer?.size.width else { return false }
                    return expected[index] ? abs(width - viewport) <= 1 : width > viewport
                }
            }
            for (index, editor) in editors.enumerated() {
                XCTAssertTrue(files[index].textView === editor)
                XCTAssertEqual(editor.wrapsAtViewport, expected[index])
                XCTAssertEqual(editor.string, "X" + source)
                XCTAssertTrue(files[index].isDirty)
                XCTAssertEqual(editor.selectedRange(), selection)
                let viewport = try XCTUnwrap(editor.enclosingScrollView).contentView.bounds.width
                let width = try XCTUnwrap(editor.textContainer).size.width
                if expected[index] {
                    XCTAssertEqual(width, viewport, accuracy: 1)
                } else {
                    XCTAssertGreaterThan(width, viewport)
                }
            }
        }
        XCTAssertEqual(editors.map(\.wrapsAtViewport), [true, false])
        for editor in editors {
            editor.insertText("X", replacementRange: NSRange(location: 0, length: 0))
            editor.setSelectedRange(selection)
        }
        try await verify([true, false])
        try FileManager.default.moveItem(at: localPath, to: renamed)
        files[0].updatePath(renamed.path)
        try await backend.rename(from: remotePath, to: remoteRenamed)
        files[1].updatePath(remoteRenamed)
        try await verify([false, true])
        for (mode, expected) in [(EditorWrapMode.all, [true, true]), (.off, [false, false]), (.documents, [false, true])] {
            settings.editorWrapMode = mode
            for width in [320.0, 980.0] {
                for window in windows { window.setContentSize(NSSize(width: width, height: 300)) }
                try await verify(expected)
            }
        }
        await files[0].save()
        let saving = Task { await files[1].save() }
        try await waitForFileTabState { await backend.writingPath == remoteRenamed }
        await backend.finishWrite()
        await saving.value
        let expected = Data(("X" + source).utf8)
        XCTAssertEqual(try Data(contentsOf: renamed), expected)
        let remote = await backend.data(at: remoteRenamed)
        XCTAssertEqual(remote, expected)
        XCTAssertFalse(FileManager.default.fileExists(atPath: localPath.path))
        let obsolete = await backend.data(at: remotePath)
        XCTAssertNil(obsolete)
        XCTAssertTrue(files.allSatisfy { !$0.isDirty })
        for (index, file) in files.enumerated() {
            file.retireContent()
            XCTAssertNil(file.nativeDocument)
            XCTAssertNil(file.editorCoordinator)
            XCTAssertEqual(editors[index].string, "")
        }
    }

    func testConcurrentSourceQueryPreparesWhileReadsAreBlockedAndInputIsConsumedOnce() async throws {
        let fixtures = [
            ("/workspace/top.rs", "fn first() { let n = \"中文👋\"; }\rfn next() {}\r\n"),
            ("/workspace/second.rs", "struct Second { value: usize }\n"),
            ("/workspace/other.go", "package fixture\r\nconst greeting = \"另一份👋\"\u{2028}\n"),
        ]
        let opened = try fixtures.map { path, source in
            let bytes = Data(source.utf8)
            let backend = EditorWorkspaceFixture(path: path, contents: bytes)
            let file = FileTab(path: path, backend: backend, workspaceIdentity: nil)
            let language = try XCTUnwrap(file.sourceLanguageForPresentation(previewOnly: false))
            XCTAssertNil(file.sourceLanguageForPresentation(previewOnly: true))
            return (path: path, source: source, bytes: bytes, backend: backend, file: file, language: language)
        }
        defer { for document in opened { document.file.retireContent() } }
        let cache = HighlightQueryCache.shared
        for document in opened { await document.backend.pauseOneRead() }
        // Attach all three FileTabs in one MainActor turn to independently held reads.
        for document in opened { document.file.attachFilePresentation(UUID(), sourceLanguage: document.language) }
        try await waitForFileTabState {
            for document in opened {
                if await document.backend.pendingReadCount != 1 { return false }
            }
            return true
        }
        try await waitForFileTabState { opened.allSatisfy { cache.cached($0.language) != nil } }
        let queries = try opened.map { try XCTUnwrap(cache.cached($0.language)) }
        XCTAssertTrue(queries[0] === queries[1], "Both simultaneous Rust tabs share exactly one compiled query")
        XCTAssertFalse(queries[0] === queries[2], "Simultaneously opened Go has its own grammar query")
        var waiting = Set(opened.indices)
        var retainedDocuments: [NSTextStorage] = []

        for selected in [1, 2, 0] {
            for index in waiting {
                let file = opened[index].file
                guard case .loading = file.content else {
                    return XCTFail("A sibling's result cannot release this held source")
                }
                XCTAssertNil(file.editorView)
                XCTAssertNil(file.takeSourceSyntaxPreparation())
            }

            let (path, source, bytes, backend, file, language) = opened[selected]
            await backend.finishRead(with: bytes)
            waiting.remove(selected)
            try await file.waitForText()
            let preparation = try XCTUnwrap(file.takeSourceSyntaxPreparation())
            let root = try await preparation.root.syntaxSnapshot().tree
            XCTAssertEqual(root.rootNode?.range.length, source.utf16.count, "Accepted bytes already own a complete root")
            if selected == 1 {
                XCTAssertNil(preparation.coordinates, "LF-only text shares the native index")
            } else {
                let coordinates: NativeTextLineIndex?
                switch preparation.coordinates {
                case .ready(let ready): coordinates = ready
                case .pending(let task): coordinates = await task.value
                case .none: coordinates = nil
                }
                XCTAssertEqual(try XCTUnwrap(coordinates).length, file.nativeTextStorage.length)
            }
            XCTAssertNil(file.takeSourceSyntaxPreparation(), "The per-file input transfers once")
            XCTAssertTrue(cache.cached(language) === queries[selected])
            let document = file.nativeTextStorage
            retainedDocuments.append(document)
            file.refreshWhenSelected()
            try await file.waitForText()
            XCTAssertTrue(file.nativeTextStorage === document)
            XCTAssertNil(file.takeSourceSyntaxPreparation(), "Same-byte refresh does not prepare again")
            let stored = await backend.data(at: path)
            XCTAssertEqual(stored, bytes)
            let mounted = NativeCodeTextView(contentStorage: file.nativeContentStorage)
            mounted.updateSyntaxHighlighting(for: path, preparation: preparation)
            // Coordinate delivery may lag the text/root for unusual separators.
            try await waitForFileTabState { mounted.syntaxCoordinator != nil }
            XCTAssertTrue(mounted.syntaxCoordinator?.tsClient === preparation.root)
            file.retireContent()
            XCTAssertNil(file.nativeDocument)
            XCTAssertEqual(document.string, "")
            mounted.retireNativeDocument()
        }
        let documents = Set(retainedDocuments.map(ObjectIdentifier.init))
        XCTAssertEqual(documents.count, opened.count, "Shared queries never share a native document")
    }

    func testHiddenPreviewRenameAndRejectedReadDoNotRetainSourcePreparation() async throws {
        let markdownPath = "/workspace/preview.md"
        let data = Data("# 中文 👋\r\n".utf8)
        let backend = EditorWorkspaceFixture(path: markdownPath, contents: data)
        let preview = FileTab(path: markdownPath, backend: backend, workspaceIdentity: nil)
        defer { preview.retireContent() }
        XCTAssertTrue(preview.setFilePreview(true))
        XCTAssertNil(preview.sourceLanguageForPresentation(previewOnly: false))
        XCTAssertNil(preview.sourceLanguageForPresentation(previewOnly: true))
        try await preview.waitForText()
        XCTAssertNil(preview.takeSourceSyntaxPreparation(), "Reading a preview does not claim a source view")
        XCTAssertNil(preview.editorView)

        let original = "/workspace/gone.swift"
        let renamed = "/workspace/now.ts"
        let editBytes = Data("const source = \"原字节 👋\";\r\n".utf8)
        let sourceBackend = EditorWorkspaceFixture(path: original, contents: editBytes)
        let sourceFile = FileTab(path: original, backend: sourceBackend, workspaceIdentity: nil)
        defer { sourceFile.retireContent() }
        let first = UUID()
        await sourceBackend.pauseOneRead()
        sourceFile.attachFilePresentation(first, sourceLanguage: sourceFile.sourceLanguageForPresentation(previewOnly: false))
        try await waitForFileTabState { await sourceBackend.pendingReadCount == 1 }
        sourceFile.detachFilePresentation(first)
        try await sourceBackend.rename(from: original, to: renamed)
        sourceFile.updatePath(renamed)
        await sourceBackend.finishRead(with: Data("obsolete".utf8))
        try await sourceFile.waitForText()
        XCTAssertEqual(Data(sourceFile.text.utf8), editBytes)
        XCTAssertNil(sourceFile.takeSourceSyntaxPreparation(), "Hidden rename cannot install the old or speculative input")
        let named = try XCTUnwrap(sourceFile.sourceLanguageForPresentation(previewOnly: false))
        XCTAssertEqual(named, SyntaxHighlighting.language(for: renamed))
        let restored = UUID()
        sourceFile.attachFilePresentation(restored, sourceLanguage: named)
        try await sourceFile.waitForText()
        XCTAssertNil(sourceFile.takeSourceSyntaxPreparation(), "Reattaching stable bytes is not a replacement")
        XCTAssertEqual(Data(sourceFile.text.utf8), editBytes)

        let failedPath = "/workspace/fail.go"
        let failedBackend = EditorWorkspaceFixture(path: failedPath, contents: Data("package fixture\n".utf8))
        let failed = FileTab(path: failedPath, backend: failedBackend, workspaceIdentity: nil)
        await failedBackend.pauseOneRead()
        failed.attachFilePresentation(UUID(), sourceLanguage: failed.sourceLanguageForPresentation(previewOnly: false))
        try await waitForFileTabState { await failedBackend.pendingReadCount == 1 }
        await failedBackend.finishRead()
        try await waitForFileTabState {
            if case .unavailable = failed.content { return true }
            return false
        }
        XCTAssertNil(failed.sourceLanguageForPresentation(previewOnly: false))
        XCTAssertNil(failed.takeSourceSyntaxPreparation())
        failed.retireContent()
        XCTAssertNil(failed.takeSourceSyntaxPreparation())

        let disguisedPath = "/workspace/image.swift"
        let raster = try XCTUnwrap(CGContext(data: nil, width: 16, height: 16, bitsPerComponent: 8,
                                            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        raster.setFillColor(CGColor(gray: 0.4, alpha: 1))
        raster.fill(CGRect(x: 0, y: 0, width: 16, height: 16))
        let bitmap = NSBitmapImageRep(cgImage: try XCTUnwrap(raster.makeImage()))
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        let imageBackend = EditorWorkspaceFixture(path: disguisedPath, contents: png)
        let image = FileTab(path: disguisedPath, backend: imageBackend, workspaceIdentity: nil)
        defer { image.retireContent() }
        image.attachFilePresentation(UUID(), sourceLanguage: image.sourceLanguageForPresentation(previewOnly: false))
        try await waitForFileTabState {
            if case .loading = image.content { return false }
            return true
        }
        guard case .image = image.content else {
            return XCTFail("Valid PNG content, not the .swift suffix, must determine the viewer")
        }
        XCTAssertNil(image.sourceLanguageForPresentation(previewOnly: false))
        XCTAssertNil(image.takeSourceSyntaxPreparation())
        XCTAssertNil(image.editorView)
    }

    func testSupportedPreviewMenuKeepsItsActionWhileTheTabIsUnread() async throws {
        let path = "/workspace/preview-menu.md"
        let backend = EditorWorkspaceFixture(path: path, contents: Data("# Existing heading\n".utf8))
        let file = FileTab(path: path, backend: backend, workspaceIdentity: nil)
        let project = Project(customDirectory: "/workspace", layout: .init())
        let tab = PaneTab(content: .file(file))
        project.append(tab)
        defer { file.retireContent() }

        let pending = try XCTUnwrap(project.filePreviewToggle(for: tab))
        XCTAssertEqual(pending.mode, .preview)
        XCTAssertEqual(pending.title, FilePreviewMode.preview.title(for: .markdown))
        XCTAssertFalse(pending.canToggle)
        XCTAssertFalse(pending.canShowSideBySide)
        project.toggleFilePreview(for: tab)
        project.showFilePreviewSideBySide(for: tab)
        XCTAssertFalse(file.showsFilePreview, "An open menu cannot bypass an unread file")
        XCTAssertEqual(project.filePreviewMode(for: tab), .source)
        let unread = await backend.readCount
        XCTAssertEqual(unread, 0, "Displaying or trying the disabled command must not start an IO request")

        try await file.waitForText()
        XCTAssertTrue(project.filePreviewToggle(for: tab)?.canToggle == true)
        project.toggleFilePreview(for: tab)
        XCTAssertEqual(project.filePreviewMode(for: tab), .preview)
        XCTAssertEqual(project.filePreviewToggle(for: tab)?.mode, .source)
        project.showFilePreviewSideBySide(for: tab)
        XCTAssertEqual(project.filePreviewMode(for: tab), .sideBySide)
        XCTAssertFalse(project.filePreviewToggle(for: tab)?.canShowSideBySide ?? true)
        XCTAssertTrue(project.filePreviewToggle(for: tab)?.canToggle == true)

        let unsupported = FileTab(path: "/workspace/plain.txt", backend: backend, workspaceIdentity: nil)
        let plain = PaneTab(content: .file(unsupported))
        project.append(plain)
        defer { unsupported.retireContent() }
        XCTAssertNil(project.filePreviewToggle(for: plain))
    }

    func testMarkdownPreviewPreservesBOMCRLFAndDefaultSourceMode() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("bailey-markdown-encoding-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        for (name, encoding) in [
            ("UTF8-BOM", TextFileEncoding.utf8BOM),
            ("UTF16LE-BOM", TextFileEncoding.utf16LEBOM)
        ] {
            let path = folder.appendingPathComponent("\(name).md")
            let source = "# 标题 中文\r\n\r\nOriginal paragraph🙂.\r\n"
            let originalBytes = try XCTUnwrap(encoding.encoded(source))
            try originalBytes.write(to: path)

            let file = FileTab(path: path.path, backend: LocalWorkspaceBackend.shared,
                               workspaceIdentity: nil)
            try await file.waitForText()
            file.autoSaveSuspendedForClose = true
            XCTAssertEqual(file.text, source)
            XCTAssertEqual(file.fileEncoding, encoding)
            XCTAssertFalse(file.showsFilePreview)
            file.setFilePreview(true)
            XCTAssertTrue(file.showsFilePreview)
            file.setFilePreview(false)
            file.setFilePreview(true)
            XCTAssertEqual(try Data(contentsOf: path), originalBytes,
                           "Switching Markdown preview cannot re-encode the original file")
            XCTAssertFalse(file.isDirty)

            let edited = source + "\r\nNew unsaved paragraph.\r\n"
            file.replaceFixtureText(edited)
            XCTAssertTrue(file.isDirty)
            XCTAssertEqual(try Data(contentsOf: path), originalBytes)
            await file.save()
            XCTAssertNil(file.saveError)
            XCTAssertEqual(try Data(contentsOf: path), try XCTUnwrap(encoding.encoded(edited)),
                           "The existing save path must retain BOM, UTF encoding and CRLF")

            let reopened = FileTab(path: path.path, backend: LocalWorkspaceBackend.shared,
                                   workspaceIdentity: nil)
            try await reopened.waitForText()
            XCTAssertFalse(reopened.showsFilePreview,
                           "Reopening a Markdown file defaults to source mode")
            XCTAssertEqual(reopened.text, edited)
            XCTAssertEqual(reopened.fileEncoding, encoding)
        }
    }

    func testDistinctMarkdownTabsCannotShareAStalePreviewRequestIdentity() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("bailey-markdown-identities-\(UUID().uuidString)")
        let a = root.appendingPathComponent("A/README.md")
        let b = root.appendingPathComponent("B/README.md")
        try FileManager.default.createDirectory(at: a.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: b.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("# First\n".utf8).write(to: a)
        try Data("# Second\n".utf8).write(to: b)

        let first = FileTab(path: a.path, backend: LocalWorkspaceBackend.shared,
                            workspaceIdentity: nil)
        let second = FileTab(path: b.path, backend: LocalWorkspaceBackend.shared,
                             workspaceIdentity: nil)
        try await first.waitForText()
        try await second.waitForText()
        XCTAssertNotEqual(first.fileContentRevision, second.fileContentRevision,
                          "Two different files may have identical revisions but must not share a preview target")
        XCTAssertNotEqual(first.textPreviewRequestID, second.textPreviewRequestID,
                          "SwiftUI .task(id:) must reparse after a different FileTab becomes visible")
        XCTAssertEqual(first.text, "# First\n")
        XCTAssertEqual(second.text, "# Second\n")
    }

    func testMarkdownLiveEditsParseComplete500To20000LineDocumentsWithoutSaving() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("bailey-markdown-load-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        for count in [500, 5_000, 20_000] {
            let url = folder.appendingPathComponent("Document-\(count).md")
            let original = "# Before\n\n" + (0..<count).map { index in
                "Paragraph \(index): 中文🙂 **strong** [link](guide.md)"
            }.joined(separator: "\n\n")
            try Data(original.utf8).write(to: url)
            let file = FileTab(path: url.path, backend: LocalWorkspaceBackend.shared,
                               workspaceIdentity: nil)
            try await file.waitForText()
            file.autoSaveSuspendedForClose = true
            let oldRequest = file.textPreviewRequestID
            file.nativeTextStorage.replaceCharacters(in: NSRange(location: 2, length: 6),
                                                    with: "After")
            XCTAssertNotEqual(file.textPreviewRequestID, oldRequest)
            let document = try await MarkdownDocument.parse(file.text)
            XCTAssertEqual(document.blocks.count, count + 1,
                           "The newest source must retain every long-document block")
            guard case let .heading(_, heading, _) = document.blocks.first?.content else {
                return XCTFail("Edited document heading missing for \(count) lines")
            }
            XCTAssertTrue(heading.contains {
                if case .text("After", _) = $0 { return true }
                return false
            })
            guard case .paragraph = document.blocks.last?.content else {
                return XCTFail("Final paragraph disappeared after live Markdown edit")
            }
            XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), original)
            XCTAssertTrue(file.isDirty)
        }
    }

    func testMarkdownLiveRevisionPreservesOneSourceAndReadingPosition() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("bailey-markdown-live-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = folder.appendingPathComponent("Live.md")
        let original = Data("# Before\n\n中文🙂 and code.\n".utf8)
        try original.write(to: path)
        let file = FileTab(path: path.path, backend: LocalWorkspaceBackend.shared,
                           workspaceIdentity: nil)
        try await file.waitForText()
        file.autoSaveSuspendedForClose = true
        XCTAssertTrue(file.canPreviewMarkdown)
        let resource = file.fileContentRevision
        let firstRequest = file.textPreviewRequestID
        let bodyOffset = (file.text as NSString).range(of: "中文").location
        file.markdownReadingOffset = bodyOffset
        file.setFilePreview(true)
        XCTAssertTrue(file.showsFilePreview)
        XCTAssertEqual(file.textPreviewRequestID, firstRequest)

        file.nativeTextStorage.replaceCharacters(in: NSRange(location: 2, length: 6),
                                                with: "After")
        let secondRequest = file.textPreviewRequestID
        XCTAssertNotEqual(secondRequest, firstRequest)
        XCTAssertEqual(file.fileContentRevision, resource,
                       "Ordinary typing must not invalidate the file's resource identity")
        XCTAssertEqual(file.text, "# After\n\n中文🙂 and code.\n")
        XCTAssertEqual(file.markdownReadingOffset, bodyOffset - 1)
        file.nativeTextStorage.replaceCharacters(in: NSRange(location: 2, length: 5),
                                                with: "Newest")
        XCTAssertNotEqual(file.textPreviewRequestID, secondRequest,
                          "A second edit must supersede a pending asynchronous preview parse")
        XCTAssertEqual(file.text, "# Newest\n\n中文🙂 and code.\n")
        file.setFilePreview(false)
        file.setFilePreview(true)
        XCTAssertEqual(file.markdownReadingOffset, bodyOffset,
                       "Switching source/preview cannot reset the stored reading position")
        XCTAssertEqual(file.fileContentRevision, resource)
        XCTAssertTrue(file.isDirty)
        XCTAssertEqual(try Data(contentsOf: path), original,
                       "Live preview and unsaved edits must not write the original file")
    }

    func testSaveRefusesExternalSameSizeSameMtimeRewriteAndKeepsDraft() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = folder.appendingPathComponent("document.txt")
        let baseline = Data("alpha 中🙂\n".utf8)
        let external = Data("omega 中🙂\n".utf8)
        XCTAssertEqual(baseline.count, external.count)
        try baseline.write(to: path)
        let modified = Date(timeIntervalSince1970: 1_700_000_000)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: path.path)
        let file = FileTab(path: path.path, backend: LocalWorkspaceBackend.shared,
                           workspaceIdentity: nil)
        try await file.waitForText()
        file.autoSaveSuspendedForClose = true
        file.replaceFixtureText("Bailey draft 中文\n")
        try external.write(to: path, options: .atomic)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: path.path)
        await file.save()
        XCTAssertEqual(try Data(contentsOf: path), external)
        XCTAssertEqual(file.text, "Bailey draft 中文\n")
        XCTAssertTrue(file.isDirty)
        XCTAssertNotNil(file.saveError)
    }

    func testReviewedSaveConflictBindsDiskDraftAndOwnerAcrossTextFormats() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let encoding = TextFileEncoding.utf8BOM
        for suffix in ["csv", "html", "svg", "txt"] {
            let path = root.appendingPathComponent("document." + suffix)
            let base = "Name,Value\r\nItem,old 中文\n"
            let external = "Name,Value\r\nItem,ext 中文\n"
            let newer = "Name,Value\r\nItem,two 中文\n"
            let draft = "Name,Value\r\nItem,new 中文\n"
            let latest = "Name,Value\r\nItem,end 中文\n"
            let original = try XCTUnwrap(encoding.encoded(base))
            let disk = try XCTUnwrap(encoding.encoded(external))
            let disk2 = try XCTUnwrap(encoding.encoded(newer))
            try original.write(to: path)
            let first = FileTab(path: path.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
            let other = FileTab(path: path.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
            defer { first.retireContent(); other.retireContent() }
            try await first.waitForText()
            try await other.waitForText()
            first.autoSaveSuspendedForClose = true
            other.autoSaveSuspendedForClose = true
            first.replaceFixtureText(draft)
            other.replaceFixtureText(draft)
            try disk.write(to: path, options: .atomic)
            await first.save()
            await other.save()
            XCTAssertTrue(first.canCompareSaveConflict, suffix)
            let review = try await first.compareSaveConflict()
            XCTAssertEqual(review.diskVersion, WorkspaceFileVersion(data: disk))
            XCTAssertEqual(review.draftVersion, WorkspaceFileVersion(data: try XCTUnwrap(encoding.encoded(draft))))
            XCTAssertTrue(review.review.text.contains("Item,ext 中文"))
            XCTAssertTrue(review.review.text.contains("Item,new 中文"))
            XCTAssertEqual(try Data(contentsOf: path), disk, "Comparison/cancel never writes")
            do {
                try await other.resolveSaveConflict(review)
                XCTFail("A review must not authorize another document")
            } catch WorkspaceError.changedExternally {}
            try disk2.write(to: path, options: .atomic)
            do {
                try await first.resolveSaveConflict(review)
                XCTFail("A stale disk revision must not be overwritten")
            } catch WorkspaceError.changedExternally {}
            XCTAssertEqual(try Data(contentsOf: path), disk2)
            XCTAssertTrue(first.isDirty)
            XCTAssertEqual(first.text, draft)
            let second = try await first.compareSaveConflict()
            first.replaceFixtureText(latest)
            do {
                try await first.resolveSaveConflict(second)
                XCTFail("A changed draft needs another comparison")
            } catch WorkspaceError.changedExternally {}
            XCTAssertEqual(try Data(contentsOf: path), disk2)
            XCTAssertEqual(first.text, latest)
            let final = try await first.compareSaveConflict()
            try await first.resolveSaveConflict(final)
            XCTAssertEqual(try Data(contentsOf: path), try XCTUnwrap(encoding.encoded(latest)))
            XCTAssertFalse(first.isDirty)
            XCTAssertNil(first.saveError)
            XCTAssertFalse(first.canCompareSaveConflict)
            XCTAssertTrue(other.isDirty)
            do {
                try await first.resolveSaveConflict(final)
                XCTFail("Successful confirmation cannot be replayed")
            } catch WorkspaceError.changedExternally {}
        }
    }

    func testReviewedEncodingOnlyConflictRetainsExplicitIntentAcrossRefresh() async throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".txt")
        defer { try? FileManager.default.removeItem(at: path) }
        let original = "draft 中文🙂\r\n"
        try Data(original.utf8).write(to: path)
        let file = FileTab(path: path.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        defer { file.retireContent() }
        try await file.waitForText()
        file.autoSaveSuspendedForClose = true
        let external = Data("disk 中文🙂\r\n".utf8)
        try external.write(to: path, options: .atomic)
        await file.save(as: .utf16LEBOM)
        XCTAssertNotNil(file.saveError)
        XCTAssertTrue(file.canCompareSaveConflict)
        file.refreshWhenSelected()
        file.reopen(using: .latin1)
        let review = try await file.compareSaveConflict()
        XCTAssertEqual(file.text, original)
        XCTAssertEqual(review.diskEncoding, TextFileEncoding.utf8.name)
        XCTAssertTrue(review.review.text.contains("disk 中文🙂"))
        XCTAssertEqual(review.draftEncoding, TextFileEncoding.utf16LEBOM.name)
        XCTAssertEqual(review.diskVersion, WorkspaceFileVersion(data: external))
        try await file.resolveSaveConflict(review)
        XCTAssertEqual(try Data(contentsOf: path), try XCTUnwrap(TextFileEncoding.utf16LEBOM.encoded(original)))
        XCTAssertEqual(file.fileEncoding, .utf16LEBOM)
        XCTAssertFalse(file.isDirty)
        XCTAssertNil(file.saveError)
    }

    func testReviewedOverwritePreservesEditsMadeDuringPublication() async throws {
        let path = "/fixture/\(UUID().uuidString).csv"
        let backend = EditorWorkspaceFixture(path: path, contents: Data("Name,Value\nItem,old\n".utf8))
        let file = FileTab(path: path, backend: backend, workspaceIdentity: nil)
        defer { file.retireContent() }
        try await file.waitForText()
        file.autoSaveSuspendedForClose = true
        let reviewed = "Name,Value\nItem,new\n"
        let newest = "Name,Value\nItem,end\n"
        file.replaceFixtureText(reviewed)
        await backend.replace(path: path, with: Data("Name,Value\nItem,ext\n".utf8))
        await file.save()
        let review = try await file.compareSaveConflict()
        let publishing = Task { try await file.resolveSaveConflict(review) }
        try await waitForFileTabState { await backend.writingPath == path }
        file.replaceFixtureText(newest)
        await backend.finishWrite(transportTimedOut: true)
        try await publishing.value
        let published = await backend.data(at: path)
        XCTAssertEqual(published, Data(reviewed.utf8))
        XCTAssertEqual(file.text, newest)
        XCTAssertTrue(file.isDirty)
        XCTAssertNil(file.saveError)
        let retry = Task { await file.save() }
        try await waitForFileTabState { await backend.writingPath == path }
        await backend.finishWrite()
        await retry.value
        let final = await backend.data(at: path)
        XCTAssertEqual(final, Data(newest.utf8))
        XCTAssertFalse(file.isDirty)
        XCTAssertNil(file.saveError)
    }

    func testReviewedComparisonHandlesLargeCSVAndRefusesUnboundedLineModel() async throws {
        let path = "/fixture/\(UUID().uuidString).csv"
        let base = "Name,Value\n" + String(repeating: "row,12345678901234567890123456789012345678901234567890\n", count: 100_000)
        let external = base + "disk,external\n"
        let draft = base + "draft,local\n"
        let backend = EditorWorkspaceFixture(path: path, contents: Data(base.utf8))
        let file = FileTab(path: path, backend: backend, workspaceIdentity: nil)
        defer { file.retireContent() }
        try await file.waitForText()
        file.autoSaveSuspendedForClose = true
        file.replaceFixtureText(draft)
        await backend.replace(path: path, with: Data(external.utf8))
        await file.save()
        let review = try await file.compareSaveConflict()
        XCTAssertEqual(review.diskVersion, WorkspaceFileVersion(data: Data(external.utf8)))
        XCTAssertTrue(review.review.text.contains("disk,external"))
        XCTAssertTrue(review.review.text.contains("draft,local"))
        await backend.replace(path: path, with: Data(repeating: 10, count: 500_001))
        do {
            _ = try await file.compareSaveConflict()
            XCTFail("Excessive row allocation must be refused without writing")
        } catch WorkspaceError.tooLarge {}
        let actual = await backend.data(at: path)
        XCTAssertEqual(actual, Data(repeating: 10, count: 500_001))
        XCTAssertEqual(file.text, draft)
        XCTAssertTrue(file.isDirty)
    }

    func testReviewedOverwriteStillPreservesLateIndependentWriterAndRecovery() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("table.csv")
        let rival = root.appendingPathComponent("rival.csv")
        let base = Data("Name,Value\nItem,old\n".utf8)
        let external = Data("Name,Value\nItem,ext\n".utf8)
        let late = Data("Name,Value\nItem,end\n".utf8)
        let draft = "Name,Value\nItem,new\n"
        try base.write(to: path)
        let backend = LocalWorkspaceBackend(beforeConditionalPublication: {
            try publishIndependentFile(rival, to: $0, replacing: true)
        })
        let file = FileTab(path: path.path, backend: backend, workspaceIdentity: nil)
        defer { file.retireContent() }
        try await file.waitForText()
        file.autoSaveSuspendedForClose = true
        file.replaceFixtureText(draft)
        try external.write(to: path, options: .atomic)
        await file.save()
        let review = try await file.compareSaveConflict()
        try late.write(to: rival)
        do {
            try await file.resolveSaveConflict(review)
            XCTFail("Explicit approval must retain the exchange verification and recovery")
        } catch WorkspaceError.changedExternally {}
        XCTAssertTrue(file.isDirty)
        XCTAssertEqual(file.text, draft)
        let recovery = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            .first { $0.lastPathComponent.hasPrefix("Bailey Save Recovery ") })
            .appendingPathComponent(path.lastPathComponent)
        XCTAssertEqual(try Data(contentsOf: recovery), late)
        XCTAssertTrue(file.saveError?.contains(recovery.path) == true)
        XCTAssertEqual(try Data(contentsOf: path), Data(draft.utf8))
        let next = try await file.compareSaveConflict()
        try await file.resolveSaveConflict(next)
        XCTAssertFalse(file.isDirty)
        XCTAssertNil(file.saveError)
        XCTAssertEqual(try Data(contentsOf: recovery), late, "Explicit resolution must not delete recovery files")
    }

    func testReviewedConflictCannotFollowRenamedTargetOrCompareBinaryDisk() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("old.txt")
        let renamed = root.appendingPathComponent("new.txt")
        try Data("base".utf8).write(to: path)
        let file = FileTab(path: path.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        defer { file.retireContent() }
        try await file.waitForText()
        file.autoSaveSuspendedForClose = true
        file.replaceFixtureText("draft")
        let external = Data("external".utf8)
        try external.write(to: path, options: .atomic)
        await file.save()
        let review = try await file.compareSaveConflict()
        try FileManager.default.moveItem(at: path, to: renamed)
        try external.write(to: path)
        file.updatePath(renamed.path)
        do {
            try await file.resolveSaveConflict(review)
            XCTFail("A prior target's review must expire")
        } catch WorkspaceError.changedExternally {}
        XCTAssertEqual(try Data(contentsOf: path), external)
        XCTAssertEqual(try Data(contentsOf: renamed), external)
        let binary = Data([0, 1, 2, 0])
        try binary.write(to: renamed, options: .atomic)
        do {
            _ = try await file.compareSaveConflict()
            XCTFail("A binary replacement cannot be blindly approved as text")
        } catch {}
        XCTAssertEqual(try Data(contentsOf: renamed), binary)
        XCTAssertEqual(file.text, "draft")
        XCTAssertTrue(file.isDirty)
    }

    func testCSVLateIndependentPublicationRetainsDisplacedBytesAndDraft() async throws {
        for replacing in [false, true] {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("bailey-csv-late-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: root) }
            let path = root.appendingPathComponent("table 中文.csv")
            let rival = root.appendingPathComponent("rival.csv")
            let baseline = Data("Name,Value\r\nItem,old\n".utf8)
            let external = Data("Name,Value\r\nItem,ext\n".utf8)
            let draft = "Name,Value\r\nItem,new\n"
            try baseline.write(to: path)
            try external.write(to: rival)
            let backend = LocalWorkspaceBackend(beforeConditionalPublication: {
                try publishIndependentFile(rival, to: $0, replacing: replacing)
            })
            let file = FileTab(path: path.path, backend: backend, workspaceIdentity: nil)
            defer { file.retireContent() }
            try await file.waitForText()
            file.autoSaveSuspendedForClose = true
            let loaded = try await file.delimitedSnapshot()
            let snapshot = try XCTUnwrap(loaded)
            try await requireDelimitedEdit(file, .paste("new", rows: .consecutive(1..<2), origin: .init(row: 0, column: 1), columns: 2),
                                         using: snapshot)
            XCTAssertEqual(file.text, draft)
            await file.save()
            XCTAssertFalse(FileManager.default.fileExists(atPath: rival.path), "Independent publication must have run")
            XCTAssertTrue(file.isDirty)
            XCTAssertEqual(file.text, draft)
            XCTAssertNotNil(file.saveError)
            let entries = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            let recovery = entries.filter { $0.lastPathComponent.hasPrefix("Bailey Save Recovery ") }
            XCTAssertEqual(recovery.count, 1)
            guard let directory = recovery.first else { continue }
            let stored = directory.appendingPathComponent(path.lastPathComponent)
            XCTAssertEqual(try Data(contentsOf: stored), external)
            XCTAssertTrue(file.saveError?.contains(stored.path) == true,
                          "Expected recovery at \(stored.path), got \(file.saveError ?? "nil")")
            XCTAssertEqual(try Data(contentsOf: path), Data(draft.utf8))
            // Repeating Save must neither consume the recovery nor accept the stale baseline.
            await file.save()
            XCTAssertTrue(file.isDirty)
            XCTAssertTrue(file.saveError?.contains(stored.path) == true, "A retry must retain the exact recovery location")
            XCTAssertEqual(try Data(contentsOf: stored), external)
            XCTAssertEqual(try Data(contentsOf: path), Data(draft.utf8))
            // A second independent publication must retain both recovery paths.
            try baseline.write(to: path, options: .atomic)
            let secondExternal = Data("Name,Value\r\nItem,two\n".utf8)
            try secondExternal.write(to: rival)
            await file.save()
            XCTAssertTrue(file.isDirty)
            let recoveries = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
                .filter { $0.lastPathComponent.hasPrefix("Bailey Save Recovery ") }
                .map { $0.appendingPathComponent(path.lastPathComponent) }
            XCTAssertEqual(recoveries.count, 2)
            let second = try XCTUnwrap(recoveries.first { $0.path != stored.path })
            XCTAssertEqual(try Data(contentsOf: second), secondExternal)
            await file.save()
            let notice = try XCTUnwrap(file.saveError)
            for location in [stored, second] {
                XCTAssertTrue(notice.contains(location.path))
                XCTAssertEqual(notice.components(separatedBy: location.path).count, 2,
                               "Each recovery should be reported once")
            }
            XCTAssertEqual(try Data(contentsOf: path), Data(draft.utf8))
            XCTAssertEqual(file.text, draft)
            // Explicitly reconcile the source to the accepted baseline, then retry.
            try baseline.write(to: path, options: .atomic)
            await file.save()
            XCTAssertFalse(file.isDirty)
            XCTAssertNil(file.saveError)
            XCTAssertEqual(try Data(contentsOf: path), Data(draft.utf8))
            XCTAssertEqual(try Data(contentsOf: stored), external)
            XCTAssertEqual(try Data(contentsOf: second), secondExternal)
        }
    }

    func testRecoveryBannerWrapsLongPathsInNarrowNativeHost() throws {
        let path = "/private/var/folders/" + String(repeating: "目录-with-long-name/", count: 6)
            + "Bailey Save Recovery 12345678-1234-1234-1234-123456789012/实验.csv"
        let messages = [DisplacedSaveError(recoveryPath: path).localizedDescription,
                        "保存期间文件发生变化，目标可能包含草稿。被替换的文件已保留在：" + path]
        for message in messages {
            for scheme in [ColorScheme.light, .dark] {
                func height(_ width: CGFloat) -> CGFloat {
                    let host = NSHostingView(rootView: WorkspaceErrorBanner(message: message)
                        .environment(\.colorScheme, scheme).frame(width: width))
                    let size = host.fittingSize
                    XCTAssertEqual(size.width, width, accuracy: 1)
                    return size.height
                }
                let wide = height(920), medium = height(480), narrow = height(220)
                XCTAssertGreaterThan(wide, 20)
                XCTAssertGreaterThan(medium, wide)
                XCTAssertGreaterThan(narrow, medium)
                print("RECOVERY_BANNER scheme=\(scheme) widths=920/480/220 heights=\(wide)/\(medium)/\(narrow)")
            }
        }
    }

    func testLocalConditionalWriteKeepsModeAndDoesNotFollowSymlink() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("bailey-cas-local-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("executable.sh")
        let baseline = Data("echo first\n".utf8)
        let update = Data("echo next\n".utf8)
        try baseline.write(to: source)
        try FileManager.default.setAttributes([.posixPermissions: 0o751],
                                              ofItemAtPath: source.path)
        let backend = LocalWorkspaceBackend.shared
        try await backend.write(path: source.path, data: update,
                                ifUnchanged: WorkspaceFileVersion(data: baseline))
        XCTAssertEqual(try Data(contentsOf: source), update)
        let mode = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: source.path)[.posixPermissions] as? NSNumber)
        XCTAssertEqual(mode.intValue, 0o751)
        let linked = folder.appendingPathComponent("linked.sh")
        try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: source)
        try await backend.write(path: linked.path, data: baseline,
                                ifUnchanged: WorkspaceFileVersion(data: update))
        XCTAssertEqual(try Data(contentsOf: linked), baseline)
        XCTAssertEqual(try Data(contentsOf: source), update)
        XCTAssertThrowsError(try FileManager.default.destinationOfSymbolicLink(atPath: linked.path))
        let relative = folder.appendingPathComponent("relative.sh")
        try FileManager.default.createSymbolicLink(atPath: relative.path, withDestinationPath: source.lastPathComponent)
        try await backend.write(path: relative.path, data: baseline,
                                ifUnchanged: WorkspaceFileVersion(data: update))
        XCTAssertEqual(try Data(contentsOf: relative), baseline)
        XCTAssertEqual(try Data(contentsOf: source), update)
        XCTAssertThrowsError(try FileManager.default.destinationOfSymbolicLink(atPath: relative.path))
        let removed = folder.appendingPathComponent("removed.sh")
        try baseline.write(to: removed)
        try FileManager.default.removeItem(at: removed)
        do {
            try await backend.write(path: removed.path, data: update,
                                    ifUnchanged: WorkspaceFileVersion(data: baseline))
            XCTFail("A removed source must not be resurrected")
        } catch WorkspaceError.changedExternally {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: removed.path))
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: folder.path)),
                       Set([source.lastPathComponent, linked.lastPathComponent, relative.lastPathComponent]))
    }

    func testLocalConditionalWriteSupportsLongLegalFileName() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("bailey-long-save-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let target = folder.appendingPathComponent(String(repeating: "a", count: 240) + ".txt")
        let original = Data("origin".utf8)
        let updated = Data("updated".utf8)
        try original.write(to: target)
        try await LocalWorkspaceBackend.shared.write(
            path: target.path, data: updated,
            ifUnchanged: WorkspaceFileVersion(data: original)
        )
        XCTAssertEqual(try Data(contentsOf: target), updated)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path),
                       [target.lastPathComponent])
    }

    func testTwoIndependentFileTabsCannotOverwriteOneAnothersSavedRevision() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("bailey-same-file-cas-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let target = folder.appendingPathComponent("shared.md")
        try Data("shared baseline 中文\r\n".utf8).write(to: target)
        let first = FileTab(path: target.path, backend: LocalWorkspaceBackend.shared,
                            workspaceIdentity: nil)
        let second = FileTab(path: target.path, backend: LocalWorkspaceBackend.shared,
                             workspaceIdentity: nil)
        try await first.waitForText()
        try await second.waitForText()
        first.autoSaveSuspendedForClose = true
        second.autoSaveSuspendedForClose = true
        first.replaceFixtureText("first editor revision\r\n")
        second.replaceFixtureText("second independent draft\r\n")
        await first.save()
        XCTAssertNil(first.saveError)
        XCTAssertFalse(first.isDirty)
        await second.save()
        XCTAssertEqual(try Data(contentsOf: target), Data("first editor revision\r\n".utf8))
        XCTAssertEqual(second.text, "second independent draft\r\n")
        XCTAssertTrue(second.isDirty)
        XCTAssertNotNil(second.saveError)
        XCTAssertEqual(first.text, "first editor revision\r\n")
    }

    func testExplicitEncodingChangeQueuedDuringWriteKeepsNewestDraftAndBothIntents() async throws {
        let path = "/fixture/\(UUID().uuidString)-encoding-queue.txt"
        let backend = EditorWorkspaceFixture(path: path, contents: Data("original".utf8))
        let file = FileTab(path: path, backend: backend, workspaceIdentity: nil)
        try await file.waitForText()
        file.autoSaveSuspendedForClose = true
        file.replaceFixtureText("first 中文")
        let firstBytes = try XCTUnwrap(TextFileEncoding.utf8BOM.encoded("first 中文"))
        let first = Task { await file.save(as: .utf8BOM) }
        try await waitForFileTabState { await backend.writingPath == path }
        file.replaceFixtureText("second 中文👋")
        let secondBytes = try XCTUnwrap(TextFileEncoding.utf16LEBOM.encoded("second 中文👋"))
        let second = Task { await file.save(as: .utf16LEBOM) }
        // Ensure the second save has joined the active writer before releasing it.
        await Task.yield()
        await backend.finishWrite()
        try await waitForFileTabState {
            let current = await backend.data(at: path)
            let pending = await backend.writingPath
            return current == firstBytes && pending == path
        }
        await backend.finishWrite()
        await first.value
        await second.value
        let finalBytes = await backend.data(at: path)
        XCTAssertEqual(finalBytes, secondBytes)
        XCTAssertEqual(file.fileEncoding, .utf16LEBOM)
        XCTAssertNil(file.saveError)
        XCTAssertFalse(file.isDirty)
        XCTAssertEqual(file.text, "second 中文👋")
    }

    func testSaveAfterExternalRestoreToOriginalBytesCanRecover() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("bailey-retry-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = folder.appendingPathComponent("document.txt")
        let baseline = Data("base\r\n中文🙂".utf8)
        try baseline.write(to: path)
        let file = FileTab(path: path.path, backend: LocalWorkspaceBackend.shared,
                           workspaceIdentity: nil)
        try await file.waitForText()
        file.replaceFixtureText("local revision\r\n中文🙂")
        try Data("external".utf8).write(to: path)
        await file.save()
        XCTAssertTrue(file.isDirty)
        XCTAssertNotNil(file.saveError)
        XCTAssertEqual(try Data(contentsOf: path), Data("external".utf8))
        try baseline.write(to: path)
        await file.save()
        XCTAssertFalse(file.isDirty)
        XCTAssertNil(file.saveError)
        XCTAssertEqual(try Data(contentsOf: path), Data("local revision\r\n中文🙂".utf8))
    }

    func testCanonicalEquivalentCleanReloadInstallsNewBytes() async throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".txt")
        let composed = "café 中文👋\r\na\u{301}\u{323}"
        let decomposed = "cafe\u{301} 中文👋\r\na\u{301}\u{323}"
        try Data(composed.utf8).write(to: path)
        defer { try? FileManager.default.removeItem(at: path) }
        let file = FileTab(path: path.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        try await file.waitForText()
        let revision = file.reloadRevision
        try Data(decomposed.utf8).write(to: path)
        file.reloadFromDiskIfClean()
        try await file.waitForText()
        XCTAssertEqual(Data(file.text.utf8), Data(decomposed.utf8))
        XCTAssertEqual(file.reloadRevision, revision + 1)
        let updated = file.reloadRevision
        file.reloadFromDiskIfClean()
        try await file.waitForText()
        XCTAssertEqual(file.reloadRevision, updated, "Identical bytes must not replace the document")
        XCTAssertFalse(file.isDirty)

        file.autoSaveSuspendedForClose = true
        let storage = file.nativeTextStorage
        let marks = NSRange(location: storage.length - 2, length: 2)
        storage.replaceCharacters(in: marks, with: "\u{323}\u{301}")
        file.nativeTextChangedWithoutReplacement()
        file.refreshDirtyState()
        XCTAssertEqual(file.text, decomposed)
        XCTAssertNotEqual(Data(file.text.utf8), Data(decomposed.utf8))
        XCTAssertTrue(file.isDirty)
        storage.replaceCharacters(in: marks, with: "\u{301}\u{323}")
        file.nativeTextChangedWithoutReplacement()
        file.refreshDirtyState()
        XCTAssertFalse(file.isDirty)
    }

    func testUTF8SavePreservesExactScalarsAndTheSelectedBOM() async throws {
        for encoding in [TextFileEncoding.utf8, .utf8BOM] {
            let signature = encoding == .utf8BOM ? Data([0xef, 0xbb, 0xbf]) : Data()
            for text in ["", "e\u{301}\r\n页岩👩🏽‍💻\u{feff}\r\n", "é\n"] {
                let expected = signature + Data(text.utf8)
                let result = await TextFileEncoding.prepareSave(
                    text, as: encoding, path: "fixture.txt", checkDeclaration: false
                )
                guard case .success(let saved) = result else { return XCTFail("UTF-8 cannot lose valid scalars") }
                XCTAssertEqual(saved.bytes, expected)
                XCTAssertEqual(saved.version, WorkspaceFileVersion(data: expected))
                XCTAssertEqual(encoding.decoded(saved.bytes).map { Array($0.utf16) }, Array(text.utf16))
            }
            // Foundation consumes a UTF-8 BOM at the start of the body, even
            // when the selected disk encoding already writes its own BOM.
            XCTAssertNil(encoding.encoded("\u{feff}literal"))
        }
    }

    func testExactDirtyComparisonRejectsCanonicallyEquivalentReorderingAndChunkBoundaryChange() async throws {
        let cases: [(String, String)] = [
            ("a\u{0301}\u{0323}", "a\u{0323}\u{0301}"),
            (String(repeating: "A", count: 65_535) + "🐈\n",
             String(repeating: "A", count: 65_535) + "🐕\n"),
        ]
        for (original, revised) in cases {
            let path = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString + ".txt")
            try Data(original.utf8).write(to: path)
            defer { try? FileManager.default.removeItem(at: path) }
            let file = FileTab(path: path.path, backend: LocalWorkspaceBackend.shared,
                               workspaceIdentity: nil)
            try await file.waitForText()
            XCTAssertEqual(original.utf16.count, revised.utf16.count)
            file.replaceFixtureText(revised)
            XCTAssertTrue(file.isDirty, "Equal UTF-16 lengths cannot imply equal source bytes")
            file.replaceFixtureText(original)
            XCTAssertFalse(file.isDirty)
            file.replaceFixtureText(revised)
            await file.save()
            XCTAssertNil(file.saveError)
            XCTAssertFalse(file.isDirty)
            XCTAssertEqual(try Data(contentsOf: path), Data(revised.utf8))
        }
    }

    func testCanonicalEquivalentEditDuringWriteRemainsDirty() async throws {
        let path = "/fixture/canonical.txt"
        let backend = EditorWorkspaceFixture(path: path, contents: Data("baseline".utf8))
        let file = FileTab(path: path, backend: backend, workspaceIdentity: nil)
        try await file.waitForText()
        file.replaceFixtureText("café")
        file.refreshDirtyState()
        let saving = Task { await file.save() }
        try await waitForFileTabState { await backend.writingPath == path }
        file.replaceFixtureText("cafe\u{301}")
        file.refreshDirtyState()
        await backend.finishWrite()
        await saving.value
        let stored = await backend.data(at: path)
        XCTAssertEqual(stored, Data("café".utf8))
        XCTAssertTrue(file.isDirty, "A completed write must not claim different current bytes were saved")
        XCTAssertEqual(Data(file.text.utf8), Data("cafe\u{301}".utf8))
    }

    func testUnconsumedTabDoesNotReadAndWaitLoadsExactlyOnce() async throws {
        let path = "/fixture/lazy.txt"
        let backend = EditorWorkspaceFixture(path: path, contents: Data("original".utf8))
        let file = FileTab(path: path, backend: backend, workspaceIdentity: "ssh:fixture")
        await Task.yield()
        let before = await backend.readCount
        XCTAssertEqual(before, 0)
        try await backend.rename(from: path, to: "/fixture/renamed-lazy.txt")
        file.updatePath("/fixture/renamed-lazy.txt")
        await Task.yield()
        let afterRename = await backend.readCount
        XCTAssertEqual(afterRename, 0)
        try await file.waitForText()
        try await file.waitForText()
        XCTAssertEqual(file.text, "original")
        let after = await backend.readCount
        XCTAssertEqual(after, 1)
    }

    func testInitialReadFollowsRenameAndOldReadCannotWin() async throws {
        let backend = EditorWorkspaceFixture(path: "/fixture/old.txt", contents: Data("original".utf8))
        await backend.pauseOneRead()
        let file = FileTab(path: "/fixture/old.txt", backend: backend, workspaceIdentity: nil)
        file.loadIfNeeded()
        try await waitForFileTabState { await backend.pendingReadCount == 1 }
        try await backend.rename(from: file.path, to: "/fixture/new.txt")
        await backend.pauseOneRead()
        file.updatePath("/fixture/new.txt")
        try await waitForFileTabState { await backend.pendingReadCount == 2 }
        await backend.finishRead(with: Data("stale".utf8))
        XCTAssertEqual(file.text, "")
        await backend.finishRead(with: Data("new path content".utf8))
        try await file.waitForText()
        XCTAssertEqual(file.text, "new path content")
        XCTAssertEqual(file.path, "/fixture/new.txt")
    }

    func testSaveCannotCreateUnreopenableOversizedTextAndKeepsDraft() async throws {
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString + ".txt")
        defer { try? FileManager.default.removeItem(at: path) }
        let original = Data(repeating: 65, count: 32 << 20)
        try original.write(to: path)

        let file = FileTab(path: path.path, backend: LocalWorkspaceBackend.shared,
                           workspaceIdentity: nil)
        try await file.waitForText()
        file.replaceFixtureText(file.text + "👋")
        file.refreshDirtyState()
        XCTAssertTrue(file.isDirty)
        await file.save()
        XCTAssertEqual(try Data(contentsOf: path), original,
                       "Saving a file above the readable limit must never publish it")
        XCTAssertTrue(file.isDirty, "A refused write cannot discard the draft")
        XCTAssertNotNil(file.saveError)
        XCTAssertTrue(file.text.hasSuffix("👋"))

        // A smaller revision must still save through the same version-checked path.
        file.replaceFixtureText(String(repeating: "A", count: (32 << 20) - 4) + "👋")
        file.refreshDirtyState()
        await file.save()
        let expected = Data(file.text.utf8)
        XCTAssertEqual(expected.count, 32 << 20)
        XCTAssertNil(file.saveError)
        XCTAssertFalse(file.isDirty)
        XCTAssertEqual(try Data(contentsOf: path), expected)
        let reopened = FileTab(path: path.path, backend: LocalWorkspaceBackend.shared,
                               workspaceIdentity: nil)
        try await reopened.waitForText()
        XCTAssertEqual(Data(reopened.text.utf8), expected)
    }

    func testExplicitEncodingSaveCannotExceedReadableTextCapacity() async throws {
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString + ".txt")
        defer { try? FileManager.default.removeItem(at: path) }
        let original = Data(repeating: 65, count: 16 << 20)
        try original.write(to: path)

        let file = FileTab(path: path.path, backend: LocalWorkspaceBackend.shared,
                           workspaceIdentity: nil)
        try await file.waitForText()
        await file.save(as: .utf16LEBOM)
        XCTAssertEqual(try Data(contentsOf: path), original)
        XCTAssertNotNil(file.saveError)
        XCTAssertEqual(file.fileEncoding, .utf8)
        let reopened = FileTab(path: path.path, backend: LocalWorkspaceBackend.shared,
                               workspaceIdentity: nil)
        try await reopened.waitForText()
        XCTAssertEqual(Data(reopened.text.utf8), original)
    }

    func testLocalTextReadCapacityAndFailureKinds() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let limit = 32 << 20
        for count in [0, 1, (8 << 20) - 1, 8 << 20, (8 << 20) + 1,
                      16 << 20, limit - 1, limit, limit + 1, 64 << 20] {
            let path = root.appendingPathComponent("\(count).txt")
            try Data(repeating: 65, count: count).write(to: path)
            let file = FileTab(path: path.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
            guard case .loading = file.content else { return XCTFail("init must remain lazy") }
            if count <= limit {
                try await file.waitForText()
                XCTAssertEqual(file.text.utf8.count, count)
            } else {
                do { try await file.waitForText(); XCTFail("Expected capacity rejection") } catch {}
                guard case .unavailable(let reason) = file.content else { return XCTFail("Expected capacity placeholder") }
                XCTAssertEqual(reason, String(localized: "File is too large to open", table: "Workspace"))
            }
        }
        let emoji = Data("👋".utf8)
        let exactPath = root.appendingPathComponent("utf8-at-boundary.txt")
        let exactBytes = Data(repeating: 65, count: limit - emoji.count) + emoji
        try exactBytes.write(to: exactPath)
        let exact = FileTab(path: exactPath.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        try await exact.waitForText()
        XCTAssertEqual(Data(exact.text.utf8), exactBytes)

        let overflowPath = root.appendingPathComponent("utf8-beyond-boundary.txt")
        try (Data(repeating: 65, count: limit - emoji.count + 1) + emoji).write(to: overflowPath)
        let overflow = FileTab(path: overflowPath.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        do { try await overflow.waitForText(); XCTFail("Exceeded UTF-8 byte capacity") } catch {}
        guard case .unavailable = overflow.content else { return XCTFail("Expected size placeholder") }

        let truncatedPath = root.appendingPathComponent("invalid-utf8-boundary.txt")
        try (Data(repeating: 65, count: limit - 2) + emoji.prefix(2)).write(to: truncatedPath)
        let truncated = FileTab(path: truncatedPath.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        do { try await truncated.waitForText(); XCTFail("Truncated UTF-8 cannot be decoded") } catch {}
        guard case .unavailable(let invalidReason) = truncated.content else { return XCTFail("Expected unavailable text") }
        XCTAssertEqual(invalidReason, String(
            localized: "Unknown text encoding. Choose an encoding to reopen.", table: "Workspace"
        ))

        do {
            _ = try await LocalWorkspaceBackend.shared.read(path: exactPath.path, maxBytes: .max)
            XCTFail("Unbounded reads must not bypass byte budgets")
        } catch let error as NSError {
            XCTAssertEqual(error.domain, NSPOSIXErrorDomain)
            XCTAssertEqual(error.code, Int(EINVAL))
        }

        let missing = FileTab(path: root.appendingPathComponent("missing.txt").path,
                              backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        do { try await missing.waitForText(); XCTFail("Expected missing read failure") } catch {}
        guard case .unavailable(let reason) = missing.content else { return XCTFail("Expected read failure") }
        XCTAssertEqual(reason, String(localized: "Could not read file", table: "Workspace"))
        try Data("recovered".utf8).write(to: URL(fileURLWithPath: missing.path))
        try await missing.waitForText()
        XCTAssertEqual(missing.text, "recovered")
    }

    func testLocalReadOwnsItsBytesAcrossBlockBoundaryAndExternalTruncation() async throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".txt")
        defer { try? FileManager.default.removeItem(at: path) }
        let source = String(repeating: "a", count: 65_535) + "👋\r\n" + String(repeating: "中文b", count: 150_000)
        let original = Data(source.utf8)
        try original.write(to: path)

        let backend = LocalWorkspaceBackend.shared
        for limit in [(1 << 20) - 1, 1 << 20, (1 << 20) + 1] {
            let bytes = try await backend.readPrefix(path: path.path, maxBytes: limit)
            XCTAssertEqual(bytes, Data(original.prefix(limit)))
        }
        let accepted = try await backend.read(path: path.path, maxBytes: original.count)
        let tab = FileTab(path: path.path, backend: backend, workspaceIdentity: nil)
        try await tab.waitForText()
        XCTAssertEqual(Data(tab.text.utf8), original)

        let writer = try FileHandle(forWritingTo: path)
        try writer.truncate(atOffset: 17)
        try writer.close()
        XCTAssertEqual(accepted, original)
        let current = try await backend.read(path: path.path, maxBytes: original.count)
        XCTAssertEqual(current, Data(original.prefix(17)))
    }

    func testLocalBackendRejectsNonregularFilesRatherThanReturningEmptyText() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let deviceLink = root.appendingPathComponent("device-link")
        try FileManager.default.createSymbolicLink(atPath: deviceLink.path,
                                                    withDestinationPath: "/dev/null")
        let fifo = root.appendingPathComponent("pipe")
        let fifoLink = root.appendingPathComponent("pipe-link")
        XCTAssertEqual(mkfifo(fifo.path, mode_t(0o600)), 0)
        try FileManager.default.createSymbolicLink(atPath: fifoLink.path,
                                                    withDestinationPath: fifo.path)
        for path in ["/dev/null", deviceLink.path, root.path, fifo.path, fifoLink.path] {
            let started = ProcessInfo.processInfo.systemUptime
            do {
                let actual = try await LocalWorkspaceBackend.shared.read(path: path, maxBytes: 128)
                XCTFail("Nonregular file must not be accepted as text: \(path), bytes=\(actual.count)")
            } catch let error as NSError {
                XCTAssertEqual(error.domain, NSPOSIXErrorDomain, path)
                XCTAssertEqual(error.code, Int(ENOTSUP), path)
            }
            do {
                _ = try await LocalWorkspaceBackend.shared.readPrefix(path: path, maxBytes: 128)
                XCTFail("Nonregular file must not expose a prefix: \(path)")
            } catch let error as NSError {
                XCTAssertEqual(error.domain, NSPOSIXErrorDomain, path)
                XCTAssertEqual(error.code, Int(ENOTSUP), path)
            }
            XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - started, 1.5,
                              "FIFO and device reads must not block while waiting for input")
        }
    }

    func testLocalSymbolicLinkUsesTargetContents() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let target = directory.appendingPathComponent("target.txt")
        let link = directory.appendingPathComponent("link.txt")
        let original = "symlink 中文 👋\r\n"
        try Data(original.utf8).write(to: target)
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: target.path)
        let file = FileTab(path: link.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        try await file.waitForText()
        XCTAssertEqual(Data(file.text.utf8), Data(original.utf8))
        XCTAssertFalse(file.isDirty)
        XCTAssertEqual(try Data(contentsOf: target), Data(original.utf8))
        let prefix = try await LocalWorkspaceBackend.shared.readPrefix(path: link.path, maxBytes: 7)
        XCTAssertEqual(prefix, Data(original.utf8.prefix(7)))
        let entire = try await LocalWorkspaceBackend.shared.readPrefix(path: link.path, maxBytes: 64)
        XCTAssertEqual(entire, Data(original.utf8))
    }

    func testImageExtensionNeverAuthorizesUnboundedBackendRead() async throws {
        let path = "/fixture/not-a-picture.png"
        let backend = EditorWorkspaceFixture(path: path, contents: Data("plain text".utf8))
        let file = FileTab(path: path, backend: backend, workspaceIdentity: nil)
        try await file.waitForText()
        XCTAssertEqual(file.text, "plain text")
        let limit = await backend.lastReadLimit
        XCTAssertEqual(limit, 32 << 20,
                       "An image-looking extension must not bypass the text size limit")
    }

    func testRasterContentRatherThanSuffixDeterminesTheViewerAcrossRenameAndReload() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let context = try XCTUnwrap(CGContext(data: nil, width: 16, height: 16, bitsPerComponent: 8,
                                             bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(CGColor(red: 0.1, green: 0.9, blue: 0.2, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 16, height: 16))
        let artwork = try XCTUnwrap(context.makeImage())
        var fixtures: [(UTType, Data)] = []
        for format in [UTType.png, .jpeg, .heic, .gif, .tiff, .bmp, .icns] {
            let bytes = NSMutableData()
            let writer = try XCTUnwrap(CGImageDestinationCreateWithData(bytes, format.identifier as CFString, 1, nil))
            CGImageDestinationAddImage(writer, artwork, nil)
            XCTAssertTrue(CGImageDestinationFinalize(writer), format.identifier)
            fixtures.append((format, bytes as Data))
        }
        let webp = try XCTUnwrap(Data(base64Encoded: "UklGRhwAAABXRUJQVlA4TA8AAAAvD8ADAAcQ9Y/+ByKi/wEA"))
        fixtures.append((.webP, webp))
        for (format, bytes) in fixtures {
            let folder = root.appendingPathComponent(format.identifier)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            let named = folder.appendingPathComponent("sample.png")
            try bytes.write(to: named)
            let file = FileTab(path: named.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
            defer { file.retireContent() }
            func assertImage(_ tab: FileTab, at path: URL) async throws {
                tab.loadIfNeeded()
                try await waitForFileTabState { if case .loading = tab.content { return false }; return true }
                guard case .image(let image) = tab.content else {
                    return XCTFail("Expected \(format.identifier) image at \(path.lastPathComponent)")
                }
                let expected = try MarkdownPicture.decode(bytes)
                XCTAssertEqual(image.pixelSize, CGSize(width: expected.poster.width, height: expected.poster.height))
                XCTAssertEqual(try Data(contentsOf: path), bytes)
                XCTAssertFalse(tab.isDirty)
                XCTAssertFalse(tab.canPreviewFile, "A raster has no editable XML or CSV buffer")
            }
            try await assertImage(file, at: named)
            for filename in ["无后缀 #100%", "sample.txt", "sample.svg", "sample.TIFF"] {
                let destination = folder.appendingPathComponent(filename)
                let from = URL(fileURLWithPath: file.path)
                try FileManager.default.moveItem(at: from, to: destination)
                file.updatePath(destination.path)
                file.reloadFromDiskIfClean()
                let reopened = FileTab(path: destination.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
                defer { reopened.retireContent() }
                try await assertImage(reopened, at: destination)
                try await assertImage(file, at: destination)
            }
        }
        for (name, source) in [("text.png", "ordinary text\n"),
                               ("notes.txt", "BM is a shorthand for benchmark.\n"),
                               ("format.md", "GIF89a is a GIF file header, not an image.\n"),
                               ("vector.svg", "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"16\" height=\"16\"/>")] {
            let url = root.appendingPathComponent(name)
            let bytes = Data(source.utf8)
            try bytes.write(to: url)
            let file = FileTab(path: url.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
            defer { file.retireContent() }
            try await file.waitForText()
            XCTAssertEqual(file.text, source)
            XCTAssertEqual(try Data(contentsOf: url), bytes)
        }
    }

    func testActualLargeImagePreviewKeepsIndependentBoundedRead() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 4096, pixelsHigh: 3072,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
            isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0
        ))
        let buffer = try XCTUnwrap(bitmap.bitmapData)
        var entropy: UInt32 = 0x1234_5678
        for i in 0..<(bitmap.bytesPerRow * bitmap.pixelsHigh) {
            entropy ^= entropy << 13
            entropy ^= entropy >> 17
            entropy ^= entropy << 5
            buffer[i] = UInt8(truncatingIfNeeded: entropy)
        }
        let pixels = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        XCTAssertGreaterThan(pixels.count, 32 << 20)
        let path = root.appendingPathComponent("large-image.png")
        try pixels.write(to: path)

        let file = FileTab(path: path.path, backend: LocalWorkspaceBackend.shared,
                           workspaceIdentity: nil)
        file.loadIfNeeded()
        try await waitForFileTabState { if case .image = file.content { return true }; return false }
        guard case .image(let preview) = file.content else {
            return XCTFail("Real PNG larger than text limit must remain previewable")
        }
        XCTAssertEqual(preview.poster.width, 4096)
        XCTAssertEqual(try Data(contentsOf: path), pixels)

        let linked = root.appendingPathComponent("linked-image.png")
        try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: path)
        let linkedFile = FileTab(path: linked.path, backend: LocalWorkspaceBackend.shared,
                                 workspaceIdentity: nil)
        linkedFile.loadIfNeeded()
        try await waitForFileTabState {
            if case .loading = linkedFile.content { return false }
            return true
        }
        guard case .image = linkedFile.content else {
            return XCTFail("A symlink to a large regular image must retain image preview")
        }
        let renamed = root.appendingPathComponent("large raster #100%.txt")
        try FileManager.default.moveItem(at: path, to: renamed)
        let reopened = FileTab(path: renamed.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        defer { reopened.retireContent() }
        reopened.loadIfNeeded()
        try await waitForFileTabState { if case .loading = reopened.content { return false }; return true }
        guard case .image(let actual) = reopened.content else {
            return XCTFail("A real image larger than the text limit remains previewable after a suffix change")
        }
        XCTAssertEqual(actual.pixelSize, CGSize(width: 4096, height: 3072))
        XCTAssertEqual(try Data(contentsOf: renamed), pixels)
    }

    func testNativePNGsAtTheExactRasterPixelBudget() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let bounds = [
            (width: 1, height: 1, pixels: 1, allowed: true),
            (width: 4_095, height: 1, pixels: 4_095, allowed: true),
            (width: 4_096, height: 1, pixels: 4_096, allowed: true),
            (width: 4_097, height: 1, pixels: 4_097, allowed: true),
            (width: 1, height: 4_097, pixels: 4_097, allowed: true),
            (width: 73_903, height: 433, pixels: 31_999_999, allowed: true),
            (width: 8_000, height: 4_000, pixels: 32_000_000, allowed: true),
            (width: 57_041, height: 561, pixels: 32_000_001, allowed: false),
        ]
        for fixture in bounds {
            let bytes: Data = try autoreleasepool {
                let canvas = try XCTUnwrap(CGContext(
                    data: nil, width: fixture.width, height: fixture.height, bitsPerComponent: 8, bytesPerRow: 0,
                    space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
                ))
                canvas.setFillColor(gray: 0.4, alpha: 1)
                canvas.fill(CGRect(x: 0, y: 0, width: fixture.width, height: fixture.height))
                let buffer = NSMutableData()
                let destination = try XCTUnwrap(CGImageDestinationCreateWithData(
                    buffer, UTType.png.identifier as CFString, 1, nil
                ))
                CGImageDestinationAddImage(destination, try XCTUnwrap(canvas.makeImage()), nil)
                XCTAssertTrue(CGImageDestinationFinalize(destination))
                let source = try XCTUnwrap(CGImageSourceCreateWithData(buffer, nil))
                let properties = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
                XCTAssertEqual(properties[kCGImagePropertyPixelWidth] as? Int, fixture.width)
                XCTAssertEqual(properties[kCGImagePropertyPixelHeight] as? Int, fixture.height)
                XCTAssertEqual(fixture.width * fixture.height, fixture.pixels)
                let control = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceThumbnailMaxPixelSize: 128,
                ] as CFDictionary)
                XCTAssertNotNil(control, "Even the over-budget input is a valid native PNG")
                return buffer as Data
            }
            let path = root.appending(path: "\(fixture.width)x\(fixture.height).png")
            try bytes.write(to: path)
            let file = FileTab(path: path.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
            file.loadIfNeeded()
            try await waitForFileTabState { if case .loading = file.content { return false }; return true }
            if fixture.allowed {
                let size = CGSize(width: fixture.width, height: fixture.height)
                guard case .image(let preview) = file.content else {
                    return XCTFail("Native PNG with \(fixture.pixels) pixels must open")
                }
                XCTAssertEqual(preview.pixelSize, size)
                let longest = max(fixture.width, fixture.height)
                XCTAssertEqual(max(preview.poster.width, preview.poster.height), min(4_096, longest))
                let inspected: CGImage
                if longest > 4_096 {
                    let request = try XCTUnwrap(file.originalImageRequest())
                    let detail = try await request()
                    let rect = CGRect(x: 0, y: 0, width: 20, height: 20).intersection(CGRect(origin: .zero, size: size))
                    let region = try await detail.render(rect)
                    XCTAssertEqual(region.rect, rect)
                    XCTAssertEqual(region.image.width, Int(rect.width))
                    XCTAssertEqual(region.image.height, Int(rect.height))
                    inspected = region.image
                } else {
                    XCTAssertNil(file.originalImageRequest())
                    inspected = preview.poster
                }
                let crop = try XCTUnwrap(inspected.cropping(to: CGRect(x: 0, y: 0, width: 1, height: 1)))
                let probe = try XCTUnwrap(NSBitmapImageRep(cgImage: crop).colorAt(x: 0, y: 0)?.usingColorSpace(.sRGB))
                XCTAssertGreaterThan(probe.redComponent, 0.1)
                XCTAssertLessThan(probe.redComponent, 0.8)
                let inline = try MarkdownPicture.decode(bytes).poster
                XCTAssertEqual(max(inline.width, inline.height), min(2_048, longest))
            } else {
                if case .unavailable(let reason) = file.content {
                    XCTAssertEqual(reason, String(localized: "Image is too large or invalid", table: "Workspace"))
                } else {
                    XCTFail("Over-budget PNG must not publish decoded pixels")
                }
                XCTAssertNil(file.originalImageRequest())
                XCTAssertThrowsError(try MarkdownPicture.decode(bytes))
            }
            XCTAssertEqual(try Data(contentsOf: path), bytes)
            file.retireContent()
        }
    }

    func testRealJPEGAtTheExactImageFileByteBudgets() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard environment["BAILEY_IMAGE_LONG_SESSION"] == "1",
              let fixture = environment["BAILEY_IMAGE_ACCEPTANCE_ROOT"] else {
            throw XCTSkip("Set BAILEY_IMAGE_LONG_SESSION=1 and BAILEY_IMAGE_ACCEPTANCE_ROOT")
        }
        let original = URL(fileURLWithPath: fixture).appending(path: "images/超清大图-6000x4000.jpg")
        let bytes = try Data(contentsOf: original)
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let textBudget = 32 << 20
        let imageBudget = 256 << 20
        let endMarker = Data([0x5a])
        for byteCount in [textBudget - 1, textBudget, textBudget + 1, imageBudget - 1, imageBudget, imageBudget + 1] {
            let path = root.appending(path: "\(byteCount).jpg")
            try bytes.write(to: path)
            do {
                let writer = try FileHandle(forWritingTo: path)
                try writer.truncate(atOffset: UInt64(byteCount))
                try writer.seek(toOffset: UInt64(byteCount - 1))
                try writer.write(contentsOf: endMarker)
                try writer.close()
            }
            let file = FileTab(path: path.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
            file.loadIfNeeded()
            try await waitForFileTabState { if case .loading = file.content { return false }; return true }
            if byteCount <= imageBudget {
                guard case .image(let preview) = file.content else {
                    return XCTFail("A native JPEG of \(byteCount) bytes must open")
                }
                XCTAssertEqual(preview.pixelSize, CGSize(width: 6000, height: 4000))
                XCTAssertEqual(preview.poster.width, 4_096)
                if byteCount == textBudget || byteCount == imageBudget {
                    let request = try XCTUnwrap(file.originalImageRequest())
                    let detail = try await request()
                    let patch = try await detail.render(CGRect(x: 200, y: 200, width: 64, height: 64))
                    XCTAssertEqual(patch.image.width, 64)
                    XCTAssertEqual(patch.image.height, 64)
                    let pixel = try XCTUnwrap(NSBitmapImageRep(cgImage: patch.image).colorAt(x: 10, y: 10))
                    XCTAssertEqual(pixel.alphaComponent, 1, accuracy: 0.01)
                }
            } else {
                if case .unavailable = file.content {} else { XCTFail("The +1 byte file must not become previewable") }
                XCTAssertNil(file.originalImageRequest())
            }
            file.retireContent()
            XCTAssertEqual(try path.resourceValues(forKeys: [.fileSizeKey]).fileSize, byteCount)
            let reader = try FileHandle(forReadingFrom: path)
            XCTAssertEqual(try reader.read(upToCount: bytes.count), bytes)
            try reader.seek(toOffset: UInt64(byteCount - 1))
            XCTAssertEqual(try reader.read(upToCount: 1), endMarker)
            try reader.close()
            try FileManager.default.removeItem(at: path)
        }
        XCTAssertEqual(try Data(contentsOf: original), bytes)
    }

    func testOversizedFakeImageCannotBypassTextCapacity() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("not-an-image.png")
        let original = Data(repeating: 0x41, count: (32 << 20) + 1)
        try original.write(to: path)
        let file = FileTab(path: path.path, backend: LocalWorkspaceBackend.shared,
                           workspaceIdentity: nil)
        file.loadIfNeeded()
        try await waitForFileTabState {
            if case .unavailable = file.content { return true }
            return false
        }
        guard case .unavailable = file.content else {
            return XCTFail("An oversized renamed text file must not become editable")
        }
        XCTAssertEqual(try Data(contentsOf: path), original)
    }

    func testCompressedSVGIsReportedWithoutMisclassifyingText() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let gzip = try SVGArtworkTests.compressedSVGBytes()
        for suffix in ["svgz", "SVGZ", "svg"] {
            let url = root.appending(path: "compressed.\(suffix)")
            try gzip.write(to: url)
            let file = FileTab(path: url.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
            file.loadIfNeeded()
            try await waitForFileTabState { if case .loading = file.content { return false }; return true }
            if case .unavailable(let reason) = file.content {
                XCTAssertEqual(reason, String(localized: "Compressed SVG is not supported. Open an uncompressed SVG file.",
                                               table: "Workspace"))
            } else {
                XCTFail("The compressed bytes must not enter the text or vector preview")
            }
            XCTAssertFalse(file.canPreviewFile)
            XCTAssertTrue(file.text.isEmpty)
            XCTAssertEqual(try Data(contentsOf: url), gzip)
        }

        let url = root.appending(path: "plain.SVGZ")
        let source = "Plain text with an SVGZ suffix.\n"
        try Data(source.utf8).write(to: url)
        let file = FileTab(path: url.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        try await file.waitForText()
        XCTAssertEqual(file.text, source)
        XCTAssertFalse(file.canPreviewFile)
        XCTAssertEqual(try Data(contentsOf: url), Data(source.utf8))
    }

    func testFileAndMarkdownImagePreviewsRespectEXIFOrientation() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 20, height: 12, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        let quadrantColors = [4, 2, 1, 7]
        for (index, color) in quadrantColors.enumerated() {
            context.setFillColor(CGColor(
                red: color & 4 == 0 ? 0 : 1, green: color & 2 == 0 ? 0 : 1,
                blue: color & 1 == 0 ? 0 : 1, alpha: 1
            ))
            context.fill(CGRect(x: (index % 2) * 10, y: (1 - index / 2) * 6, width: 10, height: 6))
        }
        let original = try XCTUnwrap(context.makeImage())
        let expectedQuadrants = [
            [0, 1, 2, 3], [1, 0, 3, 2], [3, 2, 1, 0], [2, 3, 0, 1],
            [0, 2, 1, 3], [2, 0, 3, 1], [3, 1, 2, 0], [1, 3, 0, 2],
        ]

        func quadrants(_ image: CGImage) throws -> [Int] {
            let sample = try XCTUnwrap(CGContext(
                data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
            ))
            let pixels = try XCTUnwrap(sample.data).assumingMemoryBound(to: UInt8.self)
            return try (0..<4).map { index in
                let rect = CGRect(x: (1 + 2 * (index % 2)) * image.width / 4,
                                  y: (1 + 2 * (index / 2)) * image.height / 4, width: 1, height: 1)
                let pixel = try XCTUnwrap(image.cropping(to: rect))
                sample.draw(pixel, in: CGRect(x: 0, y: 0, width: 1, height: 1))
                return (pixels[0] >= 128 ? 4 : 0) + (pixels[1] >= 128 ? 2 : 0) + (pixels[2] >= 128 ? 1 : 0)
            }
        }

        for orientation in 1...8 {
            let bytes = NSMutableData()
            let destination = try XCTUnwrap(CGImageDestinationCreateWithData(
                bytes, UTType.jpeg.identifier as CFString, 1, nil
            ))
            CGImageDestinationAddImage(destination, original, [
                kCGImagePropertyOrientation: orientation,
            ] as CFDictionary)
            XCTAssertTrue(CGImageDestinationFinalize(destination))
            let data = bytes as Data
            let path = directory.appendingPathComponent("orientation-\(orientation).JPG")
            try data.write(to: path)
            let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
            let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
            XCTAssertEqual(properties?[kCGImagePropertyOrientation] as? Int, orientation)
            let expected = orientation >= 5 ? CGSize(width: 12, height: 20) : CGSize(width: 20, height: 12)

            let picture = try MarkdownPicture.decode(data)
            XCTAssertEqual(CGSize(width: picture.poster.width, height: picture.poster.height), expected)
            let expectedColors = expectedQuadrants[orientation - 1].map { quadrantColors[$0] }
            XCTAssertEqual(try quadrants(picture.poster), expectedColors, "EXIF \(orientation) in Markdown")
            let file = FileTab(path: path.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
            file.loadIfNeeded()
            try await waitForFileTabState { if case .image = file.content { return true }; return false }
            guard case .image(let image) = file.content else { return XCTFail("Expected JPEG preview") }
            XCTAssertEqual(image.pixelSize, expected)
            XCTAssertEqual(CGSize(width: image.poster.width, height: image.poster.height), expected)
            XCTAssertEqual(try quadrants(image.poster), expectedColors, "EXIF \(orientation) in FileTab")
            XCTAssertEqual(try Data(contentsOf: path), data)
        }
    }

    func testLargeImagePreviewUsesBoundedDecodedDimensions() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 5000, pixelsHigh: 2500,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
            isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0
        ))
        let imageBytes = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        let path = root.appendingPathComponent("wide-preview.png")
        try imageBytes.write(to: path)

        let file = FileTab(path: path.path, backend: LocalWorkspaceBackend.shared,
                           workspaceIdentity: nil)
        file.loadIfNeeded()
        try await waitForFileTabState { if case .image = file.content { return true }; return false }
        guard case .image(let image) = file.content else {
            return XCTFail("Valid image must remain previewable")
        }
        XCTAssertEqual(image.pixelSize, CGSize(width: 5000, height: 2500))
        XCTAssertLessThanOrEqual(image.poster.width, 4096)
        XCTAssertLessThanOrEqual(image.poster.height, 4096)
        let request = try XCTUnwrap(file.originalImageRequest())
        let original = try await request()
        guard case .region = original else { return XCTFail("PNG must use bounded scanline extraction") }
        let rect = CGRect(x: 1000, y: 1000, width: 120, height: 120)
        let pixels = try await original.render(rect)
        XCTAssertEqual(pixels.rect, rect)
        XCTAssertEqual(pixels.image.width, 120)
        XCTAssertEqual(pixels.image.height, 120)
        XCTAssertEqual(try Data(contentsOf: path), imageBytes)

        var changed = imageBytes
        changed[changed.count - 1] ^= 1
        try changed.write(to: path)
        do {
            _ = try await request()
            XCTFail("A detail request must not render bytes other than the accepted original")
        } catch WorkspaceError.changedExternally {}
        XCTAssertEqual(try Data(contentsOf: path), changed)
    }

    func testTruncatedRealJPEGDoesNotPublishAnImageAndRecoversWhenReplaced() async throws {
        guard let fixture = ProcessInfo.processInfo.environment["BAILEY_IMAGE_ACCEPTANCE_ROOT"] else {
            throw XCTSkip("Set BAILEY_IMAGE_ACCEPTANCE_ROOT to the comprehensive sample directory")
        }
        let original = URL(fileURLWithPath: fixture).appending(path: "images/超清大图-6000x4000.jpg")
        let bytes = try Data(contentsOf: original)
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        for truncation in [2, bytes.count / 2] {
            let target = folder.appending(path: "truncated-\(truncation).jpg")
            let shortened = Data(bytes.dropLast(truncation))
            try shortened.write(to: target)
            let file = FileTab(path: target.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
            file.loadIfNeeded()
            try await waitForFileTabState { if case .loading = file.content { return false }; return true }
            if case .unavailable(let reason) = file.content {
                XCTAssertEqual(reason, String(localized: "Image is too large or invalid", table: "Workspace"))
            } else {
                XCTFail("A cut JPEG must not publish partial pixels")
            }
            XCTAssertNil(file.originalImageRequest())
            XCTAssertEqual(try Data(contentsOf: target), shortened)

            let prior = file.reloadRevision
            try bytes.write(to: target, options: .atomic)
            file.reloadFromDiskIfClean()
            try await waitForFileTabState {
                if case .image = file.content { return file.reloadRevision != prior }
                return false
            }
            let request = try XCTUnwrap(file.originalImageRequest())
            let detail = try await request()
            let region = CGRect(x: 5750, y: 3800, width: 103, height: 77)
            let patch = try await detail.render(region)
            XCTAssertEqual(patch.rect, region)
            XCTAssertEqual(patch.image.width, 103)
            XCTAssertEqual(patch.image.height, 77)
            XCTAssertEqual(try Data(contentsOf: target), bytes)
        }
        XCTAssertEqual(try Data(contentsOf: original), bytes)
    }

    func testOriginalImageReadCannotPublishAfterRenameDisconnectOrClose() async throws {
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 4300, pixelsHigh: 8,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        let bytes = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        let path = "/fixture/detail.png"
        let actions: [(FileTab) -> Void] = [
            { $0.updatePath("/fixture/renamed.png") },
            { $0.rebindWorkspace(to: nil) },
            { $0.retireContent() },
        ]
        for action in actions {
            let backend = EditorWorkspaceFixture(path: path, contents: bytes)
            let file = FileTab(path: path, backend: backend, workspaceIdentity: "fixture-remote")
            file.loadIfNeeded()
            try await waitForFileTabState { if case .image = file.content { return true }; return false }
            let request = try XCTUnwrap(file.originalImageRequest())
            await backend.pauseOneRead()
            let pending = Task { try await request() }
            try await waitForFileTabState { await backend.pendingReadCount == 1 }
            let originalPath = await backend.readingPath
            XCTAssertEqual(originalPath, path)
            action(file)
            await backend.finishRead(with: bytes)
            do {
                _ = try await pending.value
                XCTFail("Canceled image decoding must not deliver pixels")
            } catch is CancellationError {}
            do {
                _ = try await request()
                XCTFail("A stale request must not start new reads")
            } catch WorkspaceError.changedExternally {}
            let reads = await backend.readCount
            let onDisk = await backend.data(at: path)
            XCTAssertEqual(reads, 2)
            XCTAssertEqual(onDisk, bytes)
        }
    }

    func testMountedOriginalImageRecoversFromRenameDuringDetailRead() async throws {
        let size = CGSize(width: 5001, height: 101)
        let sample = CGRect(x: 2500, y: 50, width: 1, height: 1)
        let context = try XCTUnwrap(CGContext(
            data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        context.setFillColor(NSColor.black.cgColor)
        context.fill(CGRect(origin: .zero, size: size))
        context.setFillColor(NSColor.green.cgColor)
        context.fill(sample)
        let png = try XCTUnwrap(NSBitmapImageRep(cgImage: XCTUnwrap(context.makeImage()))
            .representation(using: .png, properties: [:]))
        let oldPath = "/fixture/detail.png"
        let newPath = "/fixture/renamed.png"
        let backend = EditorWorkspaceFixture(path: oldPath, contents: png)
        let file = FileTab(path: oldPath, backend: backend, workspaceIdentity: "fixture-remote")
        let host = NSHostingView(rootView: FileViewerView(file: file))
        let window = NSWindow(contentRect: CGRect(x: -2000, y: -2000, width: 420, height: 260),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer {
            file.retireContent()
            window.close()
            Task { await backend.finishRead() }
        }
        window.contentView = host
        window.orderBack(nil)
        func scrollView(in view: NSView) -> PreviewScrollView? {
            (view as? PreviewScrollView) ?? view.subviews.lazy.compactMap(scrollView(in:)).first
        }
        try await waitForFileTabState { scrollView(in: host) != nil }
        host.layoutSubtreeIfNeeded()
        let scroll = try XCTUnwrap(scrollView(in: host))
        let canvas = try XCTUnwrap(scroll.documentView)
        func paintedGreen() -> CGFloat {
            guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1, pixelsHigh: 1,
                                                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                                isPlanar: false, colorSpaceName: .deviceRGB,
                                                bytesPerRow: 0, bitsPerPixel: 0),
                  let painting = NSGraphicsContext(bitmapImageRep: bitmap) else { return -1 }
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = painting
            painting.cgContext.translateBy(x: -sample.minX, y: -sample.minY)
            canvas.draw(sample)
            NSGraphicsContext.restoreGraphicsState()
            return bitmap.colorAt(x: 0, y: 0)?.usingColorSpace(.sRGB)?.greenComponent ?? -1
        }
        XCTAssertLessThan(paintedGreen(), 0.9, "The thumbnail cannot retain the original one-pixel detail")
        await backend.pauseOneRead()
        scroll.actualSize()
        try await waitForFileTabState { await backend.readingPath == oldPath }
        let center = scroll.contentView.bounds.midX

        try await backend.rename(from: oldPath, to: newPath)
        file.updatePath(newPath)
        try await waitForFileTabState { paintedGreen() > 0.95 }
        // The new target is usable before a cancellation-insensitive old
        // backend finishes; the old call is still physically held here.
        let holdingOldRead = await backend.pendingReadCount
        XCTAssertEqual(holdingOldRead, 1)
        await backend.finishRead(with: png)
        XCTAssertTrue(scrollView(in: host) === scroll)
        XCTAssertEqual(scroll.pixelScale, 1, accuracy: 0.001)
        XCTAssertEqual(scroll.contentView.bounds.midX, center, accuracy: 1)
        let reads = await backend.readCount
        let moved = await backend.data(at: newPath)
        XCTAssertEqual(reads, 3, "Read the poster, cancel the original, and request the renamed original exactly once")
        XCTAssertEqual(moved, png)
    }

    func testInvalidUTF8AndImageFallbackRespectTextCapacity() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let binaryReason = String(localized: "Binary file", table: "Workspace")
        let sizeReason = String(localized: "File is too large to open", table: "Workspace")
        for (name, data, expected) in [
            ("invalid.txt", Data([0xff, 0xfe, 0x00]), binaryReason),
            ("embedded-nul.txt", Data([0x61, 0x00, 0x62]), binaryReason),
            ("invalid.png", Data([0xff, 0xfe, 0x00]), binaryReason),
            ("oversized.png", Data(repeating: 0xff, count: (32 << 20) + 1), sizeReason),
        ] {
            let path = directory.appendingPathComponent(name)
            try data.write(to: path)
            let file = FileTab(path: path.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
            do {
                try await file.waitForText()
                XCTFail("Expected unavailable content for \(name)")
            } catch {}
            guard case .unavailable(let reason) = file.content else {
                return XCTFail("Expected unavailable content for \(name)")
            }
            XCTAssertEqual(reason, expected)
            XCTAssertFalse(file.isDirty)
        }
        let imageNamedText = directory.appendingPathComponent("plain.png")
        try Data("not an image; valid UTF-8".utf8).write(to: imageNamedText)
        let file = FileTab(path: imageNamedText.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        try await file.waitForText()
        XCTAssertEqual(file.text, "not an image; valid UTF-8")

        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 2,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
            isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0
        ))
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        let imagePath = directory.appendingPathComponent("valid.png")
        try png.write(to: imagePath)
        let image = FileTab(path: imagePath.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        image.loadIfNeeded()
        try await waitForFileTabState { if case .image = image.content { return true }; return false }
        guard case .image(let preview) = image.content else { return XCTFail("Expected actual image preview") }
        XCTAssertEqual(preview.poster.width, 2)
    }

    func testFixedHostDisconnectRebindsDirtyFileWithoutLosingDraft() async throws {
        let host = "fixture-\(UUID().uuidString)"
        let project = Project(customDirectory: "/fixture", sshHost: host, layout: .init())
        let path = "/fixture/file.txt"
        let file = FileTab(path: path, backend: EditorWorkspaceFixture(path: path, contents: Data("original".utf8)),
                           workspaceIdentity: "ssh:" + host)
        try await file.waitForText()
        file.replaceFixtureText("unsaved")
        file.refreshDirtyState()
        project.append(PaneTab(content: .file(file)))
        SSHHostWorkspaces.setConnected(false, for: host)
        XCTAssertNil(project.connectedWorkspace(for: "ssh:" + host))
        try await waitForFileTabState { file.readOnlyReason != nil }
        guard file.readOnlyReason != nil else { return }
        await file.save()
        XCTAssertEqual(file.text, "unsaved")
        XCTAssertTrue(file.isDirty)
        XCTAssertNotNil(file.saveError)
        SSHHostWorkspaces.setConnected(true, for: host)
        XCTAssertNil(file.readOnlyReason)
        XCTAssertEqual(file.text, "unsaved")
        XCTAssertTrue(file.isDirty)
    }

    func testUnconsumedRemoteTabRemainsLazyAcrossReconnect() async throws {
        let path = "/fixture/restored.txt"
        let backend = EditorWorkspaceFixture(path: path, contents: Data("restored".utf8))
        let identity = "ssh:p2-\(UUID().uuidString)"
        let file = FileTab(path: path, backend: backend, workspaceIdentity: identity)
        file.rebindWorkspace(to: nil)
        file.rebindWorkspace(to: backend)
        try await Task.sleep(for: .milliseconds(80))
        let unreadCount = await backend.readCount
        XCTAssertEqual(unreadCount, 0, "Reconnect must not read an unconsumed restored tab")
        try await file.waitForText()
        let loadedCount = await backend.readCount
        XCTAssertEqual(loadedCount, 1)
        XCTAssertEqual(file.text, "restored")
    }

    func testVisibleRemoteTabRecoversWhenConnectionReturns() async throws {
        let path = "/fixture/visible.txt"
        let backend = EditorWorkspaceFixture(path: path, contents: Data("visible".utf8))
        let identity = "ssh:p2-\(UUID().uuidString)"
        let file = FileTab(path: path, backend: backend, workspaceIdentity: identity)
        file.rebindWorkspace(to: nil)
        file.refreshWhenSelected()
        file.rebindWorkspace(to: backend)
        try await waitForFileTabState { if case .text = file.content { return true }; return false }
        XCTAssertEqual(file.text, "visible")
        let readCount = await backend.readCount
        XCTAssertEqual(readCount, 1)
    }

    func testRefreshBeforeReadBeginsUsesTheAlreadyScheduledRead() async throws {
        let path = "/fixture/coalesced-\(UUID().uuidString).txt"
        let backend = EditorWorkspaceFixture(path: path, contents: Data("first version".utf8))
        let file = FileTab(path: path, backend: backend, workspaceIdentity: "ssh:fixture-\(UUID().uuidString)")
        defer { file.retireContent() }

        file.loadIfNeeded()
        file.refreshWhenSelected()
        file.refreshWhenSelected()
        try await file.waitForText()
        XCTAssertEqual(file.text, "first version")
        let initialReads = await backend.readCount
        XCTAssertEqual(initialReads, 1)

        await backend.replace(path: path, with: Data("next version".utf8))
        file.refreshWhenSelected()
        file.refreshWhenSelected()
        try await file.waitForText()
        XCTAssertEqual(file.text, "next version")
        let totalReads = await backend.readCount
        XCTAssertEqual(totalReads, 2)
    }

    func testRepeatedWindowFocusCoalescesInFlightCleanRefresh() async throws {
        let path = "/fixture/\(UUID().uuidString)-focus.txt"
        let backend = EditorWorkspaceFixture(path: path, contents: Data("original".utf8))
        let file = FileTab(path: path, backend: backend, workspaceIdentity: nil)
        try await file.waitForText()
        await backend.pauseOneRead()
        file.refreshWhenSelected()
        try await waitForFileTabState { await backend.pendingReadCount == 1 }
        await backend.replace(path: path, with: Data("updated".utf8))
        for _ in 0..<12 { file.refreshWhenSelected() }
        try await Task.sleep(for: .milliseconds(100))
        let reads = await backend.readCount
        await backend.finishRead(with: Data("original".utf8))
        try await waitForFileTabState { file.text == "updated" }
        let total = await backend.readCount
        XCTAssertEqual(reads, 2, "Repeated activation must reuse the pending disk read")
        XCTAssertEqual(total, 3, "One follow-up read must observe later changes without a refresh storm")
        XCTAssertEqual(file.text, "updated")
    }

    func testQueuedRefreshCannotResurrectAfterDirtyEdit() async throws {
        let path = "/fixture/\(UUID().uuidString)-edit.txt"
        let backend = EditorWorkspaceFixture(path: path, contents: Data("original".utf8))
        let file = FileTab(path: path, backend: backend, workspaceIdentity: nil)
        try await file.waitForText()
        await backend.pauseOneRead()
        file.refreshWhenSelected()
        try await waitForFileTabState { await backend.pendingReadCount == 1 }
        file.refreshWhenSelected()
        file.replaceFixtureText("user draft")
        file.refreshDirtyState()
        await backend.finishRead(with: Data("late disk snapshot".utf8))
        try await Task.sleep(for: .milliseconds(70))
        XCTAssertEqual(file.text, "user draft")
        XCTAssertTrue(file.isDirty)
        let reads = await backend.readCount
        XCTAssertEqual(reads, 2)
    }

    func testQueuedRefreshCannotResurrectAfterSSHDisconnect() async throws {
        let path = "/fixture/\(UUID().uuidString)-ssh.txt"
        let backend = EditorWorkspaceFixture(path: path, contents: Data("original".utf8))
        let file = FileTab(path: path, backend: backend,
                           workspaceIdentity: "ssh:fixture-\(UUID().uuidString)")
        try await file.waitForText()
        await backend.pauseOneRead()
        file.refreshWhenSelected()
        try await waitForFileTabState { await backend.pendingReadCount == 1 }
        file.refreshWhenSelected()
        file.rebindWorkspace(to: nil)
        await backend.finishRead(with: Data("late disconnected data".utf8))
        try await Task.sleep(for: .milliseconds(70))
        XCTAssertEqual(file.text, "original")
        XCTAssertNotNil(file.readOnlyReason)
        let reads = await backend.readCount
        XCTAssertEqual(reads, 2, "Old pending focus must not retry over a disconnected channel")
        file.rebindWorkspace(to: backend)
        try await file.waitForText()
        XCTAssertNil(file.readOnlyReason)
        XCTAssertEqual(file.text, "original")
        let recoveredCount = await backend.readCount
        XCTAssertEqual(recoveredCount, 3)
    }

    func testTransientCleanRefreshErrorPreservesLoadedTextAndRecovers() async throws {
        let path = "/fixture/\(UUID().uuidString)-transient.txt"
        let backend = EditorWorkspaceFixture(path: path, contents: Data("original".utf8))
        let file = FileTab(path: path, backend: backend, workspaceIdentity: nil)
        try await file.waitForText()
        let revision = file.reloadRevision
        await backend.pauseOneRead()
        file.refreshWhenSelected()
        try await waitForFileTabState { await backend.pendingReadCount == 1 }
        await backend.finishRead()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(file.text, "original", "A transient refresh failure cannot erase a loaded preview")
        if case .text = file.content {} else { XCTFail("A loaded document must survive a transient read error") }
        XCTAssertEqual(file.reloadRevision, revision)
        XCTAssertNotNil(file.reloadError, "Stale cached content must be visibly identified")
        await backend.replace(path: path, with: Data("recovered".utf8))
        file.refreshWhenSelected()
        try await file.waitForText()
        XCTAssertEqual(file.text, "recovered")
        XCTAssertNil(file.reloadError)
        try await backend.rename(from: path, to: path + ".gone")
        file.refreshWhenSelected()
        try await waitForFileTabState { if case .unavailable = file.content { return true }; return false }
        XCTAssertEqual(file.text, "", "A genuinely removed file must not masquerade as loaded data")
        XCTAssertNil(file.reloadError)
    }

    func testAppendRejectsStaleCachedTextWhenFreshReadFails() async throws {
        let path = "/fixture/\(UUID().uuidString)-ignore.txt"
        let backend = EditorWorkspaceFixture(path: path, contents: Data("old-rule\n".utf8))
        let file = FileTab(path: path, backend: backend, workspaceIdentity: nil)
        try await file.waitForText()
        await backend.pauseOneRead()
        let append = Task {
            try await file.waitForTextBeforeAppending()
            file.appendText("/unsafe\n")
        }
        try await waitForFileTabState { await backend.pendingReadCount == 1 }
        await backend.finishRead()
        do {
            try await append.value
            XCTFail("A failed freshness check must not silently save stale .gitignore rules")
        } catch {}
        XCTAssertEqual(file.text, "old-rule\n")
        XCTAssertFalse(file.isDirty)
        let unchanged = await backend.data(at: path)
        XCTAssertEqual(unchanged, Data("old-rule\n".utf8))
        await backend.replace(path: path, with: Data("external-rule\n".utf8))
        try await file.waitForTextBeforeAppending()
        file.appendText("/safe\n")
        XCTAssertEqual(file.text, "external-rule\n/safe\n")
        XCTAssertTrue(file.isDirty)
    }

    func testFailedRefreshBlocksStaleWritesUntilSuccessfulRetry() async throws {
        let path = "/fixture/\(UUID().uuidString)-protected.txt"
        let backend = EditorWorkspaceFixture(path: path, contents: Data("original".utf8))
        let file = FileTab(path: path, backend: backend, workspaceIdentity: nil)
        try await file.waitForText()
        await backend.pauseOneRead()
        file.refreshWhenSelected()
        try await waitForFileTabState { await backend.pendingReadCount == 1 }
        await backend.finishRead()
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertNotNil(file.reloadError)
        file.replaceFixtureText("stale edit")
        file.refreshDirtyState()
        let attempted = Task { await file.save() }
        try await Task.sleep(for: .milliseconds(100))
        let unexpectedWrite = await backend.writingPath
        if unexpectedWrite != nil { await backend.finishWrite(failing: true) }
        await attempted.value
        XCTAssertNil(unexpectedWrite, "A stale preview must not initiate a disk write")
        XCTAssertTrue(file.isDirty)
        XCTAssertNotNil(file.reloadError)
        let unchanged = await backend.data(at: path)
        XCTAssertEqual(unchanged, Data("original".utf8), "Refresh failure must block a stale write")
        file.replaceFixtureText("original")
        file.refreshDirtyState()
        file.refreshWhenSelected()
        try await file.waitForText()
        XCTAssertNil(file.reloadError)
        file.replaceFixtureText("new edit")
        file.refreshDirtyState()
        let saved = Task { await file.save() }
        try await waitForFileTabState { await backend.writingPath == path }
        await backend.finishWrite()
        await saved.value
        XCTAssertFalse(file.isDirty)
        let result = await backend.data(at: path)
        XCTAssertEqual(result, Data("new edit".utf8))
    }

    func testFixedHostDisconnectBeforeLoadShowsReasonWithoutReading() async throws {
        let host = "fixture-\(UUID().uuidString)"
        let project = Project(customDirectory: "/fixture", sshHost: host, layout: .init())
        let backend = EditorWorkspaceFixture(path: "/fixture/file.txt", contents: Data("original".utf8))
        let file = FileTab(path: "/fixture/file.txt", backend: backend, workspaceIdentity: "ssh:" + host)
        project.append(PaneTab(content: .file(file)))
        SSHHostWorkspaces.setConnected(false, for: host)
        guard case .unavailable(let reason) = file.content else { return XCTFail("Must not remain blank/loading") }
        XCTAssertEqual(reason, file.readOnlyReason)
        let reads = await backend.readCount
        XCTAssertEqual(reads, 0)
    }

    func testAppendWaitsForReplacementReadWithoutUsingLoadingOrCachedText() async throws {
        for initiallyLoading in [true, false] {
            let path = "/fixture/.gitignore"
            let backend = EditorWorkspaceFixture(path: path, contents: Data("cached\n".utf8))
            if initiallyLoading { await backend.pauseOneRead() }
            let file = FileTab(path: path, backend: backend, workspaceIdentity: "ssh:fixture")
            file.loadIfNeeded()
            file.autoSaveSuspendedForClose = true
            if !initiallyLoading {
                try await waitForFileTabState { if case .text = file.content { return true }; return false }
                await backend.pauseOneRead()
                file.reloadFromDiskIfClean()
            }
            try await waitForFileTabState { await backend.pendingReadCount == 1 }
            let premature = expectation(description: "Wait must follow the replacement read")
            premature.isInverted = true
            let waiting = expectation(description: "Append began waiting for the first read")
            var checkingEarlyCompletion = true
            let append = Task {
                defer { if checkingEarlyCompletion { premature.fulfill() } }
                waiting.fulfill()
                try await file.waitForText()
                file.appendText("/new\n")
            }
            await fulfillment(of: [waiting], timeout: 1)
            await backend.pauseOneRead()
            file.reloadFromDiskIfClean()
            try await waitForFileTabState { await backend.pendingReadCount == 2 }
            await backend.finishRead(with: Data("superseded\n".utf8))
            await fulfillment(of: [premature], timeout: 0.1)
            checkingEarlyCompletion = false
            await backend.finishRead(with: Data("latest rules\n".utf8))
            do { try await append.value } catch { XCTFail(error.localizedDescription) }
            XCTAssertEqual(file.text, "latest rules\n/new\n")
            XCTAssertTrue(file.isDirty)
        }
    }

    func testAppendWaitsForRemoteReadAndRetainsTextOnSaveFailure() async throws {
        let path = "/fixture/.gitignore"
        let backend = EditorWorkspaceFixture(path: path, contents: Data("existing\n".utf8))
        await backend.pauseOneRead()
        let file = FileTab(path: path, backend: backend, workspaceIdentity: "ssh:fixture")
        file.loadIfNeeded()
        try await waitForFileTabState { await backend.readingPath == path }
        let append = Task {
            try await file.waitForText()
            file.appendText("/new\n")
            await file.save()
        }
        await Task.yield()
        XCTAssertEqual(file.text, "")
        await backend.finishRead(with: Data("existing\n".utf8))
        try await waitForFileTabState { await backend.writingPath == path }
        await backend.finishWrite(failing: true)
        try await append.value
        XCTAssertEqual(file.text, "existing\n/new\n")
        XCTAssertTrue(file.isDirty)
        XCTAssertNotNil(file.saveError)
        let stored = await backend.data(at: path)
        XCTAssertEqual(stored, Data("existing\n".utf8))
        file.autoSaveSuspendedForClose = true
    }
    func testFailedCleanEncodingSaveBlocksGitAndProtectedFileMutation() async throws {
        let manager = workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        let project = Project(customDirectory: "/fixture/git", layout: manager.dockLayout)
        manager.projects = [project]
        manager.selectedProjectID = project.id
        let repository = "/fixture/git"
        let path = repository + "/failed-encoding.txt"
        let original = Data("original".utf8)
        let backend = EditorWorkspaceFixture(path: path, contents: original)
        let file = FileTab(path: path, backend: backend, workspaceIdentity: "ssh:fixture")
        try await file.waitForText()
        project.append(PaneTab(content: .file(file)))

        let converting = Task { await file.save(as: .utf8BOM) }
        try await waitForFileTabState { await backend.writingPath == path }
        await backend.finishWrite(failing: true)
        await converting.value
        XCTAssertFalse(file.isDirty)
        XCTAssertFalse(file.isSaving)
        XCTAssertNotNil(file.saveError)

        XCTAssertFalse(workspaceApplication.canRunGitAction(repository: repository, scope: "ssh:fixture"))
        let gitReady = await workspaceApplication.saveBeforeGitAction(
            repository: repository, scope: "ssh:fixture", isCurrent: { true }
        )
        XCTAssertFalse(gitReady, "A Git action cannot supersede a failed clean encoding conversion")

        var mutated = false
        do {
            try await workspaceApplication.withProtectedFiles(
                paths: [path], workspace: "ssh:fixture"
            ) {
                mutated = true
            }
            XCTFail("A file rename/delete cannot run while an encoding conversion is unresolved")
        } catch {}
        XCTAssertFalse(mutated)
        XCTAssertFalse(file.isDirty)
        XCTAssertNotNil(file.saveError)
        let persisted = await backend.data(at: path)
        XCTAssertEqual(persisted, original)

        let retry = Task { await file.save(as: .utf8BOM) }
        try await waitForFileTabState { await backend.writingPath == path }
        await backend.finishWrite()
        await retry.value
        XCTAssertNil(file.saveError)
        XCTAssertTrue(workspaceApplication.canRunGitAction(repository: repository, scope: "ssh:fixture"))
        let gitReadyAfterSave = await workspaceApplication.saveBeforeGitAction(
            repository: repository, scope: "ssh:fixture", isCurrent: { true }
        )
        XCTAssertTrue(gitReadyAfterSave)
        try await workspaceApplication.withProtectedFiles(paths: [path], workspace: "ssh:fixture") {
            mutated = true
        }
        XCTAssertTrue(mutated, "A successful conversion must restore file mutation eligibility")
        let saved = await backend.data(at: path)
        XCTAssertEqual(saved, TextFileEncoding.utf8BOM.encoded("original"))
    }

    func testGitPreparationWaitsForWritesAndNeverClosesOrLosesEditedTab() async throws {
        let manager = workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        let project = Project(customDirectory: "/fixture/git", layout: manager.dockLayout)
        manager.projects = [project]
        manager.selectedProjectID = project.id
        let path = "/fixture/git/file.txt"
        let backend = EditorWorkspaceFixture(path: path, contents: Data("baseline".utf8))
        let file = FileTab(path: path, backend: backend, workspaceIdentity: "ssh:fixture")
        try await file.waitForText()
        let tab = PaneTab(content: .file(file))
        project.append(tab)
        try await waitForFileTabState { if case .text = file.content { return true }; return false }
        file.replaceFixtureText("first edit")
        file.refreshDirtyState()
        let saving = Task {
            await self.workspaceApplication.saveBeforeGitAction(repository: "/fixture/git", scope: "ssh:fixture", isCurrent: { true })
        }
        try await waitForFileTabState { await backend.writingPath == path }
        file.replaceFixtureText("new edit while saving")
        file.refreshDirtyState()
        await backend.finishWrite()
        let prepared = await saving.value
        XCTAssertFalse(prepared)
        XCTAssertTrue(project.tabs.contains { $0 === tab })
        XCTAssertTrue(file.isDirty)
        XCTAssertEqual(file.text, "new edit while saving")
        let persisted = await backend.data(at: path)
        XCTAssertEqual(persisted, Data("first edit".utf8))

        let failed = Task {
            await self.workspaceApplication.saveBeforeGitAction(repository: "/fixture/git", scope: "ssh:fixture", isCurrent: { true })
        }
        try await waitForFileTabState { await backend.writingPath == path }
        await backend.finishWrite(failing: true)
        let readyAfterFailure = await failed.value
        XCTAssertFalse(readyAfterFailure)
        XCTAssertTrue(project.tabs.contains { $0 === tab })
        XCTAssertEqual(file.text, "new edit while saving")
        XCTAssertNotNil(file.saveError)
    }

    func testGitPreparationMatchesNativePrivatePathAliasWithoutSavingOtherRepository() async throws {
        let manager = workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let inside = root.appendingPathComponent("inside.txt")
        let outside = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".txt")
        try Data("baseline".utf8).write(to: inside)
        try Data("other repository".utf8).write(to: outside)
        defer { try? FileManager.default.removeItem(at: outside) }
        let project = Project(customDirectory: root.path, layout: manager.dockLayout)
        manager.projects = [project]
        manager.selectedProjectID = project.id
        let selected = FileTab(path: inside.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        try await selected.waitForText()
        let other = FileTab(path: outside.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        try await other.waitForText()
        project.append(PaneTab(content: .file(selected)))
        project.append(PaneTab(content: .file(other)))
        selected.replaceFixtureText("save selected")
        selected.refreshDirtyState()
        other.replaceFixtureText("keep unsaved elsewhere")
        other.refreshDirtyState()
        let repository = root.path.hasPrefix("/var/") ? "/private" + root.path : root.path
        let prepared = await workspaceApplication.saveBeforeGitAction(repository: repository, scope: "local", isCurrent: { true })
        XCTAssertTrue(prepared)
        XCTAssertEqual(try String(contentsOf: inside, encoding: .utf8), "save selected")
        XCTAssertFalse(selected.isDirty)
        XCTAssertEqual(try String(contentsOf: outside, encoding: .utf8), "other repository")
        XCTAssertTrue(other.isDirty)
    }

    func testProjectCloseWaitsForFileSaveAndRetainsUnsavedOnFailure() async throws {
        let prior = SessionStore.load()
        let histories = TerminalHistoryStore.load()
        defer { SessionStore.save(prior); TerminalHistoryStore.save(histories) }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let manager = self.workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        manager.addLocalFolders([root])
        let firstProject = try XCTUnwrap(manager.selectedProject)
        let firstURL = root.appendingPathComponent("must-save.txt")
        try "before".write(to: firstURL, atomically: true, encoding: .utf8)
        let local = FileTab(path: firstURL.path, backend: LocalWorkspaceBackend.shared,
                            workspaceIdentity: nil)
        try await local.waitForText()
        firstProject.append(PaneTab(content: .file(local)))
        local.replaceFixtureText("durably saved")
        local.refreshDirtyState()
        manager.close(firstProject)
        try await waitForFileTabState { !manager.projects.contains(where: { $0 === firstProject }) }
        XCTAssertEqual(try String(contentsOf: firstURL, encoding: .utf8), "durably saved")

        manager.addLocalFolders([root])
        let failingProject = try XCTUnwrap(manager.selectedProject)
        let activeRoot = root.appendingPathComponent("still-open", isDirectory: true)
        try FileManager.default.createDirectory(at: activeRoot, withIntermediateDirectories: true)
        manager.addLocalFolders([activeRoot])
        let activeProject = try XCTUnwrap(manager.selectedProject)
        let remotePath = root.appendingPathComponent("remote.txt")
        try "local sentinel".write(to: remotePath, atomically: true, encoding: .utf8)
        let backend = EditorWorkspaceFixture(path: remotePath.path, contents: Data("old".utf8))
        let remote = FileTab(path: remotePath.path, backend: backend,
                             workspaceIdentity: "ssh:fixture")
        try await remote.waitForText()
        failingProject.append(PaneTab(content: .file(remote)))
        remote.replaceFixtureText("draft not yet persisted")
        remote.refreshDirtyState()
        manager.close(failingProject)
        try await waitForFileTabState { await backend.writingPath == remotePath.path }
        await backend.finishWrite(failing: true)
        try await waitForFileTabState { remote.saveError != nil }
        XCTAssertTrue(manager.projects.contains(where: { $0 === failingProject }))
        XCTAssertTrue(manager.projects.contains(where: { $0 === activeProject }))
        XCTAssertEqual(manager.selectedProjectID, activeProject.id,
                       "A failed background project close cannot switch the active project")
        XCTAssertTrue(remote.isDirty)
        XCTAssertEqual(try String(contentsOf: remotePath, encoding: .utf8), "local sentinel")

        XCTAssertTrue(self.workspaceApplication.hasUnsavedEditors)
        let exitAttempt = Task { await self.workspaceApplication.saveBeforeTermination() }
        try await waitForFileTabState { await backend.writingPath == remotePath.path }
        await backend.finishWrite(failing: true)
        let shouldExit = await exitAttempt.value
        XCTAssertFalse(shouldExit, "A failed auto-save must veto application termination")
        XCTAssertTrue(remote.isDirty)
    }

    func testBatchCloseSavesOriginallyCleanTabEditedDuringAnotherTabWrite() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let project = Project(customDirectory: root.path, layout: .init())
        let remotePath = root.appendingPathComponent("blocked-remote.txt").path
        let backend = EditorWorkspaceFixture(path: remotePath, contents: Data("remote original".utf8))
        let remote = FileTab(path: remotePath, backend: backend, workspaceIdentity: "ssh:fixture")
        try await remote.waitForText()
        let localURL = root.appendingPathComponent("newly-edited.txt")
        try "local original".write(to: localURL, atomically: true, encoding: .utf8)
        let local = FileTab(path: localURL.path, backend: LocalWorkspaceBackend.shared,
                            workspaceIdentity: nil)
        try await local.waitForText()
        project.append(PaneTab(content: .file(remote)))
        project.append(PaneTab(content: .file(local)))
        remote.replaceFixtureText("remote saved")
        remote.refreshDirtyState()
        project.closePanels(project.tabs.map { .tab($0.id) })
        try await waitForFileTabState { await backend.writingPath == remotePath }

        local.replaceFixtureText("new draft before close finishes")
        local.refreshDirtyState()
        await backend.finishWrite()
        try await waitForFileTabState { project.tabs.isEmpty }

        XCTAssertFalse(local.isDirty)
        XCTAssertEqual(try String(contentsOf: localURL, encoding: .utf8),
                       "new draft before close finishes")
        let persistedRemote = await backend.data(at: remotePath)
        XCTAssertEqual(persistedRemote, Data("remote saved".utf8))
    }

    func testProjectCloseKeepsNewDraftCreatedInAnotherTabDuringPendingSave() async throws {
        let previous = SessionStore.load()
        let previousHistory = TerminalHistoryStore.load()
        defer { SessionStore.save(previous); TerminalHistoryStore.save(previousHistory) }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let manager = self.workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        manager.addLocalFolders([root])
        let project = try XCTUnwrap(manager.selectedProject)
        let remotePath = root.appendingPathComponent("blocked-remote.txt").path
        let backend = EditorWorkspaceFixture(path: remotePath, contents: Data("original".utf8))
        let remote = FileTab(path: remotePath, backend: backend, workspaceIdentity: "ssh:fixture")
        try await remote.waitForText()
        let localURL = root.appendingPathComponent("newly-edited.txt")
        try "local original".write(to: localURL, atomically: true, encoding: .utf8)
        let local = FileTab(path: localURL.path, backend: LocalWorkspaceBackend.shared,
                            workspaceIdentity: nil)
        try await local.waitForText()
        project.append(PaneTab(content: .file(remote)))
        project.append(PaneTab(content: .file(local)))
        remote.replaceFixtureText("remote saved")
        remote.refreshDirtyState()
        manager.close(project)
        try await waitForFileTabState { await backend.writingPath == remotePath }

        local.replaceFixtureText("new draft while remote save is pending")
        local.refreshDirtyState()
        XCTAssertTrue(local.isDirty)
        await backend.finishWrite()
        try await waitForFileTabState { !remote.isDirty }
        for _ in 0..<5 { await Task.yield() }

        XCTAssertTrue(manager.projects.contains { $0 === project },
                      "A new draft in another tab must not disappear during project close")
        XCTAssertTrue(local.isDirty)
        XCTAssertEqual(local.text, "new draft while remote save is pending")
        XCTAssertEqual(try String(contentsOf: localURL, encoding: .utf8), "local original")
        let persistedRemote = await backend.data(at: remotePath)
        XCTAssertEqual(persistedRemote, Data("remote saved".utf8))
        XCTAssertFalse(remote.autoSaveSuspendedForClose)

        // Retrying close should persist the new draft rather than strand it.
        manager.close(project)
        try await waitForFileTabState { !manager.projects.contains(where: { $0 === project }) }
        XCTAssertEqual(try String(contentsOf: localURL, encoding: .utf8),
                       "new draft while remote save is pending")
    }

    func testCleanEncodingWriteCannotBeSkippedByAnyCloseRoute() async throws {
        enum CloseRoute: CaseIterable { case tab, batch, project, window, application }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let expected = try XCTUnwrap(TextFileEncoding.utf8BOM.encoded("original"))

        for route in CloseRoute.allCases {
            let manager = workspaceApplication.makeWindow()
            defer { manager.windowClosed() }
            manager.addLocalFolders([root])
            let project = try XCTUnwrap(manager.selectedProject)
            let path = root.appendingPathComponent(UUID().uuidString + ".txt").path
            let backend = EditorWorkspaceFixture(path: path, contents: Data("original".utf8))
            let file = FileTab(path: path, backend: backend, workspaceIdentity: nil)
            try await file.waitForText()
            let tab = PaneTab(content: .file(file))
            project.append(tab)

            let writing = Task { await file.save(as: .utf8BOM) }
            try await waitForFileTabState { await backend.writingPath == path }
            XCTAssertFalse(file.isDirty, "Encoding-only save must keep the text clean")
            XCTAssertTrue(file.isSaving)
            XCTAssertTrue(manager.hasUnsavedEditorsInWindow,
                          "An active write must protect its window even without text edits")
            XCTAssertTrue(workspaceApplication.hasUnsavedEditors,
                          "An active write must protect application termination")

            let closing: Task<Bool, Never>?
            switch route {
            case .tab:
                project.close(tab)
                XCTAssertTrue(project.tabs.contains { $0 === tab },
                              "Single-tab close must not retire an active writer")
                closing = nil
            case .batch:
                project.closePanels([.tab(tab.id)])
                XCTAssertTrue(project.tabs.contains { $0 === tab },
                              "Batch close must not retire an active writer")
                closing = nil
            case .project:
                manager.close(project)
                XCTAssertTrue(manager.projects.contains { $0 === project },
                              "Project close must not retire an active writer")
                closing = nil
            case .window:
                closing = Task { await manager.saveBeforeWindowClose() }
            case .application:
                closing = Task { await workspaceApplication.saveBeforeTermination() }
            }

            await backend.finishWrite()
            await writing.value
            if let closing {
                let approved = await closing.value
                XCTAssertTrue(approved, "A completed successful write must permit close")
            } else if route == .project {
                try await waitForFileTabState { !manager.projects.contains { $0 === project } }
            } else {
                try await waitForFileTabState { project.tabs.isEmpty }
            }
            let persisted = await backend.data(at: path)
            XCTAssertEqual(persisted, expected)
        }
    }

    func testFailedCleanEncodingWriteVetoesAllCloseRoutes() async throws {
        enum CloseRoute: CaseIterable { case tab, batch, project, window, application }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        for route in CloseRoute.allCases {
            let manager = workspaceApplication.makeWindow()
            defer { manager.windowClosed() }
            manager.addLocalFolders([root])
            let project = try XCTUnwrap(manager.selectedProject)
            let path = root.appendingPathComponent(UUID().uuidString + ".txt").path
            let original = Data("original".utf8)
            let backend = EditorWorkspaceFixture(path: path, contents: original)
            let file = FileTab(path: path, backend: backend, workspaceIdentity: nil)
            try await file.waitForText()
            let tab = PaneTab(content: .file(file))
            project.append(tab)

            let writing = Task { await file.save(as: .utf8BOM) }
            try await waitForFileTabState { await backend.writingPath == path }
            XCTAssertTrue(file.isSaving)
            XCTAssertFalse(file.isDirty)

            let closing: Task<Bool, Never>?
            var closeStarted = false
            switch route {
            case .tab:
                project.close(tab)
                closing = nil
            case .batch:
                project.closePanels([.tab(tab.id)])
                closing = nil
            case .project:
                manager.close(project)
                closing = nil
            case .window:
                closing = Task {
                    closeStarted = true
                    return await manager.saveBeforeWindowClose()
                }
            case .application:
                closing = Task {
                    closeStarted = true
                    return await workspaceApplication.saveBeforeTermination()
                }
            }
            if closing != nil {
                try await waitForFileTabState { closeStarted }
            } else {
                XCTAssertTrue(project.tabs.contains { $0 === tab },
                              "An active writer must remain open while its close is pending")
                XCTAssertTrue(manager.projects.contains { $0 === project })
            }

            // Complete the write immediately, even if a close Task has not been scheduled yet.
            await backend.finishWrite(failing: true)
            await writing.value
            if let closing {
                let mayClose = await closing.value
                XCTAssertFalse(mayClose, "A failed encoding write must veto this close attempt")
            } else {
                try await waitForFileTabState { !file.autoSaveSuspendedForClose }
            }

            XCTAssertTrue(manager.projects.contains { $0 === project },
                          "A failed encoding write must preserve its project")
            XCTAssertTrue(project.tabs.contains { $0 === tab },
                          "A failed encoding write must preserve the file tab")
            XCTAssertFalse(file.isDirty)
            XCTAssertNotNil(file.saveError)
            let persisted = await backend.data(at: path)
            XCTAssertEqual(persisted, original)
        }
    }

    func testFailedEncodingConversionStillProtectsASecondCloseAttempt() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let manager = workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        manager.addLocalFolders([root])
        let project = try XCTUnwrap(manager.selectedProject)
        let path = root.appendingPathComponent("failed-encoding.txt").path
        let original = Data("original".utf8)
        let backend = EditorWorkspaceFixture(path: path, contents: original)
        let file = FileTab(path: path, backend: backend, workspaceIdentity: nil)
        try await file.waitForText()
        project.append(PaneTab(content: .file(file)))

        let writing = Task { await file.save(as: .utf8BOM) }
        try await waitForFileTabState { await backend.writingPath == path }
        await backend.finishWrite(failing: true)
        await writing.value
        XCTAssertFalse(file.isDirty)
        XCTAssertFalse(file.isSaving)
        XCTAssertNotNil(file.saveError)

        XCTAssertTrue(project.tabs[0].content.hasUnresolvedSave,
                      "A failed encoding conversion still represents an unresolved save intent")
        XCTAssertTrue(manager.hasUnsavedEditorsInWindow)
        XCTAssertTrue(workspaceApplication.hasUnsavedEditors)
        let mayClose = await manager.saveBeforeWindowClose()
        XCTAssertFalse(mayClose, "Retrying window close cannot discard the failed conversion")
        let mayQuit = await workspaceApplication.saveBeforeTermination()
        XCTAssertFalse(mayQuit, "Retrying Quit cannot silently discard the failed conversion")

        manager.close(project)
        for _ in 0..<10 { await Task.yield() }
        XCTAssertTrue(manager.projects.contains { $0 === project })
        XCTAssertTrue(project.tabs.contains { $0.content.id == file.id })
        let persisted = await backend.data(at: path)
        XCTAssertEqual(persisted, original)
    }

    func testWindowCloseDetectsEncodingFailureAfterAnotherTabFinishesSaving() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let manager = workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        manager.addLocalFolders([root])
        let project = try XCTUnwrap(manager.selectedProject)

        let firstPath = root.appendingPathComponent("first.txt").path
        let firstBackend = EditorWorkspaceFixture(path: firstPath, contents: Data("first original".utf8))
        let first = FileTab(path: firstPath, backend: firstBackend, workspaceIdentity: nil)
        try await first.waitForText()
        project.append(PaneTab(content: .file(first)))
        first.replaceFixtureText("first saved")
        first.refreshDirtyState()

        let secondPath = root.appendingPathComponent("encoding.txt").path
        let original = Data("second original".utf8)
        let secondBackend = EditorWorkspaceFixture(path: secondPath, contents: original)
        let second = FileTab(path: secondPath, backend: secondBackend, workspaceIdentity: nil)
        try await second.waitForText()
        project.append(PaneTab(content: .file(second)))
        let encoding = Task { await second.save(as: .utf8BOM) }
        try await waitForFileTabState { await secondBackend.writingPath == secondPath }

        let closing = Task { await manager.saveBeforeWindowClose() }
        try await waitForFileTabState { await firstBackend.writingPath == firstPath }
        await secondBackend.finishWrite(failing: true)
        await encoding.value
        XCTAssertNotNil(second.saveError)
        XCTAssertFalse(second.isDirty)
        await firstBackend.finishWrite()
        let mayClose = await closing.value

        XCTAssertFalse(mayClose, "Close must remember an encoding write pending at the start")
        XCTAssertTrue(project.tabs.contains { $0.content.id == second.id })
        let firstStored = await firstBackend.data(at: firstPath)
        let secondStored = await secondBackend.data(at: secondPath)
        XCTAssertEqual(firstStored, Data("first saved".utf8))
        XCTAssertEqual(secondStored, original)
    }

    func testApplicationTerminationDetectsEncodingFailureInLaterWindow() async throws {
        let previous = SessionStore.load()
        let previousHistory = TerminalHistoryStore.load()
        defer { SessionStore.save(previous); TerminalHistoryStore.save(previousHistory) }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let firstWindow = workspaceApplication.makeWindow()
        let secondWindow = workspaceApplication.makeWindow()
        defer { firstWindow.windowClosed(); secondWindow.windowClosed() }
        firstWindow.addLocalFolders([root])
        secondWindow.addLocalFolders([root])
        let firstProject = try XCTUnwrap(firstWindow.selectedProject)
        let secondProject = try XCTUnwrap(secondWindow.selectedProject)

        let firstPath = root.appendingPathComponent("blocking.txt").path
        let firstBackend = EditorWorkspaceFixture(path: firstPath, contents: Data("old first".utf8))
        let first = FileTab(path: firstPath, backend: firstBackend, workspaceIdentity: nil)
        try await first.waitForText()
        firstProject.append(PaneTab(content: .file(first)))
        first.replaceFixtureText("new first")
        first.refreshDirtyState()

        let secondPath = root.appendingPathComponent("conversion.txt").path
        let original = Data("old encoding".utf8)
        let secondBackend = EditorWorkspaceFixture(path: secondPath, contents: original)
        let second = FileTab(path: secondPath, backend: secondBackend, workspaceIdentity: nil)
        try await second.waitForText()
        secondProject.append(PaneTab(content: .file(second)))
        let encoding = Task { await second.save(as: .utf8BOM) }
        try await waitForFileTabState { await secondBackend.writingPath == secondPath }

        let terminating = Task { await workspaceApplication.saveBeforeTermination() }
        try await waitForFileTabState { await firstBackend.writingPath == firstPath }
        await secondBackend.finishWrite(failing: true)
        await encoding.value
        XCTAssertFalse(second.isDirty)
        XCTAssertNotNil(second.saveError)
        await firstBackend.finishWrite()
        let mayQuit = await terminating.value

        XCTAssertFalse(mayQuit, "An earlier window save must not hide a failed encoding write elsewhere")
        XCTAssertTrue(secondProject.tabs.contains { $0.content.id == second.id })
        let firstStored = await firstBackend.data(at: firstPath)
        let secondStored = await secondBackend.data(at: secondPath)
        XCTAssertEqual(firstStored, Data("new first".utf8))
        XCTAssertEqual(secondStored, original)
    }

    func testWindowCloseVetoesNewDraftCreatedInAnotherTabDuringPendingSave() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let manager = self.workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        manager.addLocalFolders([root])
        let project = try XCTUnwrap(manager.selectedProject)
        let remotePath = root.appendingPathComponent("blocked-remote.txt").path
        let backend = EditorWorkspaceFixture(path: remotePath, contents: Data("original".utf8))
        let remote = FileTab(path: remotePath, backend: backend, workspaceIdentity: "ssh:fixture")
        try await remote.waitForText()
        let localURL = root.appendingPathComponent("newly-edited.txt")
        try "local original".write(to: localURL, atomically: true, encoding: .utf8)
        let local = FileTab(path: localURL.path, backend: LocalWorkspaceBackend.shared,
                            workspaceIdentity: nil)
        try await local.waitForText()
        // The clean tab is visited before the pending remote write. It can
        // become dirty after the close flow has already skipped it.
        project.append(PaneTab(content: .file(local)))
        project.append(PaneTab(content: .file(remote)))
        remote.replaceFixtureText("remote saved")
        remote.refreshDirtyState()
        let closing = Task { await manager.saveBeforeWindowClose() }
        try await waitForFileTabState { await backend.writingPath == remotePath }

        local.replaceFixtureText("new draft while window close is pending")
        local.refreshDirtyState()
        await backend.finishWrite()
        let mayClose = await closing.value

        XCTAssertFalse(mayClose, "A new draft must veto window closure until it is saved")
        XCTAssertTrue(manager.projects.contains { $0 === project })
        XCTAssertTrue(local.isDirty)
        XCTAssertEqual(local.text, "new draft while window close is pending")
        XCTAssertEqual(try String(contentsOf: localURL, encoding: .utf8), "local original")
        let persistedRemote = await backend.data(at: remotePath)
        XCTAssertEqual(persistedRemote, Data("remote saved".utf8))

        let mayCloseOnRetry = await manager.saveBeforeWindowClose()
        XCTAssertTrue(mayCloseOnRetry,
                      "A second close must successfully save the newly edited tab")
        XCTAssertEqual(try String(contentsOf: localURL, encoding: .utf8),
                       "new draft while window close is pending")
    }

    func testApplicationTerminationRechecksEarlierWindowAfterAnotherWindowSave() async throws {
        let previous = SessionStore.load()
        let previousHistory = TerminalHistoryStore.load()
        defer { SessionStore.save(previous); TerminalHistoryStore.save(previousHistory) }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let first = self.workspaceApplication.makeWindow()
        let second = self.workspaceApplication.makeWindow()
        defer { first.windowClosed(); second.windowClosed() }
        first.addLocalFolders([root])
        second.addLocalFolders([root])
        let firstProject = try XCTUnwrap(first.selectedProject)
        let secondProject = try XCTUnwrap(second.selectedProject)

        let localURL = root.appendingPathComponent("earlier-window.txt")
        try "original".write(to: localURL, atomically: true, encoding: .utf8)
        let local = FileTab(path: localURL.path, backend: LocalWorkspaceBackend.shared,
                            workspaceIdentity: nil)
        try await local.waitForText()
        firstProject.append(PaneTab(content: .file(local)))
        let remotePath = root.appendingPathComponent("later-window.txt").path
        let backend = EditorWorkspaceFixture(path: remotePath, contents: Data("remote original".utf8))
        let remote = FileTab(path: remotePath, backend: backend, workspaceIdentity: "ssh:fixture")
        try await remote.waitForText()
        secondProject.append(PaneTab(content: .file(remote)))
        remote.replaceFixtureText("remote saved")
        remote.refreshDirtyState()

        let terminating = Task { await self.workspaceApplication.saveBeforeTermination() }
        try await waitForFileTabState { await backend.writingPath == remotePath }
        local.replaceFixtureText("new draft in the already checked window")
        local.refreshDirtyState()
        await backend.finishWrite()
        let mayQuit = await terminating.value

        XCTAssertFalse(mayQuit, "Quit must recheck other windows edited during a pending save")
        XCTAssertTrue(local.isDirty)
        XCTAssertEqual(local.text, "new draft in the already checked window")
        XCTAssertEqual(try String(contentsOf: localURL, encoding: .utf8), "original")
        let persistedRemote = await backend.data(at: remotePath)
        XCTAssertEqual(persistedRemote, Data("remote saved".utf8))

        let retryMayQuit = await self.workspaceApplication.saveBeforeTermination()
        XCTAssertTrue(retryMayQuit, "The next quit must save drafts in all windows")
        XCTAssertEqual(try String(contentsOf: localURL, encoding: .utf8),
                       "new draft in the already checked window")
    }

    func testCommandCloseDuringSourceLoadKeepsAnotherTabUsableAndRejectsLatePublication() async throws {
        let previous = SessionStore.load(), history = TerminalHistoryStore.load()
        defer { SessionStore.save(previous); TerminalHistoryStore.save(history) }
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let manager = workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        manager.addLocalFolders([root])
        let project = try XCTUnwrap(manager.selectedProject)
        let normalURL = root.appending(path: "sibling.txt")
        try Data("editable".utf8).write(to: normalURL)
        let normal = FileTab(path: normalURL.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        try await normal.waitForText()
        let sibling = PaneTab(content: .file(normal))
        project.append(sibling)
        let path = root.appending(path: "pending.csv").path
        let current = Data("name,value\r\nfresh,42\r\n".utf8)
        let backend = EditorWorkspaceFixture(path: path, contents: current)
        await backend.pauseOneRead()
        let pending = FileTab(path: path, backend: backend, workspaceIdentity: "ssh:fixture")
        let closing = PaneTab(content: .file(pending))
        project.append(closing)
        let staleLoad = Task { try await pending.waitForText() }
        try await waitForFileTabState { await backend.readingPath == path }
        project.setFilePreviewMode(.source, for: closing)
        XCTAssertEqual(project.filePreviewMode(for: closing), .source)
        manager.closeActivePanelOrWindow()
        try await waitForFileTabState { !project.tabs.contains { $0 === closing } }
        XCTAssertTrue(project.focusedTab === sibling)
        let stillReading = await backend.pendingReadCount
        XCTAssertEqual(stillReading, 1, "Close and sibling edit must work before the backend returns")
        normal.replaceFixtureText("edited while another read is held")
        await normal.save()
        XCTAssertEqual(try String(contentsOf: normalURL, encoding: .utf8), normal.text)
        let reopened = FileTab(path: path, backend: backend, workspaceIdentity: "ssh:fixture")
        let replacement = PaneTab(content: .file(reopened))
        project.append(replacement)
        try await reopened.waitForText()
        await backend.finishRead(with: Data("stale snapshot from the closed tab".utf8))
        do { try await staleLoad.value; XCTFail("Closed file must reject the old read") } catch {}
        XCTAssertNil(pending.nativeDocument)
        XCTAssertTrue(project.focusedTab === replacement)
        XCTAssertEqual(Data(reopened.text.utf8), current)
        XCTAssertFalse(reopened.isDirty)
    }

    func testProjectTabSwitchAndCloseAutomaticallySaveBeforeRemoving() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("autosave.txt")
        try "original".write(to: url, atomically: true, encoding: .utf8)
        let file = FileTab(path: url.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        try await file.waitForText()
        let project = Project(customDirectory: root.path, layout: .init())
        let filePane = PaneTab(content: .file(file))
        project.append(filePane)

        file.replaceFixtureText("saved when selecting the browser")
        file.refreshDirtyState()
        project.append(PaneTab(content: .browser(BrowserTab(initialFocus: .none))))
        try await waitForFileTabState { !file.isDirty }
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "saved when selecting the browser")

        file.replaceFixtureText("saved when closing the file")
        file.refreshDirtyState()
        project.close(filePane)
        try await waitForFileTabState { !project.tabs.contains(where: { $0.id == filePane.id }) }
        XCTAssertFalse(file.isDirty)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "saved when closing the file")
    }

    func testAnnotationSaveQueuesLaterDraftAndKeepsFailedRevision() async throws {
        let path = "/fixture/\(UUID().uuidString).png"
        let context = try XCTUnwrap(CGContext(data: nil, width: 120, height: 100,
            bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let bytes = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(
            bytes, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        let original = bytes as Data
        let version = WorkspaceFileVersion(data: original)
        let size = CGSize(width: 120, height: 100)
        let sidecar = ImageAnnotationSidecar.path(for: path)
        let backend = EditorWorkspaceFixture(path: path, contents: original, reportsRegularFiles: true)
        let initial = try await ImageAnnotationSidecar.encode(.init(), version: version, size: size)
        await backend.replace(path: sidecar, with: initial)
        let file = FileTab(path: path, backend: backend, workspaceIdentity: "ssh:fixture")
        file.loadIfNeeded()
        defer { file.retireContent() }
        try await waitForFileTabState { file.imageAnnotations != nil }
        let document = try XCTUnwrap(file.imageAnnotations)
        document.begin()
        document.tool = .rectangle
        document.commitGesture(from: CGPoint(x: 10, y: 10), to: CGPoint(x: 30, y: 30))
        let first = document.state
        file.autoSaveOnFocusLoss()
        try await waitForFileTabState { await backend.writingPath == sidecar }
        document.commitGesture(from: CGPoint(x: 40, y: 40), to: CGPoint(x: 70, y: 70))
        let second = document.state
        file.autoSaveOnFocusLoss()
        await backend.finishWrite(transportTimedOut: true)
        try await waitForFileTabState { document.savedState == first && file.isSaving }
        XCTAssertNil(file.saveError, "Lost acknowledgement must reconcile the actual published revision")
        XCTAssertTrue(file.isDirty)
        let persistedFirst = await backend.data(at: sidecar)
        XCTAssertEqual(try ImageAnnotationSidecar.decode(try XCTUnwrap(persistedFirst),
                                                        version: version, size: size), first)
        try await waitForFileTabState { await backend.writingPath == sidecar }
        await backend.finishWrite()
        try await waitForFileTabState { !file.isSaving }
        XCTAssertFalse(file.isDirty)
        XCTAssertEqual(document.savedState, second)
        let persistedSecond = await backend.data(at: sidecar)
        document.commitGesture(from: CGPoint(x: 4, y: 60), to: CGPoint(x: 20, y: 90))
        let unsaved = document.state
        file.autoSaveOnFocusLoss()
        try await waitForFileTabState { await backend.writingPath == sidecar }
        await backend.finishWrite(failing: true, transportTimedOut: true)
        try await waitForFileTabState { !file.isSaving }
        XCTAssertTrue(file.isDirty)
        XCTAssertNotNil(file.saveError)
        XCTAssertEqual(document.state, unsaved)
        XCTAssertEqual(document.savedState, second)
        let retained = await backend.data(at: sidecar)
        let untouched = await backend.data(at: path)
        XCTAssertEqual(retained, persistedSecond)
        XCTAssertEqual(untouched, original)

        // Disconnect after a successful publication and make read-back over
        // the old channel fail too. Reconnect to the same machine and preserve
        // the newer edits while accepting only the exact published snapshot.
        file.autoSaveOnFocusLoss()
        try await waitForFileTabState { await backend.writingPath == sidecar }
        await backend.pauseOneRead()
        file.rebindWorkspace(to: nil)
        await backend.finishWrite(transportTimedOut: true)
        try await waitForFileTabState { await backend.readingPath == sidecar }
        let remotePublished = await backend.data(at: sidecar)
        await backend.finishRead()
        try await waitForFileTabState { !file.isSaving }
        XCTAssertTrue(file.isDirty)
        let live = EditorWorkspaceFixture(path: path, contents: original, reportsRegularFiles: true)
        await live.replace(path: sidecar, with: try XCTUnwrap(remotePublished))
        file.rebindWorkspace(to: live)
        XCTAssertTrue(file.isDirty)
        document.commitGesture(from: CGPoint(x: 75, y: 70), to: CGPoint(x: 110, y: 95))
        let later = document.state
        file.autoSaveOnFocusLoss()
        try await waitForFileTabState { await live.writingPath == sidecar }
        XCTAssertEqual(document.savedState, unsaved)
        XCTAssertTrue(file.isDirty)
        await live.finishWrite()
        try await waitForFileTabState { !file.isSaving }
        XCTAssertEqual(document.savedState, later)
        XCTAssertFalse(file.isDirty)
        XCTAssertNil(file.saveError)
        let storedLater = await live.data(at: sidecar)
        XCTAssertEqual(try ImageAnnotationSidecar.decode(try XCTUnwrap(storedLater),
                                                        version: version, size: size), later)

        // Undoing an in-flight draft to the old baseline cannot make the
        // document clean while publication is unresolved.
        document.commitGesture(from: CGPoint(x: 2, y: 2), to: CGPoint(x: 12, y: 12))
        let inFlight = document.state
        file.autoSaveOnFocusLoss()
        try await waitForFileTabState { await live.writingPath == sidecar }
        document.undoManager.undo()
        XCTAssertEqual(document.state, later)
        XCTAssertTrue(file.isDirty)
        await live.finishWrite(transportTimedOut: true)
        try await waitForFileTabState { !file.isSaving }
        XCTAssertEqual(document.savedState, inFlight)
        XCTAssertTrue(file.isDirty)
        file.autoSaveOnFocusLoss()
        try await waitForFileTabState { await live.writingPath == sidecar }
        await live.finishWrite()
        try await waitForFileTabState { !file.isSaving }
        XCTAssertEqual(document.savedState, later)
        XCTAssertFalse(file.isDirty)

        // The transport can also disappear after publication while another
        // writer replaces the original image. Exact sidecar read-back alone
        // must not mark an annotation for the obsolete source as saved.
        document.commitGesture(from: CGPoint(x: 80, y: 10), to: CGPoint(x: 110, y: 35))
        let finalDraft = document.state
        file.autoSaveOnFocusLoss()
        try await waitForFileTabState { await live.writingPath == sidecar }
        await live.pauseOneRead()
        await live.finishWrite(transportTimedOut: true)
        try await waitForFileTabState { await live.readingPath == sidecar }
        let published = await live.data(at: sidecar)
        await live.replace(path: path, with: Data(repeating: 0xA5, count: original.count))
        await live.finishRead(with: published)
        try await waitForFileTabState { !file.isSaving }
        XCTAssertTrue(file.isDirty)
        XCTAssertNotNil(file.saveError)
        XCTAssertEqual(document.savedState, later)
        XCTAssertEqual(document.state, finalDraft)
    }

    func testGridByteProofTracksAcceptedBaselineWithoutReplacingUnchangedText() async throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".csv")
        defer { try? FileManager.default.removeItem(at: path) }
        let source = "Name,Value\r\nItem,old\n"
        let plain = Data(source.utf8)
        let bom = try XCTUnwrap(TextFileEncoding.utf8BOM.encoded(source))
        try bom.write(to: path)
        let file = FileTab(path: path.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        defer { file.retireContent() }
        file.reopen(using: .utf8)
        try await file.waitForText()
        XCTAssertEqual(file.text, source)
        XCTAssertEqual(file.fileEncoding, .utf8)
        let loaded = try await file.delimitedSnapshot()
        let snapshot = try XCTUnwrap(loaded)
        let storage = file.nativeTextStorage
        XCTAssertFalse(file.canEditDelimited(snapshot), "An explicit decode that strips a BOM cannot prove byte equality")
        XCTAssertEqual(try Data(contentsOf: path), bom)

        try plain.write(to: path, options: .atomic)
        file.reloadFromDiskIfClean()
        try await waitForFileTabState { file.savedTextPreservesOriginalBytes }
        XCTAssertTrue(file.canEditDelimited(snapshot))
        XCTAssertTrue(file.nativeTextStorage === storage)
        try bom.write(to: path, options: .atomic)
        file.reloadFromDiskIfClean()
        try await waitForFileTabState { !file.savedTextPreservesOriginalBytes }
        XCTAssertFalse(file.canEditDelimited(snapshot))
        XCTAssertTrue(file.nativeTextStorage === storage)

        await file.save(as: .utf16LEBOM)
        XCTAssertNil(file.saveError)
        XCTAssertTrue(file.canEditDelimited(snapshot))
        XCTAssertEqual(try Data(contentsOf: path), TextFileEncoding.utf16LEBOM.encoded(source))
        XCTAssertTrue(file.nativeTextStorage === storage)
    }

    func testCSVPreviewMenuWaitsForCompositionAndAcceptedGridInput() async throws {
        let path = "/fixture/preview-menu.csv"
        let backend = EditorWorkspaceFixture(path: path, contents: Data("Name,Value\nItem,old\n".utf8))
        let file = FileTab(path: path, backend: backend, workspaceIdentity: nil)
        let project = Project(customDirectory: "/fixture", layout: .init())
        let tab = PaneTab(content: .file(file))
        project.append(tab)
        try await file.waitForText()
        defer { file.retireContent() }

        let loaded = try await file.delimitedSnapshot()
        let snapshot = try XCTUnwrap(loaded)
        let grid = DelimitedGrid()
        grid.file = file
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 500, height: 260),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = grid
        window.orderBack(nil)
        defer { grid.detach(); window.close() }
        let presentation = try await DelimitedTablePresentation.evaluate(
            source: snapshot.source, index: snapshot.index, configuration: file.delimitedTable.configuration
        )
        await grid.install(snapshot, presentation: presentation)?.value
        grid.layoutSubtreeIfNeeded()
        grid.table.onEdit(.init(row: 0, column: 1))
        let editor = try XCTUnwrap(grid.activeEditor)
        editor.setMarkedText("n", selectedRange: NSRange(location: 1, length: 0),
                             replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
        XCTAssertTrue(editor.hasMarkedText())
        XCTAssertEqual(project.filePreviewToggle(for: tab)?.mode, .source)
        XCTAssertFalse(project.filePreviewToggle(for: tab)?.canToggle ?? true)
        project.toggleFilePreview(for: tab)
        XCTAssertTrue(file.showsFilePreview)
        XCTAssertTrue(editor.hasMarkedText())

        editor.insertText("new", replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
        XCTAssertTrue(project.filePreviewToggle(for: tab)?.canToggle == true,
                      "Plain, finishable editing retains the existing command")
        grid.finishEditing()
        let accepted = try XCTUnwrap(file.delimitedEditTask)
        XCTAssertFalse(project.filePreviewToggle(for: tab)?.canShowSideBySide ?? true)
        project.showFilePreviewSideBySide(for: tab)
        XCTAssertEqual(project.filePreviewMode(for: tab), .preview)
        let applied = await accepted.value
        XCTAssertTrue(applied)
        XCTAssertTrue(project.filePreviewToggle(for: tab)?.canToggle == true)
        XCTAssertEqual(file.text, "Name,Value\nItem,new\n")
    }

    func testBrowsingDoesNotRetireSourceEditorDuringNativeComposition() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("First.txt")
        let other = root.appendingPathComponent("Other.txt")
        let original = "before 👋after\r\n"
        try Data(original.utf8).write(to: path)
        try Data("separate".utf8).write(to: other)
        let project = Project(customDirectory: root.path, layout: .init())
        defer { project.terminateAll() }
        project.browseFile(path.path)
        let tab = try XCTUnwrap(project.selectedTab)
        guard case .file(let file) = tab.content else { return XCTFail("Expected a file") }
        project.selectTab(tab.id)
        try await file.waitForText()
        let host = NSHostingView(rootView: SourceTextEditor(file: file,
            font: .monospacedSystemFont(ofSize: 13, weight: .regular),
            palette: .theme(dark: false), wrapLines: false, isFocused: false))
        let window = NSWindow(contentRect: CGRect(x: -2000, y: -2000, width: 500, height: 280),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        let editor = try XCTUnwrap((file.editorView as? NSScrollView)?.documentView as? NativeCodeTextView)
        editor.setSelectedRange((original as NSString).range(of: "after"))
        editor.setMarkedText("中文", selectedRange: NSRange(location: 2, length: 0), replacementRange: .notFound)
        XCTAssertTrue(editor.hasMarkedText())
        project.browseFile(other.path)
        XCTAssertTrue(project.tabs.contains { $0 === tab })
        XCTAssertTrue(editor.hasMarkedText(), "Browsing must not detach an unfinished source composition")
        await file.save()
        XCTAssertEqual(try Data(contentsOf: path), Data(original.utf8),
                       "Neither deactivation nor Save may publish provisional marked text")
        editor.insertText("完成", replacementRange: .notFound)
        XCTAssertEqual(file.text, "before 👋完成\r\n")
        await file.save()
        XCTAssertEqual(try Data(contentsOf: path), Data("before 👋完成\r\n".utf8))
    }

    func testBrowsingDoesNotDiscardAProvisionalCSVGridEdit() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("Browse.csv")
        let other = root.appendingPathComponent("Another.txt")
        let original = "Name,Value\nItem,old\n"
        try original.write(to: path, atomically: true, encoding: .utf8)
        try "separate".write(to: other, atomically: true, encoding: .utf8)
        let project = Project(customDirectory: root.path, layout: .init())
        defer { project.terminateAll() }
        project.browseFile(path.path)
        let tab = try XCTUnwrap(project.selectedTab)
        guard case .file(let file) = tab.content else { return XCTFail("Expected a file") }
        try await file.waitForText()
        let loaded = try await file.delimitedSnapshot()
        let snapshot = try XCTUnwrap(loaded)
        let grid = DelimitedGrid()
        grid.file = file
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 500, height: 260),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = grid
        window.orderBack(nil)
        defer { grid.detach(); window.close() }
        let presentation = try await DelimitedTablePresentation.evaluate(
            source: snapshot.source, index: snapshot.index, configuration: file.delimitedTable.configuration
        )
        await grid.install(snapshot, presentation: presentation)?.value
        grid.layoutSubtreeIfNeeded()
        grid.table.onEdit(.init(row: 0, column: 1))
        let editor = try XCTUnwrap(grid.activeEditor)
        editor.setMarkedText("n", selectedRange: NSRange(location: 1, length: 0),
                             replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
        XCTAssertFalse(file.isDirty, "The source bytes have not received this native cell draft yet")
        XCTAssertTrue(editor.hasMarkedText())
        project.browseFile(other.path)
        let next = try XCTUnwrap(project.selectedTab)
        XCTAssertTrue(project.tabs.contains { $0 === tab })
        XCTAssertEqual(project.dock.group(containing: .tab(tab.id))?.browsingTabID, next.id)
        XCTAssertTrue(editor.hasMarkedText(), "Browsing must not retire the grid's active input")
        editor.insertText("new", replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
        grid.finishEditing()
        let accepted = try XCTUnwrap(file.delimitedEditTask)
        let applied = await accepted.value
        XCTAssertTrue(applied)
        XCTAssertEqual(file.text, "Name,Value\nItem,new\n")
        XCTAssertEqual(try String(contentsOf: path, encoding: .utf8), original)
    }

    func testAcceptedCSVInputSurvivesDisconnectAndSameMachineReconnect() async throws {
        for committed in [false, true] {
            let path = "/fixture/\(UUID().uuidString).csv"
            let original = "Name,Value\r\nItem,old\n"
            let bytes = try XCTUnwrap(TextFileEncoding.utf8BOM.encoded(original))
            let backend = EditorWorkspaceFixture(path: path, contents: bytes)
            let file = FileTab(path: path, backend: backend, workspaceIdentity: "ssh:fixture")
            try await file.waitForText()
            defer { file.retireContent() }
            let loaded = try await file.delimitedSnapshot()
            let snapshot = try XCTUnwrap(loaded)
            let grid = DelimitedGrid()

            grid.file = file
            let presentation = try await DelimitedTablePresentation.evaluate(
                source: snapshot.source, index: snapshot.index, configuration: file.delimitedTable.configuration)
            let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 500, height: 260),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = grid
            window.orderBack(nil)
            defer { grid.detach(); window.close() }
            await grid.install(snapshot, presentation: presentation)?.value
            grid.layoutSubtreeIfNeeded()
            grid.table.onEdit(.init(row: 0, column: 1))
            let editor = try XCTUnwrap(grid.activeEditor)
            editor.insertText("中文,值", replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
            if committed { XCTAssertTrue(window.makeFirstResponder(grid.table)) }
            XCTAssertEqual(file.text, original)
            file.rebindWorkspace(to: nil)
            XCTAssertNil(grid.activeEditor, "Disconnect must end the native field editor before accepting more input")
            grid.detach()
            try await waitForFileTabState { !file.hasPendingDelimitedEdit }
            let expected = "Name,Value\r\nItem,\"中文,值\"\n"
            XCTAssertEqual(file.text, expected, "Already accepted input must survive a transport transition")
            XCTAssertTrue(file.isDirty)
            XCTAssertNotNil(file.readOnlyReason)
            let unchanged = await backend.data(at: path)
            XCTAssertEqual(unchanged, bytes)
            guard file.text == expected else { continue }
            let live = EditorWorkspaceFixture(path: path, contents: bytes)
            file.rebindWorkspace(to: live)
            let saving = Task { await file.save() }
            try await waitForFileTabState { await live.writingPath == path }
            await live.finishWrite()
            await saving.value
            let saved = await live.data(at: path)
            XCTAssertEqual(saved, TextFileEncoding.utf8BOM.encoded(expected))
            XCTAssertFalse(file.isDirty)
            XCTAssertNil(file.saveError)
            XCTAssertTrue(file.documentUndoManager.canUndo)
        }
    }

    func testAcceptedCSVEditSurvivesOverlappingEncodingPublication() async throws {
        try await checkAcceptedCSVEditOverlappingEncodingPublication(.utf16LEBOM)
    }

    func testAcceptedCSVEditSurvivesIncompatibleEncodingPublication() async throws {
        try await checkAcceptedCSVEditOverlappingEncodingPublication(.latin1)
    }

    private func checkAcceptedCSVEditOverlappingEncodingPublication(_ encoding: TextFileEncoding) async throws {
        let path = "/fixture/\(UUID().uuidString).csv"
        let original = "Name,Value\r\nItem,old\n"
        let initial = try XCTUnwrap(TextFileEncoding.utf8BOM.encoded(original))
        let backend = EditorWorkspaceFixture(path: path, contents: initial)
        let file = FileTab(path: path, backend: backend, workspaceIdentity: nil)
        defer { file.retireContent() }
        try await file.waitForText()
        file.autoSaveSuspendedForClose = true
        let storage = file.nativeTextStorage
        let loaded = try await file.delimitedSnapshot()
        let snapshot = try XCTUnwrap(loaded)

        // Pause the actual conditional publication, accept a wide grid paste,
        // then complete the conversion while the paste is being prepared.
        let converting = Task { await file.save(as: encoding) }
        try await waitForFileTabState { await backend.writingPath == path }
        let value = String(repeating: "x", count: 2 << 20) + ",中文"
        let origin = DelimitedTablePresentation.Cell(row: 0, column: 1)
        let selection = DelimitedTablePresentation.Cell(row: 1, column: 1)
        file.submitDelimitedEdit(.paste(value, rows: .consecutive(1..<2), origin: origin, columns: 2),
                                 using: snapshot, selecting: selection)
        try await waitForFileTabState { file.delimitedTable.pendingSelection == .cell(selection) }
        XCTAssertTrue(file.hasPendingDelimitedEdit)
        XCTAssertEqual(file.fileEncoding, .utf8BOM)
        XCTAssertTrue(file.text.utf16.elementsEqual(original.utf16))
        await backend.finishWrite()
        await converting.value
        try await waitForFileTabState { !file.hasPendingDelimitedEdit }

        let expected = "Name,Value\r\nItem,\"\(value)\"\n"
        let converted = await backend.data(at: path)
        XCTAssertEqual(converted, encoding.encoded(original))
        XCTAssertEqual(file.fileEncoding, encoding)
        XCTAssertNil(file.delimitedTable.editError)
        XCTAssertTrue(file.text.utf16.elementsEqual(expected.utf16),
                      "A valid accepted paste cannot disappear when the encoding baseline changes")
        XCTAssertTrue(file.isDirty)
        XCTAssertTrue(file.nativeTextStorage === storage)
        guard file.text.utf16.elementsEqual(expected.utf16) else { return }

        file.documentUndoManager.undo()
        XCTAssertTrue(file.text.utf16.elementsEqual(original.utf16))
        XCTAssertFalse(file.isDirty)
        file.documentUndoManager.redo()
        XCTAssertTrue(file.text.utf16.elementsEqual(expected.utf16))
        XCTAssertTrue(file.isDirty)
        let finalEncoding: TextFileEncoding
        if encoding == .latin1 {
            await file.save()
            XCTAssertNotNil(file.saveError)
            XCTAssertTrue(file.isDirty)
            XCTAssertTrue(file.text.utf16.elementsEqual(expected.utf16))
            let unchanged = await backend.data(at: path)
            XCTAssertEqual(unchanged, converted)
            finalEncoding = .utf8BOM
        } else {
            finalEncoding = encoding
        }
        let saving = Task { await file.save(as: finalEncoding == encoding ? nil : finalEncoding) }
        try await waitForFileTabState { await backend.writingPath == path }
        await backend.finishWrite()
        await saving.value
        let saved = await backend.data(at: path)
        XCTAssertTrue(saved == finalEncoding.encoded(expected))
        XCTAssertFalse(file.isDirty)
        XCTAssertNil(file.saveError)
    }

    func testCSVGridReconnectConfirmsPublishedRevisionBeforeSavingNewFields() async throws {
        let path = "/fixture/\(UUID().uuidString).csv"
        let original = "Name,Value\r\n中文,000\nOther,\"literal\""
        let initial = try XCTUnwrap(TextFileEncoding.utf8BOM.encoded(original))
        let backend = EditorWorkspaceFixture(path: path, contents: initial)
        let file = FileTab(path: path, backend: backend, workspaceIdentity: "ssh:fixture")
        defer { file.retireContent() }
        try await file.waitForText()
        XCTAssertEqual(file.fileEncoding, .utf8BOM)

        func edit(_ row: Int, _ value: String) async throws {
            let result = try await file.delimitedSnapshot()
            let snapshot = try XCTUnwrap(result)
            XCTAssertTrue(file.canEditDelimited(snapshot))
            try await requireDelimitedEdit(file, .cells([.init(row: row, column: 1): value]), using: snapshot)
        }
        try await edit(1, "111")
        let first = file.text
        let firstBytes = try XCTUnwrap(TextFileEncoding.utf8BOM.encoded(first))
        let saving = Task { await file.save() }
        try await waitForFileTabState { await backend.writingPath == path }
        file.rebindWorkspace(to: nil)
        await backend.finishWrite(transportTimedOut: true)
        await saving.value
        let published = await backend.data(at: path)
        XCTAssertEqual(published, firstBytes)
        XCTAssertTrue(file.isDirty)

        let live = EditorWorkspaceFixture(path: path, contents: firstBytes)
        file.rebindWorkspace(to: live)
        try await edit(2, "second,field")
        let latest = file.text
        let next = Task { await file.save() }
        try await waitForFileTabState { await live.writingPath == path }
        guard await live.writingPath == path else {
            await next.value
            return XCTFail("Reconnection must resolve the earlier publication before starting a new conditional write")
        }
        await live.finishWrite()
        await next.value
        XCTAssertFalse(file.isDirty)
        XCTAssertNil(file.saveError)
        let stored = await live.data(at: path)
        XCTAssertEqual(stored, TextFileEncoding.utf8BOM.encoded(latest))
        XCTAssertEqual(file.text, "Name,Value\r\n中文,111\nOther,\"second,field\"")

        // Undo while a different revision is in flight must not permit a clean
        // reload or lose the user's intention to restore the last saved bytes.
        try await edit(1, "222")
        let attempted = file.text
        let attempt = Task { await file.save() }
        try await waitForFileTabState { await live.writingPath == path }
        file.documentUndoManager.undo()
        XCTAssertEqual(file.text, latest)
        XCTAssertTrue(file.isDirty, "The unresolved publication may change the saved baseline")
        let readsBefore = await live.readCount
        file.reloadFromDiskIfClean()
        try await Task.sleep(for: .milliseconds(50))
        let readsAfter = await live.readCount
        XCTAssertEqual(readsAfter, readsBefore, "A clean reload must not replace an unresolved undo")
        await live.finishWrite(transportTimedOut: true)
        await attempt.value
        XCTAssertTrue(file.isDirty)
        XCTAssertEqual(file.text, latest)
        let attemptedBytes = await live.data(at: path)
        XCTAssertEqual(attemptedBytes, TextFileEncoding.utf8BOM.encoded(attempted))
        let revert = Task { await file.save() }
        try await waitForFileTabState { await live.writingPath == path }
        await live.finishWrite()
        await revert.value
        XCTAssertFalse(file.isDirty)
        let reverted = await live.data(at: path)
        XCTAssertEqual(reverted, TextFileEncoding.utf8BOM.encoded(latest))

        // The old channel may also fail before publishing. Only an exact
        // read of the old version permits another conditional submission.
        try await edit(1, "333")
        let retryDraft = file.text
        let lost = Task { await file.save() }
        try await waitForFileTabState { await live.writingPath == path }
        file.rebindWorkspace(to: nil)
        await live.finishWrite(failing: true, transportTimedOut: true)
        await lost.value
        let unchanged = EditorWorkspaceFixture(path: path, contents: try XCTUnwrap(reverted))
        file.rebindWorkspace(to: unchanged)
        let retry = Task { await file.save() }
        try await waitForFileTabState { await unchanged.writingPath == path }
        await unchanged.finishWrite()
        await retry.value
        XCTAssertFalse(file.isDirty)
        let retried = await unchanged.data(at: path)
        XCTAssertEqual(retried, TextFileEncoding.utf8BOM.encoded(retryDraft))

        // A third version is not a successful write and must never become
        // the accepted base for the next write. Preserve both real bytes
        // and the native draft, even if the foreign revision has equal size.
        try await edit(1, "444")
        let attemptedDraft = file.text
        let pendingSave = Task { await file.save() }
        try await waitForFileTabState { await unchanged.writingPath == path }
        file.rebindWorkspace(to: nil)
        await unchanged.finishWrite(transportTimedOut: true)
        await pendingSave.value
        let attemptedData = try XCTUnwrap(TextFileEncoding.utf8BOM.encoded(attemptedDraft))
        let foreignData = try XCTUnwrap(TextFileEncoding.utf8BOM.encoded(attemptedDraft.replacingOccurrences(of: "444", with: "999")))
        XCTAssertEqual(attemptedData.count, foreignData.count)
        let foreign = EditorWorkspaceFixture(path: path, contents: foreignData)
        file.rebindWorkspace(to: foreign)
        await file.save()
        XCTAssertTrue(file.isDirty)
        XCTAssertNotNil(file.saveError)
        XCTAssertEqual(file.text, attemptedDraft)
        let untouched = await foreign.data(at: path)
        XCTAssertEqual(untouched, foreignData)
        // Once the exact attempted bytes reappear, a new explicit Save
        // confirms the existing revision without writing it a second time.
        await foreign.replace(path: path, with: attemptedData)
        let beforeConfirmation = await foreign.readCount
        let confirming = Task { await file.save() }
        try await waitForFileTabState {
            let writes = await foreign.writingPath
            let reads = await foreign.readCount
            return writes != nil || reads > beforeConfirmation && !file.isSaving
        }
        if await foreign.writingPath != nil {
            XCTFail("Confirmation must not submit the same bytes again")
            await foreign.finishWrite(failing: true)
        }
        await confirming.value
        XCTAssertFalse(file.isDirty)
        XCTAssertNil(file.saveError)
        let confirmed = await foreign.data(at: path)
        XCTAssertEqual(confirmed, attemptedData)
    }

    func testUndoOfPublishedCSVColumnMoveSurvivesRejectedAndUncertainPublication() async throws {
        for (rejectBeforePublication, timedOut) in [(true, false), (true, true), (false, true)] {
            let path = "/fixture/\(UUID().uuidString).csv"
            let source = "Name,Value\r\n中文,111\nOther,\"next,field\""
            let original = try XCTUnwrap(TextFileEncoding.utf8BOM.encoded(source))
            let moved = try XCTUnwrap(TextFileEncoding.utf8BOM.encoded("Value,Name\r\n111,中文\n\"next,field\",Other"))
            let backend = EditorWorkspaceFixture(path: path, contents: original)
            let file = FileTab(path: path, backend: backend, workspaceIdentity: "ssh:fixture")
            defer { file.retireContent() }
            try await file.waitForText()

            let loaded = try await file.delimitedSnapshot()
            try await requireDelimitedEdit(file, .columns([1, 0]), using: XCTUnwrap(loaded))
            let publishMove = Task { await file.save() }
            try await waitForFileTabState { await backend.writingPath == path }
            await backend.finishWrite()
            await publishMove.value
            let published = await backend.data(at: path)
            XCTAssertEqual(published, moved)
            XCTAssertFalse(file.isDirty)

            file.documentUndoManager.undo()
            XCTAssertEqual(Data(file.text.utf8), Data(source.utf8))
            XCTAssertTrue(file.isDirty)
            let publishUndo = Task { await file.save() }
            try await waitForFileTabState { await backend.writingPath == path }
            await backend.finishWrite(failing: rejectBeforePublication, transportTimedOut: timedOut)
            await publishUndo.value
            XCTAssertEqual(Data(file.text.utf8), Data(source.utf8))
            let actual = await backend.data(at: path)
            XCTAssertEqual(actual, rejectBeforePublication ? moved : original)
            XCTAssertEqual(file.isDirty, rejectBeforePublication)
            if rejectBeforePublication {
                XCTAssertNotNil(file.saveError)
                XCTAssertTrue(PaneContent.file(file).hasUnresolvedSave)
                let retry = Task { await file.save() }
                try await waitForFileTabState { await backend.writingPath == path }
                await backend.finishWrite()
                await retry.value
            }
            XCTAssertFalse(file.isDirty)
            XCTAssertNil(file.saveError)
            let restored = await backend.data(at: path)
            XCTAssertEqual(restored, original)

            file.documentUndoManager.redo()
            XCTAssertEqual(TextFileEncoding.utf8BOM.encoded(file.text), moved)
            XCTAssertTrue(file.isDirty)
            let publishRedo = Task { await file.save() }
            try await waitForFileTabState { await backend.writingPath == path }
            await backend.finishWrite()
            await publishRedo.value
            let redone = await backend.data(at: path)
            XCTAssertEqual(redone, moved)
            XCTAssertFalse(file.isDirty)
            XCTAssertNil(file.saveError)
        }
    }

    func testDisconnectedCleanEncodingPublicationIsNotSilentlyDiscarded() async throws {
        let path = "/fixture/\(UUID().uuidString).csv"
        let source = "Name,Value\n中文,001"
        let original = Data(source.utf8)
        let backend = EditorWorkspaceFixture(path: path, contents: original)
        let file = FileTab(path: path, backend: backend, workspaceIdentity: "ssh:fixture")
        defer { file.retireContent() }
        try await file.waitForText()
        let writing = Task { await file.save(as: .utf8BOM) }
        try await waitForFileTabState { await backend.writingPath == path }
        XCTAssertFalse(file.isDirty, "Encoding-only publication is not a text edit")
        file.rebindWorkspace(to: nil)
        await backend.finishWrite(transportTimedOut: true)
        await writing.value
        let newBytes = try XCTUnwrap(TextFileEncoding.utf8BOM.encoded(source))
        let published = await backend.data(at: path)
        XCTAssertEqual(published, newBytes)
        XCTAssertTrue(PaneContent.file(file).hasUnresolvedSave)
        let live = EditorWorkspaceFixture(path: path, contents: newBytes)
        file.rebindWorkspace(to: live)
        // Reconciliation must confirm the prior conversion, not send a second write.
        await file.save()
        XCTAssertEqual(file.fileEncoding, .utf8BOM)
        XCTAssertFalse(file.isDirty)
        XCTAssertNil(file.saveError)
        let pending = await live.writingPath
        XCTAssertNil(pending)
        let persisted = await live.data(at: path)
        XCTAssertEqual(persisted, newBytes)

        // A lost response before publication must not be mistaken for a
        // successful conversion. An explicit retry can then use the verified
        // original bytes, without allowing a clean refresh to discard intent.
        let convertingBack = Task { await file.save(as: .utf8) }
        try await waitForFileTabState { await live.writingPath == path }
        file.rebindWorkspace(to: nil)
        await live.finishWrite(failing: true, transportTimedOut: true)
        await convertingBack.value
        let unchanged = EditorWorkspaceFixture(path: path, contents: newBytes)
        file.rebindWorkspace(to: unchanged)
        await file.save()
        XCTAssertEqual(file.fileEncoding, .utf8BOM)
        XCTAssertTrue(PaneContent.file(file).hasUnresolvedSave)
        let unconfirmedWrite = await unchanged.writingPath
        XCTAssertNil(unconfirmedWrite)
        let readsBeforeRefresh = await unchanged.readCount
        file.reloadFromDiskIfClean()
        try await file.waitForText()
        let readsAfterRefresh = await unchanged.readCount
        XCTAssertEqual(readsAfterRefresh, readsBeforeRefresh)
        XCTAssertTrue(PaneContent.file(file).hasUnresolvedSave, "Refresh must not discard an unpublished encoding choice")
        let retry = Task { await file.save(as: .utf8) }
        try await waitForFileTabState { await unchanged.writingPath == path }
        await unchanged.finishWrite()
        await retry.value
        XCTAssertEqual(file.fileEncoding, .utf8)
        XCTAssertFalse(PaneContent.file(file).hasUnresolvedSave)
        let restored = await unchanged.data(at: path)
        XCTAssertEqual(restored, original)
    }

    func testFocusTriggeredSaveSerializesConcurrentEditsAndKeepsFailures() async throws {
        let path = "/fixture/\(UUID().uuidString).txt"
        let backend = EditorWorkspaceFixture(path: path, contents: Data("original".utf8))
        let file = FileTab(path: path, backend: backend, workspaceIdentity: "ssh:fixture")
        try await file.waitForText()

        file.replaceFixtureText("first🙂")
        file.refreshDirtyState()
        let beforeFocusLoss = await backend.writingPath
        XCTAssertNil(beforeFocusLoss, "Typing must not launch a timed or per-keystroke save")
        file.autoSaveOnFocusLoss()
        try await waitForFileTabState { await backend.writingPath == path }

        file.replaceFixtureText("second🪨")
        file.refreshDirtyState()
        file.autoSaveOnFocusLoss()
        await backend.finishWrite()
        try await waitForFileTabState {
            let stored = await backend.data(at: path)
            let writing = await backend.writingPath
            return stored == Data("first🙂".utf8) && writing == path
        }
        XCTAssertTrue(file.isDirty, "The first completed write cannot mark the newer edit saved")
        await backend.finishWrite()
        try await waitForFileTabState { !file.isDirty }
        let final = await backend.data(at: path)
        XCTAssertEqual(final, Data("second🪨".utf8))

        file.replaceFixtureText("offline edit")
        file.refreshDirtyState()
        file.autoSaveOnFocusLoss()
        try await waitForFileTabState { await backend.writingPath == path }
        await backend.finishWrite(failing: true)
        try await waitForFileTabState { file.saveError != nil }
        XCTAssertTrue(file.isDirty)
        XCTAssertEqual(file.text, "offline edit")
        let retained = await backend.data(at: path)
        XCTAssertEqual(retained, Data("second🪨".utf8))
    }

    func testFileMutationWaitsForInFlightSaveAndDefersNewWritesUntilMoved() async throws {
        let oldPath = "/fixture/\(UUID().uuidString)-source.txt"
        let newPath = oldPath.replacingOccurrences(of: "-source", with: "-moved")
        let backend = EditorWorkspaceFixture(path: oldPath, contents: Data("original".utf8))
        let file = FileTab(path: oldPath, backend: backend, workspaceIdentity: "ssh:test")
        try await file.waitForText()
        file.replaceFixtureText("before move")
        let prior = Task { await file.save() }
        try await waitForFileTabState { await backend.writingPath == oldPath }

        let lock = Task { await file.beginFileMutation() }
        // The mutation must not claim the old write completed before the backend does.
        await backend.finishWrite()
        await prior.value
        let accepted = await lock.value
        XCTAssertTrue(accepted)
        file.replaceFixtureText("editing during move")
        file.autoSaveOnFocusLoss()
        await Task.yield()
        let writingDuringMove = await backend.writingPath
        XCTAssertNil(writingDuringMove, "A save triggered during a move cannot write the old path")
        try await backend.rename(from: oldPath, to: newPath)
        file.updatePath(newPath)
        file.endFileMutation()
        try await waitForFileTabState { await backend.writingPath == newPath }
        await backend.finishWrite()
        try await waitForFileTabState { !file.isDirty }
        let oldStored = await backend.data(at: oldPath)
        XCTAssertNil(oldStored, "Pending saves must not recreate the original path")
        let newStored = await backend.data(at: newPath)
        XCTAssertEqual(newStored, Data("editing during move".utf8))
        XCTAssertEqual(file.path, newPath)
    }

    func testDeletedFileKeepsNewDraftWithoutResurrectingRemovedTarget() async throws {
        let path = "/fixture/\(UUID().uuidString)-removed.txt"
        let backend = EditorWorkspaceFixture(path: path, contents: Data("original".utf8))
        let file = FileTab(path: path, backend: backend, workspaceIdentity: "ssh:test")
        try await file.waitForText()
        let protected = await file.beginFileMutation()
        XCTAssertTrue(protected)
        file.replaceFixtureText("edit during deletion")
        file.autoSaveOnFocusLoss()
        await Task.yield()
        file.invalidateDeletedFile()
        file.endFileMutation()
        try await Task.sleep(for: .milliseconds(70))
        let pending = await backend.writingPath
        XCTAssertNil(pending, "Delayed auto save must not start an IO write on a deleted path")
        XCTAssertTrue(file.isDirty)
        XCTAssertEqual(file.text, "edit during deletion")
        XCTAssertNotNil(file.readOnlyReason)
        file.rebindWorkspace(to: backend)
        XCTAssertNotNil(file.readOnlyReason, "Reconnect must not make a deleted file writable")
    }

    func testFailedFileSaveRefusesMutationWithoutLosingDirtyText() async throws {
        let path = "/fixture/\(UUID().uuidString)-unsaved.txt"
        let backend = EditorWorkspaceFixture(path: path, contents: Data("baseline".utf8))
        let file = FileTab(path: path, backend: backend, workspaceIdentity: "ssh:test")
        try await file.waitForText()
        file.replaceFixtureText("unsaved buffer")
        let mutation = Task { await file.beginFileMutation() }
        try await waitForFileTabState { await backend.writingPath == path }
        await backend.finishWrite(failing: true)
        let accepted = await mutation.value
        XCTAssertFalse(accepted)
        XCTAssertEqual(file.text, "unsaved buffer")
        XCTAssertTrue(file.isDirty)
        XCTAssertNotNil(file.saveError)
        let stored = await backend.data(at: path)
        XCTAssertEqual(stored, Data("baseline".utf8))
    }

    func testDirtyUndoSaveDuringEditRenameFailureAndStaleReload() async throws {
        let first = "/fixture/\(UUID().uuidString)-original.txt"
        let renamed = first.replacingOccurrences(of: "-original", with: "-renamed")
        let original = "原文😀\r\n"
        let backend = EditorWorkspaceFixture(path: first, contents: Data(original.utf8))
        let file = FileTab(path: first, backend: backend, workspaceIdentity: "ssh:fixture")
        try await file.waitForText()
        XCTAssertEqual(file.text, original)
        let pane = PaneTab(content: .file(file))

        let dirtyObserved = expectation(description: "Pane sees FileTab dirty via Observation")
        withObservationTracking({ _ = pane.content.isDirty }) { dirtyObserved.fulfill() }
        file.replaceFixtureText("改稿🪨\r\n")
        file.refreshDirtyState()
        await fulfillment(of: [dirtyObserved], timeout: 1)
        XCTAssertTrue(pane.content.isDirty)
        file.replaceFixtureText(original)
        file.refreshDirtyState()
        XCTAssertFalse(pane.content.isDirty, "Undo to baseline clears dirty state")

        file.replaceFixtureText("first draft\r\n")
        file.refreshDirtyState()
        let firstSave = Task { await file.save() }
        try await waitForFileTabState { await backend.writingPath == first }
        file.replaceFixtureText("second draft🪨\r\n")
        file.refreshDirtyState()
        await backend.finishWrite()
        await firstSave.value
        XCTAssertTrue(file.isDirty, "Edits made during save must remain unsaved")
        let firstStored = await backend.data(at: first)
        XCTAssertEqual(try XCTUnwrap(firstStored), Data("first draft\r\n".utf8))

        let secondSave = Task { await file.save() }
        try await waitForFileTabState { await backend.writingPath == first }
        await backend.finishWrite()
        await secondSave.value
        XCTAssertFalse(file.isDirty)
        let secondStored = await backend.data(at: first)
        XCTAssertEqual(try XCTUnwrap(secondStored), Data(file.text.utf8))

        file.replaceFixtureText("third draft")
        let outdatedWrite = Task { await file.save() }
        try await waitForFileTabState { await backend.writingPath == first }
        let pathObserved = expectation(description: "FileTab rename updates its path")
        withObservationTracking({ _ = file.path }) { pathObserved.fulfill() }
        file.updatePath(renamed)
        // A real rename moves the already accepted source entry. A write still
        // aimed at the old path must fail, never recreate or overwrite it.
        try await backend.rename(from: first, to: renamed)
        await fulfillment(of: [pathObserved], timeout: 1)
        await backend.finishWrite()
        await outdatedWrite.value
        XCTAssertEqual(file.path, renamed)
        XCTAssertTrue(file.isDirty, "Old path write must not claim new path was saved")
        let staleOldPath = await backend.data(at: first)
        XCTAssertNil(staleOldPath, "Stale in-flight save must not resurrect old path")
        let renamedBeforeSave = await backend.data(at: renamed)
        XCTAssertEqual(renamedBeforeSave, Data("second draft🪨\r\n".utf8),
                       "Rename must preserve the actual previous source version")

        let renamedWrite = Task { await file.save() }
        try await waitForFileTabState { await backend.writingPath == renamed }
        await backend.finishWrite()
        await renamedWrite.value
        XCTAssertFalse(file.isDirty)
        let renamedStored = await backend.data(at: renamed)
        XCTAssertEqual(try XCTUnwrap(renamedStored), Data("third draft".utf8))

        file.replaceFixtureText("fourth draft")
        let rejectedWrite = Task { await file.save() }
        try await waitForFileTabState { await backend.writingPath == renamed }
        await backend.finishWrite(failing: true)
        await rejectedWrite.value
        XCTAssertTrue(file.isDirty)
        XCTAssertNotNil(file.saveError)
        XCTAssertEqual(file.text, "fourth draft")
        let retainedAfterFailure = await backend.data(at: renamed)
        XCTAssertEqual(try XCTUnwrap(retainedAfterFailure), Data("third draft".utf8))

        file.replaceFixtureText("third draft")
        XCTAssertFalse(file.isDirty)
        await backend.pauseOneRead()
        file.reloadFromDiskIfClean()
        try await waitForFileTabState { await backend.readingPath == renamed }
        file.replaceFixtureText("local edit while old read awaits")
        await backend.finishRead(with: Data("stale remote read".utf8))
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(file.text, "local edit while old read awaits")
        XCTAssertTrue(file.isDirty)
    }

    func testFailedEncodingRefreshPreservesLastReadableFileUntilRecovery() async throws {
        let path = "/fixture/encoding-reload.txt"
        let backend = EditorWorkspaceFixture(path: path, contents: Data("first\n".utf8))
        let file = FileTab(path: path, backend: backend, workspaceIdentity: "ssh:fixture")
        try await file.waitForText()
        let initialRevision = file.reloadRevision

        await backend.replace(path: path, with: Data([0xFF, 0x80]))
        file.reloadFromDiskIfClean()
        try await waitForFileTabState { file.reloadError != nil }
        guard case .text = file.content else {
            return XCTFail("A failed reload must not destroy the previous document")
        }
        XCTAssertEqual(file.text, "first\n")
        XCTAssertEqual(file.reloadRevision, initialRevision)
        XCTAssertFalse(file.isDirty)

        await backend.replace(path: path, with: Data("restored\n".utf8))
        file.reloadFromDiskIfClean()
        try await waitForFileTabState {
            file.reloadError == nil && file.text == "restored\n"
        }
        XCTAssertEqual(file.text, "restored\n")
        XCTAssertEqual(file.fileEncoding, .utf8)
        XCTAssertEqual(file.reloadRevision, initialRevision + 1)

        await backend.replace(path: path, with: Data([0x61, 0x00, 0x62]))
        file.reloadFromDiskIfClean()
        try await waitForFileTabState {
            if case .unavailable = file.content { return true }
            return false
        }
        guard case .unavailable(let reason) = file.content else {
            return XCTFail("True binary replacement must invalidate a text document")
        }
        XCTAssertEqual(reason, String(localized: "Binary file", table: "Workspace"))
        XCTAssertEqual(file.text, "")
        XCTAssertNil(file.reloadError)
    }

    func testActualEncodingFolderOpensAndSavesWithoutChoosingAnEncoding() async throws {
        guard let sample = ProcessInfo.processInfo.environment["BAILEY_PREVIEW_ACCEPTANCE_ROOT"] else {
            throw XCTSkip("Set BAILEY_PREVIEW_ACCEPTANCE_ROOT for the actual encoding folder")
        }
        let source = URL(fileURLWithPath: sample).appendingPathComponent("工作区综合验收/项目/极端/编码")
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let local = LocalWorkspaceBackend.shared
        let formats: [(String, TextFileEncoding, String)] = [
            ("GB18030", .gb18030, "字符𠮷😀"), ("GBK", .gbk, "模型装配件"),
            ("Shift-JIS", .shiftJIS, "日本語かな"), ("Latin1", .latin1, "café"),
            ("Windows1252", .windows1252, "Café résumé"),
            ("UTF16BE", .utf16BEBOM, ""), ("UTF16LE", .utf16LEBOM, ""),
            ("UTF8", .utf8, ""), ("UTF8-BOM", .utf8BOM, ""),
        ]
        let variants = ["LF", "CR", "CRLF", "混合"]
        let suffixes = ["md", "txt", "csv", "html", "py", "swift", "js", "json", "yml", "xml", "rs", "config"]
        var opened = 0
        for (index, (format, encoding, textWitness)) in formats.enumerated() {
            for (offset, newline) in variants.enumerated() {
                let fixture = source.appendingPathComponent("\(format)-\(newline).md")
                let bytes = try Data(contentsOf: fixture)
                let expectedText = try XCTUnwrap(encoding.decoded(bytes), fixture.lastPathComponent)
                if !textWitness.isEmpty { XCTAssertTrue(expectedText.contains(textWitness)) }
                let destination = directory.appendingPathComponent(UUID().uuidString)
                    .appendingPathExtension(suffixes[(index * variants.count + offset) % suffixes.count])
                try bytes.write(to: destination)
                let file = FileTab(path: destination.path, backend: local, workspaceIdentity: nil)
                defer { file.retireContent() }
                do {
                    try await file.waitForText()
                } catch {
                    XCTFail("\(fixture.lastPathComponent) did not open automatically as .\(destination.pathExtension): \(file.content)")
                    continue
                }
                opened += 1
                XCTAssertTrue(file.savedTextPreservesOriginalBytes, fixture.lastPathComponent)
                XCTAssertEqual(file.text.utf16.map { $0 }, Array(expectedText.utf16), fixture.lastPathComponent)
                XCTAssertEqual(file.fileEncoding.encoded(file.text), bytes, fixture.lastPathComponent)
                let replacement = expectedText.replacingOccurrences(of: "HiddenEncodingTarget", with: "SavedEncodingTarget")
                XCTAssertNotEqual(expectedText, replacement)
                let expectedBytes = try XCTUnwrap(encoding.encoded(replacement), fixture.lastPathComponent)
                file.replaceFixtureText(replacement)
                await file.save()
                XCTAssertFalse(file.isDirty, fixture.lastPathComponent)
                XCTAssertEqual(try Data(contentsOf: destination), expectedBytes, fixture.lastPathComponent)
                XCTAssertEqual(try Data(contentsOf: fixture), bytes, "the fixture must not be edited")
            }
        }
        XCTAssertEqual(opened, 36)
        for (name, encoding) in [("NFC-NFD.md", TextFileEncoding.utf8), ("声明冲突.py", .utf8BOM)] {
            let fixture = source.appendingPathComponent(name)
            let bytes = try Data(contentsOf: fixture)
            let destination = directory.appendingPathComponent(name)
            try bytes.write(to: destination)
            let file = FileTab(path: destination.path, backend: local, workspaceIdentity: nil)
            defer { file.retireContent() }
            try await file.waitForText()
            let expected = try XCTUnwrap(encoding.decoded(bytes))
            XCTAssertEqual(file.fileEncoding, encoding)
            XCTAssertTrue(file.text.utf16.elementsEqual(expected.utf16))
            file.replaceFixtureText(expected + "\r\n# new")
            await file.save()
            XCTAssertFalse(file.isDirty)
            XCTAssertEqual(try Data(contentsOf: destination), encoding.encoded(expected + "\r\n# new"))
            XCTAssertEqual(try Data(contentsOf: fixture), bytes)
        }
        for (name, failure) in [("NUL.md", TextFileEncoding.DecodeFailure.binary),
                                ("非法UTF8.md", .unknownEncoding)] {
            let bytes = try Data(contentsOf: source.appendingPathComponent(name))
            let url = directory.appendingPathComponent(UUID().uuidString + ".txt")
            try bytes.write(to: url)
            let file = FileTab(path: url.path, backend: local, workspaceIdentity: nil)
            defer { file.retireContent() }
            do {
                try await file.waitForText()
                XCTFail("Unexpected editable text for \(name)")
            } catch {
                guard case .unavailable(let message) = file.content else { return XCTFail("Missing failure for \(name)") }
                XCTAssertEqual(message, failure.message)
                XCTAssertEqual(file.text, "")
                XCTAssertEqual(try Data(contentsOf: url), bytes)
            }
        }
    }

    func testBOMlessUTF16OpensAcrossSuffixesAndSavesWithoutAddingABOM() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let text = "name,value\r\nalpha,模型🧪\rβeta,é\nlast,42"
        let changed = "name,value\r\nalpha,修改🚀\rβeta,é\nlast,42"
        for (suffix, nativeEncoding) in [("txt", String.Encoding.utf16LittleEndian), ("csv", .utf16BigEndian)] {
            let location = directory.appendingPathComponent("values." + suffix)
            let bytes = try XCTUnwrap(text.data(using: nativeEncoding))
            try bytes.write(to: location)
            let file = FileTab(path: location.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
            defer { file.retireContent() }
            do {
                try await file.waitForText()
            } catch {
                XCTFail("BOM-less .\(suffix) was not recognized as text: \(file.content)")
                continue
            }
            XCTAssertEqual(file.text.utf16.map { $0 }, Array(text.utf16))
            XCTAssertTrue(file.savedTextPreservesOriginalBytes)
            XCTAssertFalse(file.fileEncoding.hasSignature)
            file.replaceFixtureText(changed)
            await file.save()
            XCTAssertFalse(file.isDirty)
            XCTAssertEqual(try Data(contentsOf: location), changed.data(using: nativeEncoding))
        }
    }

    func testEncodingInferencePrefersEvidenceOverRoundTripAndRetainsExplicitOverride() async throws {
        let backend = LocalWorkspaceBackend.shared
        let crossed = Data([0x93, 0xFA, 0x0A])
        let japanese = try XCTUnwrap(TextFileEncoding.shiftJIS.decoded(crossed))
        let chinese = try XCTUnwrap(TextFileEncoding.gbk.decoded(crossed))
        XCTAssertNotEqual(japanese, chinese)
        let noASCII = try XCTUnwrap(TextFileEncoding.utf16BE.encoded("中文模型"))
        let shortBE = try XCTUnwrap(TextFileEncoding.utf16BE.encoded("ab"))
        let malformedNUL = try XCTUnwrap(TextFileEncoding.utf16LE.encoded("ABC\u{0000}DEF"))
        let malformedTail = Data([65, 0, 66, 0, 67, 0, 68, 0, 4, 0, 18, 0])
        for (bytes, expected, override) in [
            (crossed, TextFileEncoding.DecodeFailure.unknownEncoding, TextFileEncoding.shiftJIS),
            (noASCII, .unknownEncoding, .utf16BE),
            (shortBE, .binary, .utf16BE),
        ] {
            let result = await TextFileEncoding.decode(bytes, path: "sample.swift", backend: backend)
            if case .failure(let failure) = result { XCTAssertEqual(failure.message, expected.message) }
            else { XCTFail("Ambiguous bytes were treated as editable") }
            let reopened = try await TextFileEncoding.decode(bytes, path: "sample.swift", backend: backend,
                                                            override: override).get()
            XCTAssertTrue(reopened.preservesOriginalBytes)
            XCTAssertEqual(reopened.encoding.encoded(reopened.text), bytes)
        }
        let chineseOverride = try await TextFileEncoding.decode(crossed, path: "sample.md", backend: backend,
                                                               override: .gbk).get()
        XCTAssertEqual(chineseOverride.text, chinese)
        for bytes in [malformedNUL, malformedTail, Data([0x41, 0, 0x42])] {
            let result = await TextFileEncoding.decode(bytes, path: "sample.md", backend: backend)
            if case .failure(.binary) = result {} else { XCTFail("Binary bytes were treated as editable") }
        }
        let shortest = try await TextFileEncoding.decode(Data([97, 0, 98, 0, 99, 0]),
                                                        path: "sample.yaml", backend: backend).get()
        XCTAssertEqual(shortest.text, "abc")
        XCTAssertEqual(shortest.encoding, .utf16LE)

        // Neither byte contains a clue distinguishing this valid ASCII from UTF-16.
        let indistinguishable = try XCTUnwrap(TextFileEncoding.utf16LE.encoded("中山"))
        let ascii = try await TextFileEncoding.decode(indistinguishable, path: "sample.swift", backend: backend).get()
        XCTAssertEqual(ascii.encoding, .utf8)
        XCTAssertEqual(ascii.encoding.encoded(ascii.text), indistinguishable)
        let explicit = try await TextFileEncoding.decode(indistinguishable, path: "sample.swift", backend: backend,
                                                         override: .utf16LE).get()
        XCTAssertEqual(explicit.text, "中山")
    }

    func testEncodingInferenceFindsLateTextEvidenceAndValidatesTheEntireFile() async throws {
        let backend = LocalWorkspaceBackend.shared
        let ascii = String(repeating: "value,1234\r\n", count: 6_000)
        let latin = String(repeating: "Café résumé\n", count: 5_000)
        let chinese = String(repeating: "欢迎使用中文阅读器。\r\n", count: 5_000)
        for (encoding, cutoff) in [
            (TextFileEncoding.windows1252, ascii + "“smart ASCII quotes”\r\n"),
            (.windows1252, latin + "“Not present in the sample”\n"),
            (.gb18030, chinese + "字符𠮷😀\r\n"),
            (.gbk, ascii + "欢迎使用中文阅读器。\n"),
        ] {
            let bytes = try XCTUnwrap(encoding.encoded(cutoff))
            let document = try await TextFileEncoding.decode(bytes, path: "data.csv", backend: backend).get()
            XCTAssertEqual(document.encoding, encoding)
            XCTAssertTrue(document.text.utf16.elementsEqual(cutoff.utf16))
            XCTAssertEqual(document.encoding.encoded(document.text), bytes)
        }
        let partial = try XCTUnwrap(TextFileEncoding.gbk.encoded(chinese)) + Data([0x81, 0x30, 0x81])
        let result = await TextFileEncoding.decode(partial, path: "data.html", backend: backend)
        if case .failure(.unknownEncoding) = result {} else { XCTFail("The invalid tail was accepted") }
    }

    func testEncodingInferenceDoesNotRequireLineBreaksOrSplitMultibyteSamples() async throws {
        let backend = LocalWorkspaceBackend.shared
        let lines: [(TextFileEncoding, String)] = [
            (.gbk, "欢迎使用中文阅读器"), (.gb18030, "字符𠮷"), (.shiftJIS, "猫である名前かな"),
        ]
        for (encoding, phrase) in lines {
            for prefix in ["", "x", "xy", "xyz"] {
                let text = prefix + String(repeating: phrase, count: 4_500)
                let bytes = try XCTUnwrap(encoding.encoded(text))
                XCTAssertGreaterThan(bytes.count, 32_768)
                let actual = try await TextFileEncoding.decode(bytes, path: "minified.js", backend: backend).get()
                XCTAssertEqual(actual.encoding, encoding)
                XCTAssertTrue(actual.text.utf16.elementsEqual(text.utf16))
                XCTAssertEqual(actual.encoding.encoded(actual.text), bytes)
            }
        }
    }

    func testExplicitLegacyEncodingsOnlyAcceptLosslessRoundTrips() throws {
        for (encoding, text) in [
            (TextFileEncoding.gbk, "模型装配件"),
            (.gb18030, "字符𠮷😀"),
            (.shiftJIS, "日本語かな"),
            (.windows1252, "Café résumé"),
        ] {
            let bytes = try XCTUnwrap(encoding.encoded(text), encoding.name)
            XCTAssertEqual(encoding.decoded(bytes), text, encoding.name)
            XCTAssertEqual(encoding.encoded(try XCTUnwrap(encoding.decoded(bytes))), bytes)
        }
        XCTAssertNil(TextFileEncoding.gbk.encoded("😀"))
        XCTAssertNil(TextFileEncoding.windows1252.encoded("中文"))
    }

    func testConflictReviewUsesExactDecodedBytesAndKeepsTheEncodingFallback() async throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".txt")
        defer { try? FileManager.default.removeItem(at: path) }
        let backend = LocalWorkspaceBackend.shared
        let context = WorkspaceSaveConflict.Context(owner: UUID(), generation: 0,
            failure: .init(encoding: nil), path: path.path, baseline: nil)
        let draft = "reviewed draft 中文\r\n"
        let draftBytes = Data(draft.utf8)
        let disk = "external 中文\r\n"
        let bom = try XCTUnwrap(TextFileEncoding.utf8BOM.encoded(disk))
        if case .success(let forcedUTF8) = await TextFileEncoding.decode(bom, path: path.path, backend: backend, override: .utf8) {
            XCTAssertEqual(forcedUTF8.preservesOriginalBytes, forcedUTF8.encoding.encoded(forcedUTF8.text) == bom)
        }
        for (encoding, preferred, bytes) in [
            (TextFileEncoding.utf8BOM, TextFileEncoding.utf16LEBOM, bom),
            (.utf16LEBOM, .utf16LEBOM, try XCTUnwrap(TextFileEncoding.utf16LEBOM.encoded(disk))),
            (.gbk, .gbk, try XCTUnwrap(TextFileEncoding.gbk.encoded(disk))),
        ] {
            try bytes.write(to: path, options: .atomic)
            let review = try await WorkspaceSaveConflict.text(context: context, backend: backend,
                draft: draft, encoding: .utf8, preferred: preferred, maxBytes: 4096)
            XCTAssertEqual(review.diskEncoding, encoding.name)
            XCTAssertEqual(review.diskVersion, WorkspaceFileVersion(data: bytes))
            XCTAssertEqual(review.draftVersion, WorkspaceFileVersion(data: draftBytes))
            XCTAssertTrue(review.review.text.contains("external 中文"))
            XCTAssertEqual(try Data(contentsOf: path), bytes, "Review must not change the file")
        }
        for invalid in [Data([0xEF, 0xBB, 0xBF, 0xC0, 0xAF]), Data([65, 0, 66])] {
            try invalid.write(to: path, options: .atomic)
            do {
                _ = try await WorkspaceSaveConflict.text(context: context, backend: backend,
                    draft: draft, encoding: .utf8, preferred: .utf16LEBOM, maxBytes: 4096)
                XCTFail("Lossy or binary text must not produce an overwrite review")
            } catch is TextFileEncoding.DecodeFailure {}
            XCTAssertEqual(try Data(contentsOf: path), invalid)
        }
    }

    func testAutomaticLegacySaveConflictUsesTheEstablishedCodecOnlyWhenTheDiskIsAmbiguous() async throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".txt")
        let baseline = "欢迎使用中文阅读器。标准的编码就应该自动识别。\r\n"
        let initial = try XCTUnwrap(TextFileEncoding.gbk.encoded(baseline))
        try initial.write(to: path)
        defer { try? FileManager.default.removeItem(at: path) }
        let backend = LocalWorkspaceBackend.shared
        let file = FileTab(path: path.path, backend: backend, workspaceIdentity: nil)
        defer { file.retireContent() }
        try await file.waitForText()
        XCTAssertEqual(file.fileEncoding, .gbk)
        XCTAssertEqual(file.text, baseline)

        let draft = baseline + "新的未保存内容\r\n"
        file.replaceFixtureText(draft)
        let ambiguous = Data([0x93, 0xFA, 0x0A])
        try ambiguous.write(to: path, options: .atomic)
        await file.save()
        XCTAssertTrue(file.canCompareSaveConflict)
        XCTAssertTrue(file.isDirty)
        let first = try await file.compareSaveConflict()
        XCTAssertEqual(first.diskVersion, WorkspaceFileVersion(data: ambiguous))
        XCTAssertEqual(first.diskEncoding, TextFileEncoding.gbk.name)
        let chinese = try XCTUnwrap(TextFileEncoding.gbk.decoded(ambiguous))
        let japanese = try XCTUnwrap(TextFileEncoding.shiftJIS.decoded(ambiguous))
        XCTAssertTrue(first.review.text.contains(chinese.trimmingCharacters(in: .newlines)))
        XCTAssertFalse(first.review.text.contains(japanese.trimmingCharacters(in: .newlines)))
        XCTAssertEqual(try Data(contentsOf: path), ambiguous)

        let rival = "独立磁盘版本 🧪\r\n"
        let identified = try XCTUnwrap(TextFileEncoding.utf16BEBOM.encoded(rival))
        try identified.write(to: path, options: .atomic)
        let second = try await file.compareSaveConflict()
        XCTAssertEqual(second.diskVersion, WorkspaceFileVersion(data: identified))
        XCTAssertEqual(second.diskEncoding, TextFileEncoding.utf16BEBOM.name)
        XCTAssertTrue(second.review.text.contains("独立磁盘版本 🧪"))
        XCTAssertNotEqual(second.diskVersion, first.diskVersion)
        XCTAssertEqual(try Data(contentsOf: path), identified)
        XCTAssertEqual(file.text, draft)
        XCTAssertTrue(file.isDirty)
    }

    func testCleanReloadResolvesNewMachineCodePageForIdenticalBytes() async throws {
        let path = "/fixture/identical-mbcs.py"
        let original = "# coding: mbcs\n# 中"
        let bytes = try XCTUnwrap(TextFileEncoding.gbk.encoded(original))
        let backend = EditorWorkspaceFixture(path: path, contents: bytes)
        let file = FileTab(path: path, backend: backend, workspaceIdentity: "ssh:windows")
        defer { file.retireContent() }
        try await file.waitForText()
        XCTAssertEqual(file.fileEncoding, .gbk)
        XCTAssertEqual(file.text, original)
        let prior = file.reloadRevision

        await backend.changeWindowsCodePage(to: 1252)
        file.reloadFromDiskIfClean()
        try await waitForFileTabState { file.fileEncoding == .windows1252 }
        XCTAssertNotEqual(file.reloadRevision, prior)
        XCTAssertEqual(file.text, "# coding: mbcs\n# ÖÐ")
        let unchanged = await backend.data(at: path)
        XCTAssertEqual(unchanged, bytes)
        XCTAssertFalse(file.isDirty)
    }

    func testCleanReloadStillReadsBytesAndExplicitReopenReinterpretsThem() async throws {
        let path = "/fixture/identical.txt"
        let bytes = Data("Café".utf8)
        let backend = EditorWorkspaceFixture(path: path, contents: bytes)
        let file = FileTab(path: path, backend: backend, workspaceIdentity: nil)
        defer { file.retireContent() }
        try await file.waitForText()
        let prior = file.reloadRevision
        await backend.pauseOneRead()
        file.reloadFromDiskIfClean()
        try await waitForFileTabState { await backend.pendingReadCount == 1 }
        await backend.finishRead(with: bytes)
        try await file.waitForText()
        XCTAssertEqual(file.reloadRevision, prior)
        XCTAssertEqual(file.text, "Café")
        let reads = await backend.readCount
        XCTAssertEqual(reads, 2, "A reused decode must never bypass the actual byte read")

        file.reopen(using: .windows1252)
        try await waitForFileTabState { file.fileEncoding == .windows1252 }
        XCTAssertNotEqual(file.reloadRevision, prior)
        XCTAssertEqual(file.text, "CafÃ©")
        XCTAssertFalse(file.isDirty)
    }

    func testWindowsMBCSFileUsesActualCodePageAndSavesExactlyInOriginalEncoding() async throws {
        let path = "/fixture/abaqus.rpy"
        let original = "# -*- coding: mbcs -*-\n# 模型装配件个数：二\n"
        let encoded = try XCTUnwrap(TextFileEncoding.gbk.encoded(original))
        let backend = EditorWorkspaceFixture(path: path, contents: encoded)
        let file = FileTab(path: path, backend: backend, workspaceIdentity: "ssh:windows")
        try await file.waitForText()
        XCTAssertEqual(file.text, original)
        XCTAssertEqual(file.fileEncoding, .gbk)
        XCTAssertFalse(file.isDirty)

        let edited = original + "# 新增模型\n"
        file.replaceFixtureText(edited)
        file.refreshDirtyState()
        let saving = Task { await file.save() }
        try await waitForFileTabState { await backend.writingPath == path }
        await backend.finishWrite()
        await saving.value
        XCTAssertNil(file.saveError)
        XCTAssertFalse(file.isDirty)
        let firstSaved = await backend.data(at: path)
        XCTAssertEqual(firstSaved, TextFileEncoding.gbk.encoded(edited))

        await file.save(as: .utf8)
        XCTAssertNotNil(file.saveError, "The declared mbcs header must block implicit transcoding")
        let stillGBK = await backend.data(at: path)
        XCTAssertEqual(stillGBK, firstSaved)
        file.reopen(using: .gbk)
        try await file.waitForText()
        XCTAssertNil(file.saveError)
        XCTAssertEqual(file.fileEncoding, .gbk)

        file.replaceFixtureText(edited + "# 😀 cannot fit in CP936\n")
        file.refreshDirtyState()
        await file.save()
        XCTAssertNotNil(file.saveError)
        XCTAssertTrue(file.isDirty)
        let afterRejectedSave = await backend.data(at: path)
        XCTAssertEqual(afterRejectedSave, TextFileEncoding.gbk.encoded(edited))
    }

    func testUnmarkedLegacyTextCanReopenAndConvertOnlyWhenExplicitlySelected() async throws {
        let path = "/fixture/legacy.txt"
        let original = "中文内容\n"
        let source = try XCTUnwrap(TextFileEncoding.gbk.encoded(original))
        let backend = EditorWorkspaceFixture(path: path, contents: source)
        let file = FileTab(path: path, backend: backend, workspaceIdentity: "ssh:windows")
        XCTAssertFalse(file.canReopenWithEncoding, "Do not offer encoding while the initial read is pending")
        file.loadIfNeeded()
        try await waitForFileTabState { if case .loading = file.content { return false }; return true }
        guard case .unavailable(let message) = file.content else {
            return XCTFail("Unmarked non-UTF8 bytes must require an explicit encoding")
        }
        XCTAssertTrue(file.canReopenWithEncoding)
        XCTAssertFalse(file.canSaveWithEncoding, "A decoding error must not authorize writing")
        XCTAssertEqual(message, String(
            localized: "Unknown text encoding. Choose an encoding to reopen.", table: "Workspace"
        ))

        file.reopen(using: .gbk)
        try await file.waitForText()
        XCTAssertEqual(file.text, original)
        XCTAssertEqual(file.fileEncoding, .gbk)
        let originalBytes = await backend.data(at: path)
        XCTAssertEqual(originalBytes, source)
        XCTAssertTrue(file.canReopenWithEncoding)
        XCTAssertTrue(file.canSaveWithEncoding)

        let converting = Task { await file.save(as: .utf8) }
        try await waitForFileTabState { await backend.writingPath == path }
        XCTAssertFalse(file.canReopenWithEncoding, "Reopening must not replace an in-flight conversion")
        XCTAssertTrue(file.canSaveWithEncoding, "The writer owns queued save requests")
        await backend.finishWrite()
        await converting.value
        let convertedBytes = await backend.data(at: path)
        XCTAssertEqual(convertedBytes, Data(original.utf8))
        XCTAssertEqual(file.fileEncoding, .utf8)
        XCTAssertFalse(file.isDirty)

        file.reopen(using: nil)
        try await file.waitForText()
        XCTAssertEqual(file.text, original)
        XCTAssertEqual(file.fileEncoding, .utf8)
    }

    func testCodingWordInsideOrdinaryTextDoesNotOverrideUTF8() async throws {
        let path = "/fixture/source.py"
        let contents = "message = \"coding: mbcs\"\n# 合法 UTF-8 内容\n"
        let backend = EditorWorkspaceFixture(path: path, contents: Data(contents.utf8))
        let file = FileTab(path: path, backend: backend, workspaceIdentity: "ssh:windows")
        try await file.waitForText()
        XCTAssertEqual(file.text, contents)
        XCTAssertEqual(file.fileEncoding, .utf8)
    }

    func testDelimitedDataKeepsUTF8CellsRatherThanApplyingCodingCookies() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        for (extensionName, separator) in [("CSV", ","), ("tSv", "\t")] {
            for label in ["GBK", "mbcs", "unsupported"] {
                let path = folder.appendingPathComponent("\(label).\(extensionName)")
                let original = "# coding: \(label)\(separator)模型🧪\r\n=1\(separator)é\r"
                let bytes = Data(original.utf8)
                try bytes.write(to: path)
                let file = FileTab(path: path.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
                do {
                    try await file.waitForText()
                } catch {
                    XCTFail("A UTF-8 data field must not be interpreted as a \(label) declaration: \(error)")
                    continue
                }
                XCTAssertEqual(file.text, original)
                XCTAssertEqual(file.fileEncoding, .utf8)
                XCTAssertEqual(try Data(contentsOf: path), bytes)
                await file.save(as: .utf16LEBOM)
                XCTAssertNil(file.saveError)
                XCTAssertEqual(try Data(contentsOf: path), TextFileEncoding.utf16LEBOM.encoded(original))
                let reopened = FileTab(path: path.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
                try await reopened.waitForText()
                XCTAssertEqual(reopened.fileEncoding, .utf16LEBOM)
                XCTAssertEqual(reopened.text, original)
            }
        }
    }

    func testUTF8AndUTF16ByteOrderMarksRemainByteExact() async throws {
        for encoding in [TextFileEncoding.utf8BOM, .utf16LEBOM, .utf16BEBOM] {
            let path = "/fixture/bom-\(encoding.name).txt"
            let original = "你好 123\n"
            let bytes = try XCTUnwrap(encoding.encoded(original))
            let backend = EditorWorkspaceFixture(path: path, contents: bytes)
            let file = FileTab(path: path, backend: backend, workspaceIdentity: nil)
            try await file.waitForText()
            XCTAssertEqual(file.text, original)
            XCTAssertEqual(file.fileEncoding, encoding)
            let actual = await backend.data(at: path)
            XCTAssertEqual(actual, bytes)
        }
    }

    func testBinaryAndLargeTextAreNotTreatedAsEditable() async throws {
        let invalidPath = "/fixture/\(UUID().uuidString).bin"
        let invalid = FileTab(
            path: invalidPath,
            backend: EditorWorkspaceFixture(path: invalidPath, contents: Data([0xFF, 0x00, 0x80])),
            workspaceIdentity: "ssh:fixture"
        )
        invalid.loadIfNeeded()
        try await waitForFileTabState { if case .loading = invalid.content { return false }; return true }
        guard case .unavailable = invalid.content else { return XCTFail("Expected binary placeholder") }
        XCTAssertFalse(invalid.isDirty)

        let largePath = "/fixture/\(UUID().uuidString).txt"
        let large = FileTab(
            path: largePath,
            backend: EditorWorkspaceFixture(path: largePath, contents: Data(repeating: 0x41, count: (32 << 20) + 1)),
            workspaceIdentity: "ssh:fixture"
        )
        large.loadIfNeeded()
        try await waitForFileTabState { if case .loading = large.content { return false }; return true }
        guard case .unavailable = large.content else { return XCTFail("Expected size placeholder") }
        XCTAssertFalse(large.isDirty)
    }

    func testDisconnectDuringSavePreservesBufferAndBaseline() async throws {
        let path = "/fixture/\(UUID().uuidString).txt"
        let backend = EditorWorkspaceFixture(path: path, contents: Data("baseline".utf8))
        let file = FileTab(path: path, backend: backend, workspaceIdentity: "ssh:fixture")
        try await file.waitForText()
        file.replaceFixtureText("unsaved")
        file.refreshDirtyState()
        let saving = Task { await file.save() }
        try await waitForFileTabState { await backend.writingPath == path }
        let project = Project(customDirectory: "/fixture", layout: .init())
        file.reevaluateWorkspace(in: project)
        await backend.finishWrite()
        await saving.value
        XCTAssertNotNil(file.readOnlyReason)
        XCTAssertTrue(file.isDirty)
        XCTAssertEqual(file.text, "unsaved")
        await file.save()
        XCTAssertEqual(file.saveError, file.readOnlyReason)
        file.replaceFixtureText("baseline")
        file.refreshDirtyState()
        XCTAssertTrue(file.isDirty, "The previous channel published a different revision")
        let actual = await backend.data(at: path)
        XCTAssertEqual(actual, Data("unsaved".utf8))
        let live = EditorWorkspaceFixture(path: path, contents: try XCTUnwrap(actual))
        file.rebindWorkspace(to: live)
        let restoring = Task { await file.save() }
        try await waitForFileTabState { await live.writingPath == path }
        await live.finishWrite()
        await restoring.value
        XCTAssertFalse(file.isDirty)
        XCTAssertNil(file.saveError)
        let restored = await live.data(at: path)
        XCTAssertEqual(restored, Data("baseline".utf8))
    }

    func testCleanReloadPublishesOnlyNewBytesAndDropsRenamedRead() async throws {
        let path = "/fixture/\(UUID().uuidString).txt"
        let backend = EditorWorkspaceFixture(path: path, contents: Data("baseline".utf8))
        let file = FileTab(path: path, backend: backend, workspaceIdentity: "ssh:fixture")
        try await file.waitForText()
        let revision = file.reloadRevision
        await backend.pauseOneRead()
        file.reloadFromDiskIfClean()
        try await waitForFileTabState { await backend.readingPath == path }
        await backend.finishRead(with: Data("新内容😀\r\n".utf8))
        try await waitForFileTabState { file.reloadRevision != revision }
        XCTAssertEqual(file.text, "新内容😀\r\n")
        XCTAssertFalse(file.isDirty)

        await backend.pauseOneRead()
        file.reloadFromDiskIfClean()
        try await waitForFileTabState { await backend.readingPath == path }
        let updatedRevision = file.reloadRevision
        file.updatePath(path + ".renamed")
        await backend.finishRead(with: Data("stale bytes".utf8))
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(file.text, "新内容😀\r\n")
        XCTAssertEqual(file.reloadRevision, updatedRevision)
    }
}

@MainActor
final class NativeFileTabTests: XCTestCase {
    @MainActor private lazy var workspaceApplication = WorkspaceApplication()

    func testTruncatedLongLineEditSavesAllHiddenBytesAndSurvivesReopen() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString + ".svg")
        let original = String(repeating: "M 123.45,678.90 ", count: 1_500) + "\n"
        try Data(original.utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        let file = FileTab(path: url.path, backend: LocalWorkspaceBackend.shared,
                           workspaceIdentity: nil)
        try await file.waitForText()
        file.autoSaveSuspendedForClose = true
        let host = NSHostingView(rootView: SourceTextEditor(
            file: file, font: .monospacedSystemFont(ofSize: 13, weight: .regular),
            palette: .theme(dark: false), wrapLines: false, isFocused: false
        ))
        let window = NSWindow(contentRect: NSRect(x: -980, y: -980, width: 800, height: 460),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        window.orderFront(nil)
        host.layoutSubtreeIfNeeded()

        let editor = try XCTUnwrap(mountedEditor(in: host))
        XCTAssertTrue(editor.truncatesLongLines)
        let range = NSRange(location: 20_000, length: 4)
        let expected = (original as NSString).replacingCharacters(in: range, with: "EDIT")
        editor.insertText("EDIT", replacementRange: range)
        XCTAssertEqual(file.text, expected)
        XCTAssertTrue(file.isDirty)
        await file.save()
        XCTAssertNil(file.saveError)
        XCTAssertFalse(file.isDirty)
        XCTAssertEqual(try Data(contentsOf: url), Data(expected.utf8))
        XCTAssertEqual(editor.string, expected)
        XCTAssertTrue(editor.truncatesLongLines)

        let reopened = FileTab(path: url.path, backend: LocalWorkspaceBackend.shared,
                               workspaceIdentity: nil)
        try await reopened.waitForText()
        XCTAssertEqual(reopened.text, expected)
    }

    func testFullDisplayLongLineEditUndoAndSavePersistsEveryByte() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString + ".svg")
        let original = String(repeating: "M 123.45,678.90 ", count: 8_000) + "\nend\n"
        try Data(original.utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let file = FileTab(path: url.path, backend: LocalWorkspaceBackend.shared,
                           workspaceIdentity: nil)
        try await file.waitForText()
        file.autoSaveSuspendedForClose = true
        let host = NSHostingView(rootView: SourceTextEditor(
            file: file, font: .monospacedSystemFont(ofSize: 13, weight: .regular),
            palette: .theme(dark: false), wrapLines: false,
            longLineDisplayWidth: .showAll, isFocused: false
        ))
        let window = NSWindow(contentRect: NSRect(x: -980, y: -980, width: 800, height: 460),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        window.orderFront(nil)
        host.layoutSubtreeIfNeeded()
        let editor = try XCTUnwrap(mountedEditor(in: host))
        XCTAssertTrue(editor.wrapsLines)
        XCTAssertFalse(editor.truncatesLongLines)
        XCTAssertEqual(editor.frame.width, 24_576, accuracy: 1)
        let range = NSRange(location: 105_000, length: 4)
        let expected = (original as NSString).replacingCharacters(in: range, with: "EDIT")
        editor.insertText("EDIT", replacementRange: range)
        XCTAssertEqual(file.text, expected)
        editor.undoManager?.undo()
        XCTAssertEqual(file.text, original)
        editor.undoManager?.redo()
        XCTAssertEqual(file.text, expected)
        await file.save()
        XCTAssertNil(file.saveError)
        XCTAssertEqual(try Data(contentsOf: url), Data(expected.utf8))
        XCTAssertFalse(file.isDirty)
        let reopened = FileTab(path: url.path, backend: LocalWorkspaceBackend.shared,
                               workspaceIdentity: nil)
        try await reopened.waitForText()
        XCTAssertEqual(reopened.text, expected)
    }

    func testMountedNativeMultipleSelectionsPreserveBytesDirtyStateAndUndo() async throws {
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString + ".txt")
        let original = "中文👋 + 中文👋\r\n"
        try Data(original.utf8).write(to: path)
        defer { try? FileManager.default.removeItem(at: path) }

        let file = FileTab(path: path.path, backend: LocalWorkspaceBackend.shared,
                           workspaceIdentity: nil)
        try await file.waitForText()
        file.autoSaveSuspendedForClose = true
        let host = NSHostingView(rootView: AnyView(FileViewerView(file: file)))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 500),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        window.orderFront(nil)
        host.layoutSubtreeIfNeeded()
        let editor = try XCTUnwrap(mountedEditor(in: host))
        let nsOriginal = original as NSString
        let first = nsOriginal.range(of: "中文👋")
        let tail = NSRange(location: NSMaxRange(first), length: nsOriginal.length - NSMaxRange(first))
        let second = nsOriginal.range(of: "中文👋", range: tail)
        XCTAssertNotEqual(second.location, NSNotFound)
        editor.selectedRanges = [NSValue(range: first), NSValue(range: second)]
        editor.insertText("🪨", replacementRange: .notFound)
        editor.breakUndoCoalescing()
        let edited = "🪨 + 🪨\r\n"
        XCTAssertEqual(editor.string, edited)
        XCTAssertEqual(file.text, edited)
        XCTAssertTrue(file.isDirty)
        editor.undoManager?.undo()
        XCTAssertEqual(editor.string, original)
        XCTAssertEqual(file.text, original)
        XCTAssertFalse(file.isDirty)
        editor.undoManager?.redo()
        XCTAssertEqual(file.text, edited)
        XCTAssertTrue(file.isDirty)
        await file.save()
        XCTAssertEqual(try Data(contentsOf: path), Data(edited.utf8))
        XCTAssertFalse(file.isDirty)
    }

    func testFloatingFindSearchesAndReplacesThroughMountedNativeDocument() async throws {
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString + ".txt")
        try Data("first keyword\nsecond keyword\n".utf8).write(to: path)
        defer { try? FileManager.default.removeItem(at: path) }
        let file = FileTab(path: path.path, backend: LocalWorkspaceBackend.shared,
                           workspaceIdentity: nil)
        try await file.waitForText()
        let host = NSHostingView(rootView: AnyView(FileViewerView(file: file)))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 500),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        window.orderFront(nil)
        host.layoutSubtreeIfNeeded()
        let editor = try XCTUnwrap(mountedEditor(in: host))
        XCTAssertFalse(editor.usesFindBar)
        XCTAssertTrue(window.makeFirstResponder(editor))
        let find = file.textFind
        let original = editor.string
        editor.setSelectedRange(NSRange(location: 6, length: 7))
        file.textFind.present()
        XCTAssertTrue(find.isPresented)
        XCTAssertEqual(find.query, "keyword")
        try await waitForFileTabState { find.total == 2 }
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 6, length: 7))
        find.navigate(forward: true)
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 21, length: 7))
        find.navigate(forward: false)
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 6, length: 7))
        let previousFocus = find.focusRequest
        file.textFind.present()
        XCTAssertEqual(find.focusRequest, previousFocus + 1)
        XCTAssertEqual(find.current, 0)
        find.options.regex = true
        find.query = "("
        try await waitForFileTabState { find.invalidPattern }
        XCTAssertEqual(find.total, 0)
        find.query = "KEYWORD"
        find.options.matchCase = true
        try await waitForFileTabState { find.total == 0 && !find.invalidPattern }
        find.options.matchCase = false
        try await waitForFileTabState { find.total == 2 }
        find.options.wholeWord = true
        find.query = "key"
        try await waitForFileTabState { find.total == 0 }
        find.options.wholeWord = false
        find.query = "(key)(word)"
        try await waitForFileTabState { find.total == 2 }
        file.textFind.present(replacing: true)
        XCTAssertTrue(find.showsReplace)
        find.replacement = "$2-$1"
        find.replace(all: true)
        let changed = "first word-key\nsecond word-key\n"
        try await waitForFileTabState { file.text == changed }
        XCTAssertEqual(editor.string, changed)
        XCTAssertTrue(file.isDirty)
        editor.undoManager?.undo()
        XCTAssertEqual(file.text, original)
        XCTAssertFalse(file.isDirty)
        editor.undoManager?.redo()
        XCTAssertEqual(file.text, changed)
        await file.save()
        XCTAssertEqual(try Data(contentsOf: path), Data(changed.utf8))
        file.textFind.dismiss()
        XCTAssertFalse(find.isPresented)
        XCTAssertNil(find.total)
        XCTAssertFalse(file.isDirty)
    }

    func testFindInSelectionPreservesCaseAndNeverExpandsToUnselectedText() async throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".txt")
        let original = "prefix alpha ALPHA Alpha suffix alpha\noutside ALPHA\n"
        try Data(original.utf8).write(to: path)
        defer { try? FileManager.default.removeItem(at: path) }
        let file = FileTab(path: path.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        try await file.waitForText()
        defer { file.retireContent() }
        let host = NSHostingView(rootView: AnyView(FileViewerView(file: file)))
        let window = NSWindow(contentRect: NSRect(x: -900, y: -900, width: 800, height: 500),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        window.orderFront(nil)
        host.layoutSubtreeIfNeeded()
        let editor = try XCTUnwrap(mountedEditor(in: host))
        let selection = (original as NSString).range(of: "alpha ALPHA Alpha")
        editor.setSelectedRange(selection)
        file.textFind.present()
        let find = file.textFind
        XCTAssertEqual(find.selectionCandidate, selection)
        find.query = "alpha"
        find.toggleSelectionScope()
        try await waitForFileTabState { find.total == 3 }
        XCTAssertEqual(find.scope, selection)
        file.textFind.present(replacing: true)
        find.preserveCase = true
        find.replacement = "beta"
        find.replace(all: true)
        let changed = "prefix beta BETA Beta suffix alpha\noutside ALPHA\n"
        try await waitForFileTabState { file.text == changed }
        try await waitForFileTabState { find.total != nil }
        XCTAssertEqual(find.total, 0)
        XCTAssertEqual(find.scope, (changed as NSString).range(of: "beta BETA Beta"))
        find.query = "beta"
        try await waitForFileTabState { find.total == 3 }
        find.replacement = "gamma"
        find.replace(all: true)
        let final = "prefix gamma GAMMA Gamma suffix alpha\noutside ALPHA\n"
        try await waitForFileTabState { file.text == final }
        await file.save()
        XCTAssertEqual(try Data(contentsOf: path), Data(final.utf8))
        editor.undoManager?.undo()
        XCTAssertEqual(file.text, changed)
        editor.undoManager?.undo()
        XCTAssertEqual(file.text, original)
        editor.undoManager?.redo()
        XCTAssertEqual(file.text, changed)
        editor.undoManager?.redo()
        XCTAssertEqual(file.text, final)
        find.dismiss()
        XCTAssertNil(find.scope)
        XCTAssertNil(find.total)

    }

    func testFindScopeClosesWhenAnEditCrossesItsBoundary() async throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".txt")
        let original = "prefix gamma GAMMA Gamma suffix gamma\n"
        try Data(original.utf8).write(to: path)
        defer { try? FileManager.default.removeItem(at: path) }
        let file = FileTab(path: path.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        try await file.waitForText()
        defer { file.retireContent() }
        let host = NSHostingView(rootView: AnyView(FileViewerView(file: file)))
        let window = NSWindow(contentRect: NSRect(x: -900, y: -900, width: 800, height: 500),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        window.orderFront(nil)
        host.layoutSubtreeIfNeeded()
        let editor = try XCTUnwrap(mountedEditor(in: host))
        let selected = (original as NSString).range(of: "gamma GAMMA Gamma")
        editor.setSelectedRange(selected)
        file.textFind.present()
        let find = file.textFind
        find.query = "gamma"
        find.toggleSelectionScope()
        try await waitForFileTabState { find.total == 3 }
        XCTAssertEqual(find.scope, selected)
        file.textFind.present(replacing: true)
        find.replacement = "unintended"
        editor.insertText("x", replacementRange: NSRange(location: selected.location - 1, length: 3))
        XCTAssertFalse(find.isPresented)
        XCTAssertNil(find.scope)
        let afterBoundaryEdit = file.text
        XCTAssertNotEqual(afterBoundaryEdit, original)
        find.replace(all: true)
        XCTAssertEqual(file.text, afterBoundaryEdit)
        editor.undoManager?.undo()
        XCTAssertEqual(file.text, original)
        XCTAssertEqual(try Data(contentsOf: path), Data(original.utf8))
    }

    func testFloatingFindDoesNotChangeViewportOrGutterAlignment() async throws {
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString + ".txt")
        let original = String(repeating: "keyword visible 中文\n", count: 35)
        try Data(original.utf8).write(to: path)
        defer { try? FileManager.default.removeItem(at: path) }
        let file = FileTab(path: path.path, backend: LocalWorkspaceBackend.shared,
                           workspaceIdentity: nil)
        try await file.waitForText()
        let host = NSHostingView(rootView: AnyView(FileViewerView(file: file)))
        let window = NSWindow(contentRect: NSRect(x: -900, y: -900, width: 800, height: 500),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        window.orderFront(nil)
        host.layoutSubtreeIfNeeded()
        let editor = try XCTUnwrap(mountedEditor(in: host))
        let scroll = try XCTUnwrap(editor.enclosingScrollView)
        let gutter = try XCTUnwrap(editor.gutterView)
        let container = try XCTUnwrap(scroll.superview as? SourceEditorContainer)
        let highlight = NSColor(srgbRed: 0.9, green: 0.12, blue: 0.15, alpha: 1)
        editor.backgroundColor = .clear
        scroll.backgroundColor = .black
        gutter.backgroundColor = .black
        editor.highlightSelectedLine = true
        editor.selectedLineHighlightColor = highlight
        gutter.selectedLineHighlightColor = highlight
        editor.setSelectedRange(NSRange(location: 0, length: 0))

        func verify(_ stage: String) throws {
            host.layoutSubtreeIfNeeded()
            scroll.layoutSubtreeIfNeeded()
            // A SwiftUI update reapplies the editor theme. Set the synthetic
            // diagnostic palette after layout, before sampling the actual rows.
            editor.backgroundColor = .clear
            scroll.backgroundColor = .black
            gutter.backgroundColor = .black
            editor.selectedLineHighlightColor = highlight
            gutter.selectedLineHighlightColor = highlight
            editor.needsDisplay = true
            gutter.needsDisplay = true
            window.displayIfNeeded()
            let image = try XCTUnwrap(container.bitmapImageRepForCachingDisplay(in: container.bounds))
            container.cacheDisplay(in: container.bounds, to: image)
            let scale = CGFloat(image.pixelsWide) / container.bounds.width
            let gutterRect = container.convert(gutter.bounds, from: gutter)
            let textRect = container.convert(scroll.contentView.bounds, from: scroll.contentView)
            func tintedY(at x: Int) -> [Int] {
                (0..<image.pixelsHigh).filter { y in
                    guard let c = image.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB)
                    else { return false }
                    return c.redComponent - c.greenComponent > 0.45
                        && c.redComponent - c.blueComponent > 0.45
                }
            }
            let gutter = tintedY(at: min(image.pixelsWide - 1, Int((gutterRect.minX + 2) * scale)))
            let text = tintedY(at: max(0, Int((textRect.maxX - 80) * scale)))
            XCTAssertGreaterThan(gutter.count, 8, "\(stage): gutter must draw the caret row")
            XCTAssertGreaterThan(text.count, 8, "\(stage): editor must draw the caret row")
            if let firstGutter = gutter.first, let firstText = text.first {
                XCTAssertLessThanOrEqual(abs(firstGutter - firstText), Int(2 * scale),
                    "\(stage): native gutter must align with the text after find-bar layout")
            }
        }

        try verify("before find")
        let clip = scroll.contentView
        let initialInsets = clip.contentInsets
        let initialBounds = clip.bounds
        XCTAssertTrue(window.makeFirstResponder(editor))
        func checkViewport(_ stage: String, expected: CGRect) throws {
            host.layoutSubtreeIfNeeded()
            scroll.layoutSubtreeIfNeeded()
            XCTAssertEqual(clip.contentInsets.top, initialInsets.top, accuracy: 0.5, stage)
            XCTAssertEqual(clip.bounds.minY, expected.minY, accuracy: 1, stage)
            XCTAssertEqual(clip.bounds.height, expected.height, accuracy: 1, stage)
            try verify(stage)
        }
        file.textFind.present()
        try await waitForFileTabState { file.textFind.isPresented }
        try checkViewport("find shown", expected: initialBounds)
        file.textFind.present(replacing: true)
        try await waitForFileTabState { file.textFind.showsReplace }
        try checkViewport("replace expanded", expected: initialBounds)
        file.textFind.dismiss()
        try checkViewport("find hidden", expected: initialBounds)

        let middleY: CGFloat = 80
        let lineUnits = ("keyword visible 中文\n" as NSString).length
        editor.setSelectedRange(NSRange(location: lineUnits * 10, length: 0))
        clip.setBoundsOrigin(NSPoint(x: 0, y: middleY))
        scroll.reflectScrolledClipView(clip)
        let middle = clip.bounds
        file.textFind.present()
        try checkViewport("middle find shown", expected: middle)
        XCTAssertEqual(file.editorState.scrollY ?? .nan, Double(middleY), accuracy: 1)
        window.setContentSize(NSSize(width: 620, height: 380))
        host.layoutSubtreeIfNeeded()
        scroll.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(clip.bounds.minY, middleY, accuracy: 1)
        try verify("middle find resized")
        clip.setBoundsOrigin(NSPoint(x: 0, y: 32))
        scroll.reflectScrolledClipView(clip)
        XCTAssertEqual(file.editorState.scrollY ?? .nan, 32, accuracy: 1)
        host.rootView = AnyView(Color.clear)
        try await waitForFileTabState {
            host.layoutSubtreeIfNeeded()
            return file.editorView == nil
        }
        host.rootView = AnyView(FileViewerView(file: file))
        try await waitForFileTabState {
            host.layoutSubtreeIfNeeded()
            return self.mountedEditor(in: host) === editor
        }
        scroll.layoutSubtreeIfNeeded()
        XCTAssertTrue(file.textFind.isPresented)
        XCTAssertEqual(clip.bounds.minY, 32, accuracy: 1)
        file.textFind.dismiss()
        XCTAssertEqual(clip.bounds.minY, 32, accuracy: 1)
        XCTAssertEqual(file.editorState.scrollY ?? .nan, 32, accuracy: 1)
        XCTAssertEqual(try Data(contentsOf: path), Data(original.utf8))
        XCTAssertFalse(file.isDirty)
    }

    func testHundredThousandLineDirtyStateDoesNotRescanOnEachNativeKeystroke() async throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".swift")
        defer { try? FileManager.default.removeItem(at: path) }
        let original = String(repeating: "let word = \"中文 👋\"\n", count: 100_000)
        try original.write(to: path, atomically: true, encoding: .utf8)
        let file = FileTab(path: path.path, backend: LocalWorkspaceBackend.shared,
                           workspaceIdentity: nil)
        try await file.waitForText()
        file.autoSaveSuspendedForClose = true
        let host = NSHostingView(rootView: AnyView(FileViewerView(file: file)))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 500),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        window.orderFront(nil)
        host.layoutSubtreeIfNeeded()
        let editor = try XCTUnwrap(mountedEditor(in: host))
        var costs: [Double] = []
        for _ in 0..<4 {
            let start = CFAbsoluteTimeGetCurrent()
            editor.insertText("X", replacementRange: NSRange(location: 0, length: 0))
            costs.append((CFAbsoluteTimeGetCurrent() - start) * 1_000)
            editor.insertText("", replacementRange: NSRange(location: 0, length: 1))
        }
        costs.sort()
        print("P2_NATIVE_DIRTY_HOT_INPUT median_ms=\(costs[2]) max_ms=\(costs[3])")
        XCTAssertLessThan(costs[2], 32, "One inserted code unit must not rebuild the whole UTF-16 count map")
        XCTAssertEqual(editor.string, original)
        XCTAssertFalse(file.isDirty)
    }

    func testOffscreenNativeAppendAndPreviewStayBoundedAtTextCapacity() async throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".txt")
        defer { try? FileManager.default.removeItem(at: path) }
        let content = "head 中文👋\r\n" + String(repeating: "q", count: (8 << 20) - 1_000)
        let original = Data(content.utf8)
        XCTAssertLessThan(original.count, 8 << 20)
        try original.write(to: path)
        let file = FileTab(path: path.path, backend: LocalWorkspaceBackend.shared,
                           workspaceIdentity: nil)
        try await file.waitForText()
        XCTAssertNil(file.editorCoordinator)
        let storage = file.nativeTextStorage
        let atStart = file.previewExcerpt(aroundUTF16: nil)
        XCTAssertLessThanOrEqual(atStart.text.utf16.count, 7_000)
        XCTAssertTrue(atStart.text.hasPrefix("head 中文👋\r\n"))
        let inMiddle = file.previewExcerpt(aroundUTF16: 1_000_000)
        XCTAssertLessThanOrEqual(inMiddle.text.utf16.count, 7_000)
        XCTAssertTrue(inMiddle.startsInsideLine)
        XCTAssertEqual(file.lineEndingForAppend().newline, "\r\n")
        XCTAssertEqual(file.lineEndingForAppend().separator, "\r\n")
        file.appendText("\r\nignored\r\n")
        XCTAssertTrue(file.nativeTextStorage === storage)
        XCTAssertTrue(file.isDirty)
        await file.save()
        XCTAssertFalse(file.isDirty)
        XCTAssertEqual(try Data(contentsOf: path), original + Data("\r\nignored\r\n".utf8))
    }

    func testNativeDocumentHasOneFileTabOwnerBeforeMountAndAfterClose() async throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".txt")
        let original = "中文👋 first\r\nsecond\n"
        try Data(original.utf8).write(to: path)
        defer { try? FileManager.default.removeItem(at: path) }
        let file = FileTab(path: path.path, backend: LocalWorkspaceBackend.shared,
                           workspaceIdentity: nil)
        try await file.waitForText()
        file.autoSaveSuspendedForClose = true
        let storage = file.nativeTextStorage
        XCTAssertTrue(file.nativeContentStorage.textStorage === storage)
        XCTAssertNil(file.editorCoordinator)
        XCTAssertEqual(storage.string, original)

        storage.replaceCharacters(in: NSRange(location: storage.length, length: 0),
                                  with: "offline addition\n")
        try await waitForFileTabState { file.isDirty }
        XCTAssertEqual(file.text, original + "offline addition\n")
        let host = NSHostingView(rootView: AnyView(FileViewerView(file: file)))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 500),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        window.orderFront(nil)
        host.layoutSubtreeIfNeeded()
        let editor = try XCTUnwrap(mountedEditor(in: host))
        XCTAssertTrue(editor.textStorage === storage)
        XCTAssertTrue(editor.nativeContentManager === file.nativeContentStorage)
        editor.insertText("X", replacementRange: NSRange(location: 0, length: 0))
        XCTAssertTrue(file.text.hasPrefix("X"))
        XCTAssertTrue(storage.string.hasPrefix("X"))

        host.rootView = AnyView(Color.clear)
        try await waitForFileTabState { host.layoutSubtreeIfNeeded(); return file.editorView == nil }
        XCTAssertTrue(file.nativeTextStorage === storage)
        host.rootView = AnyView(FileViewerView(file: file))
        try await waitForFileTabState {
            host.layoutSubtreeIfNeeded()
            return self.mountedEditor(in: host) === editor
        }
        XCTAssertTrue(editor.textStorage === file.nativeTextStorage)
        file.retireContent()
        XCTAssertEqual(storage.length, 0, "Closing must release the original native buffer")
        XCTAssertFalse(editor.undoManager?.canUndo ?? true)
    }

    func testDetachedEditorAppendKeepsSameNativeDocumentAndUndo() async throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".txt")
        let original = "first 中文👋\n"
        try Data(original.utf8).write(to: path)
        defer { try? FileManager.default.removeItem(at: path) }
        let file = FileTab(path: path.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        try await file.waitForText()
        file.autoSaveSuspendedForClose = true
        let host = NSHostingView(rootView: AnyView(FileViewerView(file: file)))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 500),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        window.orderFront(nil)
        host.layoutSubtreeIfNeeded()
        let editor = try XCTUnwrap(mountedEditor(in: host))
        editor.insertText("// prior\n", replacementRange: NSRange(location: 0, length: 0))
        editor.breakUndoCoalescing()
        XCTAssertTrue(file.isDirty)

        host.rootView = AnyView(Color.clear)
        try await waitForFileTabState { host.layoutSubtreeIfNeeded(); return file.editorView == nil }
        file.appendText("// appended\n")
        let expected = "// prior\n" + original + "// appended\n"
        XCTAssertEqual(file.text, expected)
        XCTAssertEqual(editor.string, expected, "An unmounted retained editor is still the document owner")
        await file.save()
        XCTAssertEqual(try Data(contentsOf: path), Data(expected.utf8))
        XCTAssertFalse(file.isDirty)

        host.rootView = AnyView(FileViewerView(file: file))
        try await waitForFileTabState {
            host.layoutSubtreeIfNeeded()
            return self.mountedEditor(in: host) === editor
        }
        editor.undoManager?.undo()
        XCTAssertEqual(editor.string, "// prior\n" + original)
        XCTAssertEqual(file.text, editor.string)
        XCTAssertTrue(file.isDirty)
    }

    func testUnpairedOffscreenChangesBeforeAppendKeepTheActualDraft() async throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".txt")
        defer { try? FileManager.default.removeItem(at: path) }
        try Data("abc".utf8).write(to: path)
        let file = FileTab(path: path.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        try await file.waitForText()
        file.autoSaveSuspendedForClose = true
        XCTAssertNil(file.editorCoordinator)
        file.nativeTextStorage.replaceCharacters(in: NSRange(location: 0, length: 2), with: "ba")
        file.nativeTextStorage.replaceCharacters(in: NSRange(location: 2, length: 1), with: "")
        file.appendText("c")
        XCTAssertTrue(file.isDirty)
        await file.save()
        XCTAssertFalse(file.isDirty)
        XCTAssertEqual(try Data(contentsOf: path), Data("bac".utf8))
    }

    func testNativeInsertionRevertRequiresTheSameRangeAndUnchangedBaseline() async throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".txt")
        defer { try? FileManager.default.removeItem(at: path) }
        try Data("ab".utf8).write(to: path)
        let file = FileTab(path: path.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        try await file.waitForText()
        file.autoSaveSuspendedForClose = true
        let host = NSHostingView(rootView: FileViewerView(file: file))
        let window = NSWindow(contentRect: NSRect(x: -980, y: -980, width: 800, height: 460),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        window.orderFront(nil)
        host.layoutSubtreeIfNeeded()
        let editor = try XCTUnwrap(mountedEditor(in: host))
        let start = NSRange(location: 0, length: 0)
        let first = NSRange(location: 0, length: 1)
        editor.insertText("👋", replacementRange: start)
        editor.insertText("", replacementRange: NSRange(location: 0, length: 2))
        XCTAssertFalse(file.isDirty)
        editor.insertText("b", replacementRange: start)
        editor.insertText("", replacementRange: NSRange(location: 2, length: 1))
        XCTAssertEqual(file.text, "ba")
        XCTAssertTrue(file.isDirty)
        editor.insertText("ab", replacementRange: NSRange(location: 0, length: 2))
        XCTAssertFalse(file.isDirty)
        editor.insertText("X", replacementRange: start)
        file.nativeTextStorage.replaceCharacters(in: NSRange(location: 1, length: 2), with: "ba")
        editor.insertText("", replacementRange: first)
        XCTAssertEqual(file.text, "ba")
        XCTAssertTrue(file.isDirty)
        await file.save()
        XCTAssertFalse(file.isDirty)
        editor.insertText("Y", replacementRange: start)
        await file.save()
        XCTAssertFalse(file.isDirty)
        editor.insertText("", replacementRange: first)
        XCTAssertTrue(file.isDirty)
        XCTAssertEqual(file.text, "ba")
        XCTAssertEqual(try Data(contentsOf: path), Data("Yba".utf8))
    }

    func testNativeReorderAndInFlightSaveKeepExactDirtyBytes() async throws {
        let path = "/fixture/\(UUID().uuidString)-permutation.txt"
        let original = "abc 中文👋\r\n"
        let backend = EditorWorkspaceFixture(path: path, contents: Data(original.utf8))
        let file = FileTab(path: path, backend: backend, workspaceIdentity: nil)
        try await file.waitForText()
        file.autoSaveSuspendedForClose = true

        let host = NSHostingView(rootView: FileViewerView(file: file))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 500),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        window.orderFront(nil)
        host.layoutSubtreeIfNeeded()
        let editor = try XCTUnwrap(mountedEditor(in: host))
        editor.insertText("ba", replacementRange: NSRange(location: 0, length: 2))
        editor.breakUndoCoalescing()
        XCTAssertEqual(file.text, "bac 中文👋\r\n")
        XCTAssertTrue(file.isDirty, "Equal code-unit frequencies do not prove equal bytes")

        let saving = Task { await file.save() }
        try await waitForFileTabState { await backend.writingPath == path }
        editor.insertText("ab", replacementRange: NSRange(location: 0, length: 2))
        editor.breakUndoCoalescing()
        XCTAssertEqual(Data(file.text.utf8), Data(original.utf8))
        XCTAssertTrue(file.isDirty, "An inverse edit cannot discard an in-flight revision before publication is known")
        await backend.finishWrite()
        await saving.value
        XCTAssertTrue(file.isDirty, "An in-flight write establishes a new baseline")
        let stale = await backend.data(at: path)
        XCTAssertEqual(stale, Data("bac 中文👋\r\n".utf8))

        let secondSave = Task { await file.save() }
        try await waitForFileTabState { await backend.writingPath == path }
        await backend.finishWrite()
        await secondSave.value
        XCTAssertFalse(file.isDirty)
        let final = await backend.data(at: path)
        XCTAssertEqual(final, Data(original.utf8))
    }

    func testCanonicalEquivalentNativeReplacementUndoAndSavePreserveBytes() async throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".txt")
        let composed = "café 中文👋\r\n"
        let decomposed = "cafe\u{301} 中文👋\r\n"
        try Data(composed.utf8).write(to: path)
        defer { try? FileManager.default.removeItem(at: path) }
        let file = FileTab(path: path.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        try await file.waitForText()
        file.autoSaveSuspendedForClose = true
        let host = NSHostingView(rootView: FileViewerView(file: file))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 500),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        window.orderFront(nil)
        host.layoutSubtreeIfNeeded()
        let editor = try XCTUnwrap(mountedEditor(in: host))
        editor.insertText(decomposed, replacementRange: NSRange(location: 0, length: composed.utf16.count))
        editor.breakUndoCoalescing()
        XCTAssertEqual(Data(editor.string.utf8), Data(decomposed.utf8))
        XCTAssertEqual(Data(file.text.utf8), Data(decomposed.utf8))
        XCTAssertTrue(file.isDirty)
        editor.undoManager?.undo()
        XCTAssertEqual(Data(file.text.utf8), Data(composed.utf8))
        XCTAssertFalse(file.isDirty)
        editor.undoManager?.redo()
        XCTAssertTrue(file.isDirty)
        await file.save()
        XCTAssertEqual(try Data(contentsOf: path), Data(decomposed.utf8))
        XCTAssertFalse(file.isDirty)
        editor.setMarkedText("中文", selectedRange: NSRange(location: 2, length: 0),
                             replacementRange: NSRange(location: 0, length: decomposed.utf16.count))
        editor.setMarkedText("中文👋", selectedRange: NSRange(location: 4, length: 0),
                             replacementRange: NSRange(location: NSNotFound, length: 0))
        editor.insertText("中文👋", replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertEqual(Data(file.text.utf8), Data("中文👋".utf8))
        await file.save()
        XCTAssertEqual(try Data(contentsOf: path), Data("中文👋".utf8))
    }

    func testHundredThousandLineSwiftFileCanLoadAbovePreviousCapacity() async throws {
        let source = (0..<100_000).map { row in
            "let value_\(row) = \(row) // 中文 👋 edit undo find verify\n"
        }.joined()
        let data = Data(source.utf8)
        XCTAssertGreaterThan(data.count, 5 << 20)
        XCTAssertLessThan(data.count, 8 << 20)

        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".swift")
        try data.write(to: path)
        defer { try? FileManager.default.removeItem(at: path) }

        let file = FileTab(path: path.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        try await file.waitForText()
        XCTAssertEqual(Data(file.text.utf8), data)
        file.autoSaveSuspendedForClose = true

        let host = NSHostingView(rootView: FileViewerView(file: file))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFront(nil)
        defer { window.close() }
        let deadline = Date().addingTimeInterval(10)
        while mountedEditor(in: host) == nil, Date() < deadline {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(10))
        }
        let editor = try XCTUnwrap(mountedEditor(in: host))
        for position in [0, source.utf16.count / 2, source.utf16.count - 1, 0] {
            editor.scrollRangeToVisible(NSRange(location: position, length: 0))
            editor.layoutSubtreeIfNeeded()
            let visible = try XCTUnwrap(editor.nativeLayoutManager.textViewportLayoutController.viewportRange)
            let range = NSRange(visible, in: editor.nativeContentManager)
            XCTAssertLessThanOrEqual(range.location, position)
            XCTAssertGreaterThanOrEqual(NSMaxRange(range), position)
        }

        let appended = "let appended = \"中文 👋\"\n"
        editor.insertText(appended, replacementRange: NSRange(location: source.utf16.count, length: 0))
        editor.breakUndoCoalescing()
        XCTAssertEqual(Data(file.text.utf8), data + Data(appended.utf8))
        XCTAssertTrue(file.isDirty)
        editor.undoManager?.undo()
        XCTAssertEqual(Data(file.text.utf8), data)
        XCTAssertFalse(file.isDirty)
        editor.undoManager?.redo()
        XCTAssertEqual(Data(file.text.utf8), data + Data(appended.utf8))
        XCTAssertTrue(file.isDirty)
        await file.save()
        XCTAssertEqual(try Data(contentsOf: path), data + Data(appended.utf8))
        XCTAssertFalse(file.isDirty)
    }

    func testSixtyFourMiBFileTabRemainsRejectedAfterIndependentCapacityTrial() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("bailey-64m-boundary-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("rejected.swift")
        let original = Data(repeating: 0x41, count: 64 << 20)
        try original.write(to: path)
        let file = FileTab(path: path.path, backend: LocalWorkspaceBackend.shared,
                           workspaceIdentity: nil)
        do {
            try await file.waitForText()
            XCTFail("64 MiB must not be opened as a partial writable file")
        } catch {}
        guard case .unavailable(let reason) = file.content else {
            return XCTFail("Expected a capacity error")
        }
        XCTAssertEqual(reason, String(localized: "File is too large to open", table: "Workspace"))
        XCTAssertEqual(try Data(contentsOf: path), original)
        XCTAssertFalse(file.isDirty)
    }

    func testThirtyTwoMiBFileTabActuallyEditsAndPublishesExactLocalBytes() async throws {
        let limit = 32 << 20
        let settings = AppSettings.shared
        let previousWrap = settings.editorWrapMode
        settings.editorWrapMode = .off
        defer { settings.editorWrapMode = previousWrap }
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("bailey-filetab-32m-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("unicode.swift")
        let row = "let row = \"中文👋\" // "
            + String(repeating: "abc_DEF01", count: 32) + "\r\n"
        // Leave room for a real save, so the new bytes remain reopenable.
        let baselineBytes = limit - 64
        let prefix = String(repeating: row, count: baselineBytes / row.utf8.count)
        let source = prefix + String(repeating: "x", count: baselineBytes - prefix.utf8.count)
        XCTAssertEqual(source.utf8.count, baselineBytes)
        let originalBytes = Data(source.utf8)
        try originalBytes.write(to: path)

        let file = FileTab(path: path.path, backend: LocalWorkspaceBackend.shared,
                           workspaceIdentity: nil)
        let readStarted = CFAbsoluteTimeGetCurrent()
        try await file.waitForText()
        let loadMs = (CFAbsoluteTimeGetCurrent() - readStarted) * 1_000
        XCTAssertEqual(Data(file.text.utf8), originalBytes)
        file.autoSaveSuspendedForClose = true

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: FileViewerView(file: file, isFocused: false))
        let mountStarted = CFAbsoluteTimeGetCurrent()
        window.contentView = host
        window.orderFront(nil)
        let deadline = Date().addingTimeInterval(20)
        while mountedEditor(in: host) == nil, Date() < deadline {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(10))
        }
        let editor = try XCTUnwrap(mountedEditor(in: host))
        let mountedMs = (CFAbsoluteTimeGetCurrent() - mountStarted) * 1_000
        XCTAssertEqual(editor.textStorage?.length, source.utf16.count)
        print("P2_FILETAB_CAPACITY bytes=\(limit) load_ms=\(loadMs) mount_ms=\(mountedMs)")

        let length = try XCTUnwrap(editor.textStorage).length
        let navigationStarted = CFAbsoluteTimeGetCurrent()
        for visit in 0..<17 {
            let position = length * ((visit * 7) % 17) / 17
            editor.scrollRangeToVisible(NSRange(location: position, length: 0))
            editor.layoutSubtreeIfNeeded()
            let visible = try XCTUnwrap(editor.nativeLayoutManager.textViewportLayoutController.viewportRange)
            let range = NSRange(visible, in: editor.nativeContentManager)
            XCTAssertLessThanOrEqual(range.location, position)
            XCTAssertGreaterThanOrEqual(NSMaxRange(range), position)
        }
        print("P2_FILETAB_32M_PHASE navigation17_ms=\((CFAbsoluteTimeGetCurrent() - navigationStarted) * 1_000)")
        let scroll = try XCTUnwrap(editor.enclosingScrollView)
        let findStarted = CFAbsoluteTimeGetCurrent()
        XCTAssertFalse(editor.usesFindBar)
        XCTAssertTrue(window.makeFirstResponder(editor))
        file.textFind.present()
        try await waitForFileTabState { file.textFind.isPresented }
        let find = file.textFind
        let expectedMatches = (baselineBytes / row.utf8.count) * 32
        find.query = "abc_DEF01"
        let findDeadline = ContinuousClock.now.advanced(by: .seconds(60))
        while find.total == nil, ContinuousClock.now < findDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(find.total, expectedMatches)
        let firstHit = (source as NSString).range(of: find.query)
        let lastHit = (source as NSString).range(of: find.query, options: .backwards)
        XCTAssertEqual(Array(find.visibleMatches(in: lastHit)), [lastHit])
        editor.setSelectedRange(lastHit)
        find.navigate(forward: true)
        XCTAssertEqual(editor.selectedRange(), firstHit)
        XCTAssertEqual(find.current, 0)
        find.navigate(forward: false)
        XCTAssertEqual(editor.selectedRange(), lastHit)
        XCTAssertEqual(find.current, expectedMatches - 1)
        print("P2_FILETAB_32M_FIND matches=\(expectedMatches) duration_ms=\((CFAbsoluteTimeGetCurrent() - findStarted) * 1_000)")
        file.textFind.present(replacing: true)
        XCTAssertTrue(find.showsReplace)
        file.textFind.dismiss()
        XCTAssertFalse(find.isPresented)
        XCTAssertTrue(find.visibleMatches(in: lastHit).isEmpty)
        XCTAssertFalse(file.isDirty)
        let multiStarted = CFAbsoluteTimeGetCurrent()

        // Two disjoint real selections must keep one undo transaction.
        let originalText = source as NSString
        let first = originalText.range(of: "中文👋")
        let second = originalText.range(of: "中文👋", range: NSRange(
            location: NSMaxRange(first), length: originalText.length - NSMaxRange(first)
        ))
        XCTAssertNotEqual(first.location, NSNotFound)
        XCTAssertNotEqual(second.location, NSNotFound)
        editor.selectedRanges = [NSValue(range: first), NSValue(range: second)]
        editor.insertText("🪨", replacementRange: .notFound)
        editor.breakUndoCoalescing()
        XCTAssertTrue(file.isDirty)
        editor.undoManager?.undo()
        XCTAssertFalse(file.isDirty)
        let multiMs = (CFAbsoluteTimeGetCurrent() - multiStarted) * 1_000
        print("P2_FILETAB_32M_PHASE multi_ms=\(multiMs)")
        XCTAssertEqual(file.text, source)
        XCTAssertLessThan(multiMs, 3_000, "Multi-cursor undo must not rebuild the whole file on the main actor")
        let imeStarted = CFAbsoluteTimeGetCurrent()

        // Real marked-text composition must not copy or corrupt a large buffer.
        editor.setSelectedRange(NSRange(location: 0, length: 0))
        editor.setMarkedText("n", selectedRange: NSRange(location: 1, length: 0),
                             replacementRange: .notFound)
        editor.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0),
                             replacementRange: .notFound)
        editor.insertText("你🐈", replacementRange: .notFound)
        editor.breakUndoCoalescing()
        XCTAssertTrue(file.isDirty)
        editor.undoManager?.undo()
        XCTAssertFalse(file.isDirty)
        let imeMs = (CFAbsoluteTimeGetCurrent() - imeStarted) * 1_000
        print("P2_FILETAB_32M_PHASE ime_ms=\(imeMs)")
        XCTAssertEqual(file.text, source)
        XCTAssertLessThan(imeMs, 3_000, "IME undo must not rebuild the whole file on the main actor")

        let wrapStarted = CFAbsoluteTimeGetCurrent()
        editor.configureWrapping(true, viewportWidth: scroll.contentView.bounds.width)
        editor.configureWrapping(false, viewportWidth: scroll.contentView.bounds.width)
        let wrapMs = (CFAbsoluteTimeGetCurrent() - wrapStarted) * 1_000
        print("P2_FILETAB_32M_PHASE wrap_roundtrip_ms=\(wrapMs)")
        XCTAssertEqual(editor.string, source)
        XCTAssertFalse(file.isDirty)
        XCTAssertLessThan(wrapMs, 1_500, "Toggling wrap must not reshape every cached line again")
        let originalAppearance = window.appearance
        for appearance in [NSAppearance.Name.darkAqua, .aqua] {
            window.appearance = NSAppearance(named: appearance)
            host.layoutSubtreeIfNeeded()
            XCTAssertTrue(editor.textStorage === file.nativeTextStorage)
            XCTAssertFalse(file.isDirty)
        }
        window.appearance = originalAppearance

        // Each distant edit starts on a real logical row boundary, never in
        // the middle of a UTF-16 surrogate pair. No full-text assertion per key.
        let rowUnits = row.utf16.count
        let rowCount = prefix.utf16.count / rowUnits
        let distantStarted = CFAbsoluteTimeGetCurrent()
        for visit in 0..<17 {
            let rowIndex = rowCount * ((visit * 7) % 17) / 17
            let offset = rowIndex * rowUnits
            editor.insertText("Q", replacementRange: NSRange(location: offset, length: 0))
            XCTAssertTrue(file.isDirty)
            editor.insertText("", replacementRange: NSRange(location: offset, length: 1))
            XCTAssertFalse(file.isDirty)
        }
        print("P2_FILETAB_32M_PHASE distant17_edits_ms=\((CFAbsoluteTimeGetCurrent() - distantStarted) * 1_000)")
        XCTAssertEqual(Data(file.text.utf8), originalBytes)

        for (label, offset) in [("head", 0), ("tail", source.utf16.count)] {
            let insertedAt = CFAbsoluteTimeGetCurrent()
            editor.insertText("Q", replacementRange: NSRange(location: offset, length: 0))
            let insertedMs = (CFAbsoluteTimeGetCurrent() - insertedAt) * 1_000
            let deletedAt = CFAbsoluteTimeGetCurrent()
            editor.insertText("", replacementRange: NSRange(location: offset, length: 1))
            let deletedMs = (CFAbsoluteTimeGetCurrent() - deletedAt) * 1_000
            print("P2_FILETAB_32M_NATIVE_EDIT position=\(label) insert_ms=\(insertedMs) delete_ms=\(deletedMs)")
            XCTAssertLessThan(deletedMs, 200, "Deleting the last typed character must not encode 32 MiB on the main actor")
            XCTAssertEqual(file.text, source)
            if ProcessInfo.processInfo.environment["BAILEY_LARGE_EDITOR_BENCHMARK"] == "1" {
                let firstUnit = NSRange(location: 0, length: 1)
                let insertion = NSRange(location: offset, length: 0)
                let deletion = NSRange(location: offset, length: 1)
                for trial in 0..<30 {
                    for remainsDirty in [trial.isMultiple(of: 2), !trial.isMultiple(of: 2)] {
                        if remainsDirty { editor.insertText("L", replacementRange: firstUnit) }
                        XCTAssertEqual(file.isDirty, remainsDirty)
                        editor.insertText("Q", replacementRange: insertion)
                        XCTAssertTrue(file.isDirty)
                        let started = ProcessInfo.processInfo.systemUptime
                        editor.insertText("", replacementRange: deletion)
                        let elapsed = (ProcessInfo.processInfo.systemUptime - started) * 1_000
                        XCTAssertEqual(file.isDirty, remainsDirty)
                        print("FILETAB_DELETE position=\(label) trial=\(trial) dirty=\(remainsDirty) ms=\(elapsed)")
                        if remainsDirty { editor.insertText("l", replacementRange: firstUnit) }
                        XCTAssertFalse(file.isDirty)
                    }
                }
                XCTAssertEqual(Data(file.text.utf8), originalBytes)
            }
        }
        let before = "前缀👋\r\n"
        editor.insertText(before, replacementRange: NSRange(location: 0, length: 0))
        editor.breakUndoCoalescing()
        let after = "\r\n末尾中文👋"
        editor.insertText(after, replacementRange: NSRange(
            location: try XCTUnwrap(editor.textStorage).length, length: 0
        ))
        editor.breakUndoCoalescing()
        XCTAssertTrue(file.isDirty)
        editor.undoManager?.undo()
        editor.undoManager?.redo()
        XCTAssertTrue(file.isDirty)

        let expected = Data((before + source + after).utf8)
        XCTAssertLessThanOrEqual(expected.count, limit)
        XCTAssertEqual(Data(file.text.utf8), expected)
        let saveStarted = CFAbsoluteTimeGetCurrent()
        await file.save()
        let saveMs = (CFAbsoluteTimeGetCurrent() - saveStarted) * 1_000
        print("P2_FILETAB_CAPACITY_SAVE bytes=\(expected.count) save_ms=\(saveMs)")
        XCTAssertNil(file.saveError)
        XCTAssertFalse(file.isDirty)
        XCTAssertEqual(try Data(contentsOf: path), expected)

        // Closing releases the single native owner even if an AppKit host
        // still retains its old view until the next run loop.
        let originalStorage = file.nativeTextStorage
        file.retireContent()
        XCTAssertEqual(originalStorage.length, 0)
        XCTAssertNil(file.editorCoordinator)
        XCTAssertNil(file.preparedLineWidths)
        let reopened = FileTab(path: path.path, backend: LocalWorkspaceBackend.shared,
                               workspaceIdentity: nil)
        try await reopened.waitForText()
        XCTAssertEqual(Data(reopened.text.utf8), expected)
    }

    func testNativeReadOnlyRejectsAXValueAndSelectionReplacement() {
        let editor = FocusReportingTextView()
        editor.string = "original"
        editor.isEditable = false
        editor.setSelectedRange(NSRange(location: 0, length: 8))
        XCTAssertFalse(editor.isAccessibilitySelectorAllowed(#selector(editor.setAccessibilityValue(_:))))
        editor.setAccessibilityValue("overwritten")
        XCTAssertEqual(editor.string, "original")
        editor.setAccessibilitySelectedText("overwritten selection")
        XCTAssertEqual(editor.string, "original")
        XCTAssertEqual(editor.accessibilityValue() as? String, "original")
    }

    func testWritableNativeAXValueReplacementUpdatesDirtyStateAndDisk() async throws {
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString + ".txt")
        try Data("original\n".utf8).write(to: path)
        defer { try? FileManager.default.removeItem(at: path) }
        let file = FileTab(path: path.path, backend: LocalWorkspaceBackend.shared,
                           workspaceIdentity: nil)
        try await file.waitForText()
        file.autoSaveSuspendedForClose = true
        let host = NSHostingView(rootView: AnyView(FileViewerView(file: file)))
        let window = NSWindow(contentRect: NSRect(x: -900, y: -900, width: 600, height: 400),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        window.orderFront(nil)
        host.layoutSubtreeIfNeeded()
        let editor = try XCTUnwrap(mountedEditor(in: host))
        XCTAssertTrue(editor.isEditable)
        editor.setAccessibilityValue("updated via AX\n")
        XCTAssertEqual(editor.string, "updated via AX\n")
        XCTAssertEqual(file.text, "updated via AX\n",
                       "Native AX input must update the file model before Save")
        XCTAssertTrue(file.isDirty)
        await file.save()
        XCTAssertEqual(try String(contentsOf: path, encoding: .utf8), "updated via AX\n")
        XCTAssertFalse(file.isDirty)
    }

    func testMountedEditorDisconnectReconnectKeepsNativeBufferAndUndo() async throws {
        let sshHost = "editor-" + UUID().uuidString
        let project = Project(customDirectory: "/fixture", sshHost: sshHost, layout: .init())
        defer { project.terminateAll() }
        SSHHostWorkspaces.setConnected(true, for: sshHost)
        let backend = EditorWorkspaceFixture(path: "/fixture/file.txt", contents: Data("original".utf8))
        let file = FileTab(path: "/fixture/file.txt", backend: backend,
                           workspaceIdentity: "ssh:" + sshHost)
        try await file.waitForText()
        file.autoSaveSuspendedForClose = true
        file.replaceFixtureText("unsaved")
        file.refreshDirtyState()
        project.append(PaneTab(content: .file(file)))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 500),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: FileViewerView(file: file))
        window.contentView = host
        window.orderFront(nil)
        try await waitForFileTabState { host.layoutSubtreeIfNeeded(); return self.mountedEditor(in: host) != nil }
        let editor = try XCTUnwrap(mountedEditor(in: host))
        XCTAssertTrue(editor.isEditable)

        SSHHostWorkspaces.setConnected(false, for: "another-" + UUID().uuidString)
        host.layoutSubtreeIfNeeded()
        XCTAssertNil(file.readOnlyReason)
        XCTAssertTrue(editor.isEditable)

        SSHHostWorkspaces.setConnected(false, for: sshHost)
        XCTAssertNotNil(file.readOnlyReason)
        try await waitForFileTabState { host.layoutSubtreeIfNeeded(); return !editor.isEditable }
        editor.setAccessibilityValue("must not replace")
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: window.windowNumber, context: nil,
            characters: "x", charactersIgnoringModifiers: "x", isARepeat: false, keyCode: 7))
        editor.keyDown(with: event)
        XCTAssertEqual(editor.string, "unsaved")
        XCTAssertEqual(file.text, "unsaved")
        XCTAssertTrue(file.isDirty)

        SSHHostWorkspaces.setConnected(true, for: sshHost)
        XCTAssertNil(file.readOnlyReason)
        try await waitForFileTabState { host.layoutSubtreeIfNeeded(); return editor.isEditable }
        XCTAssertTrue(mountedEditor(in: host) === editor)
        editor.insertText("new ", replacementRange: NSRange(location: 0, length: 0))
        XCTAssertEqual(file.text, "new unsaved")
        editor.breakUndoCoalescing()
        editor.undoManager?.undo()
        XCTAssertEqual(file.text, "unsaved")
        XCTAssertTrue(file.isDirty)
    }

    func testWindowFocusRefreshesOnlyItsMountedFile() async throws {
        let pathA = "/fixture/\(UUID().uuidString)-A.txt"
        let pathB = "/fixture/\(UUID().uuidString)-B.txt"
        let backendA = EditorWorkspaceFixture(path: pathA, contents: Data("original A".utf8))
        let backendB = EditorWorkspaceFixture(path: pathB, contents: Data("original B".utf8))
        let fileA = FileTab(path: pathA, backend: backendA, workspaceIdentity: nil)
        let fileB = FileTab(path: pathB, backend: backendB, workspaceIdentity: nil)
        let windowA = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 450),
                               styleMask: [.titled], backing: .buffered, defer: false)
        let windowB = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 450),
                               styleMask: [.titled], backing: .buffered, defer: false)
        windowA.isReleasedWhenClosed = false
        windowB.isReleasedWhenClosed = false
        defer { windowA.close(); windowB.close() }
        let hostA = NSHostingView(rootView: FileViewerView(file: fileA, presentationWindow: { [weak windowA] in windowA }))
        let hostB = NSHostingView(rootView: FileViewerView(file: fileB, presentationWindow: { [weak windowB] in windowB }))
        windowA.contentView = hostA
        windowB.contentView = hostB
        windowA.orderFront(nil)
        windowB.orderFront(nil)
        try await fileA.waitForText()
        try await fileB.waitForText()
        try await waitForFileTabState {
            hostA.layoutSubtreeIfNeeded()
            hostB.layoutSubtreeIfNeeded()
            return self.mountedEditor(in: hostA) != nil && self.mountedEditor(in: hostB) != nil
        }
        let beforeB = await backendB.readCount
        await backendA.replace(path: pathA, with: Data("external A".utf8))
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: windowA)
        try await waitForFileTabState { fileA.text == "external A" }
        try await Task.sleep(for: .milliseconds(40))
        let afterB = await backendB.readCount
        XCTAssertEqual(afterB, beforeB, "Switching to A must not re-read the mounted file in window B")
        XCTAssertEqual(fileB.text, "original B")
    }

    func testImagePreviewReloadIsScopedToItsWindow() async throws {
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 2,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
            isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0
        ))
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        let path = "/fixture/\(UUID().uuidString).png"
        let backend = EditorWorkspaceFixture(path: path, contents: png)
        let file = FileTab(path: path, backend: backend, workspaceIdentity: nil)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 450),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: FileViewerView(file: file, presentationWindow: { [weak window] in window }))
        window.contentView = host
        window.orderFront(nil)
        try await waitForFileTabState {
            host.layoutSubtreeIfNeeded()
            if case .image = file.content { return true }
            return false
        }
        let before = await backend.readCount
        let revision = file.reloadRevision
        await backend.pauseOneRead()
        file.refreshWhenSelected()
        try await waitForFileTabState { await backend.pendingReadCount == 1 }
        await backend.finishRead()
        try await Task.sleep(for: .milliseconds(60))
        if case .image = file.content {} else { XCTFail("Transient read failure must keep preview") }
        XCTAssertNotNil(file.reloadError)
        XCTAssertEqual(file.reloadRevision, revision)
        await backend.replace(path: path, with: Data("external text".utf8))
        let unrelated = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        unrelated.isReleasedWhenClosed = false
        defer { unrelated.close() }
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: unrelated)
        try await Task.sleep(for: .milliseconds(30))
        let afterUnrelated = await backend.readCount
        XCTAssertEqual(afterUnrelated, before + 1, "Other windows must not reload this image")
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
        try await waitForFileTabState { file.text == "external text" }
        let afterOwn = await backend.readCount
        XCTAssertEqual(afterOwn, before + 2)
        XCTAssertNil(file.reloadError)
    }

    func testNativeEditorSurvivesTransientRefreshFailureWithUndo() async throws {
        let path = "/fixture/\(UUID().uuidString)-native.txt"
        let backend = EditorWorkspaceFixture(path: path, contents: Data("original".utf8))
        let file = FileTab(path: path, backend: backend, workspaceIdentity: nil)
        try await file.waitForText()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 750, height: 480),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: FileViewerView(file: file))
        window.contentView = host
        window.orderFront(nil)
        try await waitForFileTabState {
            host.layoutSubtreeIfNeeded()
            return self.mountedEditor(in: host) != nil
        }
        let editor = try XCTUnwrap(mountedEditor(in: host))
        try await Task.sleep(for: .milliseconds(50))
        let revision = file.reloadRevision
        await backend.pauseOneRead()
        file.refreshWhenSelected()
        try await waitForFileTabState { await backend.pendingReadCount == 1 }
        await backend.finishRead()
        try await Task.sleep(for: .milliseconds(100))
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(file.reloadRevision, revision)
        XCTAssertTrue(mountedEditor(in: host) === editor)
        XCTAssertEqual(editor.string, "original")
        XCTAssertNotNil(file.reloadError)
        guard !editor.isEditable else {
            return XCTFail("A stale cached editor must stay read-only until a successful refresh")
        }
        editor.setAccessibilityValue("attempt overwrite")
        XCTAssertEqual(file.text, "original")
        file.refreshWhenSelected()
        try await file.waitForText()
        try await waitForFileTabState { host.layoutSubtreeIfNeeded(); return file.reloadError == nil && editor.isEditable }
        XCTAssertTrue(mountedEditor(in: host) === editor)
        editor.insertText("hello ", replacementRange: NSRange(location: 0, length: 0))
        editor.breakUndoCoalescing()
        XCTAssertEqual(file.text, "hello original")
        editor.undoManager?.undo()
        XCTAssertEqual(file.text, "original")
        XCTAssertFalse(file.isDirty)
        file.autoSaveSuspendedForClose = true
    }

    func testWindowActivationDoesNotRestartInFlightInitialRead() async throws {
        let path = "/fixture/initial.txt"
        let backend = EditorWorkspaceFixture(path: path, contents: Data("initial".utf8))
        await backend.pauseOneRead()
        let file = FileTab(path: path, backend: backend, workspaceIdentity: nil)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 500),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: FileViewerView(file: file, presentationWindow: { [weak window] in window }))
        defer { window.close() }
        window.contentView = host
        window.orderFront(nil)
        host.layoutSubtreeIfNeeded()
        try await waitForFileTabState { await backend.pendingReadCount == 1 }
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
        try await Task.sleep(for: .milliseconds(80))
        let readsDuringLoad = await backend.readCount
        XCTAssertEqual(readsDuringLoad, 1, "Window focus must reuse the pending initial read")
        await backend.finishRead(with: Data("initial".utf8))
        try await file.waitForText()
        XCTAssertEqual(file.text, "initial")
    }

    func testFilesPanelABATabSwitchKeepsEachNativeEditorAndCorrectSaveTarget() async throws {
        let snapshots = SessionStore.load()
        let histories = TerminalHistoryStore.load()
        defer {
            SessionStore.save(snapshots)
            TerminalHistoryStore.save(histories)
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let aPath = root.appendingPathComponent("A.swift")
        let bPath = root.appendingPathComponent("B.swift")
        try "let fileA = \"only A\"\n".write(to: aPath, atomically: true, encoding: .utf8)
        try "let fileB = \"only B\"\n".write(to: bPath, atomically: true, encoding: .utf8)

        let manager = self.workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        manager.addLocalFolders([root])
        let project = try XCTUnwrap(manager.selectedProject)
        func panel(for tab: PaneTab) -> some View {
            PanelContentView(tab: tab, isFocused: false,
                             onFocused: {}, onNewBrowserTab: { _ in }, onNewFileTab: { _ in })
                .id(tab.id)
        }
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1080, height: 700),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }
        // The App's file selection model stays real; the host only mounts the
        // native pane under test, not an entire user-facing workspace.
        manager.openFile(aPath.path)
        let host = NSHostingView(rootView: panel(for: try XCTUnwrap(project.selectedTab)))
        window.contentView = host
        window.orderFront(nil)
        host.layoutSubtreeIfNeeded()
        let a = try XCTUnwrap(project.tabs.compactMap {
            if case .file(let file) = $0.content, file.path == aPath.path { return file }
            return nil
        }.first)
        try await waitForFileTabState {
            host.layoutSubtreeIfNeeded()
            return self.mountedEditor(in: host)?.string == a.text
                && a.editorView?.window === window
        }
        let aEditor = try XCTUnwrap(mountedEditor(in: host))
        XCTAssertEqual(aEditor.string, "let fileA = \"only A\"\n")

        manager.openFile(bPath.path)
        host.rootView = panel(for: try XCTUnwrap(project.selectedTab))
        let b = try XCTUnwrap(project.tabs.compactMap {
            if case .file(let file) = $0.content, file.path == bPath.path { return file }
            return nil
        }.first)
        try await waitForFileTabState {
            host.layoutSubtreeIfNeeded()
            return self.mountedEditor(in: host)?.string == b.text
                && b.editorView?.window === window
        }
        let bEditor = try XCTUnwrap(mountedEditor(in: host))
        XCTAssertFalse(aEditor === bEditor)
        XCTAssertEqual(bEditor.string, "let fileB = \"only B\"\n")

        manager.openFile(aPath.path)
        host.rootView = panel(for: try XCTUnwrap(project.selectedTab))
        try await waitForFileTabState {
            host.layoutSubtreeIfNeeded()
            return self.mountedEditor(in: host) === aEditor
                && a.editorView?.window === window
        }
        XCTAssertEqual(aEditor.string, "let fileA = \"only A\"\n")
        XCTAssertEqual(a.text, aEditor.string)

        // Editing after switching back must never modify B's model or bytes.
        aEditor.insertText("// edited A\n", replacementRange: NSRange(location: 0, length: 0))
        try await waitForFileTabState { a.isDirty }
        XCTAssertEqual(b.text, "let fileB = \"only B\"\n")
        manager.openFile(bPath.path)
        host.rootView = panel(for: try XCTUnwrap(project.selectedTab))
        try await waitForFileTabState {
            host.layoutSubtreeIfNeeded()
            return self.mountedEditor(in: host) === bEditor && !a.isDirty
        }
        XCTAssertEqual(try String(contentsOf: aPath, encoding: .utf8),
                       "// edited A\nlet fileA = \"only A\"\n")
        XCTAssertEqual(try String(contentsOf: bPath, encoding: .utf8),
                       "let fileB = \"only B\"\n")

        bEditor.insertText("// edited B\n", replacementRange: NSRange(location: 0, length: 0))
        try await waitForFileTabState { b.isDirty }
        manager.openFile(aPath.path)
        host.rootView = panel(for: try XCTUnwrap(project.selectedTab))
        try await waitForFileTabState {
            host.layoutSubtreeIfNeeded()
            return self.mountedEditor(in: host) === aEditor && !b.isDirty
        }
        XCTAssertEqual(try String(contentsOf: aPath, encoding: .utf8),
                       "// edited A\nlet fileA = \"only A\"\n")
        XCTAssertEqual(try String(contentsOf: bPath, encoding: .utf8),
                       "// edited B\nlet fileB = \"only B\"\n")
    }

    func testCanceledWidthPreparationCannotPublishObsoleteFileAfterRename() async throws {
        let settings = AppSettings.shared
        let oldWrap = settings.editorWrapMode
        settings.editorWrapMode = .off
        defer { settings.editorWrapMode = oldWrap }
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("bailey-width-rename-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let old = root.appendingPathComponent("large.txt")
        let next = root.appendingPathComponent("small.txt")
        let largeText = (0..<100_000).map { row -> String in
            "语言\(String(UnicodeScalar(0x4E00 + row % 20_000)!))👋\t// \(String(UnicodeScalar(0x4E00 + row / 20_000)!))\r\n"
        }.joined()
        try largeText.write(to: old, atomically: true, encoding: .utf8)
        try "new target 中文👋\n".write(to: next, atomically: true, encoding: .utf8)
        let file = FileTab(path: old.path, backend: LocalWorkspaceBackend.shared,
                           workspaceIdentity: nil)
        file.loadIfNeeded()
        try await Task.sleep(for: .milliseconds(250))
        file.updatePath(next.path)
        try await file.waitForText()
        XCTAssertEqual(file.text, "new target 中文👋\n")
        XCTAssertEqual(file.path, next.path)
        XCTAssertEqual(file.preparedLineWidths?.widths.widths.count, 2)
        // A canceled old worker must not publish a second, obsolete document.
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(file.text, "new target 中文👋\n")
        XCTAssertNil(file.reloadError)
    }

    func testPreparedNativeWidthsInvalidateOnUnshownEditsAndFontMismatch() async throws {
        let settings = AppSettings.shared
        let oldWrap = settings.editorWrapMode
        settings.editorWrapMode = .off
        defer { settings.editorWrapMode = oldWrap }
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("bailey-prepared-width-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let target = root.appendingPathComponent("unicode.txt")
        try "短文字\n".write(to: target, atomically: true, encoding: .utf8)
        let file = FileTab(path: target.path, backend: LocalWorkspaceBackend.shared,
                           workspaceIdentity: nil)
        try await file.waitForText()
        XCTAssertNotNil(file.preparedLineWidths)
        file.replaceFixtureText(String(repeating: "中文👋\t", count: 50))
        XCTAssertNil(file.preparedLineWidths,
                     "Editing before mounting must discard the old bytes' width snapshot")
        let font = TerminalFont.editor()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 440, height: 500),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: SourceTextEditor(
            file: file, font: font, palette: .theme(dark: false),
            wrapLines: false, isFocused: false
        ))
        window.contentView = host
        window.orderFront(nil)
        host.layoutSubtreeIfNeeded()
        let editor = try XCTUnwrap(mountedEditor(in: host))
        XCTAssertEqual(editor.string, file.text)
        XCTAssertGreaterThan(editor.frame.width, editor.enclosingScrollView!.contentView.bounds.width)

        let another = FileTab(path: target.path, backend: LocalWorkspaceBackend.shared,
                              workspaceIdentity: nil)
        try await another.waitForText()
        XCTAssertNotNil(another.preparedLineWidths)
        let larger = NSFont.monospacedSystemFont(ofSize: 24, weight: .regular)
        XCTAssertFalse(another.preparedLineWidths!.font.isEqual(larger))
        let otherWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 440, height: 500),
                                   styleMask: [.titled], backing: .buffered, defer: false)
        otherWindow.isReleasedWhenClosed = false
        defer { otherWindow.close() }
        let otherHost = NSHostingView(rootView: SourceTextEditor(
            file: another, font: larger, palette: .theme(dark: false),
            wrapLines: false, isFocused: false
        ))
        otherWindow.contentView = otherHost
        otherWindow.orderFront(nil)
        otherHost.layoutSubtreeIfNeeded()
        let otherEditor = try XCTUnwrap(mountedEditor(in: otherHost))
        XCTAssertEqual(otherEditor.font, larger)
        XCTAssertNil(another.preparedLineWidths,
                     "A mismatched typography snapshot must not persist after mounting")
    }

    func testFileTabColdUniqueUnicodeMountDoesNotBlockMainActorWithFullWidthShaping() async throws {
        let settings = AppSettings.shared
        let oldWrap = settings.editorWrapMode
        settings.editorWrapMode = .off
        defer { settings.editorWrapMode = oldWrap }
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("bailey-width-load-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("non-repeating.txt")
        let source = (0..<100_000).map { row -> String in
            let first = String(UnicodeScalar(0x4E00 + row % 20_000)!)
            let second = String(UnicodeScalar(0x4E00 + row / 20_000)!)
            return "语言\(second)\(first)👋\t// 中文\r\n"
        }.joined() + String(repeating: "中文👋\t", count: 80)
        try source.write(to: url, atomically: true, encoding: .utf8)
        let file = FileTab(path: url.path, backend: LocalWorkspaceBackend.shared,
                           workspaceIdentity: nil)
        let heartbeat = Task { @MainActor in
            var last = CFAbsoluteTimeGetCurrent()
            var longest = 0.0
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(20))
                let current = CFAbsoluteTimeGetCurrent()
                longest = max(longest, (current - last) * 1_000)
                last = current
            }
            return longest
        }
        await Task.yield()
        let loadStarted = CFAbsoluteTimeGetCurrent()
        try await file.waitForText()
        let loadedMs = (CFAbsoluteTimeGetCurrent() - loadStarted) * 1_000
        heartbeat.cancel()
        let longestMainGap = await heartbeat.value
        print("P2_FILETAB_BACKGROUND_UNIQUE rows=100000 load_ms=\(loadedMs) main_tick_max_ms=\(longestMainGap)")
        XCTAssertLessThan(longestMainGap, 500, "Full font shaping must not monopolize the main actor")
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: SourceTextEditor(
            file: file, font: TerminalFont.editor(),
            palette: .theme(dark: false), wrapLines: false, isFocused: false
        ))
        let started = CFAbsoluteTimeGetCurrent()
        window.contentView = host
        window.orderFront(nil)
        host.layoutSubtreeIfNeeded()
        let editor = try XCTUnwrap(mountedEditor(in: host))
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - started) * 1_000
        print("P2_FILETAB_FIRST_NATIVE_UNIQUE rows=100000 mounted_ms=\(elapsedMs)")
        XCTAssertEqual(editor.string, source)
        let font = TerminalFont.editor()
        let style = NSParagraphStyle.default.mutableCopy() as! NSMutableParagraphStyle
        style.defaultTabInterval = NativeCodeTextView.tabInterval
        let tail = String(repeating: "中文👋\t", count: 80)
        let exactWidth = (tail as NSString).size(withAttributes: [
            .font: font, .paragraphStyle: style
        ]).width
        let clipWidth = try XCTUnwrap(editor.enclosingScrollView).contentView.bounds.width
        let padding = (editor.textContainer?.lineFragmentPadding ?? 5) * 2
        XCTAssertEqual(editor.frame.width, max(clipWidth, ceil(exactWidth + padding)),
                       accuracy: 1, "The background font must match exact on-screen glyph widths")
        XCTAssertLessThan(elapsedMs, 3_000,
                          "Full-document font shaping must not block the actual file view")
    }

    func testLargeDocumentUnwrapKeepsTheMainActorResponsiveAndMeasuresActualWidth() async throws {
        let settings = AppSettings.shared
        let previous = settings.editorWrapMode
        settings.editorWrapMode = .documents
        defer { settings.editorWrapMode = previous }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("long-document.txt")
        let tail = String(repeating: "中文👋\t", count: 80)
        let source = (0..<100_000).map { row -> String in
            let first = String(UnicodeScalar(0x4E00 + row % 20_000)!)
            let second = String(UnicodeScalar(0x4E00 + row / 20_000)!)
            return "语言\(second)\(first)👋\t// 中文\r\n"
        }.joined() + tail
        try source.write(to: path, atomically: true, encoding: .utf8)
        let file = FileTab(path: path.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        defer { file.retireContent() }
        try await file.waitForText()
        let host = NSHostingView(rootView: FileViewerView(file: file, isFocused: false))
        let window = NSWindow(contentRect: NSRect(x: -900, y: -900, width: 520, height: 300),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.contentView = nil; window.close() }
        window.contentView = host
        window.orderFront(nil)
        try await waitForFileTabState {
            host.layoutSubtreeIfNeeded()
            return file.textView?.wrapsAtViewport == true
        }
        let editor = try XCTUnwrap(file.textView)
        let font = TerminalFont.editor()
        let style = NSParagraphStyle.default.mutableCopy() as! NSMutableParagraphStyle
        style.defaultTabInterval = NativeCodeTextView.tabInterval
        let expectedWidth = ceil((tail as NSString).size(withAttributes: [.font: font, .paragraphStyle: style]).width
            + (editor.textContainer?.lineFragmentPadding ?? 5) * 2)
        let heartbeat = Task { @MainActor in
            var last = CFAbsoluteTimeGetCurrent()
            var longest = 0.0
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(20))
                let now = CFAbsoluteTimeGetCurrent()
                longest = max(longest, (now - last) * 1_000)
                last = now
            }
            return longest
        }
        defer { heartbeat.cancel() }
        await Task.yield()
        let start = CFAbsoluteTimeGetCurrent()
        settings.editorWrapMode = .off
        try await waitForFileTabState {
            host.layoutSubtreeIfNeeded()
            return !editor.wrapsAtViewport && abs(editor.frame.width - expectedWidth) <= 1
        }
        let elapsed = (CFAbsoluteTimeGetCurrent() - start) * 1_000
        heartbeat.cancel()
        let gap = await heartbeat.value
        print("WRAP_TOGGLE rows=100000 elapsed_ms=\(elapsed) main_tick_max_ms=\(gap)")
        XCTAssertLessThan(gap, 500, "Changing a display preference must not synchronously shape the whole document")
        XCTAssertFalse(editor.wrapsAtViewport)
        XCTAssertEqual(editor.frame.width, expectedWidth, accuracy: 1)
        XCTAssertTrue(file.textView === editor)
        XCTAssertEqual(editor.string, source)
        XCTAssertFalse(file.isDirty)
        XCTAssertEqual(try Data(contentsOf: path), Data(source.utf8))
    }

    func testUnwrapPreparationFollowsTheLatestEditFontAndModeAndStopsOnRetirement() async throws {
        let settings = AppSettings.shared
        let previous = (settings.editorWrapMode, settings.editorFontSize)
        settings.editorWrapMode = .documents
        settings.editorFontSize = 13
        defer {
            settings.editorWrapMode = previous.0
            settings.editorFontSize = previous.1
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("document.txt")
        let prefix = (0..<100_000).map { row in
            "row \(row) 中文\(String(UnicodeScalar(0x4E00 + row % 20_000)!)) 👋\t\r\n"
        }.joined()
        let oldTail = String(repeating: "i", count: 400)
        let newTail = String(repeating: "港", count: 400)
        let original = prefix + oldTail
        let edited = prefix + newTail
        try original.write(to: path, atomically: true, encoding: .utf8)
        let file = FileTab(path: path.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        defer { file.retireContent() }
        try await file.waitForText()
        file.autoSaveSuspendedForClose = true
        let host = NSHostingView(rootView: FileViewerView(file: file, isFocused: false))
        let window = NSWindow(contentRect: NSRect(x: -900, y: -900, width: 520, height: 300),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.contentView = nil; window.close() }
        window.contentView = host
        window.orderFront(nil)
        try await waitForFileTabState {
            host.layoutSubtreeIfNeeded()
            return file.textView?.wrapsAtViewport == true
        }
        let editor = try XCTUnwrap(file.textView)
        func waitForPreparation() async throws {
            try await waitForFileTabState {
                host.layoutSubtreeIfNeeded()
                return editor.isPreparingSourceWidths
            }
            XCTAssertTrue(editor.isPreparingSourceWidths)
        }
        settings.editorWrapMode = .off
        try await waitForPreparation()
        XCTAssertTrue(editor.replaceDocumentText(in: NSRange(location: prefix.utf16.count, length: oldTail.utf16.count),
                                                 with: newTail))
        XCTAssertEqual(editor.string.utf16.count, original.utf16.count)
        settings.editorFontSize = 18
        settings.editorWrapMode = .all
        try await waitForFileTabState {
            host.layoutSubtreeIfNeeded()
            return editor.wrapsAtViewport && !editor.isPreparingSourceWidths && editor.font == TerminalFont.editor()
        }
        settings.editorWrapMode = .off
        try await waitForPreparation()
        let expectedWidth = ceil((newTail as NSString).size(withAttributes: [.font: TerminalFont.editor()]).width
            + (editor.textContainer?.lineFragmentPadding ?? 5) * 2)
        try await waitForFileTabState {
            host.layoutSubtreeIfNeeded()
            return !editor.wrapsAtViewport && !editor.isPreparingSourceWidths
        }
        XCTAssertEqual(editor.frame.width, expectedWidth, accuracy: 1)
        XCTAssertEqual(editor.string, edited)
        XCTAssertTrue(file.textView === editor)
        XCTAssertTrue(file.isDirty)
        await file.save()
        XCTAssertEqual(try Data(contentsOf: path), Data(edited.utf8))
        settings.editorWrapMode = .all
        try await waitForFileTabState {
            host.layoutSubtreeIfNeeded()
            return editor.wrapsAtViewport
        }
        settings.editorFontSize = 20
        settings.editorWrapMode = .off
        try await waitForPreparation()
        file.retireContent()
        XCTAssertFalse(editor.isPreparingSourceWidths)
        XCTAssertEqual(editor.string, "")
        XCTAssertEqual(try Data(contentsOf: path), Data(edited.utf8))
    }

    func testNativeEditorResignFirstResponderWritesRealFile() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("focus.txt")
        try "original".write(to: url, atomically: true, encoding: .utf8)
        let file = FileTab(path: url.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        try await file.waitForText()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: FileViewerView(file: file))
        window.contentView = host
        window.orderFront(nil)
        host.layoutSubtreeIfNeeded()

        func findEditor(in view: NSView) -> FocusReportingTextView? {
            if let editor = view as? FocusReportingTextView { return editor }
            return view.subviews.lazy.compactMap { findEditor(in: $0) }.first
        }
        let editor = try XCTUnwrap(findEditor(in: host))
        XCTAssertTrue(window.makeFirstResponder(editor))
        editor.insertText("中文😀", replacementRange: NSRange(location: 0, length: 0))
        try await waitForFileTabState { file.isDirty }
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "original")
        XCTAssertTrue(window.makeFirstResponder(nil), "Moving focus away must notify the original editor")
        try await waitForFileTabState { !file.isDirty }
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "中文😀original")
    }

    private func mountedEditor(in view: NSView) -> FocusReportingTextView? {
        if let editor = view as? FocusReportingTextView { return editor }
        return view.subviews.lazy.compactMap { self.mountedEditor(in: $0) }.first
    }
}
