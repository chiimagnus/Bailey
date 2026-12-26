import CoreGraphics
import Foundation
import Observation

/// One movable workspace tab. A project owns its live editor/terminal tabs;
/// this model owns only where each tab is displayed.
nonisolated enum DockItem: Codable, Hashable, Sendable {
    case files
    case git
    case plugins
    case settings
    case workspaceBlank(UUID)
    case tab(UUID)
    case filePreview(UUID)
    case composition(UUID)

    var tabID: UUID? {
        if case .tab(let id) = self { return id }
        return nil
    }

    var contentTabID: UUID? {
        if case .filePreview(let id) = self { return id }
        return tabID
    }

    static let auxiliaryTools: [DockItem] = [.plugins, .settings]
    static let windowTools: [DockItem] = [.files, .git] + auxiliaryTools
    var isWindowTool: Bool { Self.windowTools.contains(self) }

    var isAuxiliaryTool: Bool { Self.auxiliaryTools.contains(self) }

    var isWorkspaceBlank: Bool {
        if case .workspaceBlank = self { return true }
        return false
    }

    var compositionID: UUID? {
        if case .composition(let id) = self { return id }
        return nil
    }
}

/// One work-navigation stop; contained tabs remain the actual document and session owners.
nonisolated struct DockWorkEntry: Equatable, Identifiable {
    let id: DockItem
    let tabIDs: [UUID]
    let displayedWhenSelected: [UUID]
}

nonisolated enum DockAxis: String, Codable, Sendable {
    case horizontal, vertical
}

nonisolated enum DockEdge: Equatable, Sendable {
    case left, right, top, bottom
}

nonisolated enum DockSide: String, Sendable {
    case left, right
}

nonisolated struct DockComposition: Codable, Equatable, Sendable {
    let id: UUID
    var members: [DockItem] {
        didSet { if let hiddenTitles { storeHiddenTitles(Set(hiddenTitles)) } }
    }
    var fraction: Double
    private(set) var hiddenTitles: [DockItem]?

    init(id: UUID = UUID(), members: [DockItem], fraction: Double = 0.5, hiddenTitles: [DockItem] = []) {
        self.id = id
        self.members = members
        self.fraction = fraction
        storeHiddenTitles(Set(hiddenTitles))
    }

    var item: DockItem { .composition(id) }
    /// The project places its companion previews too, but only .tab owns a work document.
    var hasWorkMembers: Bool { members.contains { $0.contentTabID != nil } }

    func isTitleHidden(_ member: DockItem) -> Bool { hiddenTitles?.contains(member) == true }

    mutating func setTitleHidden(_ hidden: Bool, for member: DockItem) {
        var titles = Set(hiddenTitles ?? [])
        if hidden { titles.insert(member) } else { titles.remove(member) }
        storeHiddenTitles(titles)
    }

    private mutating func storeHiddenTitles(_ titles: Set<DockItem>) {
        let ordered = members.filter(titles.contains)
        hiddenTitles = ordered.isEmpty ? nil : ordered
    }
}

nonisolated struct DockMetrics: Equatable, Sendable {
    static let standard = Self(scale: 1)
    let scale: CGFloat
    var headerHeight: CGFloat { 32 * scale }
    var itemSpacing: CGFloat { 4 * scale }
    var itemHeight: CGFloat { headerHeight - 2 * itemSpacing }
}

/// Hit-test directly against the pane's visible content, not a five-zone
/// overlay. The tab strip always accepts a merge/reorder drop.
enum DockDropHitTest {
    static func edge(at pointer: CGPoint, in frame: CGRect,
                     headerHeight: CGFloat = DockMetrics.standard.headerHeight) -> DockEdge? {
        guard frame.contains(pointer), pointer.y >= frame.minY + headerHeight else { return nil }
        let x = (pointer.x - frame.minX) / max(frame.width, 1)
        let y = (pointer.y - frame.minY - headerHeight) / max(frame.height - headerHeight, 1)
        let nearest = min(x, 1 - x, y, 1 - y)
        guard nearest < 0.22 else { return nil }
        if nearest == x { return .left }
        if nearest == 1 - x { return .right }
        return nearest == y ? .top : .bottom
    }
}

nonisolated struct DockGroup: Codable, Equatable, Sendable {
    let id: UUID
    var items: [DockItem]
    var selected: DockItem?
    var browsingTabID: UUID?
    var compositions: [DockComposition]?

    init(id: UUID = UUID(), items: [DockItem], selected: DockItem? = nil, browsingTabID: UUID? = nil,
         compositions: [DockComposition]? = nil) {
        self.id = id
        self.items = items
        self.selected = selected.flatMap { items.contains($0) ? $0 : nil } ?? items.first
        self.browsingTabID = browsingTabID.flatMap { items.contains(.tab($0)) ? $0 : nil }
        self.compositions = compositions?.isEmpty == false ? compositions : nil
    }

    func composition(id: UUID) -> DockComposition? {
        compositions?.first { $0.id == id }
    }

    func composition(containing item: DockItem) -> DockComposition? {
        compositions?.first { $0.members.contains(item) }
    }

    func outerItem(containing item: DockItem) -> DockItem? {
        if items.contains(item) { return item }
        return composition(containing: item)?.item
    }

    func contains(_ item: DockItem) -> Bool { outerItem(containing: item) != nil }

    func isWorkItem(_ item: DockItem) -> Bool {
        item.tabID != nil || item.compositionID.flatMap(composition(id:))?.members.contains { $0.tabID != nil } == true
    }

    var isVacant: Bool { items.isEmpty || (items.count == 1 && items[0].isWorkspaceBlank) }

    mutating func presentVacancy() {
        let blank = DockItem.workspaceBlank(id)
        if items.count == 1, items.first == blank {
            selected = blank
            return
        }
        items.removeAll(where: \.isWorkspaceBlank)
        if items.isEmpty { items = [blank] }
        if selected.map(items.contains) != true { selected = items.first }
    }

    var hasWorkContent: Bool {
        items.contains { item in
            item.isWorkspaceBlank || item.contentTabID != nil
                || item.compositionID.flatMap(composition(id:))?.hasWorkMembers == true
        }
    }

    func isCloseOtherTarget(_ item: DockItem) -> Bool {
        isWorkItem(item) && item.compositionID.flatMap(composition(id:))?.members.contains(where: \.isWindowTool) != true
    }

    mutating func remove(_ items: Set<DockItem>) {
        self.items.removeAll { items.contains($0) }
        if let selected, items.contains(selected) { self.selected = self.items.first }
        if let browsingTabID, items.contains(.tab(browsingTabID)) { self.browsingTabID = nil }
        compositions?.removeAll { items.contains($0.item) }
        if compositions?.isEmpty == true { compositions = nil }
    }

    mutating func removeMembers(_ items: Set<DockItem>) {
        for composition in compositions ?? [] where composition.members.contains(where: items.contains) {
            replace(composition, with: composition.members.filter { !items.contains($0) })
        }
        remove(items)
    }

    /// Replace one outer entry, retaining the identifier only while it is still a group.
    mutating func replace(_ composition: DockComposition, with remaining: [DockItem]) {
        guard let index = items.firstIndex(of: composition.item) else { return }
        if remaining.count > 1, (!composition.hasWorkMembers || remaining.contains(where: { $0.contentTabID != nil })) {
            var updated = composition
            updated.members = remaining
            if let position = compositions?.firstIndex(where: { $0.id == composition.id }) {
                compositions?[position] = updated
            }
        } else {
            let wasSelected = selected == composition.item
            remove([composition.item])
            // The window projection puts borrowed tools back into their own slots.
            if let member = remaining.first(where: { !composition.hasWorkMembers || $0.contentTabID != nil }) {
                items.insert(member, at: index)
                if wasSelected { selected = member }
            }
        }
    }

    mutating func insertCompositions(_ inserted: [DockComposition]) {
        guard !inserted.isEmpty else { return }
        compositions = (compositions ?? []) + inserted
    }
}

