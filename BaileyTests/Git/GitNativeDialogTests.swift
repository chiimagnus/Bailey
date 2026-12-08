import XCTest
@testable import Bailey

@MainActor
final class GitNativeDialogTests: XCTestCase {
    private var target: GitStatusModel.ActionTarget { GitStatusModel().actionTarget() }

    private func commit(_ number: Int, parents: [String] = []) -> GitStatusModel.RecentCommit {
        GitStatusModel.RecentCommit(
            hash: String(repeating: String(number), count: 40),
            shortHash: String(repeating: String(number), count: 7),
            subject: "Selected \(number)", author: "Tester", date: .now,
            parentHashes: parents, references: []
        )
    }

    func testBatchSummaryAndWorktreeSelectionKeepTheExactTarget() {
        let linked = GitStatusModel.WorktreeLocation(
            path: "/repo/feature", headOID: String(repeating: "a", count: 40), branch: "feature"
        )
        let detached = GitStatusModel.WorktreeLocation(
            path: "/repo/detached", headOID: String(repeating: "a", count: 40), branch: nil
        )
        let worktrees: [GitStatusModel.WorktreeTarget] = [.current, .worktree(linked), .worktree(detached)]
        let commits = (1...7).map { commit($0) }
        for action in GitStatusModel.CommitBatchAction.allCases {
            let batch = GitBatchCommitDialog(action: action, commits: commits,
                                             target: target, worktrees: worktrees)
            XCTAssertTrue(batch.detail.contains("Selected 1"))
            XCTAssertTrue(batch.detail.contains("Selected 5"))
            XCTAssertFalse(batch.detail.contains("Selected 6"))
            XCTAssertEqual(batch.isDestructive, action == .drop)
            XCTAssertFalse(batch.recordOrigin)
            XCTAssertFalse(batch.noCommit)
            XCTAssertEqual(batch.worktree.selected, .current)
            XCTAssertNil(batch.worktree.solePath)
            XCTAssertTrue(batch.worktree.title(for: .worktree(linked)).contains("/repo/feature"))
            batch.worktree.index = 2
            XCTAssertEqual(batch.worktree.selected, .worktree(detached))
        }

        let single = GitSquashDialog(count: 2, suggestedMessage: "oldest", target: target,
                                     worktrees: [.worktree(detached)])
        XCTAssertEqual(single.worktree.solePath, "/repo/detached")
        XCTAssertTrue(single.detail.contains("/repo/detached"))
        XCTAssertEqual(single.commitMessage, "oldest")
        single.message = "   \n "
        XCTAssertTrue(single.commitMessage.isEmpty)
        single.message = " 新标题\n\n详细描述 "
        XCTAssertEqual(single.commitMessage, "新标题\n\n详细描述")
    }

    func testBranchNameValidationAndCheckoutDefaults() {
        let current = GitBranchDialog(kind: .create(checkout: true), title: "Create", detail: "HEAD")
        XCTAssertTrue(current.checkout)
        XCTAssertFalse(current.canConfirm)
        current.name = "   "
        XCTAssertFalse(current.canConfirm)
        current.name = "修复/feature-β"
        XCTAssertTrue(current.canConfirm)

        let historical = GitBranchDialog(kind: .create(checkout: false),
            title: "Historical", detail: "Selected commit", initialName: "retry-name")
        XCTAssertFalse(historical.checkout)
        XCTAssertEqual(historical.name, "retry-name")
        XCTAssertTrue(historical.canConfirm)

        let rename = GitBranchDialog(kind: .rename, title: "Rename", detail: "main", initialName: "main")
        XCTAssertTrue(rename.canConfirm)
        rename.name = " \t "
        XCTAssertFalse(rename.canConfirm)

        let checkout = GitBranchDialog(kind: .remoteCheckout, title: "Remote", detail: "origin/topic", initialName: "topic")
        XCTAssertEqual(checkout.name, "topic")
        XCTAssertTrue(checkout.canConfirm)
        checkout.name = ""
        XCTAssertFalse(checkout.canConfirm)
    }

