import Foundation

/// Snapshot of open projects and tabs, saved so a relaunch restores the
/// previous layout. Terminal sessions restore as fresh shells started in
/// their last known working directory — with their previous scrollback
/// replayed above the prompt when the "Restore session history" setting is on
/// (see `historyKey` and `TerminalHistoryStore`); file and diff panes reload
/// from disk.
nonisolated struct SessionSnapshot: Codable, Equatable, Sendable {
    struct ProjectSnapshot: Codable, Equatable, Sendable {
        /// A tab's content — the terminal, file, browser, or diff it
        /// holds.
        enum ContentSnapshot: Codable, Equatable, Sendable {
            case session(workingDirectory: String)
            case file(path: String, editorState: EditorState?)
            case browser(url: String?)
            case diff(repoRoot: String, path: String, source: DiffTab.Source,
                      untracked: Bool, origPath: String?)
            case builtin(BuiltinTabKind)
        }

        struct TabSnapshot: Codable, Equatable, Sendable {
            var content: ContentSnapshot
            var historyKey: String?
            /// True only for a Mac file tab.
            var localFile = false
        }

        /// Root chosen when the project was added.
        var customDirectory: String?
        var sshHost: String?
        var pinnedFile: String?
        var tabs: [TabSnapshot]
        var selectedTabIndex: Int?
        var groups: [DockSavedGroup]
        var customName: String? = nil
    }

    struct SpaceSnapshot: Codable, Equatable, Sendable {
        var id: UUID
        var name: String
        var projectIndices: [Int]
        var selectedProjectIndex: Int?
        var iconValue: String
    }

    struct TabWorkspaceSnapshot: Codable, Equatable, Sendable {
        var tabs: [ProjectSnapshot.TabSnapshot] = []
        var selectedTabIndex: Int?
        var groups: [DockSavedGroup] = []
        var activeGroupID: UUID?
    }

    var projects: [ProjectSnapshot]
    var selectedProjectIndex: Int?
    var layout: DockNode
    var gitWorktreeFolders: GitStatusModel.WorktreeFolderSnapshot? = nil
    var spaces: [SpaceSnapshot]? = nil
    var selectedSpaceID: UUID? = nil
    var defaultSpaceID: UUID? = nil
    var windowTabs = TabWorkspaceSnapshot()

    var savedTabs: [ProjectSnapshot.TabSnapshot] {
        projects.flatMap(\.tabs) + windowTabs.tabs
    }

    var hasUniqueBuiltinTabs: Bool {
        (projects.map(\.tabs) + [windowTabs.tabs]).allSatisfy { tabs in
            var kinds = Set<BuiltinTabKind>()
            return tabs.allSatisfy { tab in
                if case .builtin(let kind) = tab.content { return kinds.insert(kind).inserted }
                return true
            }
        }
    }
}

/// Persisted top level: one `SessionSnapshot` per open window, in
/// window-creation order.
nonisolated struct AppSnapshot: Codable {
    var windows: [SessionSnapshot]
}

/// Explicitly isolated secondary instances must not overwrite the running
/// Bailey window snapshot or start its saved background forwards.
nonisolated enum BaileyInstanceMode {
    static let isIsolated = ProcessInfo.processInfo.arguments.contains("--isolated-ui-test")
        || ProcessInfo.processInfo.environment["BAILEY_UI_TEST_RUN_ID"].flatMap(UUID.init(uuidString:)) != nil

    /// Each isolated process must have its own snapshot. A caller-supplied
    /// UUID allows a deliberate restart test to reopen that same snapshot.
    static let testRunID = ProcessInfo.processInfo.environment["BAILEY_UI_TEST_RUN_ID"]
        .flatMap(UUID.init(uuidString:))?.uuidString
        ?? UUID().uuidString
    static let snapshotSuiteName = AppIdentity.bundleIdentifier + ".isolated-ui-test." + testRunID
}