nonisolated struct DockSplit: Codable, Equatable, Sendable {
    let id: UUID
    var axis: DockAxis
    var fraction: Double
    var first: DockNode
    var second: DockNode

    init(id: UUID = UUID(), axis: DockAxis, fraction: Double, first: DockNode, second: DockNode) {
        self.id = id
        self.axis = axis
        self.fraction = fraction
        self.first = first
        self.second = second
    }
}

nonisolated indirect enum DockNode: Codable, Equatable, Sendable {
    case group(DockGroup)
    case split(DockSplit)

    var groups: [DockGroup] {
        switch self {
        case .group(let group): return [group]
        case .split(let split): return split.first.groups + split.second.groups
        }
    }

    var isToolRegion: Bool {
        switch self {
        case .group(let group):
            return !group.items.isEmpty && !group.hasWorkContent
        case .split(let split):
            return split.first.isToolRegion && split.second.isToolRegion
        }
    }

    /// Only a continuous, full-height edge containing tools can be folded.
    /// The empty work slot and any group with document/session tabs are not tools.
    func sideGroups(_ side: DockSide) -> Set<UUID> {
        guard !isToolRegion else { return [] }
        return edgeGroups(side)
    }

    private func edgeGroups(_ side: DockSide) -> Set<UUID> {
        if isToolRegion { return Set(groups.map(\.id)) }
        guard case .split(let split) = self else { return [] }
        if split.axis == .horizontal {
            let near = side == .left ? split.first : split.second
            let far = side == .left ? split.second : split.first
            let edge = near.edgeGroups(side)
            return near.isToolRegion ? edge.union(far.edgeGroups(side)) : edge
        }
        // A tool row spanning the entire width is not a side column. Both
        // work rows must have an independently foldable edge on this side.
        guard !split.first.isToolRegion, !split.second.isToolRegion else { return [] }
        let first = split.first.edgeGroups(side)
        let second = split.second.edgeGroups(side)
        return first.isEmpty || second.isEmpty ? [] : first.union(second)
    }

    private func firstGroup(where matches: (DockGroup) -> Bool) -> DockGroup? {
        switch self {
        case .group(let group): return matches(group) ? group : nil
        case .split(let split):
            return split.first.firstGroup(where: matches) ?? split.second.firstGroup(where: matches)
        }
    }

    func group(id: UUID) -> DockGroup? { firstGroup { $0.id == id } }
    func group(containing item: DockItem) -> DockGroup? { firstGroup { $0.contains(item) } }

    var hasValidWindowGroups: Bool {
        var groupIDs = Set<UUID>()
        var found = Set<DockItem>()
        return groups.allSatisfy { group in
            let compositions = group.compositions ?? []
            return groupIDs.insert(group.id).inserted
                && (group.selected.map(group.items.contains) ?? group.items.isEmpty)
                && Set(group.items.compactMap(\.compositionID)) == Set(compositions.map(\.id))
                && group.items.allSatisfy { $0.contentTabID == nil && found.insert($0).inserted }
                && compositions.allSatisfy { composition in
                    composition.members.count >= 2
                        && composition.members.allSatisfy(\.isWindowTool)
                        && (0.1...0.9).contains(composition.fraction)
                        && (composition.hiddenTitles?.allSatisfy(composition.members.contains) ?? true)
                        && composition.members.allSatisfy { found.insert($0).inserted }
                }
        }
    }

    func tabDestination(near selectedTab: UUID?, excluding hidden: Set<UUID> = []) -> DockGroup? {
        selectedTab.flatMap { group(containing: .tab($0)) }.flatMap { hidden.contains($0.id) ? nil : $0 }
            ?? firstGroup { !hidden.contains($0.id) && $0.isVacant }
            ?? firstGroup { !hidden.contains($0.id) && $0.hasWorkContent }
            ?? firstGroup { !hidden.contains($0.id) }
    }

    func editingGroup(_ id: UUID, _ edit: (inout DockGroup) -> Void) -> DockNode {
        switch self {
        case .group(var group):
            if group.id == id { edit(&group) }
            return .group(group)
        case .split(var split):
            split.first = split.first.editingGroup(id, edit)
            split.second = split.second.editingGroup(id, edit)
            return .split(split)
        }
    }

    func mappingGroups(_ edit: (inout DockGroup) -> Void) -> DockNode {
        switch self {
        case .group(var group):
            edit(&group)
            return .group(group)
        case .split(var split):
            split.first = split.first.mappingGroups(edit)
            split.second = split.second.mappingGroups(edit)
            return .split(split)
        }
    }

    func inserting(_ new: DockNode, edge: DockEdge, at groupID: UUID) -> DockNode {
        switch self {
        case .group(let group):
            guard group.id == groupID else { return self }
            return .split(DockSplit(
                axis: edge == .left || edge == .right ? .horizontal : .vertical,
                fraction: 0.5,
                first: edge == .left || edge == .top ? new : self,
                second: edge == .left || edge == .top ? self : new
            ))
        case .split(var split):
            split.first = split.first.inserting(new, edge: edge, at: groupID)
            split.second = split.second.inserting(new, edge: edge, at: groupID)
            return .split(split)
        }
    }

    func closingLayoutItems(_ items: Set<DockItem>, hidden: Set<UUID> = []) -> DockNode {
        var result = mappingGroups { $0.removeMembers(items) }
        var available = Set(groups.map(\.id)).subtracting(hidden)
        for group in groups where group.isVacant && available.contains(group.id)
            && group.selected.map(items.contains) == true && available.count > 1 {
            if let reduced = result.removingEmptyGroup(group.id) {
                available.remove(group.id)
                result = reduced
            }
        }
        return result
    }

    func removingEmptyGroup(_ groupID: UUID) -> DockNode? {
        switch self {
        case .group(let group):
            return group.items.isEmpty && groupID == group.id ? nil : self
        case .split(var split):
            switch (split.first.removingEmptyGroup(groupID), split.second.removingEmptyGroup(groupID)) {
            case (let first?, let second?):
                split.first = first
                split.second = second
                return .split(split)
            case (let first?, nil): return first
            case (nil, let second?): return second
            case (nil, nil): return nil
            }
        }
    }

    func settingFraction(_ splitID: UUID, _ fraction: Double) -> DockNode {
        switch self {
        case .group: return self
        case .split(var split):
            if split.id == splitID {
                split.fraction = min(max(fraction, 0.1), 0.9)
            } else {
                split.first = split.first.settingFraction(splitID, fraction)
                split.second = split.second.settingFraction(splitID, fraction)
            }
            return .split(split)
        }
    }

}

