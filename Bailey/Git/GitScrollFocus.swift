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

    struct Reading: Equatable {
        let region: Region
        let progress: CGFloat
        let initialViewportHeight: CGFloat
    }

    private(set) var reading: Reading?
    @ObservationIgnored private var motion: (region: Region, phase: ScrollPhase, measurement: Measurement)?
    @ObservationIgnored private var candidate: Region?
    @ObservationIgnored private var travel: CGFloat = 0
    @ObservationIgnored private var restoreWhenIdle = false

    // The phase context supplies the endpoint even when geometry callbacks
    // arrive later. Both paths consume the same last measurement exactly once.
    @discardableResult
    func phase(_ region: Region, _ phase: ScrollPhase, at measurement: Measurement,
               minimumTravel: CGFloat, canExpand: Bool) -> Bool {
        let previous = motion
        switch phase {
        case .tracking, .interacting, .decelerating:
            let started = advance(region, to: measurement, minimumTravel: minimumTravel, canExpand: canExpand)
            motion = (region, phase, measurement)
            return started
        case .animating:
            if previous?.region == region {
                motion = nil
                if restoreWhenIdle { reset(); return false }
            }
            if reading == nil { candidate = nil; travel = 0 }
        case .idle:
            guard previous?.region == region else { return false }
            let started = advance(region, to: measurement, minimumTravel: minimumTravel, canExpand: canExpand)
            motion = nil
            if restoreWhenIdle { reset(); return false }
            return started
        @unknown default: break
        }
        return false
    }

    @discardableResult
    func geometryChanged(_ region: Region, to new: Measurement,
                         minimumTravel: CGFloat, canExpand: Bool) -> Bool {
        guard let previous = motion, previous.region == region, previous.measurement != new else { return false }
        let started = advance(region, to: new, minimumTravel: minimumTravel, canExpand: canExpand)
        motion = (region, previous.phase, new)
        return started
    }

    private func advance(_ region: Region, to new: Measurement,
                         minimumTravel: CGFloat, canExpand: Bool) -> Bool {
        guard let previous = motion, previous.region == region,
              previous.phase == .interacting || previous.phase == .decelerating,
              !restoreWhenIdle else { return false }
        let old = previous.measurement
        guard canExpand else {
            if reading == nil { travel = 0 }
            return false
        }
        // A changing viewport or refreshed content can clamp the native offset.
        // That is not a gesture; preserve the reading session and rebase its sample.
        guard old.viewportHeight == new.viewportHeight,
              old.contentHeight == new.contentHeight,
              new.scrollRange > minimumTravel else { return false }
        let distance = abs(new.boundedOffset - old.boundedOffset)
        guard distance > 0 else { return false }
        let fullTravel = minimumTravel * 5
        var remaining = distance
        if let current = reading {
            if current.region == region {
                let progress = min(1, current.progress + distance / fullTravel)
                if progress != current.progress {
                    reading = .init(region: region, progress: progress,
                                    initialViewportHeight: current.initialViewportHeight)
                }
                return false
            }
            // Scrolling the visible peer first returns the existing reading
            // space towards its baseline, instead of jumping across the split.
            let toBaseline = current.progress * fullTravel
            if distance < toBaseline {
                reading = .init(region: current.region, progress: current.progress - distance / fullTravel,
                                initialViewportHeight: current.initialViewportHeight)
                return false
            }
            reading = nil
            remaining -= toBaseline
        }
        if candidate != region {
            candidate = region
            travel = 0
        }
        travel += remaining
        let deadZone = minimumTravel / 4
        let progress = min(1, (travel - deadZone) / fullTravel)
        guard progress > 0 else { return false }
        reading = .init(region: region, progress: progress, initialViewportHeight: old.viewportHeight)
        candidate = nil
        travel = 0
        return true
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
        if reading != nil { reading = nil }
        motion = nil
        candidate = nil
        travel = 0
        restoreWhenIdle = false
    }
}