/// Serial owner of this app's saved workspace; no AppKit objects cross into it.
actor SessionStore {
    nonisolated struct State: Sendable {
        var windows: [SessionSnapshot]
        var histories: [String: String]

        /// An unavailable history must never be advertised in a new layout.
        func withAvailableHistories() -> State {
            var result = self
            var referenced = Set<String>()
            func retainAvailableHistories(_ tabs: inout [SessionSnapshot.ProjectSnapshot.TabSnapshot]) {
                for index in tabs.indices {
                    guard let key = tabs[index].historyKey else { continue }
                    if histories[key] != nil { referenced.insert(key) }
                    else { tabs[index].historyKey = nil }
                }
            }
            for window in result.windows.indices {
                for project in result.windows[window].projects.indices {
                    retainAvailableHistories(&result.windows[window].projects[project].tabs)
                }
                retainAvailableHistories(&result.windows[window].windowTabs.tabs)
            }
            if result.histories.count != referenced.count {
                result.histories = result.histories.filter { referenced.contains($0.key) }
            }
            return result
        }
    }

    static let snapshotKey = "dockWorkspaceSnapshot"
    private static var defaults: UserDefaults? {
        BaileyInstanceMode.isIsolated
            ? UserDefaults(suiteName: BaileyInstanceMode.snapshotSuiteName) : .standard
    }

    private var newestSequence: UInt64 = 0
    private var savedLayout: (bytes: Data?, windows: [SessionSnapshot])?
    private var savedHistories: (revision: TerminalHistoryStore.Revision?, contents: [String: String]?)?

    /// Writes new history before publishing references, and only prunes old
    /// keys after the layout no longer refers to them.
    func write(_ requested: State, sequence: UInt64) -> Bool {
        guard sequence >= newestSequence else { return false }
        newestSequence = sequence
        let state = requested.withAvailableHistories()

        let previousWindows = readLayout()
        let layoutChanged = previousWindows != state.windows
        let existing = readHistories() ?? [:]
        if layoutChanged {
            let previousKeys = Set(previousWindows.flatMap(\.savedTabs).compactMap(\.historyKey))
            var required = state.histories
            for key in previousKeys where required[key] == nil {
                required[key] = existing[key]
            }
            if existing != required, !writeHistories(required) { return false }
            guard Self.save(state.windows) else { return false }
            savedLayout = (Self.defaults?.data(forKey: Self.snapshotKey), state.windows)
        }

        let current = savedHistories?.contents
        if (current ?? [:]) != state.histories
            || (current == nil && savedHistories?.revision != nil) {
            if writeHistories(state.histories) { return true }
            // An orphan cleanup failure is not a lost save. Keep the cached
            // on-disk state so a subsequent write can retry that cleanup.
            return state.histories.allSatisfy { current?[$0.key] == $0.value }
        }
        return true
    }

    func loadWorkspace() -> State {
        let windows = readLayout()
        return State(windows: windows, histories: windows.isEmpty ? [:] : (readHistories() ?? [:]))
    }

    private func readLayout() -> [SessionSnapshot] {
        let bytes = Self.defaults?.data(forKey: Self.snapshotKey)
        if let savedLayout, savedLayout.bytes == bytes { return savedLayout.windows }
        let windows = Self.decode(bytes)
        savedLayout = (bytes, windows)
        return windows
    }

    private func readHistories() -> [String: String]? {
        let revision = TerminalHistoryStore.revision()
        if let savedHistories, savedHistories.revision == revision { return savedHistories.contents }
        let contents = TerminalHistoryStore.read()
        savedHistories = (revision, contents)
        return contents
    }

    private func writeHistories(_ histories: [String: String]) -> Bool {
        guard TerminalHistoryStore.save(histories) else { return false }
        savedHistories = (TerminalHistoryStore.revision(), histories)
        return true
    }

    @discardableResult
    static func save(_ windows: [SessionSnapshot]) -> Bool {
        guard let defaults,
              let data = try? JSONEncoder().encode(AppSnapshot(windows: windows))
        else { return false }
        let previous = defaults.data(forKey: snapshotKey)
        defaults.set(data, forKey: snapshotKey)
        // Persist the new layout before pruning history keys it no longer references.
        guard defaults.synchronize() else {
            defaults.set(previous, forKey: snapshotKey)
            return false
        }
        return true
    }

    static func load() -> [SessionSnapshot] { decode(defaults?.data(forKey: snapshotKey)) }

    private static func decode(_ data: Data?) -> [SessionSnapshot] {
        guard let data else { return [] }
        return (try? JSONDecoder().decode(AppSnapshot.self, from: data))?.windows ?? []
    }
}
