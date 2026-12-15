import Foundation
import XCTest
@testable import Bailey

/// Configure a fresh, test-owned repository before any model or Git operation uses it.
/// Preserve Git's initialized config (including object format) and default template.
func initializeGitFixture(
    in directory: URL,
    name: String,
    email: String,
    hooksPath: String? = nil,
    initArguments: [String] = ["-b", "main"],
    additionalConfig: String = ""
) throws {
    let result = GitCommandExecution.run(["init", "-q"] + initArguments, in: directory.path)
    guard result.status == 0 else {
        XCTFail(result.stderr)
        throw WorkspaceError.notFound
    }
    let url = directory.appendingPathComponent(".git/config")
    var configuration = try Data(contentsOf: url)
    // All values below come from fixture-authored literals, not user inputs.
    var settings = "\n[user]\n\tname = \(name)\n\temail = \(email)\n[commit]\n\tgpgsign = false\n"
    if let hooksPath {
        settings += "[core]\n\thooksPath = \(hooksPath)\n"
    }
    configuration.append(contentsOf: (settings + additionalConfig + "\n").utf8)
    try configuration.write(to: url, options: .atomic)
}

/// A synthetic commit used only to populate a test-owned history.
struct GitFixtureCommit {
    let message: String
    var file: (path: String, bytes: Data)? = nil
}

/// Keep real Git commits and trees without starting Git once per revision.
/// File-changing fixtures use a clean, checked-out branch: the final tree is checked out.
func importGitFixtureHistory(
    in directory: URL,
    commits: [GitFixtureCommit],
    parent: String? = nil,
    reference: String = "refs/heads/main",
    environment: [String: String] = [:]
) throws {
    guard !commits.isEmpty else { return }
    func git(_ arguments: [String], stdin: Data? = nil) throws -> Data {
        let result = GitCommandExecution.runData(arguments, in: directory.path, timeout: 60, stdin: stdin,
                                                 environment: environment)
        guard result.status == 0 else {
            XCTFail(result.stderr)
            throw WorkspaceError.notFound
        }
        return result.stdout
    }
    func ident(_ key: String) throws -> String {
        String(decoding: try git(["var", key]), as: UTF8.self).trimmingCharacters(in: .newlines)
    }
    let changesFiles = commits.contains { $0.file != nil }
    if changesFiles {
        let checkedOut = String(decoding: try git(["symbolic-ref", "HEAD"]), as: UTF8.self)
            .trimmingCharacters(in: .newlines)
        guard checkedOut == reference else {
            XCTFail("File-changing fixture history requires its branch to be checked out")
            throw WorkspaceError.notFound
        }
    }
    let author = try ident("GIT_AUTHOR_IDENT")
    let committer = try ident("GIT_COMMITTER_IDENT")
    var stream = Data()
    func line(_ value: String) { stream.append(contentsOf: (value + "\n").utf8) }
    func block(_ bytes: Data) {
        line("data \(bytes.count)")
        stream.append(bytes)
        line("")
    }
    for (index, commit) in commits.enumerated() {
        line("commit \(reference)")
        line("author \(author)")
        line("committer \(committer)")
        block(Data((commit.message + "\n").utf8))
        if index == 0, let parent { line("from \(parent)") }
        if let file = commit.file {
            // All paths are fixture-authored, not derived from user input.
            line("M 100644 inline \(file.path)")
            block(file.bytes)
        }
        line("")
    }
    _ = try git(["fast-import", "--quiet"], stdin: stream)
    if changesFiles {
        _ = try git(["reset", "--hard", "HEAD"])
    }
}