/// Saved tab references are indices into the *persistable* project tab list:
/// restored PaneTab UUIDs are intentionally different from the original IDs.
nonisolated enum DockSavedItem: Codable, Hashable, Sendable {
    case files, git, plugins, settings, tab(Int), composition(UUID)

    init?(_ item: DockItem, tabIDs: [UUID]) {
        switch item {
        case .files: self = .files
        case .git: self = .git
        case .plugins: self = .plugins
        case .settings: self = .settings
        case .composition(let id): self = .composition(id)
        case .workspaceBlank, .filePreview: return nil
        case .tab(let id):
            guard let index = tabIDs.firstIndex(of: id) else { return nil }
            self = .tab(index)
        }
    }

    func resolve(tabIDs: [UUID]) -> DockItem? {
        switch self {
        case .files: return .files
        case .git: return .git
        case .plugins: return .plugins
        case .settings: return .settings
        case .composition(let id): return .composition(id)
        case .tab(let index):
            guard tabIDs.indices.contains(index) else { return nil }
            return .tab(tabIDs[index])
        }
    }
}

nonisolated struct DockSavedGroup: Codable, Equatable, Sendable {
    struct WorkComposition: Codable, Equatable, Sendable {
        let id: UUID
        let members: [DockSavedItem]
        let fraction: Double
        var hiddenTitles: [DockSavedItem]? = nil
    }

    var id: UUID
    var items: [DockSavedItem]
    var selected: DockSavedItem?
    var browsingTabIndex: Int? = nil
    var workCompositions: [WorkComposition]? = nil
}

extension DockSavedGroup {
    init(_ source: DockGroup, tabIDs: [UUID]) {
        var group = source
        if let local = source.compositions?.filter(\.hasWorkMembers), !local.isEmpty {
            let allowed = Set(tabIDs)
            for composition in local {
                // Companions are session-only; use the same reduction as a real removal.
                group.replace(composition, with: composition.members.filter {
                    if case .filePreview = $0 { return false }
                    return $0.tabID.map(allowed.contains) ?? true
                })
            }
        }
        let work = (group.compositions ?? []).compactMap { composition -> WorkComposition? in
            guard composition.hasWorkMembers else { return nil }
            return WorkComposition(id: composition.id, members: composition.members.compactMap {
                DockSavedItem($0, tabIDs: tabIDs)
            }, fraction: composition.fraction, hiddenTitles: composition.hiddenTitles?.compactMap {
                DockSavedItem($0, tabIDs: tabIDs)
            })
        }
        self.init(id: group.id, items: group.items.compactMap { DockSavedItem($0, tabIDs: tabIDs) },
                  selected: group.selected.flatMap { DockSavedItem($0, tabIDs: tabIDs) },
                  browsingTabIndex: group.browsingTabID.flatMap { tabIDs.firstIndex(of: $0) },
                  workCompositions: work.isEmpty ? nil : work)
    }

    func restore(tabIDs: [UUID], seenCompositions: inout Set<UUID>) -> DockGroup {
        let browsing = browsingTabIndex.flatMap { tabIDs.indices.contains($0) ? tabIDs[$0] : nil }
        var uniqueItems = Set<DockItem>()
        var group = DockGroup(id: id, items: items.compactMap {
            guard let item = $0.resolve(tabIDs: tabIDs), uniqueItems.insert(item).inserted else { return nil }
            return item
        }, selected: selected?.resolve(tabIDs: tabIDs), browsingTabID: browsing)
        for saved in workCompositions ?? [] {
            let outer = DockItem.composition(saved.id)
            guard group.items.contains(outer) else { continue }
            guard seenCompositions.insert(saved.id).inserted, (0.1...0.9).contains(saved.fraction) else {
                if group.composition(id: saved.id) == nil { group.remove([outer]) }
                continue
            }
            // Resolve against the full saved ordering first. Discarding a member
            // cannot shift a later reference to a different, valid file.
            var uniqueMembers = Set<DockItem>()
            let members = saved.members.compactMap { stored -> DockItem? in
                guard let item = stored.resolve(tabIDs: tabIDs), uniqueMembers.insert(item).inserted,
                      item.tabID.map({ $0 != browsing }) ?? item.isWindowTool
                else { return nil }
                return item
            }
            guard members.contains(where: { $0.tabID != nil }) else { group.remove([outer]); continue }
            let hiddenTitles = saved.hiddenTitles?.compactMap { $0.resolve(tabIDs: tabIDs) } ?? []
            let composition = DockComposition(id: saved.id, members: members, fraction: saved.fraction,
                                              hiddenTitles: hiddenTitles)
            group.insertCompositions([composition])
            group.replace(composition, with: members)
        }
        return group
    }
}

/// The window owns the split structure and entries that need no project.
@MainActor
@Observable
final class DockWindowLayout {
    private var structure = DockNode.split(DockSplit(
        axis: .horizontal, fraction: 0.24,
        first: .group(DockGroup(items: [.files])),
        second: .split(DockSplit(
            axis: .horizontal, fraction: 0.52 / 0.76,
            first: .group(DockGroup(items: [])),
            second: .group(DockGroup(items: [.git]))
        ))
    )).mappingGroups { $0.presentVacancy() }

    var root: DockNode {
        get { structure }
        set {
            let presented = newValue.mappingGroups { $0.presentVacancy() }
            if presented != structure { structure = presented }
        }
    }

    var availableTools: [DockItem] {
        [DockItem.files, .git].filter { root.group(containing: $0) == nil }
    }

    @discardableResult
    func resize(_ splitID: UUID, to fraction: Double) -> Bool {
        let updated = root.settingFraction(splitID, fraction)
        guard updated != root else { return false }
        root = updated
        return true
    }
}

@MainActor
@Observable
final class DockWorkspaceModel {
    enum SelectionChange { case replace, toggle, range, focusWork }
    enum CommandScope { case selection, otherTabs }
    struct BrowsingPlacement {
        let id: UUID
        let groupID: UUID
        let replacing: UUID?
        var showsDocument = true
    }

