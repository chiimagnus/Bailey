import Observation
import SwiftUI

/// Owns only an in-flight annotation gesture. FileTab's document owns all committed edits and Undo.
@MainActor @Observable
final class ImageAnnotationInteraction {
    enum Draft {
        case crop(CGRect)
        case marks(ImageAnnotationState)
    }

    enum StartResult { case ignored, handled, started }
    enum EndResult { case handled, inkLimit }

    struct Press {
        let point: CGPoint
        let modifiers: EventModifiers
        let magnification: CGFloat

        var extending: Bool { !modifiers.intersection([.shift, .command]).isEmpty }
        var constrained: Bool { modifiers.contains(.shift) }
        func devicePoints(_ value: CGFloat) -> CGFloat { value / max(magnification, 0.001) }
    }

    private struct MarkDrag {
        let tool: ImageAnnotationTool
        let start: CGPoint
        let grip: ImageAnnotationDocument.Grip?
    }

    private enum Drag { case crop(ImageCropDrag), mark(MarkDrag) }

    private var drag: Drag?
    @ObservationIgnored private var samples: [CGPoint] = []
    private(set) var draft: Draft?

    var dragging: Bool { drag != nil }
    var grip: ImageAnnotationDocument.Grip? {
        guard case .mark(let mark) = drag else { return nil }; return mark.grip
    }
    var cropDrag: ImageCropDrag? {
        guard case .crop(let crop) = drag else { return nil }; return crop
    }

    func begin(_ press: Press, in workspace: CGRect, document: ImageAnnotationDocument) -> StartResult {
        cancel()
        guard document.canMutate, document.isEditing, document.textEdit == nil,
              press.modifiers.intersection([.option, .control]).isEmpty,
              workspace.contains(press.point) else { return .ignored }
        if let crop = document.cropDraft {
            drag = .crop(ImageCropDrag(start: press.point, rect: crop, bounds: document.imageBounds,
                                       tolerance: press.devicePoints(7)))
            return .started
        }
        let grip: ImageAnnotationDocument.Grip?
        if document.selectsLayers {
            grip = press.extending ? nil : document.grip(at: press.point, tolerance: press.devicePoints(7))
            if grip == nil {
                let hadSelection = !document.selection.isEmpty
                document.select(at: press.point, tolerance: press.devicePoints(6),
                                extending: document.tool == .select && press.extending)
                if (document.tool == .number || document.tool.isFreehand), hadSelection, document.selection.isEmpty {
                    return .handled
                }
            }
        } else { grip = nil }
        drag = .mark(.init(tool: document.tool, start: press.point, grip: grip))
        return .started
    }

    func editText(at point: CGPoint, document: ImageAnnotationDocument) {
        guard document.canMutate, document.isEditing, document.textEdit == nil, document.tool == .select else { return }
        cancel()
        document.editSelectedText(at: point)
    }

    func update(_ press: Press, document: ImageAnnotationDocument, recognizedText: [CGRect]?) {
        guard document.canMutate, document.isEditing, let drag else { cancel(); return }
        switch drag {
        case .crop(let crop):
            guard document.cropDraft != nil else { cancel(); return }
            draft = proposedCrop(crop, press, document: document).map(Draft.crop)
        case .mark(let mark):
            guard document.tool == mark.tool else { cancel(); return }
            if mark.tool.isFreehand, document.selection.isEmpty, press.point != (samples.last ?? mark.start) {
                if samples.count == ImageAnnotationLayer.maximumStrokePoints - 2 {
                    samples = stride(from: 0, to: samples.count, by: 2).map { samples[$0] }
                }
                samples.append(press.point)
            }
            if let grip = mark.grip {
                draft = .marks(document.movedGrip(grip, to: press.point, constrained: press.constrained,
                                                  straightSnap: press.devicePoints(2)))
            } else {
                let (start, end) = highlightPoints(mark.start, press, document: document, recognizedText: recognizedText)
                draft = .marks(document.proposedGesture(from: start, to: end, via: samples, constrained: press.constrained))
            }
        }
    }

    func end(_ press: Press, document: ImageAnnotationDocument, recognizedText: [CGRect]?) -> EndResult {
        defer { cancel() }
        guard document.canMutate, document.isEditing, let drag else { return .handled }
        switch drag {
        case .crop(let crop):
            guard document.cropDraft != nil, let rect = proposedCrop(crop, press, document: document) else { return .handled }
            document.updateCrop(rect)
        case .mark(let mark):
            guard document.tool == mark.tool else { return .handled }
            if let grip = mark.grip {
                if press.point != mark.start {
                    document.commitGrip(grip, to: press.point, constrained: press.constrained,
                                        straightSnap: press.devicePoints(2))
                }
            } else {
                let previousCount = document.state.layers.count
                let addingStroke = mark.tool.isFreehand && document.selection.isEmpty &&
                    (mark.tool == .pen || press.point != mark.start || !samples.isEmpty)
                let (start, end) = highlightPoints(mark.start, press, document: document, recognizedText: recognizedText)
                document.commitGesture(from: start, to: end, via: samples, constrained: press.constrained)
                if addingStroke, previousCount == document.state.layers.count { return .inkLimit }
            }
        }
        return .handled
    }