    func testBranchPushAndFetchReactToRiskAndRemoteSelection() {
        let offline = GitBranchDialog(kind: .push(remotes: [], preferred: nil), title: "Push", detail: "No remote")
        XCTAssertFalse(offline.canConfirm)
        XCTAssertTrue(offline.selectedRemotes.isEmpty)
        let dialog = GitBranchDialog(kind: .push(remotes: ["origin", "backup"], preferred: "backup"),
                                     title: "Push", detail: "main")
        XCTAssertTrue(dialog.canConfirm)
        XCTAssertTrue(dialog.setUpstream)
        XCTAssertEqual(dialog.selectedRemotes, ["backup"])
        XCTAssertEqual(dialog.pushMode, .normal)
        XCTAssertFalse(dialog.isDestructive)
        dialog.pushMode = .forceWithLease
        XCTAssertTrue(dialog.isDestructive)
        dialog.pushMode = .force
        XCTAssertTrue(dialog.isDestructive)
        dialog.remoteSelection.removeAll()
        XCTAssertFalse(dialog.canConfirm)
        dialog.remoteSelection.formUnion(["backup", "origin"])
        XCTAssertEqual(dialog.selectedRemotes, ["origin", "backup"])
        XCTAssertTrue(dialog.canConfirm)

        let fetch = GitBranchDialog(kind: .remoteFetch, title: "Fetch", detail: "origin/topic")
        XCTAssertFalse(fetch.forceFetch)
        XCTAssertFalse(fetch.isDestructive)
        fetch.forceFetch = true
        XCTAssertTrue(fetch.isDestructive)
        fetch.forceFetch = false
        XCTAssertFalse(fetch.isDestructive)
    }

    func testBranchDeleteAndPullDoNotOptInAutomatically() {
        let delete = GitBranchDialog(kind: .delete(remotes: ["origin"]), title: "Delete", detail: "topic")
        XCTAssertTrue(delete.isDestructive)
        XCTAssertFalse(delete.forceDelete)
        XCTAssertFalse(delete.deleteRemotes)
        let pull = GitBranchDialog(kind: .remotePull, title: "Pull", detail: "origin/topic")
        XCTAssertFalse(pull.noFastForward)
        XCTAssertFalse(pull.squash)
        XCTAssertFalse(pull.isDestructive)
    }

    func testTagCreateUsesNoHeadingAndOnlyRestoresAnAvailableRemote() {
        for remotes in [[], ["origin"], ["origin", "backup"]] {
            let create = GitTagDialog(kind: .create(remotes: remotes))
            XCTAssertNil(create.title)
            XCTAssertNil(create.detail)
            XCTAssertFalse(create.pushOnCreate)
            XCTAssertNil(create.creationRemote)
            XCTAssertFalse(create.canConfirm)
        }

        let invalid = GitTagDialog(kind: .create(remotes: ["origin"]),
                                   initialName: "\n  ", initialRemote: "deleted")
        XCTAssertFalse(invalid.canConfirm)
        XCTAssertFalse(invalid.pushOnCreate)
        XCTAssertNil(invalid.creationRemote)
        let retry = GitTagDialog(kind: .create(remotes: ["origin", "backup"]),
                                 initialName: "修复-v2", initialRemote: "backup")
        XCTAssertEqual(retry.name, "修复-v2")
        XCTAssertTrue(retry.pushOnCreate)
        XCTAssertEqual(retry.creationRemote, "backup")
        XCTAssertTrue(retry.canConfirm)
        retry.name = "\n  "
        XCTAssertFalse(retry.canConfirm)
        retry.name = "next"
        XCTAssertTrue(retry.canConfirm)
    }

    func testTagCreateCheckboxRequiresExplicitChoiceOnlyWithMultipleRemotes() {
        let single = GitTagDialog(kind: .create(remotes: ["origin"]), initialName: "v1")
        single.pushOnCreate = true
        XCTAssertTrue(single.canConfirm)
        XCTAssertEqual(single.creationRemote, "origin")

        let multiple = GitTagDialog(kind: .create(remotes: ["origin", "backup"]), initialName: "v1")
        multiple.pushOnCreate = true
        XCTAssertFalse(multiple.canConfirm)
        XCTAssertNil(multiple.creationRemote)
        multiple.selectedRemote = "removed-remote"
        XCTAssertFalse(multiple.canConfirm)
        multiple.selectedRemote = "backup"
        XCTAssertTrue(multiple.canConfirm)
        XCTAssertEqual(multiple.creationRemote, "backup")
        multiple.pushOnCreate = false
        XCTAssertTrue(multiple.canConfirm)
        XCTAssertNil(multiple.creationRemote)
    }

