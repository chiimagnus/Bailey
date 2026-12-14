import AppKit
import Observation
import SwiftUI

/// Temporary reading space, independent of the user's split ratio and disclosures.
@Observable
final class GitScrollFocus {
    enum Region: Equatable { case changes, graph }

    struct Split: Equatable {
        let available: CGFloat
        let baselineChangesHeight: CGFloat
        let headerHeight: CGFloat

        var baseline: CGFloat { min(max(0, baselineChangesHeight), available) }
    }

    struct Reading: Equatable {
        let region: Region
        let progress: CGFloat
        let baselineFraction: CGFloat
    }

    struct Layout: Equatable {
        let available: CGFloat
        let baselineChangesHeight: CGFloat
        let headerHeight: CGFloat
        let reading: Reading?

        var changesVisible: CGFloat {
            guard let reading else { return baselineChangesHeight }
            let distance = collapseDistance(for: reading.region) * reading.progress
            return baselineChangesHeight + (reading.region == .changes ? distance : -distance)
        }
        var graphVisible: CGFloat { max(0, available - changesVisible) }
        var changesHidden: Bool { reading?.region == .graph && reading?.progress == 1 }
        var graphHidden: Bool { reading?.region == .changes && reading?.progress == 1 }

        // Both fixed headers are outside the body-height budget.
        func region(at y: CGFloat) -> Region? {
            if y >= headerHeight, y < headerHeight + changesVisible { return .changes }
            let graphTop = 2 * headerHeight + changesVisible
            if y >= graphTop, y < 2 * headerHeight + available { return .graph }
            return nil
        }

        func collapseDistance(for region: Region) -> CGFloat {
            switch region {
            case .changes: available - baselineChangesHeight
            case .graph: baselineChangesHeight
            }
        }
    }

    private(set) var reading: Reading?
    @ObservationIgnored private(set) var generation = 0
    @ObservationIgnored private weak var changesAnchor: NSView?
    @ObservationIgnored private weak var graphAnchor: NSView?

    func registerViewportAnchor(_ anchor: NSView, for region: Region) {
        switch region {
        case .changes: changesAnchor = anchor
        case .graph: graphAnchor = anchor
        }
    }

    func viewport(for region: Region) -> NSScrollView? {
        let anchor = region == .changes ? changesAnchor : graphAnchor
        return anchor?.window == nil ? nil : anchor?.enclosingScrollView
    }

    func layout(in split: Split) -> Layout {
        let base = reading.map { $0.baselineFraction * split.available } ?? split.baseline
        return Layout(available: split.available, baselineChangesHeight: base,
                      headerHeight: split.headerHeight, reading: reading)
    }

    /// Positive distance scrolls toward the end of the document. Allocate it
    /// to the split first. Negative distance returns to the document's top
    /// before restoring the split. The returned distance belongs to the native
    /// viewport, not to another layout pass.
    func distribute(_ distance: CGFloat, in region: Region, offset: CGFloat,
                    canScrollDown: Bool, split: Split) -> CGFloat {
        guard distance.isFinite, distance != 0, split.available > 0 else { return distance }
        var remaining = abs(distance)
        var content: CGFloat = 0

        if distance < 0 {
            guard reading != nil else { return distance }
            let toTop = max(0, offset)
            guard remaining > toTop else { return distance }
            content = -toTop
            remaining -= toTop
        }

        if let current = reading, distance < 0 || current.region != region {
            let span = layout(in: split).collapseDistance(for: current.region)
            let toBaseline = span * current.progress
            let used = min(remaining, toBaseline)
            remaining -= used
            if toBaseline - used <= span.ulp * 4 {
                reading = nil
            } else {
                reading = Reading(region: current.region,
                                  progress: current.progress - used / span,
                                  baselineFraction: current.baselineFraction)
            }
        }

        if distance > 0, remaining > 0 {
            if reading == nil, canScrollDown, layout(in: split).collapseDistance(for: region) > 0 {
                reading = Reading(region: region, progress: 0,
                                  baselineFraction: split.baseline / split.available)
            }
            if let current = reading, current.region == region, current.progress < 1 {
                let span = layout(in: split).collapseDistance(for: region)
                if span > 0 {
                    let toEnd = span * (1 - current.progress)
                    let used = min(remaining, toEnd)
                    remaining -= used
                    reading = Reading(region: region,
                                      progress: toEnd - used <= span.ulp * 4 ? 1 : current.progress + used / span,
                                      baselineFraction: current.baselineFraction)
                }
            }
        }

        return content + (distance > 0 ? remaining : -remaining)
    }

    func reset() {
        reading = nil
        generation &+= 1
    }
}