    enum Cursor: Equatable { case system, arrow, text, selection, grab, grabbing, resize(x: Int, y: Int) }

    func cursor(at point: CGPoint?, magnification: CGFloat, document: ImageAnnotationDocument, canAnnotate: Bool,
                canPan: Bool, isPanning: Bool, modifiers: EventModifiers) -> Cursor {
        if modifiers.contains(.control) { return .system }
        if isPanning { return .grabbing }
        guard document.textEdit == nil else { return .arrow }
        guard canAnnotate, document.canMutate, document.isEditing, !modifiers.contains(.option) else {
            return canPan ? .grab : .arrow
        }
        if document.tool == .text { return .text }
        guard let point, magnification > 0 else { return .arrow }
        if let crop = document.cropDraft {
            let hit = cropDrag ?? ImageCropDrag(start: point, rect: crop, bounds: document.imageBounds,
                                                tolerance: 7 / magnification)
            switch hit.target {
            case .new: return .selection
            case .move: return dragging ? .grabbing : .grab
            case .resize(let x, let y): return .resize(x: x, y: y)
            }
        }
        if document.selectsLayers {
            if let grip = grip ?? document.grip(at: point, tolerance: 7 / magnification) {
                if case .rectangle(let shape) = grip, case .resize(let x, let y) = shape.target { return .resize(x: x, y: y) }
                return .selection
            }
            if document.selectableLayer(at: point, tolerance: 5 / magnification) != nil { return dragging ? .grabbing : .grab }
        }
        return document.tool == .select ? .arrow : .selection
    }

    func handleKey(_ key: KeyEquivalent, modifiers eventModifiers: EventModifiers, document: ImageAnnotationDocument) -> KeyPress.Result {
        guard document.canMutate, document.isEditing, document.textEdit == nil else { return .ignored }
        let modifiers = eventModifiers.subtracting([.capsLock, .numericPad])
        let shortcut = String(key.character).lowercased()
        if document.selectsLayers, !document.selection.isEmpty {
            if modifiers == .command, shortcut == "d" {
                document.duplicateSelection()
                return .handled
            }
            if modifiers.isEmpty || modifiers == .shift {
                let step: CGFloat = modifiers.contains(.shift) ? 10 : 1
                let delta: CGPoint? = switch key {
                case .leftArrow: CGPoint(x: -step, y: 0)
                case .rightArrow: CGPoint(x: step, y: 0)
                case .downArrow: CGPoint(x: 0, y: -step)
                case .upArrow: CGPoint(x: 0, y: step)
                default: nil
                }
                if let delta { document.moveSelection(by: delta); return .handled }
            }
        }
        switch key {
        case .escape:
            let wasDragging = dragging
            cancel()
            if !wasDragging {
                if document.cropDraft == nil { document.cancel() } else { document.cancelCrop() }
            }
        case .return:
            guard document.cropDraft != nil else { return .ignored }
            cancel()
            document.applyCrop()
        default:
            guard modifiers.isEmpty, let tool = ImageAnnotationTool.allCases.first(where: {
                $0.shortcut == shortcut
            }) else { return .ignored }
            if document.tool != tool { cancel(); document.tool = tool }
        }
        return .handled
    }

    func cancel() {
        drag = nil
        samples.removeAll(keepingCapacity: true)
        if draft != nil { draft = nil }
    }

    private func proposedCrop(_ crop: ImageCropDrag, _ press: Press, document: ImageAnnotationDocument) -> CGRect? {
        let ratio = document.cropRatio.value(in: document.size) ?? (press.constrained ? 1 : nil)
        let snap = press.modifiers.contains(.command) ? 0 : press.devicePoints(5)
        return crop.proposed(at: press.point, in: document.imageBounds, ratio: ratio, snap: snap)
    }

    private func highlightPoints(_ start: CGPoint, _ press: Press, document: ImageAnnotationDocument,
                                 recognizedText: [CGRect]?) -> (CGPoint, CGPoint) {
        guard document.tool == .highlight, !press.constrained, let recognizedText,
              let rect = ImageAnnotationHighlightTargets.frame(from: start, to: press.point,
                                                               in: document.imageBounds, targets: recognizedText) else {
            return (start, press.point)
        }
        return (rect.origin, CGPoint(x: rect.maxX, y: rect.maxY))
    }
}