    private struct ExtendedSelection {
        var items: Set<DockItem>
        var anchor: DockItem?
    }

    private struct CompositionPresentation {
        var collapsed: Set<DockItem> = []
        var member: DockItem?
    }

    private var extendedSelections: [UUID: ExtendedSelection] = [:]
    private var compositionPresentation: [UUID: CompositionPresentation] = [:]
    let layout: DockWindowLayout
    // Only groups differing from the window defaults belong to the project.
    private var contents: [DockGroup] = []
    private var preferredGroupID: UUID?
    // Visibility is a temporary project preference, not a second layout tree.
    private var collapsedSides: [DockSide: Set<UUID>] = [:]

    var hiddenGroupIDs: Set<UUID> { hiddenGroupIDs(in: root) }

    func hiddenGroupIDs(in node: DockNode) -> Set<UUID> {
        var hidden: Set<UUID> = []
        if contents.contains(where: { $0.compositions?.contains(where: \.hasWorkMembers) == true }) {
            let borrowed = DockWorkspaceProjection.borrowedTools(in: node)
            if !borrowed.isEmpty {
                hidden.formUnion(node.groups.lazy.filter { $0.isVacant && self.keepsWindowSlot($0.id, borrowing: borrowed) }.map(\.id))
            }
        }
        for (side, groups) in collapsedSides where node.sideGroups(side) == groups {
            hidden.formUnion(groups)
        }
        return hidden
    }

    func tabDestination(near selectedTab: UUID?) -> DockGroup? {
        let current = root
        return current.tabDestination(near: selectedTab, excluding: hiddenGroupIDs(in: current))
    }

    /// A tree or Git click may show an independent document, never replace its own composition.
    func browsingDestination(near selectedTab: UUID?, keeping tool: DockItem) -> (DockGroup, showsDocument: Bool)? {
        let current = root
        let hidden = hiddenGroupIDs(in: current)
        guard let source = current.group(containing: tool), source.composition(containing: tool) != nil,
              !hidden.contains(source.id), isMemberDisplayed(tool, in: source) else {
            return current.tabDestination(near: selectedTab, excluding: hidden).map { ($0, true) }
        }
        func canShowIn(_ group: DockGroup) -> Bool {
            group.id != source.id && !hidden.contains(group.id) && group.selected?.compositionID == nil
                && group.hasWorkContent
        }
        if let selectedTab, let group = current.group(containing: .tab(selectedTab)), canShowIn(group) {
            return (group, true)
        }
        return current.groups.first(where: canShowIn).map { ($0, true) } ?? (source, false)
    }

    private func keepsWindowSlot(_ id: UUID, borrowing borrowed: Set<DockItem>) -> Bool {
        DockWorkspaceProjection.keepsWindowSlot(id, window: layout.root, borrowed: borrowed)
    }

    private func revealGroup(_ id: UUID) {
        for (side, groups) in collapsedSides where groups.contains(id) {
            collapsedSides[side] = nil
        }
    }

    func toggleSide(_ side: DockSide) {
        let current = root
        let ids = current.sideGroups(side)
        guard !ids.isEmpty else { return }
        if collapsedSides[side] == ids {
            collapsedSides[side] = nil
            return
        }
        if let activeGroupID, ids.contains(activeGroupID) {
            let hidden = hiddenGroupIDs(in: current)
            if let target = current.groups.first(where: { $0.hasWorkContent && !hidden.contains($0.id) }) {
                activate(target.id)
            }
        }
        if let contextTarget, let group = current.group(containing: contextTarget), ids.contains(group.id) {
            clearContextTarget()
        }
        collapsedSides[side] = ids
    }

    var root: DockNode {
        DockWorkspaceProjection.project(window: layout.root, overrides: contents, preferredGroupID: preferredGroupID)
    }

    var activeGroupID: UUID? { activeGroupID(in: root) }

    private func activeGroupID(in node: DockNode) -> UUID? {
        let hidden = hiddenGroupIDs(in: node)
        if let preferredGroupID, node.group(id: preferredGroupID) != nil,
           !hidden.contains(preferredGroupID) { return preferredGroupID }
        let selected = contents.first { $0.id == preferredGroupID }?.selected
        if let id = selected.flatMap({ node.group(containing: $0)?.id }), !hidden.contains(id) { return id }
        return node.groups.first { !hidden.contains($0.id) }?.id
    }
    private(set) var contextTarget: DockItem?
    @ObservationIgnored var onSnapshotChange: (() -> Void)?
    @ObservationIgnored var onDeactivate: ((DockItem) -> Void)?
    @ObservationIgnored var onActiveItemChange: ((DockItem?, DockItem?) -> Void)?

    init(layout: DockWindowLayout) {
        self.layout = layout
        preferredGroupID = self.layout.root.groups.first?.id
    }

    var activeGroup: DockGroup? {
        let node = root
        return activeGroupID(in: node).flatMap(node.group(id:))
    }
    var activeMember: DockItem? { member(in: activeGroup) }

    func member(in group: DockGroup?) -> DockItem? {
        guard let group, let item = group.selected,
              let id = item.compositionID, let composition = group.composition(id: id) else { return group?.selected }
        let presentation = compositionPresentation[id]
        let visible = composition.members.filter { presentation?.collapsed.contains($0) != true }
        return presentation?.member.flatMap { visible.contains($0) ? $0 : nil } ?? visible.first
    }

    private func revealMember(_ item: DockItem, in group: DockGroup?) {
        guard let group, let selected = group.selected,
              let composition = group.composition(containing: item), selected == composition.item else { return }
        let id = composition.id
        var presentation = compositionPresentation[id] ?? CompositionPresentation()
        guard presentation.collapsed.remove(item) != nil || presentation.member != item else { return }
        presentation.member = item
        compositionPresentation[id] = presentation
    }

    var displayedContentTabIDs: Set<UUID> {
        let node = root
        let hidden = hiddenGroupIDs(in: node)
        var ids: Set<UUID> = []
        for group in node.groups where !hidden.contains(group.id) {
            guard let selected = group.selected else { continue }
            if let id = selected.contentTabID {
                ids.insert(id)
            } else if let id = selected.compositionID, let composition = group.composition(id: id) {
                for member in composition.members where !isMemberCollapsed(member, in: id) {
                    if let tabID = member.contentTabID { ids.insert(tabID) }
                }
            }
        }
        return ids
    }

    func isMemberDisplayed(_ item: DockItem, in group: DockGroup) -> Bool {
        guard let selected = group.selected, group.outerItem(containing: item) == selected else { return false }
        return selected.compositionID.map { !isMemberCollapsed(item, in: $0) } ?? true
    }

