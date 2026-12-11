import Observation
import SwiftUI

/// Temporary reading space, independent of the user's split ratio and disclosures.
@Observable
final class GitScrollFocus {
    enum Region: Equatable { case changes, graph }

    struct Measurement: Equatable {
        let offset: CGFloat
        let contentHeight: CGFloat
        let viewportHeight: CGFloat

        init(offset: CGFloat, contentHeight: CGFloat, viewportHeight: CGFloat) {
            self.offset = offset
            self.contentHeight = contentHeight
            self.viewportHeight = viewportHeight
        }

        init(_ geometry: ScrollGeometry) {
            self.init(offset: geometry.contentOffset.y + geometry.contentInsets.top,
                      contentHeight: geometry.contentSize.height + geometry.contentInsets.top
                        + geometry.contentInsets.bottom,
                      viewportHeight: geometry.containerSize.height)
        }

        var scrollRange: CGFloat { max(0, contentHeight - viewportHeight) }
        var boundedOffset: CGFloat { min(max(0, offset), scrollRange) }
    }

    private(set) var expanded: Region?
    @ObservationIgnored private var motion: (region: Region, phase: ScrollPhase, measurement: Measurement)?
    @ObservationIgnored private var candidate: Region?
    @ObservationIgnored private var travel: CGFloat = 0
    @ObservationIgnored private var restoreWhenIdle = false

    // Use geometry from the phase transition itself, not independently scheduled
    // geometry callbacks. A resize must never compete with the native gesture.
    @discardableResult
    func phase(_ region: Region, _ phase: ScrollPhase, at measurement: Measurement,
               minimumTravel: CGFloat, canExpand: Bool) -> Bool {
        let previous = motion
        switch phase {
        case .tracking, .interacting, .decelerating:
            if candidate != region {
                candidate = region
                travel = 0
            }
            if let previous, previous.region == region {
                accumulate(from: previous, to: measurement, minimumTravel: minimumTravel,
                           canExpand: canExpand)
            }
            if !canExpand { travel = 0 }
            motion = (region, phase, measurement)
        case .animating:
            if previous?.region == region {
                motion = (region, phase, measurement)
                candidate = nil
                travel = 0
            }
        case .idle:
            guard let previous, previous.region == region else { return false }
            motion = nil
            if restoreWhenIdle { reset(); return false }
            accumulate(from: previous, to: measurement, minimumTravel: minimumTravel,
                       canExpand: canExpand)
            guard expanded == nil, canExpand, candidate == region, travel >= minimumTravel else {
                return false
            }
            expanded = region
            return true
        @unknown default: break
        }
        return false
    }

    private func accumulate(from previous: (region: Region, phase: ScrollPhase, measurement: Measurement),
                            to new: Measurement, minimumTravel: CGFloat, canExpand: Bool) {
        let old = previous.measurement
        guard canExpand, old.viewportHeight == new.viewportHeight,
              old.contentHeight == new.contentHeight, new.scrollRange > minimumTravel else {
            travel = 0
            return
        }
        guard expanded == nil, !restoreWhenIdle,
              previous.phase == .interacting || previous.phase == .decelerating else { return }
        travel += abs(new.boundedOffset - old.boundedOffset)
    }

    func pointerInside(_ inside: Bool) {
        if inside {
            restoreWhenIdle = false
        } else if motion == nil {
            reset()
        } else {
            restoreWhenIdle = true
        }
    }

    func reset() {
        if expanded != nil { expanded = nil }
        motion = nil
        candidate = nil
        travel = 0
        restoreWhenIdle = false
    }
}
