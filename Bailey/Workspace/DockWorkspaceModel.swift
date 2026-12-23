import CoreGraphics
import Foundation
import Observation

/// One movable workspace tab. A project owns its live editor/terminal tabs;
/// this model owns only where each tab is displayed.
nonisolated enum DockItem: Codable, Hashable, Sendable {
    case files
    case git
    case plugins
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

    var compositionID: UUID? {
        if case .composition(let id) = self { return id }
        return nil
    }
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
    var members: [DockItem]
    var axis: DockAxis
    var fraction: Double

    init(id: UUID = UUID(), members: [DockItem], axis: DockAxis, fraction: Double = 0.5) {
        self.id = id
        self.members = members
        self.axis = axis
        self.fraction = fraction
    }

    var item: DockItem { .composition(id) }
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

    mutating func remove(_ items: Set<DockItem>) {
        self.items.removeAll { items.contains($0) }
        if let selected, items.contains(selected) { self.selected = self.items.first }
        if let browsingTabID, items.contains(.tab(browsingTabID)) { self.browsingTabID = nil }
        compositions?.removeAll { items.contains($0.item) }
        if compositions?.isEmpty == true { compositions = nil }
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
            return !group.items.isEmpty && group.items.allSatisfy { $0.contentTabID == nil }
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
                    composition.members.count == 2
                        && Set(composition.members) == Set([.files, .git])
                        && (0.1...0.9).contains(composition.fraction)
                        && composition.members.allSatisfy { found.insert($0).inserted }
                }
        }
    }

    func tabDestination(near selectedTab: UUID?) -> DockGroup? {
        selectedTab.flatMap { group(containing: .tab($0)) }
            ?? firstGroup { $0.items.isEmpty }
            ?? firstGroup { $0.items.contains { $0.tabID != nil } }
            ?? firstGroup { _ in true }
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

    /// Explicit panel removal folds only its own empty group; keep the last slot.
    func removing(_ item: DockItem) -> DockNode {
        guard let group = group(containing: item), group.items.contains(item) else { return self }
        let updated = editingGroup(group.id) { $0.remove([item]) }
        return updated.removingEmptyGroup(group.id) ?? updated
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
    case files, git, plugins, tab(Int), composition(UUID)

    init?(_ item: DockItem, tabIDs: [UUID]) {
        switch item {
        case .files: self = .files
        case .git: self = .git
        case .plugins: self = .plugins
        case .composition(let id): self = .composition(id)
        case .filePreview: return nil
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
        case .composition(let id): return .composition(id)
        case .tab(let index):
            guard tabIDs.indices.contains(index) else { return nil }
            return .tab(tabIDs[index])
        }
    }
}

nonisolated struct DockSavedGroup: Codable, Equatable, Sendable {
    var id: UUID
    var items: [DockSavedItem]
    var selected: DockSavedItem?
    var browsingTabIndex: Int? = nil
}

extension DockSavedGroup {
    init(_ group: DockGroup, tabIDs: [UUID]) {
        self.init(id: group.id, items: group.items.compactMap { DockSavedItem($0, tabIDs: tabIDs) },
                  selected: group.selected.flatMap { DockSavedItem($0, tabIDs: tabIDs) },
                  browsingTabIndex: group.browsingTabID.flatMap { tabIDs.firstIndex(of: $0) })
    }

    func restore(tabIDs: [UUID]) -> DockGroup {
        let browsing = browsingTabIndex.flatMap { tabIDs.indices.contains($0) ? tabIDs[$0] : nil }
        return DockGroup(id: id, items: items.compactMap { $0.resolve(tabIDs: tabIDs) },
                         selected: selected?.resolve(tabIDs: tabIDs), browsingTabID: browsing)
    }
}

/// Owned by one window; contains only the split structure and tool panels.
@MainActor
@Observable
final class DockWindowLayout {
    var root = DockNode.split(DockSplit(
        axis: .horizontal, fraction: 0.24,
        first: .group(DockGroup(items: [.files])),
        second: .split(DockSplit(
            axis: .horizontal, fraction: 0.52 / 0.76,
            first: .group(DockGroup(items: [])),
            second: .group(DockGroup(items: [.git]))
        ))
    ))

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
    enum SelectionChange { case replace, preserve, toggle, range }
    enum CommandScope { case selection, otherTabs }
    struct BrowsingPlacement {
        let id: UUID
        let groupID: UUID
        let replacing: UUID?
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

    var hiddenGroupIDs: Set<UUID> { collapsedSides.isEmpty ? [] : hiddenGroupIDs(in: root) }

    func hiddenGroupIDs(in node: DockNode) -> Set<UUID> {
        collapsedSides.reduce(into: Set<UUID>()) { result, entry in
            if node.sideGroups(entry.key) == entry.value { result.formUnion(entry.value) }
        }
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
            if let target = current.groups.first(where: { $0.items.contains { $0.contentTabID != nil } })
                ?? current.groups.first(where: { $0.items.isEmpty }) {
                activate(target.id)
            }
        }
        if let contextTarget, let group = current.group(containing: contextTarget), ids.contains(group.id) {
            clearContextTarget()
        }
        collapsedSides[side] = ids
    }

    var root: DockNode {
        let structure = layout.root
        guard !contents.isEmpty else { return structure }
        let slots = structure.groups
        let ids = Set(slots.map(\.id))
        let fallback = slots.first { $0.items.isEmpty } ?? slots.first
        let local = Dictionary(contents.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let displaced = contents.filter { !ids.contains($0.id) }
        return structure.mappingGroups { group in
            var items = group.items
            var selected = group.selected
            if let saved = local[group.id] {
                let allowed = Set(items)
                var tools = items.makeIterator()
                items = saved.items.compactMap { item in
                    item.contentTabID != nil ? item : (allowed.contains(item) ? tools.next() : nil)
                } + Array(tools)
                selected = saved.selected ?? selected
            }
            if group.id == fallback?.id {
                items.append(contentsOf: displaced.flatMap(\.items).filter { $0.contentTabID != nil })
                if let previous = displaced.first(where: { $0.id == preferredGroupID }) {
                    selected = previous.selected ?? selected
                }
            }
            group = DockGroup(id: group.id, items: items, selected: selected,
                              browsingTabID: local[group.id]?.browsingTabID, compositions: group.compositions)
        }
    }

    var activeGroupID: UUID? {
        let hidden = hiddenGroupIDs
        if let preferredGroupID, layout.root.group(id: preferredGroupID) != nil,
           !hidden.contains(preferredGroupID) { return preferredGroupID }
        let selected = contents.first { $0.id == preferredGroupID }?.selected
        if let id = selected.flatMap({ root.group(containing: $0)?.id }), !hidden.contains(id) { return id }
        return layout.root.groups.first { !hidden.contains($0.id) }?.id
    }
    private(set) var contextTarget: DockItem?
    @ObservationIgnored var onSnapshotChange: (() -> Void)?
    @ObservationIgnored var onDeactivate: ((DockItem) -> Void)?
    @ObservationIgnored var onActiveItemChange: ((DockItem?, DockItem?) -> Void)?

    init(layout: DockWindowLayout) {
        self.layout = layout
        preferredGroupID = self.layout.root.groups.first?.id
    }

    var activeGroup: DockGroup? { activeGroupID.flatMap { root.group(id: $0) } }
    var activeMember: DockItem? { member(in: activeGroup) }

    private func member(in group: DockGroup?) -> DockItem? {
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
        presentation.collapsed.remove(item)
        presentation.member = item
        compositionPresentation[id] = presentation
    }

    func isMemberDisplayed(_ item: DockItem, in group: DockGroup) -> Bool {
        guard let selected = group.selected, group.outerItem(containing: item) == selected else { return false }
        return selected.compositionID.map { !isMemberCollapsed(item, in: $0) } ?? true
    }

    func isMemberVisible(_ item: DockItem) -> Bool {
        let node = root
        guard let group = node.group(containing: item),
              !hiddenGroupIDs(in: node).contains(group.id) else { return false }
        return isMemberDisplayed(item, in: group)
    }

    func isMemberActive(_ item: DockItem) -> Bool { activeMember == item }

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
        case .otherTabs: return group.items.filter { $0.tabID != nil && !targets.contains($0) }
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

    private func update(_ updated: DockNode, from old: DockNode, activating groupID: UUID? = nil,
                        changesLayout: Bool = false, selecting memberToReveal: DockItem? = nil) {
        let previousGroupID = activeGroupID
        let previous = member(in: previousGroupID.flatMap { old.group(id: $0) })
        if let groupID { revealGroup(groupID) }
        reconcileSelection(with: updated, activating: groupID, previousGroupID: previousGroupID)
        if contextTarget.map({ updated.group(containing: $0)?.items.contains($0) != true }) == true {
            contextTarget = nil
        }
        if groupID != nil { contextTarget = nil }
        preferredGroupID = (groupID ?? previousGroupID).flatMap { updated.group(id: $0)?.id }
            ?? updated.groups.first?.id
        if changesLayout {
            let structure = updated.mappingGroups { group in
                group.items.removeAll { $0.contentTabID != nil }
                group.browsingTabID = nil
                group.selected = layout.root.group(id: group.id)?.selected
                    .flatMap { group.items.contains($0) ? $0 : nil } ?? group.items.first
            }
            if layout.root != structure { layout.root = structure }
        }
        let groups = updated.groups.filter { layout.root.group(id: $0.id) != $0 }
        if contents != groups { contents = groups }
        let valid = collapsedSides.filter { updated.sideGroups($0.key) == $0.value }
        if valid != collapsedSides { collapsedSides = valid }
        let hidden = Set(valid.values.joined())
        if let preferredGroupID, hidden.contains(preferredGroupID) {
            self.preferredGroupID = updated.groups.first { !hidden.contains($0.id) }?.id
        }
        if !compositionPresentation.isEmpty {
            let ids = Set(updated.groups.flatMap { ($0.compositions ?? []).map(\.id) })
            compositionPresentation = compositionPresentation.filter { ids.contains($0.key) }
        }
        let currentGroup = preferredGroupID.flatMap { updated.group(id: $0) }
        if let memberToReveal { revealMember(memberToReveal, in: currentGroup) }
        if old != updated { onSnapshotChange?() }
        notifyMemberChange(from: previous, to: member(in: currentGroup))
    }

    private func notifyMemberChange(from previous: DockItem?, to current: DockItem?) {
        guard previous != current else { return }
        if let previous, previous.contentTabID == nil || previous.contentTabID != current?.contentTabID {
            onDeactivate?(previous)
        }
        onActiveItemChange?(previous, current)
    }

    func activate(_ groupID: UUID, selecting memberToReveal: DockItem? = nil) {
        let node = root
        guard let group = node.group(id: groupID) else { return }
        let old = activeGroupID
        let previous = member(in: old.flatMap { node.group(id: $0) })
        revealGroup(groupID)
        if old != groupID {
            contextTarget = nil
            if let old { extendedSelections[old] = nil }
            preferredGroupID = groupID
        }
        if let memberToReveal { revealMember(memberToReveal, in: group) }
        notifyMemberChange(from: previous, to: member(in: group))
    }

    func group(containing item: DockItem) -> DockGroup? { root.group(containing: item) }

    func select(_ item: DockItem, activating: Bool = true,
                extending change: SelectionChange = .replace, preferred: @autoclosure () -> [DockItem] = []) {
        let current = root
        guard let owner = current.group(containing: item), let outer = owner.outerItem(containing: item) else { return }
        let memberToReveal = item == outer ? nil : item
        let item = outer
        var selected = Set(selection(in: owner.id))
        var anchor = anchor(in: owner.id)
        var displayed = item
        switch change {
        case .replace:
            selected = [item]
            anchor = nil
        case .preserve:
            if !selected.contains(item) { selected = [item]; anchor = nil }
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
        if activating { contextTarget = nil }
        if owner.selected != displayed {
            update(current.editingGroup(owner.id) { $0.selected = displayed },
                   from: current, activating: activating ? owner.id : nil,
                   selecting: activating && displayed == item ? memberToReveal : nil)
        } else if activating {
            activate(owner.id, selecting: displayed == item ? memberToReveal : nil)
        }
    }

    func selectMember(_ item: DockItem) {
        let group = group(containing: item)
        let composition = group?.composition(containing: item)
        select(item, extending: composition != nil && group?.selected == composition?.item ? .preserve : .replace)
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
        -> (source: DockGroup, target: DockGroup)? {
        guard source != target, (source == .files || source == .git), (target == .files || target == .git),
              let sourceGroup = node.group(containing: source), sourceGroup.items.contains(source),
              let targetGroup = node.group(containing: target), targetGroup.items.contains(target) else { return nil }
        let hidden = hiddenGroupIDs(in: node)
        guard !hidden.contains(sourceGroup.id), !hidden.contains(targetGroup.id) else { return nil }
        return (sourceGroup, targetGroup)
    }

    func canCompose(_ source: DockItem, with target: DockItem) -> Bool {
        compositionGroups(source, with: target, in: root) != nil
    }

    @discardableResult
    func compose(_ source: DockItem, with target: DockItem, axis: DockAxis) -> Bool {
        let current = root
        guard let groups = compositionGroups(source, with: target, in: current) else { return false }
        let composition = DockComposition(members: [target, source], axis: axis)
        var updated = current.editingGroup(groups.source.id) { $0.remove([source]) }
        updated = updated.editingGroup(groups.target.id) { group in
            guard let index = group.items.firstIndex(of: target) else { return }
            group.items[index] = composition.item
            group.insertCompositions([composition])
            group.selected = composition.item
        }
        if groups.source.id != groups.target.id {
            updated = updated.removingEmptyGroup(groups.source.id) ?? updated
        }
        let member = activeMember.flatMap { composition.members.contains($0) ? $0 : nil } ?? target
        update(updated, from: current, activating: groups.target.id, changesLayout: true, selecting: member)
        return true
    }

    @discardableResult
    func detach(_ item: DockItem, from compositionID: UUID) -> Bool {
        let current = root
        let outer = DockItem.composition(compositionID)
        guard let group = current.group(containing: outer),
              let composition = group.composition(id: compositionID),
              let first = composition.members.first,
              let remaining = composition.members.first(where: { $0 != item }),
              composition.members.contains(item) else { return false }
        let detached = DockGroup(items: [item])
        let edge: DockEdge = switch (composition.axis, first == item) {
        case (.horizontal, true): .left
        case (.horizontal, false): .right
        case (.vertical, true): .top
        case (.vertical, false): .bottom
        }
        let updated = current.editingGroup(group.id) { group in
            guard let index = group.items.firstIndex(of: outer) else { return }
            group.items[index] = remaining
            if group.selected == outer { group.selected = remaining }
            group.compositions?.removeAll { $0.id == compositionID }
            if group.compositions?.isEmpty == true { group.compositions = nil }
        }.inserting(.group(detached), edge: edge, at: group.id)
        update(updated, from: current, activating: activeMember == item ? detached.id : nil, changesLayout: true)
        return true
    }

    @discardableResult
    func disband(_ compositionID: UUID) -> Bool {
        guard let member = root.group(containing: .composition(compositionID))?
            .composition(id: compositionID)?.members.last else { return false }
        return detach(member, from: compositionID)
    }

    @discardableResult
    func setCompositionAxis(_ axis: DockAxis, for id: UUID) -> Bool {
        editComposition(id) { $0.axis = axis }
    }

    @discardableResult
    func setCompositionFraction(_ fraction: Double, for id: UUID) -> Bool {
        guard fraction.isFinite else { return false }
        return editComposition(id) { $0.fraction = min(max(fraction, 0.1), 0.9) }
    }

    private func editComposition(_ id: UUID, _ edit: (inout DockComposition) -> Void) -> Bool {
        let current = root
        guard let group = current.group(containing: .composition(id)),
              var composition = group.composition(id: id) else { return false }
        let previous = composition
        edit(&composition)
        guard previous != composition else { return false }
        let updated = current.editingGroup(group.id) { group in
            guard let index = group.compositions?.firstIndex(where: { $0.id == id }) else { return }
            group.compositions?[index] = composition
        }
        update(updated, from: current, changesLayout: true)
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
                group.selected = item
            }
        }
        updated = updated.mappingGroups { group in
            group.items = group.items.filter { item in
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
        if !missing.isEmpty, let destination = updated.tabDestination(near: selectedTab) {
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
        if source.id != targetID {
            updated = updated.removingEmptyGroup(source.id) ?? updated
        }
        update(updated, from: current, activating: targetID, changesLayout: true)
        extendedSelections[source.id] = nil
        extendedSelections[targetID] = moving.count > 1 ? ExtendedSelection(items: movingSet, anchor: item) : nil
        return true
    }

    @discardableResult
    func place(_ item: DockItem, in groupID: UUID) -> Bool {
        let current = root
        guard current.group(id: groupID) != nil else { return false }
        if current.group(containing: item) != nil { return move(item, into: groupID) }
        guard item.compositionID == nil else { return false }
        update(current.editingGroup(groupID) { group in
            group.items.append(item)
            group.selected = item
        }, from: current, activating: groupID, changesLayout: item.contentTabID == nil)
        return true
    }

    func removeTool(_ item: DockItem) {
        if case .tab = item { return }
        if case .filePreview(let id) = item {
            setFilePreview(of: id, visible: false)
            return
        }
        let current = root
        let remaining = current.removing(item)
        if remaining != current { update(remaining, from: current, changesLayout: true) }
    }

    func setFilePreview(of tabID: UUID, visible: Bool) {
        let item = DockItem.filePreview(tabID)
        let current = root
        guard let sourceGroup = current.group(containing: .tab(tabID)) else { return }
        if visible {
            guard current.group(containing: item) == nil else { return }
            let preview = DockNode.group(DockGroup(items: [item]))
            update(current.inserting(preview, edge: .right, at: sourceGroup.id), from: current, changesLayout: true)
        } else if current.group(containing: item) != nil {
            var updated = current.removing(item)
            let destination = activeGroup?.selected == item ? sourceGroup.id : nil
            if let destination { updated = updated.editingGroup(destination) { $0.selected = .tab(tabID) } }
            update(updated, from: current, activating: destination, changesLayout: true)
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
        contents = saved.map { $0.restore(tabIDs: tabIDs) }
        preferredGroupID = layout.root.groups.first?.id
        syncTabs(tabIDs, near: nil)
    }

    var tabOrder: [UUID] {
        root.groups.flatMap(\.items).compactMap { item in
            if case .tab(let id) = item { return id }
            return nil
        }
    }

}
