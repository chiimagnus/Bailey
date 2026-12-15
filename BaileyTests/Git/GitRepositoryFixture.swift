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

final class GitRepositoryFixtureTests: XCTestCase {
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
