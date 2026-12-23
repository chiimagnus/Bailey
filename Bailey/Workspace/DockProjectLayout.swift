import Foundation

/// Projects place work tabs and borrow existing window tools. A borrowed tool is
/// removed only from that project's projection; its window slot remains authoritative.
nonisolated enum DockProjectLayout {
    static func project(window: DockNode, overrides: [DockGroup], preferredGroupID: UUID?) -> DockNode {
        guard !overrides.isEmpty else { return window }
        let slots = window.groups
        let windowIDs = Set(slots.map(\.id))
        let fallback = slots.first(where: \.isVacant) ?? slots.first
        let hasProjectCompositions = overrides.contains { $0.compositions?.contains(where: \.hasProjectMembers) == true }
        var borrowed = Set<DockItem>()
        var projectMembers = Set<DockItem>()
        let groups: [DockGroup]
        if hasProjectCompositions {
            let tools = Set(DockItem.windowTools.filter { window.group(containing: $0) != nil })
            groups = overrides.map { group in
                var resolved: [DockItem: DockItem] = [:]
                var retained: [DockComposition] = []
                for var composition in group.compositions ?? []
                where composition.hasProjectMembers && group.items.contains(composition.item) {
                    var unique = Set<DockItem>()
                    composition.members.removeAll { item in
                        guard unique.insert(item).inserted else { return true }
                        if item.contentTabID != nil { return projectMembers.contains(item) }
                        return !item.isWindowTool || !tools.contains(item) || borrowed.contains(item)
                    }
                    guard composition.hasProjectMembers else { continue }
                    projectMembers.formUnion(composition.members.filter { $0.contentTabID != nil })
                    if let only = composition.members.first, composition.members.count == 1 {
                        resolved[composition.item] = only
                    } else {
                        borrowed.formUnion(composition.members.filter(\.isWindowTool))
                        retained.append(composition)
                        resolved[composition.item] = composition.item
                    }
                }
                let mixed = Set((group.compositions ?? []).filter(\.hasProjectMembers).map(\.item))
                return DockGroup(id: group.id, items: group.items.compactMap {
                    mixed.contains($0) ? resolved[$0] : $0
                }, selected: group.selected.flatMap { mixed.contains($0) ? resolved[$0] : $0 },
                browsingTabID: group.browsingTabID, compositions: retained)
            }
            // If a composition shrank to a single work member, it is now direct.
            projectMembers = Set(groups.flatMap { ($0.compositions ?? []).flatMap(\.members).filter { $0.contentTabID != nil } })
        } else {
            groups = overrides
        }

        let local = Dictionary(groups.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let displaced = groups.filter { !windowIDs.contains($0.id) }
        var direct = Set<DockItem>()
        return window.mappingGroups { base in
            let shared = withoutBorrowedTools(borrowed, in: base)
            let available = Set(shared.items)
            var sharedOrder = shared.items.makeIterator()
            var items: [DockItem] = []
            var compositions = shared.compositions ?? []
            var selection = shared.selected
            var browsing: UUID?
            func append(_ group: DockGroup, displaced: Bool) {
                let localCompositions = (group.compositions ?? []).filter(\.hasProjectMembers)
                let localItems = Set(localCompositions.map(\.item))
                items.append(contentsOf: group.items.compactMap { item in
                    if localItems.contains(item) { return item }
                    if item.contentTabID != nil {
                        if hasProjectCompositions, projectMembers.contains(item) || !direct.insert(item).inserted { return nil }
                        return item
                    }
                    return !displaced && available.contains(item) ? sharedOrder.next() : nil
                })
                compositions.append(contentsOf: localCompositions)
                if !displaced || group.id == preferredGroupID, let picked = group.selected { selection = picked }
                if !displaced { browsing = group.browsingTabID }
            }
            if let saved = local[base.id] { append(saved, displaced: false) }
            items.append(contentsOf: Array(sharedOrder))
            if base.id == fallback?.id { for group in displaced { append(group, displaced: true) } }
            base = DockGroup(id: base.id, items: items, selected: selection,
                             browsingTabID: browsing, compositions: compositions)
            base.presentVacancy()
        }
    }

    private static func withoutBorrowedTools(_ borrowed: Set<DockItem>, in group: DockGroup) -> DockGroup {
        guard !borrowed.isEmpty else { return group }
        var items: [DockItem] = []
        var compositions: [DockComposition] = []
        var selected = group.selected
        for item in group.items {
            guard !borrowed.contains(item) else { continue }
            if let id = item.compositionID, var composition = group.composition(id: id) {
                composition.members.removeAll(where: borrowed.contains)
                if composition.members.count > 1 {
                    items.append(composition.item)
                    compositions.append(composition)
                } else if let remaining = composition.members.first {
                    items.append(remaining)
                    if selected == item { selected = remaining }
                }
            } else {
                items.append(item)
            }
        }
        return DockGroup(id: group.id, items: items, selected: selected, compositions: compositions)
    }

    static func borrowedTools(in node: DockNode) -> Set<DockItem> {
        Set(node.groups.flatMap { group in
            (group.compositions ?? []).filter(\.hasProjectMembers).flatMap(\.members).filter(\.isWindowTool)
        })
    }

    static func keepsWindowSlot(_ id: UUID, window: DockNode, borrowed: Set<DockItem>) -> Bool {
        guard !borrowed.isEmpty, let slot = window.group(id: id) else { return false }
        return slot.items.contains { members(of: $0, in: slot).contains(where: borrowed.contains) }
    }

    /// Lift a structural edit back to the window without copying any work
    /// tabs, and restore borrowed tools even when their work group just dissolved.
    static func windowStructure(from edited: DockNode, preserving window: DockNode,
                                borrowed: Set<DockItem>) -> DockNode? {
        let lentSlots = window.groups.filter { keepsWindowSlot($0.id, window: window, borrowed: borrowed) }
        guard lentSlots.allSatisfy({ edited.group(id: $0.id) != nil }) else { return nil }
        let lifted = edited.mappingGroups { group in
            let local = Set((group.compositions ?? []).filter(\.hasProjectMembers).map(\.item))
            group.remove(local.union(group.items.filter { $0.contentTabID != nil }))
            group.browsingTabID = nil
            let original = window.group(id: group.id)
            if let original, !borrowed.isEmpty {
                for (index, item) in original.items.enumerated() {
                    let members = members(of: item, in: original)
                    let lent = members.filter(borrowed.contains)
                    guard !lent.isEmpty else { continue }
                    let remaining = members.filter { !borrowed.contains($0) }
                    if let id = item.compositionID, let composition = original.composition(id: id),
                       remaining.allSatisfy(group.items.contains) {
                        group.remove(Set(remaining))
                        group.items.insert(item, at: min(index, group.items.count))
                        group.insertCompositions([composition])
                    } else {
                        group.items.insert(contentsOf: lent, at: min(index, group.items.count))
                    }
                }
            }
            group.selected = original?.selected.flatMap { group.items.contains($0) ? $0 : nil } ?? group.items.first
        }
        return borrowed.isEmpty || lifted.hasValidWindowGroups ? lifted : nil
    }

    private static func members(of item: DockItem, in group: DockGroup) -> [DockItem] {
        item.compositionID.flatMap(group.composition(id:))?.members ?? [item]
    }
}
