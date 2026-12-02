import Foundation
import XCTest
@testable import Bailey

final class GitHostedRemoteURLTests: XCTestCase {
    func testGitHubHTTPSAndSSHOpenTheSameCommit() throws {
        let hash = String(repeating: "a", count: 40)
        for raw in [
            "https://github.com/owner/repo.git",
            "git@github.com:owner/repo.git",
            "ssh://git@github.com:2222/owner/repo.git",
        ] {
            let link = try XCTUnwrap(GitHostedRemoteURL(remoteURL: raw))
            XCTAssertEqual(link.provider, .github)
            XCTAssertEqual(link.repositoryURL.absoluteString, "https://github.com/owner/repo")
            XCTAssertEqual(link.commitURL(hash)?.absoluteString,
                           "https://github.com/owner/repo/commit/\(hash)")
        }
    }

    func testGitLabSubgroupsAndPrivateHostMapping() throws {
        let hash = String(repeating: "b", count: 40)
        let link = try XCTUnwrap(GitHostedRemoteURL(
            remoteURL: "git@gitlab.com:team/group/repo.git"
        ))
        XCTAssertEqual(link.provider, .gitlab)
        XCTAssertEqual(link.commitURL(hash)?.absoluteString,
                       "https://gitlab.com/team/group/repo/-/commit/\(hash)")

        let overrides = try GitHostedRemoteURL.validateHostProviders(
            ["code.example.com=gitlab", "git.enterprise.test=github"]
        )
        let privateGitLab = try XCTUnwrap(GitHostedRemoteURL(
            remoteURL: "ssh://git@code.example.com:2222/team/repo.git",
            hostProviders: overrides
        ))
        XCTAssertEqual(privateGitLab.commitURL(hash)?.absoluteString,
                       "https://code.example.com/team/repo/-/commit/\(hash)")
        let enterprise = try XCTUnwrap(GitHostedRemoteURL(
            remoteURL: "https://git.enterprise.test/work/repo.git",
            hostProviders: overrides
        ))
        XCTAssertEqual(enterprise.commitURL(hash)?.absoluteString,
                       "https://git.enterprise.test/work/repo/commit/\(hash)")
    }

    func testBitbucketForgejoGiteaAndUnknownHost() throws {
        let hash = String(repeating: "c", count: 40)
        let cases: [(String, GitHostedRemoteURL.Provider, String)] = [
            ("https://bitbucket.org/team/repo.git", .bitbucket,
             "https://bitbucket.org/team/repo/commits/\(hash)"),
            ("git@codeberg.org:team/repo.git", .forgejo,
             "https://codeberg.org/team/repo/commit/\(hash)"),
            ("https://gitea.com/team/repo.git", .gitea,
             "https://gitea.com/team/repo/commit/\(hash)"),
            ("git@gitee.com:owner/repo.git", .gitee,
             "https://gitee.com/owner/repo/commit/\(hash)"),
            ("https://gitcode.com/team/repo.git", .gitcode,
             "https://gitcode.com/team/repo/commit/\(hash)"),
            ("https://codeup.aliyun.com/team/repo.git", .codeup,
             "https://codeup.aliyun.com/team/repo/commits/\(hash)"),
            ("https://hub.gitcode.com/team/repo.git", .gitcode,
             "https://hub.gitcode.com/team/repo/commit/\(hash)"),
            ("git@git.sr.ht:~team/repo.git", .sourcehut,
             "https://git.sr.ht/~team/repo/commit/\(hash)"),
            ("https://dev.azure.com/org/project/_git/repo.git", .azure,
             "https://dev.azure.com/org/project/_git/repo/commit/\(hash)"),
            ("git@ssh.dev.azure.com:v3/org/project/repo", .azure,
             "https://dev.azure.com/org/project/_git/repo/commit/\(hash)")
        ]
        for (raw, provider, expected) in cases {
            let link = try XCTUnwrap(GitHostedRemoteURL(remoteURL: raw))
            XCTAssertEqual(link.provider, provider)
            XCTAssertEqual(link.commitURL(hash)?.absoluteString, expected)
        }
        let unknown = try XCTUnwrap(GitHostedRemoteURL(
            remoteURL: "git@source.internal:division/repo.git"
        ))
        XCTAssertEqual(unknown.provider, .generic)
        XCTAssertNil(unknown.commitURL(hash))
        XCTAssertEqual(unknown.repositoryURL.absoluteString,
                       "https://source.internal/division/repo")
        XCTAssertEqual(GitHostedRemoteURL(remoteURL: "ssh://git@custom.host/repo.git")?
                       .repositoryURL.absoluteString, "https://custom.host/repo")
    }