final class GitRepositoryFixtureTests: XCTestCase {
    func testImportedHistoryPreservesActualParentsTreesAndFileBytes() throws {
        let parent = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: parent) }
        for format in ["sha1", "sha256"] {
            let root = parent.appendingPathComponent(format)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try initializeGitFixture(in: root, name: "Fixture", email: "fixture@example.invalid",
                                     hooksPath: "/dev/null", initArguments: ["-b", "main", "--object-format=" + format])
            func git(_ arguments: [String]) throws -> Data {
                let result = GitCommandExecution.runData(arguments, in: root.path)
                guard result.status == 0 else {
                    XCTFail(result.stderr)
                    throw WorkspaceError.notFound
                }
                return result.stdout
            }
            func text(_ arguments: [String]) throws -> String {
                String(decoding: try git(arguments), as: UTF8.self).trimmingCharacters(in: .newlines)
            }
            try importGitFixtureHistory(in: root, commits: [GitFixtureCommit(message: "root")])
            let base = try text(["rev-parse", "HEAD"])
            let bytes = Data([0, 10, 0xff, 0xe4, 0xb8, 0xad])
            try importGitFixtureHistory(in: root, commits: [
                GitFixtureCommit(message: "file\n\nbody", file: ("seed.txt", bytes)),
                GitFixtureCommit(message: "empty"),
            ], parent: base)
            XCTAssertEqual(try text(["log", "--format=%s"]), "empty\nfile\nroot")
            XCTAssertEqual(try text(["log", "-1", "--format=%b", "HEAD^"]), "body")
            XCTAssertEqual(try text(["rev-parse", "HEAD^^"]), base)
            XCTAssertEqual(try text(["rev-parse", "HEAD^{tree}"]), try text(["rev-parse", "HEAD^1^{tree}"]))
            XCTAssertNotEqual(try text(["rev-parse", "HEAD^{tree}"]), try text(["rev-parse", "HEAD~2^{tree}"]))
            XCTAssertEqual(try git(["show", "HEAD:seed.txt"]), bytes)
            XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("seed.txt")), bytes)
            XCTAssertEqual(try text(["status", "--porcelain"]), "")

            let head = try text(["rev-parse", "HEAD"])
            try importGitFixtureHistory(in: root, commits: [GitFixtureCommit(message: "topic")],
                                        parent: base, reference: "refs/heads/topic")
            XCTAssertEqual(try text(["rev-parse", "HEAD"]), head)
            XCTAssertEqual(try text(["rev-parse", "topic^"]), base)
            XCTAssertEqual(try text(["rev-parse", "topic^{tree}"]), try text(["rev-parse", "HEAD~2^{tree}"]))
            XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("seed.txt")), bytes)
            XCTAssertEqual(try text(["status", "--porcelain"]), "")

            let refs = try text(["show-ref"])
            let detached = parent.appendingPathComponent(format + "-detached")
            _ = try git(["worktree", "add", "-q", "--detach", detached.path, base])
            try importGitFixtureHistory(in: detached, commits: [GitFixtureCommit(message: "detached")],
                                        parent: base, reference: "HEAD")
            XCTAssertEqual(try text(["rev-parse", "HEAD"]), head)
            XCTAssertEqual(try text(["show-ref"]), refs)
            XCTAssertEqual(try text(["-C", detached.path, "rev-parse", "HEAD^"]), base)
            XCTAssertEqual(try text(["-C", detached.path, "log", "-1", "--format=%s"]), "detached")
            XCTAssertEqual(try text(["-C", detached.path, "status", "--porcelain"]), "")
        }
    }

    func testFreshFixturesKeepIndependentRealGitConfigAndObjectFormats() throws {
        let parent = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: parent) }

        for format in ["sha1", "sha256"] {
            let root = parent.appendingPathComponent(format)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let name = "Fixture " + format
            let email = format + "@example.invalid"
            try initializeGitFixture(in: root, name: name, email: email,
                                     hooksPath: "/dev/null",
                                     initArguments: ["-b", "main", "--object-format=" + format],
                                     additionalConfig: "[tag]\n\tgpgsign = false\n\tforceSignAnnotated = false")

            func git(_ arguments: [String]) throws -> String {
                let result = GitCommandExecution.run(arguments, in: root.path)
                guard result.status == 0 else {
                    XCTFail(result.stderr)
                    throw WorkspaceError.notFound
                }
                return result.stdout.trimmingCharacters(in: .newlines)
            }

            XCTAssertEqual(try git(["rev-parse", "--show-object-format"]), format)
            XCTAssertEqual(try git(["symbolic-ref", "--short", "HEAD"]), "main")
            XCTAssertEqual(try git(["config", "--local", "--get", "core.hooksPath"]), "/dev/null")
            XCTAssertEqual(try git(["config", "--local", "--get", "commit.gpgsign"]), "false")
            XCTAssertEqual(try git(["config", "--local", "--get", "tag.forceSignAnnotated"]), "false")
            _ = try git(["commit", "--allow-empty", "-qm", "fixture"])
            XCTAssertEqual(try git(["log", "-1", "--format=%an <%ae>"]), name + " <" + email + ">")
            XCTAssertEqual(try git(["rev-parse", "HEAD"]).count, format == "sha1" ? 40 : 64)
        }
    }
}
