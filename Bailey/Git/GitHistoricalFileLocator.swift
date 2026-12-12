import AppKit
import SwiftUI

/// Actions on a historical row or tab target the same verified working file.
@MainActor
enum HistoricalWorkingFileAction {
    case open
    case copyPath(absolute: Bool)
    case revealInFiles
    case revealInFinder

    @ViewBuilder
    static func pathMenu(
        isLocal: Bool, settings: AppSettings = .shared, perform: @escaping (Self) -> Void
    ) -> some View {
        Button(String(localized: "Reveal in File Manager", table: "Interface")) {
            perform(.revealInFiles)
        }
        if isLocal {
            Button(String(localized: "Reveal in Finder", table: "Interface")) {
                perform(.revealInFinder)
            }
            .keyboardShortcut(settings.shortcut(for: .revealInFinder, allowingScopedOverrides: true))
        }
        FocusedPathActions.copyPathMenu {
            perform(.copyPath(absolute: $0))
        }
    }

    func perform(
        root: String, path: String, revision: String, project: Project,
        manager: WorkspaceWindowModel, groupID: UUID? = nil,
        isCurrentTarget: @escaping @MainActor () -> Bool
    ) {
        let context = project.panelContext
        let connectionRevision = context.connectionRevision
        guard let window = manager.attachedWindow else { return }
        let isCurrent: @MainActor () -> Bool = {
            manager.selectedProject === project && manager.attachedWindow === window
                && window.isKeyWindow && project.matchesPanelTarget(context.identity)
                && project.panelContext.connectionRevision == connectionRevision
                && isCurrentTarget()
        }
        guard isCurrent() else { return }
        let pasteboardVersion: Int?
        if case .copyPath = self { pasteboardVersion = NSPasteboard.general.changeCount }
        else { pasteboardVersion = nil }
        Task { @MainActor in
            let result = await GitHistoricalFileLocator.resolve(
                root: root, path: path, revision: revision, backend: context.backend, forOpening: true
            )
            guard isCurrent(),
                  pasteboardVersion.map({ NSPasteboard.general.changeCount == $0 }) ?? true else { return }
            let error: String
            switch result {
            case .found(let relative):
                let absolute = (root as NSString).appendingPathComponent(relative)
                let actions = FocusedPathActions.worktree(in: project) { [absolute] }
                switch self {
                case .open:
                    project.openFile(absolute, inGroup: groupID)
                case .copyPath(let absolute):
                    actions.copy(absolute: absolute)
                case .revealInFiles:
                    manager.revealFileInFileManager(path: absolute, workspace: context.identity.workspace,
                                                    in: project, isCurrentTarget: isCurrent)
                case .revealInFinder:
                    actions.revealInFinder()
                }
                return
            case .missing:
                error = String(localized: "Historical file is not present in the working directory", table: "Git")
            case .failed(let reason):
                error = reason
            }
            WorkspaceNativeDialogs.showError(
                NSError(domain: "Bailey.Git", code: 1, userInfo: [NSLocalizedDescriptionKey: error]),
                in: window
            )
        }
    }
}