    func testCredentialsAndUntrustedRemoteURLsNeverBecomeBrowserCredentials() throws {
        let link = try XCTUnwrap(GitHostedRemoteURL(
            remoteURL: "https://alice:secret@gitlab.com/team/repo.git?token=x#part"
        ))
        XCTAssertEqual(link.repositoryURL.absoluteString, "https://gitlab.com/team/repo")
        for invalid in [
            "", "../repo", "/tmp/repo", "file:///tmp/repo", "https://github.com",
            "https://github.com/org/../secret.git", "https://github.com/org/repo.git\ninvalid",
            "ftp://github.com/org/repo.git", "git@github.com:", "https://github.com/%2e%2e/repo"
        ] {
            XCTAssertNil(GitHostedRemoteURL(remoteURL: invalid), "Unsafe: \(invalid)")
        }
        XCTAssertNil(link.commitURL("abc"))
        XCTAssertNil(link.commitURL(String(repeating: "z", count: 40)))
        XCTAssertNil(GitHostedRemoteURL(remoteURL: "https://github.com/org/.git"))
        XCTAssertEqual(
            GitHostedRemoteURL(remoteURL: "https://github.com/org/repo.bundle")?
                .repositoryURL.absoluteString,
            "https://github.com/org/repo.bundle"
        )
    }

    func testBranchRoutesKeepRefSlashesAndEscapeLiteralURLCharacters() throws {
        let name = "review/team#12+%2F/中文"
        let suffix = "review/team%2312%2B%252F/%E4%B8%AD%E6%96%87"
        let cases = [
            ("git@github.com:team/repo.git", "https://github.com/team/repo/tree/"),
            ("https://gitlab.com/group/sub/repo.git", "https://gitlab.com/group/sub/repo/-/tree/"),
            ("https://codeberg.org/team/repo.git", "https://codeberg.org/team/repo/src/branch/"),
            ("https://gitea.example.test/prefix/team/repo.git", "https://gitea.example.test/prefix/team/repo/src/branch/"),
            ("https://gogs.example.test/prefix/team/repo.git", "https://gogs.example.test/prefix/team/repo/src/"),
            ("https://gitcode.com/team/repo.git", "https://gitcode.com/team/repo/tree/"),
            ("https://gitee.com/team/repo.git", "https://gitee.com/team/repo/tree/"),
            ("https://bitbucket.org/team/repo.git", "https://bitbucket.org/team/repo/src/"),
            ("https://git.sr.ht/~team/repo.git", "https://git.sr.ht/~team/repo/tree/"),
        ]
        for (raw, prefix) in cases {
            let remote = try XCTUnwrap(GitHostedRemoteURL(remoteURL: raw))
            let url = try XCTUnwrap(remote.branchURL(name))
            XCTAssertEqual(url.absoluteString, prefix + suffix)
            XCTAssertNil(url.fragment)
            for invalid in ["/main", "a//b", "x/.hidden", "a/../b", "ref@{one", "branch with space"] {
                XCTAssertNil(remote.branchURL(invalid))
            }
        }
        let azure = try XCTUnwrap(GitHostedRemoteURL(remoteURL: "git@ssh.dev.azure.com:v3/org/project/repo"))
        XCTAssertEqual(azure.branchURL(name)?.absoluteString,
                       "https://dev.azure.com/org/project/_git/repo?version=GB" + suffix.replacingOccurrences(of: "/", with: "%2F"))
        XCTAssertNil(GitHostedRemoteURL(remoteURL: "https://source.example.test/team/repo")?.branchURL(name))
        XCTAssertNil(GitHostedRemoteURL(remoteURL: "https://bitbucket.example.test/scm/team/repo")?.branchURL(name))
    }

    func testAssociatedGitHubCommitUsesBaseRepoAndDoesNotTrustMessageOrReturnedURL() async throws {
        let base = try XCTUnwrap(GitHostedRemoteURL(remoteURL: "git@github.com:org/project.git"))
        let oid = String(repeating: "a", count: 40)
        let numbers = try await GitHostedReviews.numbers(base: base, revision: .commit(oid)) { url in
            XCTAssertEqual(url.absoluteString, "https://api.github.com/repos/org/project/commits/\(oid)/pulls?per_page=30")
            return Data("""
            [{"number":41,"base":{"repo":{"full_name":"org/project"}},"title":"Merge #999","html_url":"https://bad.test/"},
             {"number":41,"base":{"repo":{"full_name":"ORG/PROJECT"}}},
             {"number":92,"base":{"repo":{"full_name":"other/project"}}},
             {"number":17,"base":{"repo":{"full_name":"org/project"}}}]
            """.utf8)
        }
        XCTAssertEqual(numbers, [17, 41])
        XCTAssertEqual(base.reviewURL(41)?.absoluteString, "https://github.com/org/project/pull/41")
        XCTAssertNil(base.reviewURL(0))
    }