    func isMemberVisible(_ item: DockItem, in groupID: UUID? = nil) -> Bool {
        let node = root
        guard let group = node.group(containing: item),
              groupID == nil || group.id == groupID,
              !hiddenGroupIDs(in: node).contains(group.id) else { return false }
        return isMemberDisplayed(item, in: group)
    }

    func isMemberActive(_ item: DockItem, in groupID: UUID? = nil) -> Bool {
        guard let group = activeGroup, groupID == nil || group.id == groupID else { return false }
        return member(in: group) == item
    }

    func composition(containing item: DockItem) -> DockComposition? { group(containing: item)?.composition(containing: item) }

    func selection(in groupID: UUID) -> [DockItem] {
        guard let group = root.group(id: groupID) else { return [] }
        let selected = (extendedSelections[groupID]?.items ?? []).union(group.selected.map { [$0] } ?? [])
        return group.items.filter { selected.contains($0) }
    }

    func anchor(in groupID: UUID) -> DockItem? {
        extendedSelections[groupID]?.anchor.flatMap { root.group(id: groupID)?.items.contains($0) == true ? $0 : nil }
    }

    func commandTargets(for item: DockItem, scope: CommandScope = .selection) -> [DockItem] {
        guard let group = group(containing: item), let item = group.outerItem(containing: item) else { return [] }
        let selected = selection(in: group.id)
        let targets = selected.contains(item) ? selected : [item]
        switch scope {
        case .selection: return targets
        case .otherTabs: return group.items.filter { group.isCloseOtherTarget($0) && !targets.contains($0) }
        }
    }

    private func reconcileSelection(with updated: DockNode, activating groupID: UUID?, previousGroupID: UUID?) {
        if let groupID, groupID != previousGroupID, let old = previousGroupID {
            extendedSelections[old] = nil
        }
        for (identity, var state) in extendedSelections {
            guard let group = updated.group(id: identity) else {
                extendedSelections[identity] = nil
                continue
            }
            state.items.formIntersection(group.items)
            if let displayed = group.selected { state.items.insert(displayed) }
            if let anchor = state.anchor, !state.items.contains(anchor) { state.anchor = nil }
            extendedSelections[identity] = state.items.count > 1 || state.anchor != nil ? state : nil
        }
    }

    func selectForContextMenu(_ item: DockItem) {
        contextTarget = group(containing: item)?.outerItem(containing: item)
    }

    func clearContextTarget() { contextTarget = nil }

    @discardableResult
    private func update(_ edited: DockNode, from old: DockNode, activating groupID: UUID? = nil,
                        changesLayout: Bool = false, selecting memberToReveal: DockItem? = nil) -> Bool {
        let borrowed = DockWorkspaceProjection.borrowedTools(in: old).union(DockWorkspaceProjection.borrowedTools(in: edited))
        let structure: DockNode
        if changesLayout {
            guard let lifted = DockWorkspaceProjection.windowStructure(from: edited, preserving: layout.root,
                                                                 borrowed: borrowed) else { return false }
            structure = lifted.mappingGroups { $0.presentVacancy() }
        } else {
            structure = layout.root
        }
        let updated: DockNode
        if borrowed.isEmpty {
            updated = edited.mappingGroups { $0.presentVacancy() }
        } else {
            let groups = edited.groups.filter { structure.group(id: $0.id) != $0 }
            updated = DockWorkspaceProjection.project(window: structure, overrides: groups,
                                                preferredGroupID: groupID ?? preferredGroupID)
        }
        let previousGroupID = activeGroupID(in: old)
        let previous = member(in: previousGroupID.flatMap(old.group(id:)))
        if let groupID { revealGroup(groupID) }
        reconcileSelection(with: updated, activating: groupID, previousGroupID: previousGroupID)
        if contextTarget.map({ updated.group(containing: $0)?.items.contains($0) != true }) == true {
            contextTarget = nil
        }
        if groupID != nil { contextTarget = nil }
        preferredGroupID = (groupID ?? previousGroupID).flatMap { updated.group(id: $0)?.id }
            ?? updated.groups.first?.id
        if layout.root != structure { layout.root = structure }
        let projectedOverrides = updated.groups.filter { structure.group(id: $0.id) != $0 }
        if contents != projectedOverrides { contents = projectedOverrides }
        let valid = collapsedSides.filter { updated.sideGroups($0.key) == $0.value }
        if valid != collapsedSides { collapsedSides = valid }
        let hidden = hiddenGroupIDs(in: updated)
        if let preferredGroupID, hidden.contains(preferredGroupID) {
            self.preferredGroupID = updated.groups.first { !hidden.contains($0.id) }?.id
        }
        if !compositionPresentation.isEmpty {
            let compositions = updated.groups.flatMap { $0.compositions ?? [] }
            compositionPresentation = Dictionary(uniqueKeysWithValues: compositions.compactMap { composition in
                guard var state = compositionPresentation[composition.id] else { return nil }
                state.collapsed.formIntersection(composition.members)
                if state.collapsed.count == composition.members.count, let first = composition.members.first {
                    state.collapsed.remove(first)
                }
                return (composition.id, state)
            })
        }
        let currentGroup = preferredGroupID.flatMap { updated.group(id: $0) }
        if let memberToReveal { revealMember(memberToReveal, in: currentGroup) }
        if old != updated { onSnapshotChange?() }
        notifyMemberChange(from: previous, to: member(in: currentGroup))
        return true
    }

    private func notifyMemberChange(from previous: DockItem?, to current: DockItem?) {
        guard previous != current else { return }
        if let previous, previous.contentTabID == nil || previous.contentTabID != current?.contentTabID {
            onDeactivate?(previous)
        }
        onActiveItemChange?(previous, current)
    }

    func activate(_ groupID: UUID) {
        let node = root
        guard let group = node.group(id: groupID) else { return }
        activate(group, in: node)
    }

    func activateVisibleMember(_ item: DockItem, in groupID: UUID) -> Bool {
        let node = root
        guard item.compositionID == nil, let group = node.group(id: groupID),
              !hiddenGroupIDs(in: node).contains(groupID), isMemberDisplayed(item, in: group)
        else { return false }
        activate(group, in: node, selecting: item)
        return true
    }

    private func activate(_ group: DockGroup, in node: DockNode, selecting memberToReveal: DockItem? = nil) {
        let old = activeGroupID(in: node)
        let previous = member(in: old.flatMap(node.group(id:)))
        revealGroup(group.id)
        if old != group.id {
            contextTarget = nil
            if let old { extendedSelections[old] = nil }
            preferredGroupID = group.id
        }
        if let memberToReveal { revealMember(memberToReveal, in: group) }
        notifyMemberChange(from: previous, to: member(in: group))
    }

    func group(containing item: DockItem) -> DockGroup? { root.group(containing: item) }