/// Resolve historical "Open File" and "Diff with Working File" paths:
/// prefer an existing original path, otherwise follow Git tree/Index renames
/// and confirm the result through the selected local or SSH backend.
nonisolated enum GitHistoricalFileLocator {
    enum Result: Equatable, Sendable {
        case found(String)
        case missing
        case failed(String)
    }

    private static let renameLimit = 2 << 20

    static func resolve(
        root: String, path: String, revision: String, backend: WorkspaceBackend,
        forOpening: Bool = false
    ) async -> Result {
        func onDisk(_ relativePath: String) async -> Result {
            do {
                let file = (root as NSString).appendingPathComponent(relativePath)
                if let stat = try await backend.stat(path: file),
                   stat.isRegular || stat.isSymlink { return .found(relativePath) }
                return .missing
            } catch {
                return .failed(error.localizedDescription)
            }
        }

        // Only compare Git trees and the Index. Consulting the live worktree
        // through Git diff would run LFS clean filters and create media.
        // NUL separators preserve whitespace, Unicode and newlines in paths.
        func renamed(_ source: String, comparing revisions: [String]) async -> Result {
            let args = ["diff", "--name-status", "-z", "--find-renames",
                        "--diff-filter=R"] + revisions + ["--"]
            let history = await GitCommandExecution.runData(
                args, in: root, stdoutLimit: renameLimit + 1, backend: backend
            )
            guard history.status == 0 else {
                return .failed(history.stderr.isEmpty
                    ? String(localized: "Unable to resolve historical file rename", table: "Git")
                    : history.stderr)
            }
            guard history.stdout.count <= renameLimit else {
                return .failed(String(localized: "Historical rename results are too large", table: "Git"))
            }
            let tokens = history.stdout.split(separator: 0, omittingEmptySubsequences: true)
            guard tokens.count.isMultiple(of: 3) else {
                return .failed(String(localized: "Unable to parse Git rename results", table: "Git"))
            }
            for index in stride(from: 0, to: tokens.count, by: 3) {
                guard let change = String(data: Data(tokens[index]), encoding: .utf8),
                      let old = String(data: Data(tokens[index + 1]), encoding: .utf8),
                      let new = String(data: Data(tokens[index + 2]), encoding: .utf8),
                      change.hasPrefix("R") else {
                    return .failed(String(localized: "Unable to parse Git rename results", table: "Git"))
                }
                if old == source { return .found(new) }
            }
            return .missing
        }

        let original = await onDisk(path)
        if case .failed = original { return original }
        if case .found = original {
            guard forOpening else { return original }
            // A reused spelling isn't the old file. Check for a committed
            // deletion/rename-away and for a replacement outside the index.
            let committed = await GitCommandExecution.runData(
                ["--literal-pathspecs", "log", "--ancestry-path", "--reverse", "--topo-order",
                 "--full-history", "--diff-filter=D", "--no-renames", "--format=%H",
                 revision + "..HEAD", "--", path],
                in: root, stdoutLimit: renameLimit, backend: backend
            )
            guard committed.status == 0 else {
                return .failed(committed.stderr)
            }
            if let firstRemoval = String(decoding: committed.stdout, as: UTF8.self)
                .split(whereSeparator: \.isNewline).first {
                let removed = String(firstRemoval)
                switch await renamed(path, comparing: [removed + "^", removed]) {
                case .failed(let reason): return .failed(reason)
                case .missing: return .missing
                case .found(let candidate):
                    // Use the rename commit as the new anchor, not a later
                    // snapshot that also contains the unrelated reused name.
                    return await resolve(root: root, path: candidate, revision: removed,
                                         backend: backend, forOpening: true)
                }
            }
            let indexed = await GitCommandExecution.runData(
                ["--literal-pathspecs", "diff", "--cached", "--diff-filter=D", "--no-renames",
                 "--name-only", "-z", revision, "--", path],
                in: root, stdoutLimit: renameLimit, backend: backend
            )
            guard indexed.status == 0 else { return .failed(indexed.stderr) }
            if indexed.stdout.isEmpty { return original }
        }
        for comparison in [["--cached", revision], [revision, "HEAD"]] {
            switch await renamed(path, comparing: comparison) {
            case .failed(let message):
                return .failed(message)
            case .missing:
                continue
            case .found(let candidate):
                let current = await onDisk(candidate)
                guard current == .missing else { return current }
                // A committed rename can be renamed again in the Index.
                // Cumulative edits can hide the direct revision-to-Index rename
                // even though Git recognizes each individual rename.
                if comparison == [revision, "HEAD"] {
                    switch await renamed(candidate, comparing: ["--cached", "HEAD"]) {
                    case .failed(let message): return .failed(message)
                    case .missing: break
                    case .found(let staged):
                        let latest = await onDisk(staged)
                        guard latest == .missing else { return latest }
                    }
                }
            }
        }
        return .missing
    }
}