    func testForkBranchReviewRequiresSourceRepoRefTipAndSelectedBase() async throws {
        let base = try XCTUnwrap(GitHostedRemoteURL(remoteURL: "https://github.com/team/project.git"))
        let source = try XCTUnwrap(GitHostedRemoteURL(remoteURL: "git@github.com:contributor/fork.git"))
        let oid = String(repeating: "b", count: 40)
        let numbers = try await GitHostedReviews.numbers(
            base: base, revision: .branch(name: "patch/fix#1", oid: oid, source: source)
        ) { url in
            XCTAssertEqual(url.absoluteString,
                           "https://api.github.com/repos/team/project/pulls?per_page=30&state=all&head=contributor%3Apatch%2Ffix%231")
            return Data("""
            [{"number":24,"base":{"repo":{"full_name":"team/project"}},"head":{"repo":{"full_name":"contributor/fork"},"ref":"patch/fix#1","sha":"\(oid)"}},
             {"number":27,"base":{"repo":{"full_name":"team/project"}},"head":{"repo":{"full_name":"other/fork"},"ref":"patch/fix#1","sha":"\(oid)"}},
             {"number":28,"base":{"repo":{"full_name":"team/project"}},"head":{"repo":{"full_name":"contributor/fork"},"ref":"different","sha":"\(oid)"}},
             {"number":29,"base":{"repo":{"full_name":"team/project"}},"head":{"repo":{"full_name":"contributor/fork"},"ref":"patch/fix#1","sha":"old"}}]
            """.utf8)
        }
        XCTAssertEqual(numbers, [24])
        XCTAssertEqual(base.reviewURL(24)?.absoluteString, "https://github.com/team/project/pull/24")
    }

    func testGitLabBranchAndCommitReviewsUseCanonicalBaseAndSourceProject() async throws {
        let base = try XCTUnwrap(GitHostedRemoteURL(remoteURL: "https://gitlab.com/team/group/project.git"))
        let source = try XCTUnwrap(GitHostedRemoteURL(remoteURL: "git@gitlab.com:contributor/fork.git"))
        let oid = String(repeating: "c", count: 40)
        let sample = """
            [{"iid":7,"source_project_id":51,"source_branch":"branch/topic","sha":"\(oid)","web_url":"https://gitlab.com/team/group/project/-/merge_requests/7"},
             {"iid":8,"source_project_id":123,"source_branch":"branch/topic","sha":"\(oid)","web_url":"https://gitlab.com/team/group/project/-/merge_requests/8"},
             {"iid":9,"source_project_id":51,"source_branch":"branch/topic","sha":"\(oid)","web_url":"https://other.test/team/group/project/-/merge_requests/9"},
             {"iid":10,"source_project_id":51,"source_branch":"branch/topic","sha":"\(oid)","web_url":"https://gitlab.com/other/project/-/merge_requests/10"}]
        """
        let branches = try await GitHostedReviews.numbers(
            base: base, revision: .branch(name: "branch/topic", oid: oid, source: source)
        ) { url in
            if url.absoluteString == "https://gitlab.com/api/v4/projects/contributor%2Ffork" {
                return Data(#"{"id":51,"path_with_namespace":"contributor/fork"}"#.utf8)
            }
            XCTAssertEqual(url.absoluteString,
                           "https://gitlab.com/api/v4/projects/team%2Fgroup%2Fproject/merge_requests?per_page=30&scope=all&source_branch=branch%2Ftopic")
            return Data(sample.utf8)
        }
        XCTAssertEqual(branches, [7])
        let commits = try await GitHostedReviews.numbers(base: base, revision: .commit(oid)) { url in
            XCTAssertTrue(url.absoluteString.contains("/repository/commits/\(oid)/merge_requests"))
            return Data(sample.utf8)
        }
        XCTAssertEqual(commits, [7, 8])
        XCTAssertEqual(base.reviewURL(7)?.absoluteString, "https://gitlab.com/team/group/project/-/merge_requests/7")
        XCTAssertFalse(GitHostedReviews.supports(try XCTUnwrap(
            GitHostedRemoteURL(remoteURL: "http://gitlab.com/group/project.git"))))
    }

    func testExactGitHeadFallbackCannotGuessRequestFromMergeOrMalformedRef() {
        let oid = String(repeating: "a", count: 40)
        let other = String(repeating: "b", count: 40)
        let refs = """
            \(oid)\trefs/pull/8/head
            \(oid)\trefs/pull/11/head
            \(oid)\trefs/pull/12/merge
            \(oid)\trefs/pull/00/head
            \(oid)\trefs/pull/+2/head
            \(other)\trefs/pull/19/head
            \(oid)\trefs/heads/123/head
            """
        XCTAssertEqual(GitHostedReviews.advertisedHeads(in: refs, prefix: "refs/pull/", oid: oid), [8, 11])
        XCTAssertEqual(GitHostedReviews.advertisedHeads(in: refs, prefix: "refs/merge-requests/", oid: oid), [])
    }

    func testHostOverrideValidationRejectsUnknownAndConflictingProviders() throws {
        let good = try GitHostedRemoteURL.validateHostProviders(["internal.example=gitlab"])
        XCTAssertEqual(good["internal.example"], .gitlab)
        for invalid in [
            ["internal.example=unsupported"], ["=gitlab"], ["internal.example=gitlab", "internal.example=github"],
            ["https://internal.example=gitlab"], ["host/path=github"]
        ] {
            XCTAssertThrowsError(try GitHostedRemoteURL.validateHostProviders(invalid))
        }
    }
}