    func testTagDeleteAlwaysDestructiveAndLocalByDefault() {
        for remotes in [[], ["origin"], ["origin", "mirror"]] {
            let deletion = GitTagDialog(kind: .delete(remotes: remotes), title: "Delete", detail: "")
            XCTAssertTrue(deletion.isDestructive)
            XCTAssertNil(deletion.selectedRemote)
            for kind in [GitTagDialog.Kind.create(remotes: remotes), .push(remotes: remotes, preferred: nil)] {
                let normal = GitTagDialog(kind: kind, title: "Tag", detail: "", initialName: "v1")
                XCTAssertFalse(normal.isDestructive)
            }
        }
    }

    func testTagPushDoesNotPickAnImplicitOtherRemote() {
        let offline = GitTagDialog(kind: .push(remotes: [], preferred: nil), title: "Push", detail: "offline-tag")
        XCTAssertFalse(offline.canConfirm)
        XCTAssertEqual(offline.selectedPushRemotes, [])
        let single = GitTagDialog(kind: .push(remotes: ["origin"], preferred: nil), title: "Push", detail: "v1")
        XCTAssertTrue(single.canConfirm)
        XCTAssertEqual(single.selectedPushRemotes, ["origin"])
        let multiple = GitTagDialog(kind: .push(remotes: ["origin", "backup"], preferred: "backup"),
                                    title: "Push", detail: "v1")
        XCTAssertEqual(multiple.selectedPushRemotes, ["backup"])
        multiple.remoteSelection.removeAll()
        XCTAssertFalse(multiple.canConfirm)
        multiple.remoteSelection.insert("origin")
        XCTAssertEqual(multiple.selectedPushRemotes, ["origin"])
    }

    func testCommitActionsKeepRiskAndOptionDefaults() {
        let merged = commit(1, parents: [String(repeating: "b", count: 40), String(repeating: "c", count: 40)])
        for action in GitStatusModel.CommitAction.allCases {
            let dialog = GitCommitDialog(action: action, commit: merged, target: target, worktrees: [.current])
            XCTAssertEqual(dialog.isDestructive, action == .rebase || action == .reset || action == .drop)
            XCTAssertTrue(dialog.detail.contains(merged.shortHash))
            XCTAssertFalse(dialog.alwaysAccept)
            XCTAssertEqual(dialog.parent, 1)
            XCTAssertFalse(dialog.recordOrigin)
            XCTAssertFalse(dialog.noCommit)
            XCTAssertEqual(dialog.noFastForward, action == .merge)
            XCTAssertFalse(dialog.squash)
            XCTAssertFalse(dialog.interactive)
            XCTAssertTrue(dialog.ignoreDate)
            XCTAssertEqual(dialog.resetMode, .mixed)
        }
    }

    func testStashUsesCapturedEntryAndRequiresBranchName() {
        let stash = GitStatusModel.Stash(
            selector: "stash@{1}", oid: String(repeating: "f", count: 40),
            message: "older", baseHash: String(repeating: "a", count: 40),
            untrackedFilesHash: nil, author: "Tester", date: .now
        )
        for action in GitStatusModel.StashAction.allCases {
            let dialog = GitStashDialog(action: action, stash: stash, target: target)
            XCTAssertTrue(dialog.detail.contains(stash.selector))
            XCTAssertTrue(dialog.detail.contains(stash.oid))
            XCTAssertEqual(dialog.isDestructive, action != .apply)
            XCTAssertFalse(dialog.reinstateIndex)
            XCTAssertEqual(dialog.canConfirm, action != .branch)
            if action == .branch {
                dialog.name = "  "
                XCTAssertFalse(dialog.canConfirm)
                dialog.name = "old-stash-branch"
                XCTAssertTrue(dialog.canConfirm)
            }
        }
    }

    func testUncommittedRiskAndDefaults() {
        let stash = GitUncommittedDialog(action: .stash, target: target)
        XCTAssertTrue(stash.includeUntracked)
        XCTAssertFalse(stash.isDestructive)
        let reset = GitUncommittedDialog(action: .reset, target: target)
        XCTAssertEqual(reset.resetMode, .mixed)
        XCTAssertTrue(reset.isDestructive)
        let clean = GitUncommittedDialog(action: .clean, target: target)
        XCTAssertTrue(clean.directories)
        XCTAssertTrue(clean.isDestructive)
    }
}