    func select(_ requested: DockItem, activating: Bool = true,
                extending change: SelectionChange = .replace, preferred: @autoclosure () -> [DockItem] = []) {
        let current = root
        guard let owner = current.group(containing: requested),
              let item = owner.outerItem(containing: requested) else { return }
        var selected = Set(selection(in: owner.id))
        var anchor = anchor(in: owner.id)
        var displayed = item
        switch change {
        case .replace, .focusWork:
            if requested == item || owner.selected != item {
                selected = [item]
                anchor = nil
            }
        case .toggle:
            if selected.contains(item) {
                if selected.count == 1 { return }
                selected.remove(item)
                if owner.selected == item {
                    displayed = (preferred() + owner.items).first { selected.contains($0) } ?? item
                } else { displayed = owner.selected ?? item }
                if anchor == item { anchor = nil }
            } else {
                selected.insert(item)
                anchor = item
            }
        case .range:
            let origin = anchor.flatMap { selected.contains($0) ? $0 : nil } ?? owner.selected ?? item
            anchor = origin
            guard let start = owner.items.firstIndex(of: origin),
                  let end = owner.items.firstIndex(of: item) else { return }
            let opposite = end > start ? -1 : 1
            var cursor = start + opposite
            while owner.items.indices.contains(cursor), selected.contains(owner.items[cursor]) {
                selected.remove(owner.items[cursor])
                cursor += opposite
            }
            selected.formUnion(owner.items[min(start, end)...max(start, end)])
        }
        selected.insert(displayed)
        let state = ExtendedSelection(items: selected, anchor: anchor)
        extendedSelections[owner.id] = selected.count > 1 || anchor != nil ? state : nil
        let memberToReveal: DockItem?
        if activating && displayed == item {
            if requested != item {
                memberToReveal = requested
            } else if let composition = item.compositionID.flatMap(owner.composition(id:)),
                      change == .focusWork || owner.selected != item || activeGroupID(in: current) != owner.id,
                      let entry = workEntry(for: composition) {
                let candidates = (entry.displayedWhenSelected.isEmpty ? entry.tabIDs : entry.displayedWhenSelected)
                    .map(DockItem.tab)
                memberToReveal = preferred().first(where: candidates.contains) ?? candidates.first
            } else {
                memberToReveal = nil
            }
        } else {
            memberToReveal = nil
        }
        if activating { clearContextTarget() }
        if owner.selected != displayed {
            update(current.editingGroup(owner.id) { $0.selected = displayed },
                   from: current, activating: activating ? owner.id : nil,
                   selecting: memberToReveal)
        } else if activating {
            activate(owner, in: current, selecting: memberToReveal)
        }
    }

    func isMemberCollapsed(_ item: DockItem, in compositionID: UUID) -> Bool {
        compositionPresentation[compositionID]?.collapsed.contains(item) == true
    }

    @discardableResult
    func setMemberCollapsed(_ item: DockItem, in compositionID: UUID, collapsed: Bool) -> Bool {
        let node = root
        guard let group = node.group(containing: .composition(compositionID)),
              group.selected == .composition(compositionID), !hiddenGroupIDs(in: node).contains(group.id),
              let composition = group.composition(id: compositionID),
              composition.members.contains(item) else { return false }
        var presentation = compositionPresentation[compositionID] ?? CompositionPresentation()
        guard presentation.collapsed.contains(item) != collapsed else { return false }
        let previous = activeMember
        if collapsed {
            guard presentation.collapsed.count + 1 < composition.members.count else { return false }
            presentation.collapsed.insert(item)
            if presentation.member == item || previous == item {
                presentation.member = composition.members.first { !presentation.collapsed.contains($0) }
            }
        } else {
            presentation.collapsed.remove(item)
        }
        compositionPresentation[compositionID] = presentation
        notifyMemberChange(from: previous, to: activeMember)
        return true
    }

    private func compositionGroups(_ source: DockItem, with target: DockItem, in node: DockNode)
        -> (source: DockGroup, target: DockGroup, existing: DockComposition?)? {
        guard source != target,
              let sourceGroup = node.group(containing: source), sourceGroup.items.contains(source),
              let targetGroup = node.group(containing: target), targetGroup.items.contains(target),
              canEmbed(source, in: sourceGroup) else { return nil }
        let existing = target.compositionID.flatMap(targetGroup.composition(id:))
        if let existing {
            guard !existing.members.contains(source),
                  existing.members.allSatisfy({ canEmbed($0, in: targetGroup) }) else { return nil }
        } else if !canEmbed(target, in: targetGroup) { return nil }
        let hidden = hiddenGroupIDs(in: node)
        guard !hidden.contains(sourceGroup.id), !hidden.contains(targetGroup.id) else { return nil }
        return (sourceGroup, targetGroup, existing)
    }

    private func canEmbed(_ item: DockItem, in group: DockGroup) -> Bool {
        if item.isWindowTool { return true }
        guard let id = item.contentTabID else { return false }
        return id != group.browsingTabID
    }

    func canCompose(_ source: DockItem, with target: DockItem) -> Bool {
        compositionGroups(source, with: target, in: root) != nil
    }

    @discardableResult
    func compose(_ source: DockItem, with target: DockItem) -> Bool {
        let current = root
        guard let groups = compositionGroups(source, with: target, in: current) else { return false }
        var composition: DockComposition
        if let existing = groups.existing {
            // Crossing into project ownership must not reuse the still-live window identity.
            composition = !existing.hasWorkMembers && source.contentTabID != nil
                ? DockComposition(members: existing.members, fraction: existing.fraction,
                                  hiddenTitles: existing.hiddenTitles ?? [])
                : existing
        } else {
            composition = DockComposition(members: [target])
        }
        composition.members.append(source)
        var updated = current.editingGroup(groups.source.id) { $0.remove([source]) }
        updated = updated.editingGroup(groups.target.id) { group in
            guard let index = group.items.firstIndex(of: target) else { return }
            group.items[index] = composition.item
            if let previous = groups.existing { group.compositions?.removeAll { $0.id == previous.id } }
            group.insertCompositions([composition])
            group.selected = composition.item
        }
        if !composition.hasWorkMembers, groups.source.id != groups.target.id {
            updated = updated.removingEmptyGroup(groups.source.id) ?? updated
        }
        let member = activeMember.flatMap { composition.members.contains($0) ? $0 : nil } ?? composition.members.first
        return update(updated, from: current, activating: groups.target.id, changesLayout: !composition.hasWorkMembers,
                      selecting: member)
    }

