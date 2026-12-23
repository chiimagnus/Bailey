import AppKit
import SwiftUI
import XCTest
@testable import Bailey

@MainActor
final class SourceIndexFollowupTests: XCTestCase {
    private func settle(_ phase: String, _ ready: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(9)
        while !ready() {
            guard Date() < deadline else {
                XCTFail("Did not settle: \(phase)")
                throw WorkspaceError.timedOut
            }
            try await Task.sleep(for: .milliseconds(15))
        }
    }

    func testMountedSourceIndexFollowupsShareOnlyTheNewestUnstartedSnapshot() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("Bailey-IndexFollowups-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try initializeGitFixture(in: directory, name: "Index Followup", email: "followup@invalid")
        let root = LocalPathScope.physicalPath(directory.path)
        let paths = ["one.swift", "two.swift"].map { URL(fileURLWithPath: root).appendingPathComponent($0) }
        let savedText = "let value = 0\n"
        for url in paths { try Data(savedText.utf8).write(to: url) }
        for args in [["add", "."], ["commit", "-qm", "base"]] {
            let result = GitCommandExecution.run(args, in: root)
            guard result.status == 0 else { XCTFail(result.stderr); throw WorkspaceError.notFound }
        }

        let backend = SourceIndexFollowupBackend(root: root)
        let files = paths.map { FileTab(path: $0.path, backend: backend, workspaceIdentity: nil) }
        for file in files {
            try await file.waitForText()
            file.autoSaveSuspendedForClose = true
        }
        let host = NSHostingView(rootView: HStack(spacing: 3) {
            ForEach(files.indices, id: \.self) { index in
                FileViewerView(file: files[index], isFocused: false)
            }
        })
        let window = NSWindow(contentRect: CGRect(x: -1000, y: -1000, width: 760, height: 380),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFront(nil)
        defer {
            for file in files { file.retireContent() }
            window.contentView = nil
            window.close()
        }
        try await settle("mounted native source documents") {
            host.layoutSubtreeIfNeeded()
            return files.allSatisfy { $0.textView?.overviewRuler != nil }
        }
        let editors = try files.map { try XCTUnwrap($0.textView) }
        for (index, editor) in editors.enumerated() {
            editor.insertText("\(index + 2)", replacementRange: (editor.string as NSString).range(of: "0"))
        }
        try await settle("initial source Git baselines and dirty marks") {
            files.allSatisfy { $0.isDirty && $0.sourceGitChanges.marks.count == 1 }
        }

        func stage(_ texts: [String]) throws {
            var records = ""
            for (url, text) in zip(paths, texts) {
                let blob = GitCommandExecution.runData(["hash-object", "-w", "--stdin"],
                    in: root, stdin: Data(text.utf8))
                guard blob.status == 0 else { XCTFail(blob.stderr); throw WorkspaceError.notFound }
                let oid = String(decoding: blob.stdout, as: UTF8.self).trimmingCharacters(in: .newlines)
                records += "100644 \(oid)\t\(url.lastPathComponent)\n"
            }
            let result = GitCommandExecution.runData(["update-index", "--index-info"], in: root,
                                                     stdin: Data(records.utf8))
            guard result.status == 0 else { XCTFail(result.stderr); throw WorkspaceError.notFound }
        }
        @MainActor final class Receipts {
            var first: SourceIndexRefreshBatch?
            var count = 0
        }
        let receipts = Receipts()
        let token = NotificationCenter.default.addObserver(
            forName: GitStatusModel.repositoryStatusRefreshed, object: LocalWorkspaceBackend.shared, queue: nil
        ) { event in
            guard event.userInfo?["root"] as? String == root else { return }
            MainActor.assumeIsolated {
                // The actual local Git core was verified. Route its event to
                // the read-only fixture adapter solely to gate index delivery.
                let batch = SourceIndexRefreshBatch(backend: backend)
                receipts.count += 1
                if receipts.first == nil { receipts.first = batch }
                NotificationCenter.default.post(
                    name: GitStatusModel.repositoryStatusRefreshed, object: backend,
                    userInfo: ["root": root, "indexBatch": batch]
                )
            }
        }
        defer { NotificationCenter.default.removeObserver(token) }

        let model = GitStatusModel()
        model.setLocalFileEventsForeground(false)
        let start = await backend.gate.commands.count
        await backend.gate.arm()
        do {
            model.sync(root: root)
            try await settle("first verified Git core") { receipts.count == 1 && !model.isRefreshing }
            let deadline = Date().addingTimeInterval(5)
            while Date() < deadline {
                if await backend.gate.waiting { break }
                try await Task.sleep(for: .milliseconds(5))
            }
            let waiting = await backend.gate.waiting
            XCTAssertTrue(waiting, "Both mounted sources must be waiting on the captured previous index")
            let first = try XCTUnwrap(receipts.first)
            let late: SourceIndexRefreshBatch.Ticket? = first.request(path: root + "/outside-cohort.swift")
            XCTAssertNil(late, "An already issued directory scan cannot prove an unrequested path absent")
            late?.cancel()
            let earlier = ["let value = 11\n", "let value = 12\n"]
            try stage(earlier)
            model.refresh()
            try await settle("intermediate verified Git core") { receipts.count == 2 && !model.isRefreshing }
            try stage(editors.map(\.string))
            model.refresh()
            try await settle("latest verified Git core") { receipts.count == 3 && !model.isRefreshing }
        } catch {
            await backend.gate.release()
            throw error
        }
        // Both old consumers resume from the same captured metadata. Hold the
        // next stat turn so their follow-up requests overlap deterministically.
        await backend.gate.setPauseMetadata(true)
        await backend.gate.release()
        try await settle("both editors publish their latest marks") {
            files.allSatisfy { $0.sourceGitChanges.marks.isEmpty }
        }
        await backend.gate.setPauseMetadata(false)
        let commands = await backend.gate.commands.dropFirst(start)
        let reads = commands.filter { $0.hasPrefix("git --no-literal-pathspecs ls-files --stage -z ") }
        XCTAssertEqual(reads.count, 2, "One previous batch and one latest, not two independent follow-ups: \(reads)")
        XCTAssertTrue(reads.allSatisfy { $0.contains(":(literal)one.swift") && $0.contains(":(literal)two.swift") })
        for (index, file) in files.enumerated() {
            XCTAssertTrue(file.isDirty)
            XCTAssertTrue(file.textView === editors[index])
            XCTAssertEqual(editors[index].string, "let value = \(index + 2)\n")
            XCTAssertEqual(try String(contentsOf: paths[index], encoding: .utf8), savedText)
        }
    }

}

/// The real metadata query completes before its response is released. This
/// puts a newer verified core between index capture and delivery.
private actor SourceIndexResponseGate {
    private var armed = false
    private var response: CheckedContinuation<Void, Never>?
    private(set) var commands: [String] = []
    private(set) var pauseMetadata = false
    var waiting: Bool { response != nil }

    func record(_ argv: [String]) { commands.append(argv.joined(separator: " ")) }
    func setPauseMetadata(_ value: Bool) { pauseMetadata = value }
    func arm() { armed = true }
    func suspendIfArmed(_ argv: [String]) async {
        guard armed, argv.starts(with: ["git", "--no-literal-pathspecs", "ls-files", "--stage", "-z"]) else { return }
        armed = false
        await withCheckedContinuation { response = $0 }
    }
    func release() {
        response?.resume()
        response = nil
    }
}

nonisolated private final class SourceIndexFollowupBackend: WorkspaceBackend {
    let gate = SourceIndexResponseGate()
    let root: String

    init(root: String) { self.root = root }

    func list(directory: String) async throws -> [WorkspaceEntry] { [] }
    func stat(path: String) async throws -> WorkspaceStat? {
        if await gate.pauseMetadata { try await Task.sleep(for: .milliseconds(300)) }
        return try await LocalWorkspaceBackend.shared.stat(path: path)
    }
    func readSymlinkDestination(path: String) async throws -> String? {
        try await LocalWorkspaceBackend.shared.readSymlinkDestination(path: path)
    }
    func read(path: String, maxBytes: Int) async throws -> Data {
        guard LocalPathScope.contains(LocalPathScope.physicalPath(path), in: root) else { throw WorkspaceError.notFound }
        return try await LocalWorkspaceBackend.shared.read(path: path, maxBytes: maxBytes)
    }
    func write(path: String, data: Data) async throws { throw CocoaError(.featureUnsupported) }
    func write(path: String, data: Data, ifUnchanged version: WorkspaceFileVersion) async throws {
        throw CocoaError(.featureUnsupported)
    }
    func writeNewFile(path: String, data: Data) async throws { throw CocoaError(.featureUnsupported) }
    func createFile(path: String) async throws { throw CocoaError(.featureUnsupported) }
    func createDirectory(path: String) async throws { throw CocoaError(.featureUnsupported) }
    func copy(from: String, to: String) async throws { throw CocoaError(.featureUnsupported) }
    func rename(from: String, to: String) async throws { throw CocoaError(.featureUnsupported) }
    func delete(paths: [String]) async throws { throw CocoaError(.featureUnsupported) }
    func run(argv: [String], cwd: String?, env: [String: String]?,
             stdin: Data?, timeout: TimeInterval?) async throws -> WorkspaceRunResult {
        await gate.record(argv)
        let environment = ProcessInfo.processInfo.environment.merging(env ?? [:]) { _, explicit in explicit }
        let arguments = argv.map { $0.replacingOccurrences(of: "stat -c %s --", with: "stat -f %z --") }
        let result = try await LocalWorkspaceBackend.shared.run(
            argv: ["/usr/bin/env"] + arguments, cwd: cwd, env: environment, stdin: stdin, timeout: timeout
        )
        await gate.suspendIfArmed(argv)
        return result
    }
}