    @discardableResult
    func detach(_ item: DockItem, from compositionID: UUID) -> Bool {
        let current = root
        let outer = DockItem.composition(compositionID)
        guard let group = current.group(containing: outer),
              let composition = group.composition(id: compositionID),
              let first = composition.members.first, composition.members.contains(item) else { return false }
        let remaining = composition.members.filter { $0 != item }
        let reduced = current.editingGroup(group.id) { $0.replace(composition, with: remaining) }
        if composition.hasWorkMembers, item.isWindowTool {
            let groupID = activeMember == item ? layout.root.group(containing: item)?.id : nil
            return update(reduced, from: current, activating: groupID)
        }
        let detached = DockGroup(items: [item])
        let edge: DockEdge = first == item ? .top : .bottom
        let updated = reduced.inserting(.group(detached), edge: edge, at: group.id)
        return update(updated, from: current, activating: activeMember == item ? detached.id : nil, changesLayout: true)
    }

    @discardableResult
    func disband(_ compositionID: UUID) -> Bool {
        let current = root
        let outer = DockItem.composition(compositionID)
        guard let group = current.group(containing: outer), let composition = group.composition(id: compositionID),
              let index = group.items.firstIndex(of: outer) else { return false }
        let retained = composition.hasWorkMembers
            ? composition.members.filter { $0.contentTabID != nil } : composition.members
        let activeWorkMember = activeMember.flatMap { retained.contains($0) ? $0 : nil } ?? retained.first
        let updated = current.editingGroup(group.id) { group in
            let wasSelected = group.selected == outer
            group.remove([outer])
            group.items.insert(contentsOf: retained, at: index)
            if wasSelected { group.selected = activeWorkMember }
        }
        return update(updated, from: current, changesLayout: !composition.hasWorkMembers)
    }

    @discardableResult
    func setCompositionFraction(_ fraction: Double, for id: UUID) -> Bool {
        guard fraction.isFinite else { return false }
        return editComposition(id) { $0.fraction = min(max(fraction, 0.1), 0.9) }
    }

    @discardableResult
    func setMemberTitleHidden(_ hidden: Bool, for member: DockItem, in id: UUID) -> Bool {
        guard composition(containing: member)?.id == id else { return false }
        return editComposition(id) { $0.setTitleHidden(hidden, for: member) }
    }

    private func editComposition(_ id: UUID, _ edit: (inout DockComposition) -> Void) -> Bool {
        let current = root
        let outer = DockItem.composition(id)
        guard let presented = current.group(containing: outer)?.composition(id: id) else { return false }
        let owner = presented.hasWorkMembers ? current : layout.root
        guard let group = owner.group(containing: outer), let original = group.composition(id: id) else { return false }
        var composition = original
        edit(&composition)
        guard composition != original else { return false }
        let updated = owner.editingGroup(group.id) { group in
            if let index = group.compositions?.firstIndex(where: { $0.id == id }) {
                group.compositions?[index] = composition
            }
        }
        if presented.hasWorkMembers { return update(updated, from: current) }
        layout.root = updated
        onSnapshotChange?()
        return true
    }

    func reconcileLayout() {
        let current = root
        update(current, from: current)
    }

    func keepBrowsingTab(_ id: UUID) {
        let current = root
        guard let group = current.group(containing: .tab(id)), group.browsingTabID == id else { return }
        update(current.editingGroup(group.id) { $0.browsingTabID = nil }, from: current)
    }

    /// Keep new tabs near the selected tab, otherwise prefer an empty group.
    /// A browse replaces only the previous temporary slot, at its existing position.
    func syncTabs(_ tabIDs: [UUID], near selectedTab: UUID?, browsing: BrowsingPlacement? = nil) {
        let allowed = Set(tabIDs)
        var seen = Set<DockItem>()
        let current = root
        var updated = current
        if let browsing, allowed.contains(browsing.id) {
            updated = current.editingGroup(browsing.groupID) { group in
                let item = DockItem.tab(browsing.id)
                if let old = browsing.replacing, let index = group.items.firstIndex(of: .tab(old)) {
                    group.items[index] = item
                } else {
                    group.items.append(item)
                }
                group.browsingTabID = browsing.id
                if browsing.showsDocument { group.selected = item }
            }
        }
        updated = updated.mappingGroups { group in
            for composition in group.compositions ?? [] where composition.hasWorkMembers {
                let remaining = composition.members.filter { item in item.contentTabID.map(allowed.contains) ?? true }
                group.replace(composition, with: remaining)
            }
            group.items = group.items.filter { item in
                if let composition = item.compositionID.flatMap(group.composition(id:)) {
                    seen.formUnion(composition.members.filter { $0.contentTabID != nil })
                }
                if let id = item.contentTabID, !allowed.contains(id) { return false }
                return seen.insert(item).inserted
            }
            if let selected = group.selected, !group.items.contains(selected) {
                group.selected = group.items.first
            }
            if let id = group.browsingTabID, !group.items.contains(.tab(id)) {
                group.browsingTabID = nil
            }
        }
        let missing = tabIDs.map(DockItem.tab).filter { !seen.contains($0) }
        if !missing.isEmpty, let destination = updated.tabDestination(near: selectedTab, excluding: hiddenGroupIDs(in: updated)) {
            updated = updated.editingGroup(destination.id) { group in
                group.items.append(contentsOf: missing)
                group.selected = missing.last
            }
        }
        // Opening or closing project content does not create or remove window regions.
        update(updated, from: current)
    }

    func move(_ item: DockItem, into destinationID: UUID, edge: DockEdge? = nil, index: Int? = nil,
              items: [DockItem]? = nil, sourceGroupID: UUID? = nil) -> Bool {
        let current = root
        guard let source = current.group(containing: item), current.group(id: destinationID) != nil,
              sourceGroupID == nil || sourceGroupID == source.id else { return false }
        let requested = items ?? commandTargets(for: item)
        let movingSet = Set(requested)
        let moving = source.items.filter { movingSet.contains($0) }
        guard moving.contains(item), moving.count == requested.count else { return false }
        if source.id == destinationID, edge != nil, moving.count == source.items.count { return false }
        if source.id == destinationID, edge == nil,
           let first = source.items.firstIndex(where: movingSet.contains),
           let last = source.items.lastIndex(where: movingSet.contains),
           (first...last + 1).contains(min(max(index ?? source.items.count, 0), source.items.count)) { return false }
        let compositions = (source.compositions ?? []).filter { movingSet.contains($0.item) }
        var updated = current.editingGroup(source.id) { group in
            group.remove(movingSet)
            if source.id == destinationID, edge == nil { group.browsingTabID = source.browsingTabID }
        }
        let targetID: UUID
        if let edge {
            let newGroup = DockGroup(items: moving, selected: item, compositions: compositions)
            targetID = newGroup.id
            updated = updated.inserting(.group(newGroup), edge: edge, at: destinationID)
        } else {
            targetID = destinationID
            updated = updated.editingGroup(destinationID) { group in
                var insertAt = index ?? group.items.count
                if source.id == destinationID {
                    let originalIndex = min(max(index ?? source.items.count, 0), source.items.count)
                    insertAt = originalIndex - source.items.prefix(originalIndex).filter { movingSet.contains($0) }.count
                }
                insertAt = min(max(insertAt, 0), group.items.count)
                group.items.insert(contentsOf: moving, at: insertAt)
                group.insertCompositions(compositions)
                group.selected = item
            }
        }
        if source.id != targetID, !keepsWindowSlot(source.id, borrowing: DockWorkspaceProjection.borrowedTools(in: current)) {
            updated = updated.removingEmptyGroup(source.id) ?? updated
        }
        guard update(updated, from: current, activating: targetID, changesLayout: true) else { return false }
        extendedSelections[source.id] = nil
        if moving.count > 1, let target = root.group(id: targetID) {
            let retained = movingSet.intersection(target.items)
            extendedSelections[targetID] = retained.count > 1
                ? ExtendedSelection(items: retained, anchor: retained.contains(item) ? item : target.selected) : nil
        } else {
            extendedSelections[targetID] = nil
        }
        return true
    }

    @discardableResult
    func place(_ item: DockItem, in groupID: UUID) -> Bool {
        let current = root
        guard current.group(id: groupID) != nil else { return false }
        if current.group(containing: item) != nil { return move(item, into: groupID) }
        guard item.compositionID == nil, !item.isWorkspaceBlank else { return false }
        return update(current.editingGroup(groupID) { group in
            group.items.append(item)
            group.selected = item
        }, from: current, activating: groupID, changesLayout: item.contentTabID == nil)
    }

    func removeWorkComposition(_ composition: DockComposition, in groupID: UUID) {
        let current = root
        let closedPreviews = Set(composition.members.compactMap { $0.tabID.map(DockItem.filePreview) })
        let updated = current.mappingGroups { group in
            if group.id == groupID { group.remove([composition.item]) }
            group.removeMembers(closedPreviews)
        }
        update(updated, from: current)
    }

    func closeLayoutItems(_ items: Set<DockItem>) {
        let current = root
        let closed = current.groups.reduce(into: Set<DockItem>()) { result, group in
            result.formUnion(group.items.filter { $0.tabID == nil && items.contains($0) })
        }
        guard !closed.isEmpty else { return }
        let remaining = current.closingLayoutItems(closed, hidden: hiddenGroupIDs(in: current))
        update(remaining, from: current, changesLayout: closed.contains { $0.contentTabID == nil })
    }

    private func removingOuter(_ item: DockItem, from current: DockNode) -> DockNode {
        guard let group = current.group(containing: item), group.items.contains(item) else { return current }
        let updated = current.editingGroup(group.id) { $0.remove([item]) }
        if keepsWindowSlot(group.id, borrowing: DockWorkspaceProjection.borrowedTools(in: current)) { return updated }
        return updated.removingEmptyGroup(group.id) ?? updated
    }

    func setFilePreview(of tabID: UUID, visible: Bool) {
        let item = DockItem.filePreview(tabID)
        let current = root
        guard let sourceGroup = current.group(containing: .tab(tabID)) else { return }
        if visible {
            guard current.group(containing: item) == nil else { return }
            let preview = DockNode.group(DockGroup(items: [item]))
            update(current.inserting(preview, edge: .right, at: sourceGroup.id), from: current, changesLayout: true)
        } else if let previewGroup = current.group(containing: item) {
            let embedded = previewGroup.composition(containing: item) != nil
            var updated = embedded
                ? current.editingGroup(previewGroup.id) { $0.removeMembers([item]) }
                : removingOuter(item, from: current)
            let source = DockItem.tab(tabID)
            let destination = activeMember == item ? sourceGroup.id : nil
            if let destination {
                updated = updated.editingGroup(destination) { $0.selected = $0.outerItem(containing: source) }
            }
            update(updated, from: current, activating: destination, changesLayout: !embedded,
                   selecting: destination == nil ? nil : source)
        }
    }

    func snapshot(tabIDs: [UUID]) -> [DockSavedGroup] {
        root.groups.filter { layout.root.group(id: $0.id) != $0 }
            .map { DockSavedGroup($0, tabIDs: tabIDs) }
    }

    func restore(_ saved: [DockSavedGroup], tabIDs: [UUID]) {
        extendedSelections.removeAll()
        collapsedSides.removeAll()
        compositionPresentation.removeAll()
        let windowGroups = layout.root.groups
        var seenGroups = Set<UUID>()
        var seenCompositions = Set(windowGroups.flatMap { ($0.compositions ?? []).map(\.id) })
        contents = saved.compactMap { group in
            guard seenGroups.insert(group.id).inserted else { return nil }
            return group.restore(tabIDs: tabIDs, seenCompositions: &seenCompositions)
        }
        preferredGroupID = windowGroups.first?.id
        syncTabs(tabIDs, near: nil)
    }

    func adjacentTab(backward: Bool) -> DockItem? {
        let node = root
        let hidden = hiddenGroupIDs(in: node)
        let tabs = node.groups.filter { !hidden.contains($0.id) }.flatMap { group in
            group.items.filter { item in
                group.isWorkItem(item) || item.isAuxiliaryTool
                    || item.compositionID.flatMap(group.composition(id:))?.members.contains(where: \.isAuxiliaryTool) == true
            }
        }
        guard !tabs.isEmpty else { return nil }
        let group = activeGroupID(in: node).flatMap(node.group(id:))
        var index = group?.selected.flatMap { tabs.firstIndex(of: $0) }
        if index == nil, case .filePreview(let id)? = member(in: group) {
            let source = DockItem.tab(id)
            index = node.group(containing: source)?.outerItem(containing: source).flatMap { tabs.firstIndex(of: $0) }
        }
        guard let index else { return backward ? tabs.last : tabs.first }
        guard tabs.count > 1 else { return nil }
        let offset = backward ? -1 : 1
        return tabs[(index + offset + tabs.count) % tabs.count]
    }

    var workEntries: [DockWorkEntry] {
        root.groups.flatMap { group in
            group.items.compactMap { item in
                if let id = item.tabID { return DockWorkEntry(id: item, tabIDs: [id], displayedWhenSelected: [id]) }
                return item.compositionID.flatMap(group.composition(id:)).flatMap(workEntry(for:))
            }
        }
    }

    private func workEntry(for composition: DockComposition) -> DockWorkEntry? {
        let members = composition.members.compactMap(\.tabID)
        guard !members.isEmpty else { return nil }
        return DockWorkEntry(id: composition.item, tabIDs: members, displayedWhenSelected: members.filter {
            !isMemberCollapsed(.tab($0), in: composition.id)
        })
    }

    var activeWorkItem: DockItem? {
        guard let group = activeGroup, let selected = group.selected else { return nil }
        if group.isWorkItem(selected) { return selected }
        if case .filePreview(let id)? = activeMember { return self.group(containing: .tab(id))?.outerItem(containing: .tab(id)) }
        return nil
    }

}
