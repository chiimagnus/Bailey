import CoreGraphics
import Foundation
import Observation

/// Geometry is in the oriented image's original pixels, with the same
/// bottom-left origin as the shared RasterPreviewCanvas.
nonisolated enum ImageAnnotationTool: String, CaseIterable, Sendable {
    case select, pen, arrow, rectangle, ellipse, text, number, blur, pixelate, crop
    case line, filledRectangle, highlight, spotlight, blackout, freehandHighlighter

    var isFreehand: Bool { self == .pen || self == .freehandHighlighter }

    static let redactionChoices: [Self] = [.pixelate, .blur, .blackout]

    var redactionKind: ImageAnnotationLayer.Kind? {
        switch self {
        case .pixelate: .pixelate
        case .blur: .blur
        case .blackout: .blackout
        default: nil
        }
    }
}

nonisolated enum ImageAnnotationColor: RawRepresentable, Codable, CaseIterable, Hashable, Sendable {
    case black, red, orange, yellow, green, teal, blue, purple, pink, white
    case custom(red: UInt8, green: UInt8, blue: UInt8, alpha: UInt8)

    static let allCases: [Self] = [.black, .red, .orange, .yellow, .green, .teal, .blue, .purple, .pink, .white]

    var rawValue: String {
        switch self {
        case .black: "black"
        case .red: "red"
        case .orange: "orange"
        case .yellow: "yellow"
        case .green: "green"
        case .teal: "teal"
        case .blue: "blue"
        case .purple: "purple"
        case .pink: "pink"
        case .white: "white"
        case let .custom(red, green, blue, alpha):
            alpha == 255 ? String(format: "#%02X%02X%02X", red, green, blue) :
                String(format: "#%02X%02X%02X%02X", red, green, blue, alpha)
        }
    }

    init?(rawValue: String) {
        if let preset = Self.allCases.first(where: { $0.rawValue == rawValue }) {
            self = preset
            return
        }
        guard rawValue.first == "#", rawValue.count == 7 || rawValue.count == 9,
              rawValue.dropFirst().allSatisfy(\.isHexDigit),
              let value = UInt32(rawValue.dropFirst(), radix: 16) else { return nil }
        let rgb = rawValue.count == 9 ? value >> 8 : value
        self = .custom(red: UInt8((rgb >> 16) & 255), green: UInt8((rgb >> 8) & 255),
                       blue: UInt8(rgb & 255), alpha: rawValue.count == 9 ? UInt8(value & 255) : 255)
    }

    init?(cgColor: CGColor) {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let converted = cgColor.converted(to: space, intent: .relativeColorimetric, options: nil),
              let parts = converted.components, parts.count == 4, parts.allSatisfy(\.isFinite) else { return nil }
        func byte(_ value: CGFloat) -> UInt8 { UInt8((min(1, max(0, value)) * 255).rounded()) }
        self = .custom(red: byte(parts[0]), green: byte(parts[1]), blue: byte(parts[2]), alpha: byte(parts[3]))
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        guard let value = Self(rawValue: try container.decode(String.self)) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid annotation color")
        }
        self = value
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    var cgColor: CGColor {
        let rgba: (UInt8, UInt8, UInt8, UInt8) = switch self {
        case .black: (0, 0, 0, 255)
        case .red: (248, 52, 66, 255)
        case .orange: (255, 139, 0, 255)
        case .yellow: (255, 224, 0, 255)
        case .green: (63, 214, 81, 255)
        case .teal: (45, 206, 193, 255)
        case .blue: (0, 122, 255, 255)
        case .purple: (137, 81, 255, 255)
        case .pink: (254, 45, 107, 255)
        case .white: (255, 255, 255, 255)
        case let .custom(red, green, blue, alpha): (red, green, blue, alpha)
        }
        return CGColor(srgbRed: CGFloat(rgba.0) / 255, green: CGFloat(rgba.1) / 255,
                       blue: CGFloat(rgba.2) / 255, alpha: CGFloat(rgba.3) / 255)
    }
}

nonisolated enum ImageAnnotationTextStyle: String, Codable, Sendable {
    case standard, rounded, outline, mono, box, monoBox, roundedBox
    // 已有旁车的值只保留读回与原样渲染，不再作为新样式入口。
    case plain, bold, monospaced, outlined, darkLabel, lightLabel, colorLabel

    static let choices: [Self] = [.standard, .rounded, .outline, .mono, .box, .monoBox, .roundedBox]

    func inset(for fontSize: CGFloat) -> CGSize {
        switch self {
        case .outline: CGSize(width: ceil(fontSize * 0.06), height: ceil(fontSize * 0.06))
        case .box, .monoBox, .darkLabel, .lightLabel, .colorLabel: CGSize(width: 5, height: 5)
        case .roundedBox: CGSize(width: fontSize / 2, height: fontSize / 5)
        default: .zero
        }
    }
}

nonisolated enum ImageAnnotationArrowDirection: String, Codable, CaseIterable, Sendable {
    case start, end, both
}

nonisolated enum ImageAnnotationArrowStyle: String, Codable, CaseIterable, Sendable {
    case standard, fancy, curved, double
}

nonisolated enum ImageAnnotationSpotlightShape: String, Codable, CaseIterable, Sendable {
    case rectangle, roundedRectangle, ellipse

    func path(in rect: CGRect, cornerRadius: CGFloat = 10) -> CGPath {
        switch self {
        case .rectangle: CGPath(rect: rect, transform: nil)
        case .roundedRectangle:
            CGPath(roundedRect: rect, cornerWidth: min(cornerRadius, rect.width / 2),
                   cornerHeight: min(cornerRadius, rect.height / 2), transform: nil)
        case .ellipse: CGPath(ellipseIn: rect, transform: nil)
        }
    }
}

nonisolated enum ImageAnnotationCounterSize: Int, Codable, CaseIterable, Sendable {
    case pt11 = 11, pt14 = 14, pt20 = 20, pt24 = 24, pt31 = 31, pt45 = 45

    private var dimensions: (strokeWidth: CGFloat, diameter: CGFloat) {
        switch self {
        case .pt11: (1, 16)
        case .pt14: (3, 20)
        case .pt20: (7, 28)
        case .pt24: (10, 34)
        case .pt31: (15, 44)
        case .pt45: (25, 64)
        }
    }

    var strokeWidth: CGFloat { dimensions.strokeWidth }
    var diameter: CGFloat { dimensions.diameter }
}

nonisolated enum ImageAnnotationCounterFormat: String, Codable, CaseIterable, Sendable {
    case decimal, upper, roman, lower

    func label(_ number: Int) -> String {
        guard number > 0 else { return String(number) }
        switch self {
        case .decimal: return String(number)
        case .upper, .lower:
            let ascii = self == .upper ? 65 : 97
            var value = number, letters: [UInt8] = []
            while value > 0 {
                value -= 1
                letters.append(UInt8(ascii + value % 26))
                value /= 26
            }
            return String(decoding: letters.reversed(), as: UTF8.self)
        case .roman:
            var remaining = number, result = ""
            for (value, symbol) in [(1000, "M"), (900, "CM"), (500, "D"), (400, "CD"),
                                    (100, "C"), (90, "XC"), (50, "L"), (40, "XL"),
                                    (10, "X"), (9, "IX"), (5, "V"), (4, "IV"), (1, "I")] {
                result += String(repeating: symbol, count: remaining / value)
                remaining %= value
            }
            return result
        }
    }
}

nonisolated struct ImageAnnotationCounterSettings: Codable, Equatable, Sendable {
    static let startingNumbers = 0...9_999

    var format: ImageAnnotationCounterFormat = .decimal
    var startingNumber = 1
    var size: ImageAnnotationCounterSize = .pt20

    func label(for ordinal: Int) -> String { format.label(startingNumber + ordinal - 1) }
}

nonisolated struct ImageAnnotationLayer: Codable, Equatable, Identifiable, Sendable {
    enum Kind: String, Codable, Sendable {
        case pen, arrow, rectangle, ellipse, text, number, blur, pixelate
        case line, filledRectangle, highlight, spotlight, blackout, openArrow, doubleArrow, curvedArrow, freehandHighlighter

        var isFreehand: Bool { self == .pen || self == .freehandHighlighter }
        var strokeWidthScale: CGFloat { self == .freehandHighlighter ? 2 : 1 }
        var isArrow: Bool { self == .arrow || self == .openArrow || self == .doubleArrow || self == .curvedArrow }
        var hasEndpoints: Bool { self == .line || isArrow }

        var filtersPixels: Bool { self == .blur || self == .pixelate }
        var isRedaction: Bool { filtersPixels || self == .blackout }

        var redactionStrengthScale: CGFloat {
            switch self {
            case .pixelate: 4
            case .blur: 2
            default: 1
            }
        }

        var hasRoundCornerGrips: Bool { self == .spotlight || isRedaction }
    }

    static let maximumStrokePoints = 2_048

    private(set) var id: UUID
    var kind: Kind
    var start: CGPoint
    var end: CGPoint
    var color: ImageAnnotationColor
    var strokeWidth: CGFloat
    var text: String
    private(set) var via: [CGPoint]
    var textStyle: ImageAnnotationTextStyle?
    var arrowStyle: ImageAnnotationArrowStyle?
    var arrowDirection: ImageAnnotationArrowDirection?
    var curveOffset: CGPoint?
    var spotlightShape: ImageAnnotationSpotlightShape?

    init(id: UUID = UUID(), kind: Kind, start: CGPoint, end: CGPoint,
         color: ImageAnnotationColor, strokeWidth: CGFloat, text: String = "", via: [CGPoint] = [],
         textStyle: ImageAnnotationTextStyle? = nil, arrowStyle: ImageAnnotationArrowStyle? = nil,
         arrowDirection: ImageAnnotationArrowDirection? = nil, curveOffset: CGPoint? = nil, spotlightShape: ImageAnnotationSpotlightShape? = nil) {
        self.id = id
        self.kind = kind
        self.start = start
        self.end = end
        self.color = color
        self.strokeWidth = strokeWidth
        self.text = text
        self.via = via
        self.textStyle = textStyle
        self.arrowStyle = arrowStyle
        self.arrowDirection = arrowDirection
        self.curveOffset = curveOffset
        self.spotlightShape = spotlightShape
    }

    var spotlightPath: CGPath? {
        kind == .spotlight ? (spotlightShape ?? .rectangle).path(in: bounds) : nil
    }

    var strokePointCount: Int { kind.isFreehand ? 2 + via.count : 0 }
    var fontSize: CGFloat { max(8, strokeWidth * 5) }
    // Preserve the rendered strength of existing masks without a second saved value.
    var redactionStrength: CGFloat { strokeWidth * kind.redactionStrengthScale }

    var highlighterInkPath: CGPath? {
        guard kind == .freehandHighlighter,
              let outgoing = via.first(where: { $0 != start }) ?? (start == end ? nil : end) else { return nil }
        let incoming = via.last(where: { $0 != end }) ?? start
        let width = strokeWidth * kind.strokeWidthScale
        let center = CGMutablePath()
        center.move(to: start)
        for point in via { center.addLine(to: point) }
        center.addLine(to: end)
        let ink = CGMutablePath()
        ink.addPath(center.copy(strokingWithWidth: width, lineCap: .butt, lineJoin: .round, miterLimit: 2))
        let radius = width / 4
        let cap = CGPath(roundedRect: CGRect(x: -radius, y: -width / 2, width: 2 * radius, height: width),
                         cornerWidth: radius, cornerHeight: radius, transform: nil)
        for (point, toward) in [(start, outgoing), (end, incoming)] {
            let dx = toward.x - point.x, dy = toward.y - point.y, length = hypot(dx, dy)
            // Reflect the symmetric cap to match Quartz's stroked-path winding.
            // Fill the complete ink once so adjacent/retraced segments don't blend twice.
            ink.addPath(cap, transform: CGAffineTransform(a: dx / length, b: dy / length, c: dy / length,
                                                          d: -dx / length, tx: point.x, ty: point.y))
        }
        return ink
    }

    var bounds: CGRect {
        var minX = min(start.x, end.x), maxX = max(start.x, end.x)
        var minY = min(start.y, end.y), maxY = max(start.y, end.y)
        for point in via {
            minX = min(minX, point.x)
            maxX = max(maxX, point.x)
            minY = min(minY, point.y)
            maxY = max(maxY, point.y)
        }
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    var hitBounds: CGRect {
        if let nativeArrowPath { return nativeArrowPath.boundingBoxOfPath }
        let padding = switch kind {
        case .arrow, .openArrow, .doubleArrow, .curvedArrow: strokeWidth * 2
        case .line, .pen, .freehandHighlighter: strokeWidth * kind.strokeWidthScale / 2
        default: CGFloat.zero
        }
        return bounds.insetBy(dx: -padding, dy: -padding)
    }

    func hit(_ point: CGPoint, tolerance: CGFloat) -> Bool {
        if kind == .spotlight {
            let rect = bounds.insetBy(dx: -max(0, tolerance), dy: -max(0, tolerance))
            return rect.contains(point) && (spotlightShape ?? .rectangle).path(in: rect).contains(point)
        }
        if let nativeArrowPath {
            return nativeArrowPath.contains(point) || (tolerance > 0 && nativeArrowPath.copy(
                strokingWithWidth: tolerance * 2, lineCap: .round, lineJoin: .round, miterLimit: 2).contains(point))
        }
        if kind == .freehandHighlighter {
            let padding = max(0, tolerance)
            guard hitBounds.insetBy(dx: -padding, dy: -padding).contains(point), let path = highlighterInkPath else {
                return false
            }
            return path.contains(point) || (padding > 0 && path.copy(
                strokingWithWidth: padding * 2, lineCap: .round, lineJoin: .round, miterLimit: 2).contains(point))
        }
        let tolerance = max(0, tolerance) + strokeWidth / 2
        if kind == .curvedArrow {
            let control = curveControl, tip = legacyCurveShaftEnd
            var previous = start
            for step in 1...20 {
                let t = CGFloat(step) / 20, u = 1 - t
                let next = CGPoint(x: u * u * start.x + 2 * u * t * control.x + t * t * tip.x,
                                   y: u * u * start.y + 2 * u * t * control.y + t * t * tip.y)
                if Self.hitsSegment(point, from: previous, to: next, tolerance: tolerance) { return true }
                previous = next
            }
            return false
        }
        if kind == .pen || kind.hasEndpoints {
            var previous = start
            for next in via {
                if Self.hitsSegment(point, from: previous, to: next, tolerance: tolerance) { return true }
                previous = next
            }
            return Self.hitsSegment(point, from: previous, to: end, tolerance: tolerance)
        }
        let rect = bounds.insetBy(dx: -tolerance, dy: -tolerance)
        guard rect.contains(point) else { return false }
        if kind == .ellipse || kind == .number {
            let x = (point.x - rect.midX) / (rect.width / 2)
            let y = (point.y - rect.midY) / (rect.height / 2)
            return x * x + y * y <= 1
        }
        return true
    }

    var arrowChordMidpoint: CGPoint {
        CGPoint(x: (start.x + end.x) / 2, y: (start.y + end.y) / 2)
    }

    var arrowCurvePoint: CGPoint {
        let midpoint = arrowChordMidpoint
        if kind == .curvedArrow {
            let control = curveControl, tip = legacyCurveShaftEnd
            return CGPoint(x: (start.x + tip.x) / 4 + control.x / 2,
                           y: (start.y + tip.y) / 4 + control.y / 2)
        }
        return CGPoint(x: midpoint.x + (curveOffset?.x ?? 0),
                       y: midpoint.y + (curveOffset?.y ?? 0))
    }

    var effectiveArrowDirection: ImageAnnotationArrowDirection {
        arrowDirection ?? (kind == .doubleArrow || arrowStyle == .double ? .both : .end)
    }

    mutating func updateArrow(direction: ImageAnnotationArrowDirection, midpoint: CGPoint) {
        kind = .arrow
        arrowStyle = nil
        arrowDirection = direction
        updateArrowCurvePoint(midpoint)
    }

    mutating func updateArrowCurvePoint(_ point: CGPoint) {
        let chord = arrowChordMidpoint
        let offset = CGPoint(x: point.x - chord.x, y: point.y - chord.y)
        curveOffset = offset == .zero ? nil : offset
    }

    var placementBounds: CGRect {
        guard arrowDirection != nil else { return bounds }
        let bend = arrowCurvePoint
        let x = min(start.x, end.x, bend.x), y = min(start.y, end.y, bend.y)
        return CGRect(x: x, y: y, width: max(start.x, end.x, bend.x) - x,
                      height: max(start.y, end.y, bend.y) - y)
    }

    var nativeArrowPath: CGPath? {
        guard kind == .arrow else { return nil }
        if let arrowDirection { return unifiedArrowPath(arrowDirection) }
        guard let arrowStyle else { return nil }
        let dx = end.x - start.x, dy = end.y - start.y, length = hypot(dx, dy)
        guard length >= 1 else { return nil }
        let ux = dx / length, uy = dy / length
        if arrowStyle == .standard || arrowStyle == .fancy {
            let fancy = arrowStyle == .fancy
            let head = min(length * 0.45, max(8, strokeWidth * (fancy ? 6 : 4.5)))
            let half = head / 2
            let neck = min(half * 0.4, strokeWidth * (fancy ? 1 : 0.7))
            let x = length - head * (fancy ? 0.7 : 1)
            let tail = fancy ? 0 : min(neck * 0.4, strokeWidth * 0.2)
            let local = [CGPoint(x: 0, y: -tail), CGPoint(x: x, y: -neck),
                CGPoint(x: length - head, y: -half), CGPoint(x: length, y: 0),
                CGPoint(x: length - head, y: half), CGPoint(x: x, y: neck), CGPoint(x: 0, y: tail)]
            let points = local.map { CGPoint(x: start.x + ux * $0.x - uy * $0.y,
                                              y: start.y + uy * $0.x + ux * $0.y) }
            let path = CGMutablePath()
            if fancy {
                path.addLines(between: points)
            } else {
                for index in points.indices {
                    let point = points[index], previous = points[(index + points.count - 1) % points.count]
                    let next = points[(index + 1) % points.count]
                    let before = hypot(previous.x - point.x, previous.y - point.y)
                    let after = hypot(next.x - point.x, next.y - point.y)
                    let radius = min(strokeWidth * 0.2, before / 2, after / 2)
                    let entry = CGPoint(x: point.x + (previous.x - point.x) * radius / before,
                                        y: point.y + (previous.y - point.y) * radius / before)
                    let exit = CGPoint(x: point.x + (next.x - point.x) * radius / after,
                                       y: point.y + (next.y - point.y) * radius / after)
                    if index == 0 { path.move(to: entry) }
                    else { path.addLine(to: entry) }
                    path.addQuadCurve(to: exit, control: point)
                }
            }
            path.closeSubpath()
            return path
        }
        let control = CGPoint(x: arrowCurvePoint.x * 2 - (start.x + end.x) / 2,
                              y: arrowCurvePoint.y * 2 - (start.y + end.y) / 2)
        let center = CGMutablePath()
        center.move(to: start)
        if arrowStyle == .curved { center.addQuadCurve(to: end, control: control) }
        else { center.addLine(to: end) }
        let path = CGMutablePath()
        path.addPath(center.copy(strokingWithWidth: strokeWidth, lineCap: .round, lineJoin: .round, miterLimit: 2))
        func head(at tip: CGPoint, from previous: CGPoint) {
            let dx = tip.x - previous.x, dy = tip.y - previous.y, distance = hypot(dx, dy)
            guard distance > 0 else { return }
            let head = min(length * 0.4, max(6, strokeWidth * 1.5))
            let x = dx / distance, y = dy / distance
            let line = CGMutablePath()
            line.move(to: CGPoint(x: tip.x - x * head - y * head, y: tip.y - y * head + x * head))
            line.addLine(to: tip)
            line.addLine(to: CGPoint(x: tip.x - x * head + y * head, y: tip.y - y * head - x * head))
            path.addPath(line.copy(strokingWithWidth: strokeWidth, lineCap: .round, lineJoin: .round, miterLimit: 2))
        }
        head(at: end, from: arrowStyle == .curved ? control : start)
        if arrowStyle == .double { head(at: start, from: end) }
        return path
    }

    private func unifiedArrowPath(_ direction: ImageAnnotationArrowDirection) -> CGPath? {
        let chord = CGPoint(x: end.x - start.x, y: end.y - start.y)
        let length = hypot(chord.x, chord.y)
        guard length >= 1 else { return nil }
        let midpoint = CGPoint(x: (start.x + end.x) / 2, y: (start.y + end.y) / 2)
        let control = CGPoint(x: midpoint.x + 2 * (curveOffset?.x ?? 0),
                              y: midpoint.y + 2 * (curveOffset?.y ?? 0))
        let headLength = min(length * 0.44, max(8, strokeWidth * 4.5))
        let atStart = direction != .end
        let atEnd = direction != .start

        func point(_ t: CGFloat) -> CGPoint {
            let u = 1 - t
            return CGPoint(x: u * u * start.x + 2 * u * t * control.x + t * t * end.x,
                           y: u * u * start.y + 2 * u * t * control.y + t * t * end.y)
        }

        func tangent(_ t: CGFloat) -> CGPoint {
            let u = 1 - t
            return CGPoint(x: 2 * (u * (control.x - start.x) + t * (end.x - control.x)),
                           y: 2 * (u * (control.y - start.y) + t * (end.y - control.y)))
        }

        // Stop the shaft under each filled head, preserving the exact segment of the Bézier.
        func trim(_ t: CGFloat) -> CGFloat {
            let vector = tangent(t)
            return min(0.35, headLength * 0.62 / max(length * 0.4, hypot(vector.x, vector.y)))
        }
        let first = atStart ? trim(0) : 0
        let last = atEnd ? 1 - trim(1) : 1
        let origin = point(first), destination = point(last)
        let centerline = CGMutablePath()
        centerline.move(to: origin)
        if curveOffset == nil {
            centerline.addLine(to: destination)
        } else {
            let vector = tangent(first)
            centerline.addQuadCurve(to: destination, control:
                CGPoint(x: origin.x + vector.x * (last - first) / 2,
                        y: origin.y + vector.y * (last - first) / 2))
        }
        // Keep very short, thick arrows shaped like arrows instead of round dots.
        let shaftWidth = min(strokeWidth, headLength * 0.6)
        let shaft = centerline.copy(strokingWithWidth: shaftWidth, lineCap: .round, lineJoin: .round, miterLimit: 2)
        let heads = CGMutablePath()
        func appendHead(_ tip: CGPoint, toward vector: CGPoint, fallback: CGPoint) {
            let axis = hypot(vector.x, vector.y) > 0.001 ? vector : fallback
            let magnitude = hypot(axis.x, axis.y)
            let ux = axis.x / magnitude, uy = axis.y / magnitude
            let back = CGPoint(x: tip.x - ux * headLength, y: tip.y - uy * headLength)
            let half = headLength / 2
            heads.move(to: tip)
            heads.addLine(to: CGPoint(x: back.x - uy * half, y: back.y + ux * half))
            heads.addLine(to: CGPoint(x: back.x + uy * half, y: back.y - ux * half))
            heads.closeSubpath()
        }
        if atStart {
            let vector = tangent(0)
            appendHead(start, toward: CGPoint(x: -vector.x, y: -vector.y),
                       fallback: CGPoint(x: -chord.x, y: -chord.y))
        }
        if atEnd { appendHead(end, toward: tangent(1), fallback: chord) }
        return shaft.union(heads, using: .winding)
    }

    struct LegacyArrowHead {
        let base: CGPoint
        let left: CGPoint
        let right: CGPoint

        init?(at tip: CGPoint, from previous: CGPoint, width: CGFloat) {
            let dx = tip.x - previous.x, dy = tip.y - previous.y
            let length = hypot(dx, dy)
            guard length > 0 else { return nil }
            let head = min(length * 0.45, max(8, width * 4))
            base = CGPoint(x: tip.x - dx / length * head, y: tip.y - dy / length * head)
            let half = head * 0.42
            left = CGPoint(x: base.x - dy / length * half, y: base.y + dx / length * half)
            right = CGPoint(x: base.x + dy / length * half, y: base.y - dx / length * half)
        }
    }

    private var legacyCurveShaftEnd: CGPoint {
        LegacyArrowHead(at: end, from: curveControl, width: strokeWidth)?.base ?? end
    }

    var curveControl: CGPoint {
        let dx = end.x - start.x, dy = end.y - start.y
        return CGPoint(x: (start.x + end.x) / 2 - dy * 0.35,
                       y: (start.y + end.y) / 2 + dx * 0.35)
    }

    private static func hitsSegment(_ point: CGPoint, from start: CGPoint, to end: CGPoint,
                                    tolerance: CGFloat) -> Bool {
        let dx = end.x - start.x, dy = end.y - start.y
        let squared = dx * dx + dy * dy
        let x = point.x - start.x, y = point.y - start.y
        let t = squared == 0 ? 0 : min(1, max(0, (x * dx + y * dy) / squared))
        let offsetX = x - t * dx, offsetY = y - t * dy
        return offsetX * offsetX + offsetY * offsetY <= tolerance * tolerance
    }

    mutating func mapPoints(from source: CGRect, to destination: CGRect) {
        func transform(_ point: CGPoint) -> CGPoint {
            CGPoint(x: destination.minX + (point.x - source.minX) * destination.width / source.width,
                    y: destination.minY + (point.y - source.minY) * destination.height / source.height)
        }
        if let curveOffset {
            self.curveOffset = CGPoint(x: curveOffset.x * destination.width / source.width,
                                       y: curveOffset.y * destination.height / source.height)
        }
        start = transform(start)
        end = transform(end)
        via = via.map(transform)
    }

    func duplicated(x: CGFloat, y: CGFloat) -> Self {
        var copy = self
        copy.id = UUID()
        copy.translate(x: x, y: y)
        return copy
    }

    mutating func translate(x: CGFloat, y: CGFloat) {
        start.x += x
        start.y += y
        end.x += x
        end.y += y
        via = via.map { CGPoint(x: $0.x + x, y: $0.y + y) }
    }
}

nonisolated struct ImageAnnotationState: Codable, Equatable, Sendable {
    static let maximumLayers = 1_024
    static let maximumTextUnits = 4_096
    static let maximumStrokePoints = 65_536
    static let spotlightOpacityRange: ClosedRange<CGFloat> = 0.05...0.9
    static let legacySpotlightOpacity: CGFloat = 0.48

    var layers: [ImageAnnotationLayer] = []
    var crop: CGRect?
    var spotlightOpacity: CGFloat?
    var counterSettings: ImageAnnotationCounterSettings?

    var isEmpty: Bool { layers.isEmpty && crop == nil }
    var hasFilters: Bool { layers.contains { $0.kind.filtersPixels } }
    var strokePointCount: Int { layers.reduce(0) { $0 + $1.strokePointCount } }

    mutating func recountCounters() {
        guard counterSettings != nil else { return }
        var ordinal = 0
        for index in layers.indices where layers[index].kind == .number {
            ordinal += 1
            let bounds = layers[index].bounds
            let center = CGPoint(x: bounds.midX, y: bounds.midY)
            layers[index].start = center
            layers[index].end = center
            layers[index].text = String(ordinal)
        }
    }

    func validated(in size: CGSize) throws -> Self {
        guard size.width.isFinite, size.height.isFinite, size.width >= 1, size.height >= 1,
              layers.count <= Self.maximumLayers, strokePointCount <= Self.maximumStrokePoints,
              Set(layers.map(\.id)).count == layers.count,
              spotlightOpacity.map(Self.spotlightOpacityRange.contains) ?? true,
              counterSettings.map({ ImageAnnotationCounterSettings.startingNumbers.contains($0.startingNumber) }) ?? true else {
            throw CocoaError(.fileReadCorruptFile)
        }
        func valid(_ point: CGPoint) -> Bool {
            point.x.isFinite && point.y.isFinite &&
                point.x >= 0 && point.y >= 0 && point.x <= size.width && point.y <= size.height
        }
        var counterOrdinal = 0
        for layer in layers {
            guard valid(layer.start), valid(layer.end), layer.strokeWidth.isFinite,
                  layer.strokeWidth > 0, layer.strokeWidth <= 128,
                  layer.text.utf16.count <= Self.maximumTextUnits,
                  !layer.text.utf16.contains(0) else { throw CocoaError(.fileReadCorruptFile) }
            guard layer.kind.isFreehand || layer.via.isEmpty,
                  layer.strokePointCount <= ImageAnnotationLayer.maximumStrokePoints,
                  layer.via.allSatisfy(valid) else { throw CocoaError(.fileReadCorruptFile) }
            switch layer.kind {
            case .pen: break
            case .freehandHighlighter:
                guard layer.start != layer.end || layer.via.contains(where: { $0 != layer.start }) else {
                    throw CocoaError(.fileReadCorruptFile)
                }
            case .number where counterSettings != nil:
                counterOrdinal += 1
                guard layer.start == layer.end, layer.text == String(counterOrdinal) else {
                    throw CocoaError(.fileReadCorruptFile)
                }
            case _ where layer.kind.hasEndpoints:
                guard layer.start != layer.end else { throw CocoaError(.fileReadCorruptFile) }
            default:
                let bounds = layer.bounds
                guard bounds.width >= 1, bounds.height >= 1 else { throw CocoaError(.fileReadCorruptFile) }
            }
            if layer.kind == .text || layer.kind == .number {
                guard !layer.text.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
            } else if !layer.text.isEmpty {
                throw CocoaError(.fileReadCorruptFile)
            }
            guard layer.textStyle == nil || layer.kind == .text,
                  layer.arrowStyle == nil || layer.kind == .arrow,
                  layer.arrowDirection == nil || (layer.kind == .arrow && layer.arrowStyle == nil),
                  layer.spotlightShape == nil || layer.kind == .spotlight else {
                throw CocoaError(.fileReadCorruptFile)
            }
            if layer.arrowStyle != nil || layer.arrowDirection != nil {
                guard hypot(layer.end.x - layer.start.x, layer.end.y - layer.start.y) >= 1 else {
                    throw CocoaError(.fileReadCorruptFile)
                }
            }
            if let offset = layer.curveOffset {
                guard layer.arrowStyle == .curved || layer.arrowDirection != nil,
                      offset.x.isFinite, offset.y.isFinite,
                      abs(offset.x) <= size.width, abs(offset.y) <= size.height else {
                    throw CocoaError(.fileReadCorruptFile)
                }
            }
            if layer.kind == .number {
                guard let number = Int(layer.text), number > 0, number <= Self.maximumLayers else {
                    throw CocoaError(.fileReadCorruptFile)
                }
            }
        }
        if let crop {
            guard crop == crop.standardized, crop.width >= 1, crop.height >= 1,
                  valid(crop.origin), valid(CGPoint(x: crop.maxX, y: crop.maxY)) else {
                throw CocoaError(.fileReadCorruptFile)
            }
        }
        return self
    }
}

nonisolated enum ImageCropRatio: String, CaseIterable {
    case free, original, square, standard, widescreen

    func value(in size: CGSize) -> CGFloat? {
        switch self {
        case .free: nil
        case .original: size.width / size.height
        case .square: 1
        case .standard: 4 / 3
        case .widescreen: 16 / 9
        }
    }
}

/// A drag evaluates from the same starting rectangle on every pointer event.
nonisolated struct ImageCropDrag {
    enum Target {
        case new, move, resize(x: Int, y: Int)
    }

    let start: CGPoint
    let rect: CGRect
    let target: Target

    static func handles(in rect: CGRect, cornersOnly: Bool = false) -> [(point: CGPoint, x: Int, y: Int)] {
        let sides = cornersOnly ? [-1, 1] : [-1, 0, 1]
        return sides.flatMap { x in
            sides.compactMap { y in
                guard x != 0 || y != 0 else { return nil }
                return (CGPoint(x: rect.midX + CGFloat(x) * rect.width / 2,
                                y: rect.midY + CGFloat(y) * rect.height / 2), x, y)
            }
        }
    }

    init(start: CGPoint, rect: CGRect, bounds: CGRect, tolerance: CGFloat, cornersOnly: Bool = false) {
        self.start = start
        self.rect = rect
        if let handle = Self.handles(in: rect, cornersOnly: cornersOnly)
            .map({ ($0, hypot(start.x - $0.point.x, start.y - $0.point.y)) })
            .min(by: { $0.1 < $1.1 }), handle.1 <= tolerance {
            target = .resize(x: handle.0.x, y: handle.0.y)
        } else if rect != bounds, rect.contains(start) {
            target = .move
        } else {
            target = .new
        }
    }

    func proposed(at pointer: CGPoint, in bounds: CGRect, ratio: CGFloat?, snap: CGFloat) -> CGRect? {
        guard pointer.x.isFinite, pointer.y.isFinite else { return nil }
        let dx = pointer.x - start.x, dy = pointer.y - start.y
        func edge(_ value: CGFloat, _ limit: CGFloat) -> CGFloat {
            if abs(value) <= snap { return 0 }
            if abs(limit - value) <= snap { return limit }
            return min(limit, max(0, value))
        }
        if case .move = target {
            return CGRect(x: edge(rect.minX + dx, bounds.width - rect.width),
                          y: edge(rect.minY + dy, bounds.height - rect.height),
                          width: rect.width, height: rect.height).integral
        }

        let ax: CGFloat, ay: CGFloat, sx: Int, sy: Int, requestedWidth: CGFloat, requestedHeight: CGFloat
        switch target {
        case .new:
            ax = start.x; ay = start.y
            sx = dx < 0 ? -1 : 1; sy = dy < 0 ? -1 : 1
            requestedWidth = abs(edge(pointer.x, bounds.width) - ax)
            requestedHeight = abs(edge(pointer.y, bounds.height) - ay)
            guard requestedWidth >= 1, requestedHeight >= 1 else { return nil }
        case .resize(let x, let y):
            sx = x; sy = y
            ax = rect.midX - CGFloat(x) * rect.width / 2
            ay = rect.midY - CGFloat(y) * rect.height / 2
            requestedWidth = x == 0 ? rect.width : max(1, CGFloat(x) * (
                edge(ax + CGFloat(x) * rect.width + dx, bounds.width) - ax))
            requestedHeight = y == 0 ? rect.height : max(1, CGFloat(y) * (
                edge(ay + CGFloat(y) * rect.height + dy, bounds.height) - ay))
        case .move:
            return nil
        }

        let availableWidth = sx == 0 ? 2 * min(ax, bounds.width - ax) : (sx < 0 ? ax : bounds.width - ax)
        let availableHeight = sy == 0 ? 2 * min(ay, bounds.height - ay) : (sy < 0 ? ay : bounds.height - ay)
        let width: CGFloat, height: CGFloat
        if let ratio {
            let wanted = sx == 0 ? requestedHeight * ratio :
                (sy == 0 ? requestedWidth : max(requestedWidth, requestedHeight * ratio))
            width = min(availableWidth, availableHeight * ratio, wanted)
            height = width / ratio
        } else {
            width = min(availableWidth, requestedWidth)
            height = min(availableHeight, requestedHeight)
        }
        guard width >= 1, height >= 1 else { return nil }
        let x = ax - (sx == 0 ? width / 2 : sx < 0 ? width : 0)
        let y = ay - (sy == 0 ? height / 2 : sy < 0 ? height : 0)
        let rounded = CGRect(x: x.rounded(), y: y.rounded(),
                             width: max(1, (x + width).rounded() - x.rounded()),
                             height: max(1, (y + height).rounded() - y.rounded()))
        return rounded.intersection(bounds)
    }
}

/// The FileTab retains this document across viewport remounts. The view owns
/// only the transient drag and text-field focus; committed edits have one undo stack.
@MainActor
@Observable
final class ImageAnnotationDocument {
    struct TextEdit {
        let id: UUID?
        let point: CGPoint
        var text: String
    }

    let size: CGSize
    private(set) var state: ImageAnnotationState
    private(set) var savedState: ImageAnnotationState
    private(set) var sidecarVersion: WorkspaceFileVersion?
    @ObservationIgnored let undoManager = UndoManager()
    @ObservationIgnored var onChange: (() -> Void)?
    @ObservationIgnored var permitsMutation: (() -> Bool)?
    var canMutate: Bool { permitsMutation?() ?? true }
    private var checkpoint: ImageAnnotationState?
    private(set) var selection: Set<UUID> = []
    private(set) var isFreehandCanvasLocked = true
    var selectsLayers: Bool {
        tool == .select || tool == .spotlight || tool == .number || tool.redactionKind != nil ||
            (tool.isFreehand && !isFreehandCanvasLocked)
    }
    var canvasSelection: Set<UUID> { selectsLayers && textEdit == nil ? selection : [] }

    func toggleFreehandCanvasLock() {
        guard canMutate, isEditing, tool.isFreehand else { return }
        isFreehandCanvasLocked.toggle()
        if isFreehandCanvasLocked { selection.removeAll() }
    }
    var canvasState: ImageAnnotationState {
        var preview = state
        if let opacity = spotlightOpacityDraft, opacity != committedSpotlightOpacity {
            preview.spotlightOpacity = opacity
        }
        if case .changed(let strength) = redactionStrengthEdit {
            applyRedactionStrength(strength, to: &preview)
        }
        return preview
    }
    var tool: ImageAnnotationTool = .select {
        didSet {
            guard oldValue != tool else { return }
            cropDraft = tool == .crop && isEditing ? state.crop ?? imageBounds : nil
            spotlightOpacityDraft = nil
            redactionStrengthEdit = nil
            if tool.redactionKind != nil { drawingRedactionTool = tool }
            if tool != .select { selection.removeAll() }
        }
    }
    private(set) var cropDraft: CGRect?
    private(set) var cropRatio: ImageCropRatio = .free
    var imageBounds: CGRect { CGRect(origin: .zero, size: size) }
    private var drawingColor: ImageAnnotationColor = .red
    private var highlightColor: ImageAnnotationColor = .yellow
    private var drawingWidth: CGFloat?
    private var drawingFontSize: CGFloat = 30
    private var drawingTextStyle: ImageAnnotationTextStyle = .standard
    private var drawingArrowDirection: ImageAnnotationArrowDirection = .end
    private var drawingSpotlightShape: ImageAnnotationSpotlightShape = .rectangle
    private var spotlightOpacityDraft: CGFloat?
    private var drawingCounterSettings = ImageAnnotationCounterSettings()
    private var drawingRedactionTool: ImageAnnotationTool = .pixelate
    private var drawingRedactionStrength: CGFloat = 10
    private enum RedactionStrengthEdit { case started, changed(CGFloat) }
    private var redactionStrengthEdit: RedactionStrengthEdit?

    var color: ImageAnnotationColor {
        get { selectedLayer?.color ?? (tool == .highlight ? highlightColor : drawingColor) }
        set {
            if tool == .highlight { highlightColor = newValue }
            else { drawingColor = newValue }
            if usesSelectionStyles || tool == .number { updateSelection { $0.color = newValue } }
        }
    }
    var textStyle: ImageAnnotationTextStyle {
        if let selectedLayer, selectedLayer.kind == .text { return selectedLayer.textStyle ?? .plain }
        return drawingTextStyle
    }
    private var usesSelectionStyles: Bool {
        tool == .select || ((tool.isFreehand || tool.redactionKind != nil) && !canvasSelection.isEmpty)
    }
    private var styleKinds: [ImageAnnotationLayer.Kind] {
        if usesSelectionStyles { return state.layers.filter { selection.contains($0.id) }.map(\.kind) }
        return ImageAnnotationLayer.Kind(rawValue: tool.rawValue).map { [$0] } ?? []
    }
    var strokeWidthScale: CGFloat {
        let kinds = styleKinds
        return kinds.isEmpty || !kinds.allSatisfy({ $0 == .freehandHighlighter }) ? 1 :
            ImageAnnotationLayer.Kind.freehandHighlighter.strokeWidthScale
    }

    var canEditRedactionStyle: Bool { !styleKinds.isEmpty && styleKinds.allSatisfy(\.isRedaction) }
    var canEditRedactionStrength: Bool { !styleKinds.isEmpty && styleKinds.allSatisfy(\.filtersPixels) }

    static let redactionStrengthRange: ClosedRange<CGFloat> = 3...30

    var redactionStyle: ImageAnnotationTool? {
        let kinds = styleKinds
        guard let kind = kinds.first, kind.isRedaction, kinds.allSatisfy({ $0 == kind }) else { return nil }
        return ImageAnnotationTool(rawValue: kind.rawValue)
    }

    func activateRedactionTool() { tool = drawingRedactionTool }

    func setRedactionStyle(_ style: ImageAnnotationTool) {
        guard canMutate, isEditing, canEditRedactionStyle, let kind = style.redactionKind else { return }
        drawingRedactionTool = style
        if usesSelectionStyles {
            // A style change must never expose a different, unselected opaque mask.
            updateSelection { layer in
                guard layer.kind.isRedaction, layer.kind != kind else { return }
                let strength = Self.boundedRedactionStrength(layer.redactionStrength)
                layer.kind = kind
                layer.strokeWidth = strength / kind.redactionStrengthScale
                if kind == .blackout { layer.color = .black }
            }
        }
        if tool.redactionKind != nil, tool != style {
            let selected = selection
            tool = style
            selection = selected
        }
    }

    private static func boundedRedactionStrength(_ strength: CGFloat) -> CGFloat {
        min(redactionStrengthRange.upperBound, max(redactionStrengthRange.lowerBound, strength))
    }

    var redactionStrength: CGFloat {
        if case .changed(let value) = redactionStrengthEdit { return value }
        return Self.boundedRedactionStrength(selectedLayer?.redactionStrength ?? drawingRedactionStrength)
    }

    func setRedactionStrength(_ strength: CGFloat) {
        guard canMutate, isEditing, canEditRedactionStrength, strength.isFinite else { return }
        let value = Self.boundedRedactionStrength(strength)
        if redactionStrengthEdit != nil {
            redactionStrengthEdit = .changed(value)
        } else {
            drawingRedactionStrength = value
            if usesSelectionStyles {
                var next = state
                applyRedactionStrength(value, to: &next)
                replace(with: next)
            }
        }
    }

    func editRedactionStrength(_ editing: Bool) {
        if editing {
            guard canMutate, isEditing, canEditRedactionStrength else { return }
            redactionStrengthEdit = .started
        } else {
            let edit = redactionStrengthEdit
            redactionStrengthEdit = nil
            if case .changed(let value) = edit { setRedactionStrength(value) }
        }
    }

    private func applyRedactionStrength(_ value: CGFloat, to target: inout ImageAnnotationState) {
        for index in target.layers.indices where selection.contains(target.layers[index].id) &&
            target.layers[index].kind.filtersPixels {
            target.layers[index].strokeWidth = value / target.layers[index].kind.redactionStrengthScale
        }
    }

    var canEditTextStyle: Bool { !styleKinds.isEmpty && styleKinds.allSatisfy { $0 == .text } }
    var canEditArrowDirection: Bool { !styleKinds.isEmpty && styleKinds.allSatisfy(\.isArrow) }
    var canEditSpotlightShape: Bool { !styleKinds.isEmpty && styleKinds.allSatisfy { $0 == .spotlight } }
    var canEditCounterSettings: Bool { !styleKinds.isEmpty && styleKinds.allSatisfy { $0 == .number } }
    var counterSettings: ImageAnnotationCounterSettings { state.counterSettings ?? drawingCounterSettings }

    func updateCounterSettings(_ update: (inout ImageAnnotationCounterSettings) -> Void) {
        guard canMutate, isEditing, canEditCounterSettings else { return }
        var settings = counterSettings
        update(&settings)
        let range = ImageAnnotationCounterSettings.startingNumbers
        settings.startingNumber = min(range.upperBound, max(range.lowerBound, settings.startingNumber))
        drawingCounterSettings = settings
        guard state.layers.contains(where: { $0.kind == .number }) else { return }
        var next = state
        next.counterSettings = settings
        if state.counterSettings == nil { next.recountCounters() }
        replace(with: next)
    }

    private var hasSpotlights: Bool { state.layers.contains { $0.kind == .spotlight } }
    var canEditSpotlightOpacity: Bool { tool == .spotlight && hasSpotlights }
    var spotlightShape: ImageAnnotationSpotlightShape {
        if let layer = selectedLayer, layer.kind == .spotlight { return layer.spotlightShape ?? .rectangle }
        return drawingSpotlightShape
    }

    func setSpotlightShape(_ shape: ImageAnnotationSpotlightShape) {
        drawingSpotlightShape = shape
        guard selectsLayers else { return }
        updateSelection { layer in
            guard layer.kind == .spotlight, (layer.spotlightShape ?? .rectangle) != shape else { return }
            layer.spotlightShape = shape
        }
    }

    private var committedSpotlightOpacity: CGFloat {
        state.spotlightOpacity ?? (hasSpotlights ? ImageAnnotationState.legacySpotlightOpacity : 0.45)
    }
    var spotlightOpacity: CGFloat { spotlightOpacityDraft ?? committedSpotlightOpacity }

    func setSpotlightOpacity(_ opacity: CGFloat) {
        guard canMutate, isEditing, canEditSpotlightOpacity, opacity.isFinite else { return }
        let range = ImageAnnotationState.spotlightOpacityRange
        let value = min(range.upperBound, max(range.lowerBound, opacity))
        guard value != spotlightOpacity else { return }
        if spotlightOpacityDraft != nil {
            spotlightOpacityDraft = value
        } else {
            var next = state
            next.spotlightOpacity = value
            replace(with: next)
        }
    }

    func editSpotlightOpacity(_ editing: Bool) {
        if editing {
            guard canMutate, isEditing, canEditSpotlightOpacity else { return }
            spotlightOpacityDraft = spotlightOpacity
        } else if let opacity = spotlightOpacityDraft {
            spotlightOpacityDraft = nil
            setSpotlightOpacity(opacity)
        }
    }

    var arrowDirection: ImageAnnotationArrowDirection? {
        guard usesSelectionStyles else { return drawingArrowDirection }
        let ids = selection
        let directions = state.layers.lazy.filter { ids.contains($0.id) }.map(\.effectiveArrowDirection)
        guard let first = directions.first, directions.allSatisfy({ $0 == first }) else { return nil }
        return first
    }

    func setArrowDirection(_ direction: ImageAnnotationArrowDirection) {
        guard canMutate, canEditArrowDirection else { return }
        if usesSelectionStyles {
            updateSelection { layer in
                guard layer.kind.isArrow, layer.effectiveArrowDirection != direction else { return }
                layer.updateArrow(direction: direction, midpoint: layer.arrowCurvePoint)
            }
        } else {
            drawingArrowDirection = direction
        }
    }

    var canEditColor: Bool {
        !styleKinds.isEmpty && styleKinds.allSatisfy { $0 != .blackout && $0 != .spotlight && !$0.filtersPixels }
    }

    var canEditStrokeWidth: Bool {
        canEditCounterSettings || (!styleKinds.isEmpty && styleKinds.allSatisfy {
            $0 != .number && $0 != .text && $0 != .filledRectangle && $0 != .highlight && $0 != .spotlight && !$0.isRedaction
        })
    }

    func setTextStyle(_ style: ImageAnnotationTextStyle) {
        drawingTextStyle = style
        guard usesSelectionStyles else { return }
        updateSelection { layer in
            guard layer.kind == .text,
                  let next = fittedText(layer.text, anchor: CGPoint(x: layer.bounds.minX, y: layer.bounds.maxY),
                    fontSize: layer.fontSize, color: layer.color, style: style, id: layer.id) else { return }
            layer = next
        }
    }

    var defaultStrokeWidth: CGFloat { min(24, max(2, min(size.width, size.height) * 0.004)) }
    var strokeWidth: CGFloat {
        if canEditCounterSettings, state.counterSettings != nil || selectedLayer == nil {
            return counterSettings.size.strokeWidth
        }
        return selectedLayer?.strokeWidth ?? drawingWidth ?? defaultStrokeWidth
    }
    var selectedLayer: ImageAnnotationLayer? {
        guard selectsLayers, selection.count == 1 else { return nil }
        return state.layers.first { selection.contains($0.id) }
    }

    func setStrokeWidth(_ width: CGFloat) {
        guard width.isFinite else { return }
        if canEditCounterSettings {
            if let size = ImageAnnotationCounterSize.allCases.first(where: { $0.strokeWidth == width }) {
                updateCounterSettings { $0.size = size }
            }
            return
        }
        let width = min(128, max(1, width))
        drawingWidth = width
        if usesSelectionStyles {
            updateSelection { layer in
                if layer.kind != .text, !layer.kind.isRedaction { layer.strokeWidth = width }
            }
        }
    }

    var fontSize: CGFloat {
        if let layer = selectedLayer, layer.kind == .text { return layer.fontSize }
        return drawingFontSize
    }

    func setFontSize(_ size: CGFloat) {
        guard size.isFinite else { return }
        let size = min(640, max(8, size))
        drawingFontSize = size
        guard usesSelectionStyles else { return }
        updateSelection { layer in
            guard layer.kind == .text,
                  let next = fittedText(layer.text, anchor: CGPoint(x: layer.bounds.minX, y: layer.bounds.maxY),
                    fontSize: size, color: layer.color, style: layer.textStyle ?? .plain, id: layer.id) else { return }
            layer = next
        }
    }

    var textEdit: TextEdit?
    private(set) var textError: String?

    init(size: CGSize, state: ImageAnnotationState = .init(), version: WorkspaceFileVersion? = nil) {
        self.size = size
        self.state = state
        savedState = state
        sidecarVersion = version
        undoManager.groupsByEvent = false
    }

    var fullSizePNGOptions: ImageAnnotationDrawing.Options {
        let extent = state.crop?.size ?? size
        return .init(width: Int(extent.width), height: Int(extent.height))
    }

    var isEditing: Bool { checkpoint != nil }
    var isDirty: Bool { state != savedState }

    func begin() {
        guard canMutate, !isEditing else { return }
        checkpoint = state
        tool = .select
        selection.removeAll()
    }

    func finish() {
        guard canMutate, textEdit == nil else { return }
        checkpoint = nil
        tool = .select
        textError = nil
        selection.removeAll()
    }

    func cancelText() {
        textEdit = nil
        textError = nil
    }

    func cancel() {
        guard canMutate, let checkpoint else { return }
        replace(with: checkpoint)
        cancelText()
        finish()
    }

    func markSaved(_ snapshot: ImageAnnotationState, version: WorkspaceFileVersion) {
        savedState = snapshot
        sidecarVersion = version
        // An explicit save during an annotation session establishes the
        // new cancel baseline; a later cancel must not undo saved bytes.
        if isEditing { checkpoint = snapshot }
        onChange?()
    }

    func selectableLayer(at point: CGPoint, tolerance: CGFloat) -> ImageAnnotationLayer? {
        func hits(_ layer: ImageAnnotationLayer) -> Bool {
            if layer.kind == .number, let settings = state.counterSettings {
                guard abs(point.y - layer.start.y) <= settings.size.diameter / 2 + tolerance else { return false }
                return ImageAnnotationDrawing.counterPath(layer, settings: settings, padding: tolerance)?.contains(point) == true
            }
            return layer.hit(point, tolerance: tolerance)
        }
        if tool == .spotlight || tool == .number {
            let kind = ImageAnnotationLayer.Kind(rawValue: tool.rawValue)
            return state.layers.last { $0.kind == kind && hits($0) }
        }
        if tool.redactionKind != nil {
            return state.layers.last { $0.kind.isRedaction && hits($0) }
        }
        if state.spotlightOpacity != nil {
            return state.layers.last { $0.kind != .spotlight && hits($0) } ??
                state.layers.last { $0.kind == .spotlight && hits($0) }
        }
        return state.layers.last(where: hits)
    }

    func select(at point: CGPoint, tolerance: CGFloat, extending: Bool) {
        let target = selectableLayer(at: point, tolerance: tolerance)?.id
        if let target {
            if extending {
                if !selection.insert(target).inserted { selection.remove(target) }
            } else if !selection.contains(target) {
                selection = [target]
            }
        } else if !extending {
            selection.removeAll()
        }
    }

    func movedSelection(by delta: CGPoint) -> ImageAnnotationState {
        let selected = state.layers.filter { selection.contains($0.id) }
        guard !selected.isEmpty, delta.x.isFinite, delta.y.isFinite else { return state }
        let bounds = selected.reduce(CGRect.null) { $0.union($1.placementBounds) }
        let x = min(size.width - bounds.maxX, max(-bounds.minX, delta.x))
        let y = min(size.height - bounds.maxY, max(-bounds.minY, delta.y))
        var result = state
        for index in result.layers.indices where selection.contains(result.layers[index].id) {
            result.layers[index].translate(x: x, y: y)
        }
        return result
    }

    func proposedGesture(from first: CGPoint, to last: CGPoint, via: [CGPoint] = [],
                         constrained: Bool = false) -> ImageAnnotationState {
        guard canMutate, isEditing, first.x.isFinite, first.y.isFinite, last.x.isFinite, last.y.isFinite else { return state }
        if selectsLayers, !selection.isEmpty {
            return movedSelection(by: CGPoint(x: last.x - first.x, y: last.y - first.y))
        }
        guard tool != .text else { return state }
        let a = clamped(first)
        var b = clamped(last)
        if constrained, let kind = ImageAnnotationLayer.Kind(rawValue: tool.rawValue) {
            if kind.hasEndpoints {
                b = constrainedDirection(from: a, to: b)
            } else if !kind.isFreehand && kind != .number && kind != .highlight {
                let dx = b.x - a.x, dy = b.y - a.y
                let side = min(abs(dx), abs(dy))
                b = CGPoint(x: a.x + (dx < 0 ? -side : side), y: a.y + (dy < 0 ? -side : side))
            }
        }
        let line = drawingWidth ?? defaultStrokeWidth
        var result = state
        guard tool != .crop else { return state }
        guard result.layers.count < ImageAnnotationState.maximumLayers else { return result }
        let kind: ImageAnnotationLayer.Kind
        var start = a, end = b, text = ""
        var intermediate: [CGPoint] = []
        switch tool {
        case .select, .crop, .text: return result
        case .pen, .freehandHighlighter:
            guard via.count <= ImageAnnotationLayer.maximumStrokePoints - 2 else { return result }
            var points: [CGPoint] = []
            points.reserveCapacity(via.count)
            for sample in via {
                guard sample.x.isFinite, sample.y.isFinite else { return result }
                let point = clamped(sample)
                if point != (points.last ?? a) { points.append(point) }
            }
            if points.last == b { points.removeLast() }
            guard (tool == .pen || a != b || !points.isEmpty),
                  result.strokePointCount + points.count + 2 <= ImageAnnotationState.maximumStrokePoints else { return result }
            kind = tool == .pen ? .pen : .freehandHighlighter
            intermediate = points
        case .arrow, .line:
            guard hypot(b.x - a.x, b.y - a.y) >= 1,
                  let endpointKind = ImageAnnotationLayer.Kind(rawValue: tool.rawValue) else { return result }
            kind = endpointKind
        case .rectangle: kind = .rectangle
        case .filledRectangle: kind = .filledRectangle
        case .highlight: kind = .highlight
        case .spotlight: kind = .spotlight
        case .blackout: kind = .blackout
        case .ellipse: kind = .ellipse
        case .blur: kind = .blur
        case .pixelate: kind = .pixelate
        case .number:
            kind = .number
            if result.counterSettings == nil {
                result.counterSettings = drawingCounterSettings
                result.recountCounters()
            }
            text = String(result.layers.lazy.filter { $0.kind == .number }.count + 1)
            start = b
            end = b
        }
        if !kind.hasEndpoints, !kind.isFreehand, kind != .number {
            let rect = rectangle(start, end)
            guard rect.width >= 1, rect.height >= 1 else { return result }
        }
        if kind == .spotlight { result.spotlightOpacity = committedSpotlightOpacity }
        let markColor: ImageAnnotationColor = kind == .blackout || kind == .spotlight ? .black : color
        let width = kind.isRedaction ? drawingRedactionStrength / kind.redactionStrengthScale : line
        result.layers.append(.init(kind: kind, start: start, end: end, color: markColor, strokeWidth: width,
                                   text: text, via: intermediate, arrowDirection: kind == .arrow ? drawingArrowDirection : nil,
                                   spotlightShape: kind == .spotlight ? drawingSpotlightShape : nil))
        return result
    }

    func commitGesture(from first: CGPoint, to last: CGPoint, via: [CGPoint] = [], constrained: Bool = false) {
        guard canMutate, isEditing else { return }
        if tool == .text {
            editSelectedText(at: first)
            if textEdit == nil {
                let line = ImageAnnotationDrawing.textSize("M", fontSize: drawingFontSize,
                                                           within: size, style: drawingTextStyle)
                textEdit = .init(id: nil, point: clamped(CGPoint(x: first.x, y: first.y + line.height / 2)), text: "")
            }
        } else {
            let previousLayerCount = state.layers.count
            replace(with: proposedGesture(from: first, to: last, via: via, constrained: constrained))
            if tool.redactionKind != nil, state.layers.count > previousLayerCount, let layer = state.layers.last {
                selection = [layer.id]
            }
        }
    }

    func editSelectedText(at point: CGPoint) {
        guard canMutate, isEditing, let layer = state.layers.last(where: { $0.kind == .text && $0.hit(point, tolerance: 0) }) else { return }
        selection = [layer.id]
        textEdit = .init(id: layer.id, point: CGPoint(x: layer.bounds.minX, y: layer.bounds.maxY), text: layer.text)
    }

    func commitText() {
        guard canMutate, isEditing, let edit = textEdit else { return }
        let text = edit.text
        guard !text.isEmpty, text.utf16.count <= ImageAnnotationState.maximumTextUnits,
              !text.utf16.contains(0) else {
            textError = String(localized: "Enter valid annotation text (up to 4096 UTF-16 code units).", table: "Editor")
            return
        }
        var result = state
        let index = edit.id.flatMap { id in result.layers.firstIndex { $0.id == id } }
        guard index != nil || result.layers.count < ImageAnnotationState.maximumLayers else { return }
        let existing = index.map { result.layers[$0] }
        let size = existing?.fontSize ?? drawingFontSize
        guard let layer = fittedText(text, anchor: edit.point, fontSize: size, color: existing?.color ?? color,
                                     style: existing.map { $0.textStyle ?? .plain } ?? drawingTextStyle, id: existing?.id ?? UUID()) else {
            textError = String(localized: "The annotation text does not fit on this image.", table: "Editor")
            return
        }
        if let index { result.layers[index] = layer }
        else { result.layers.append(layer) }
        replace(with: result)
        selection = [layer.id]
        cancelText()
    }

    struct TextDraftLayout {
        let rect: CGRect
        let fontSize: CGFloat
        let color: ImageAnnotationColor
        let style: ImageAnnotationTextStyle
    }

    var textDraftLayout: TextDraftLayout? {
        guard let edit = textEdit else { return nil }
        let existing = edit.id.flatMap { id in state.layers.first { $0.id == id } }
        let fontSize = existing?.fontSize ?? drawingFontSize
        let style = existing.map { $0.textStyle ?? .plain } ?? drawingTextStyle
        // Reserve a place for the first character; thereafter the measured text sets the width.
        let sample = edit.text.isEmpty ? "MMMM" : String(edit.text.prefix(ImageAnnotationState.maximumTextUnits))
        let rect = textRect(sample, anchor: edit.point, fontSize: fontSize, style: style)
        return .init(rect: rect.intersection(imageBounds), fontSize: fontSize,
                     color: existing?.color ?? color, style: style)
    }

    private func textRect(_ text: String, anchor: CGPoint, fontSize: CGFloat, style: ImageAnnotationTextStyle) -> CGRect {
        let maximum = CGSize(width: min(size.width, max(80, fontSize * 12)), height: size.height)
        let measured = ImageAnnotationDrawing.textSize(text, fontSize: fontSize, within: maximum, style: style)
        let x = min(size.width - measured.width, max(0, anchor.x))
        let y = max(0, anchor.y - measured.height)
        return CGRect(origin: CGPoint(x: x, y: y), size: measured)
    }

    private func fittedText(_ text: String, anchor: CGPoint, fontSize: CGFloat, color: ImageAnnotationColor,
                            style: ImageAnnotationTextStyle, id: UUID) -> ImageAnnotationLayer? {
        let rect = textRect(text, anchor: anchor, fontSize: fontSize, style: style)
        guard rect.height <= size.height else { return nil }
        return ImageAnnotationLayer(id: id, kind: .text, start: rect.origin,
            end: CGPoint(x: rect.maxX, y: rect.maxY),
            color: color, strokeWidth: fontSize / 5, text: text, textStyle: style == .plain ? nil : style)
    }

    private func updateSelection(_ update: (inout ImageAnnotationLayer) -> Void) {
        guard canMutate, isEditing, !selection.isEmpty else { return }
        var next = state
        for index in next.layers.indices where selection.contains(next.layers[index].id) {
            update(&next.layers[index])
        }
        replace(with: next)
    }

    func moveSelection(by delta: CGPoint) {
        guard canMutate, isEditing else { return }
        replace(with: movedSelection(by: delta))
    }

    func duplicateSelection() {
        guard canMutate, isEditing, !selection.isEmpty else { return }
        let layers = state.layers.filter { selection.contains($0.id) }
        guard state.layers.count + layers.count <= ImageAnnotationState.maximumLayers,
              state.strokePointCount + layers.reduce(0, { $0 + $1.strokePointCount }) <= ImageAnnotationState.maximumStrokePoints
        else { return }
        let bounds = layers.reduce(CGRect.null) { $0.union($1.placementBounds) }
        let dx: CGFloat = bounds.maxX + 12 <= size.width ? 12 : -min(12, bounds.minX)
        let dy: CGFloat = bounds.minY >= 12 ? -12 : min(12, size.height - bounds.maxY)
        var next = state
        let copies = layers.map { $0.duplicated(x: dx, y: dy) }
        next.layers.append(contentsOf: copies)
        if copies.contains(where: { $0.kind == .number }) { next.recountCounters() }
        replace(with: next)
        selection = Set(copies.map(\.id))
    }

    // A selected rectangular layer and crop use the same native-sized handles.
    // Arrows retain independent tail and head instead of resizing an invisible box.
    enum Grip {
        case rectangle(ImageCropDrag)
        case endpoint(UUID, start: Bool)
        case curve(UUID)
    }

    func grip(at point: CGPoint, tolerance: CGFloat) -> Grip? {
        guard let layer = selectedLayer, layer.kind != .freehandHighlighter else { return nil }
        if layer.kind.hasEndpoints {
            let startDistance = hypot(point.x - layer.start.x, point.y - layer.start.y)
            let endDistance = hypot(point.x - layer.end.x, point.y - layer.end.y)
            let nearestEnd = min(startDistance, endDistance)
            if layer.kind.isArrow {
                let middle = layer.arrowCurvePoint
                let distance = hypot(point.x - middle.x, point.y - middle.y)
                if distance <= tolerance, distance < nearestEnd { return .curve(layer.id) }
            }
            guard nearestEnd <= tolerance else { return nil }
            return .endpoint(layer.id, start: startDistance <= endDistance)
        }
        guard layer.bounds.width >= 1, layer.bounds.height >= 1 else { return nil }
        let drag = ImageCropDrag(start: point, rect: layer.bounds, bounds: imageBounds, tolerance: tolerance,
                                 cornersOnly: layer.kind.hasRoundCornerGrips)
        if case .resize = drag.target { return .rectangle(drag) }
        return nil
    }

    func movedGrip(_ grip: Grip, to point: CGPoint, constrained: Bool,
                   straightSnap: CGFloat = 0) -> ImageAnnotationState {
        var next = state
        guard let layer = selectedLayer, let index = next.layers.firstIndex(where: { $0.id == layer.id }) else {
            return next
        }
        switch grip {
        case .endpoint(let id, let start):
            guard id == layer.id else { return next }
            let other = start ? layer.end : layer.start
            var target = clamped(point)
            if constrained { target = constrainedDirection(from: other, to: target) }
            guard hypot(target.x - other.x, target.y - other.y) >= 1 else { return next }
            if target == (start ? layer.start : layer.end) { return next }
            if start { next.layers[index].start = target }
            else { next.layers[index].end = target }
            if layer.kind.isArrow {
                let midpoint = next.layers[index].arrowCurvePoint
                let reachable = clamped(midpoint)
                if reachable != midpoint {
                    if layer.kind == .curvedArrow {
                        // This legacy curve derives its bend from its endpoints.
                        next.layers[index].updateArrow(direction: layer.effectiveArrowDirection, midpoint: reachable)
                    } else {
                        next.layers[index].updateArrowCurvePoint(reachable)
                    }
                }
            }
        case .curve(let id):
            guard id == layer.id, layer.kind.isArrow else { return next }
            var target = clamped(point)
            let dx = layer.end.x - layer.start.x, dy = layer.end.y - layer.start.y
            let chordLength = hypot(dx, dy)
            guard chordLength >= 1 else { return next }
            let x = target.x - layer.start.x, y = target.y - layer.start.y
            let along = (x * dx + y * dy) / chordLength
            // A pointer cannot land exactly on an arbitrary subpixel chord.
            if (0...chordLength).contains(along), abs(x * dy - y * dx) <= straightSnap * chordLength {
                target = layer.arrowChordMidpoint
            }
            guard target != layer.arrowCurvePoint else { return next }
            next.layers[index].updateArrow(direction: layer.effectiveArrowDirection, midpoint: target)
        case .rectangle(let drag):
            guard drag.rect == layer.bounds else { return next }
            let ratio = constrained ? layer.bounds.width / layer.bounds.height : nil
            guard let rect = drag.proposed(at: point, in: imageBounds, ratio: ratio, snap: 0) else { return next }
            next.layers[index].mapPoints(from: layer.bounds, to: rect)
        }
        return next
    }

    func commitGrip(_ grip: Grip, to point: CGPoint, constrained: Bool, straightSnap: CGFloat = 0) {
        guard canMutate, isEditing else { return }
        replace(with: movedGrip(grip, to: point, constrained: constrained, straightSnap: straightSnap))
    }

    func removeSelection() {
        guard canMutate, isEditing, !selection.isEmpty else { return }
        var result = state
        result.layers.removeAll { selection.contains($0.id) }
        result.recountCounters()
        replace(with: result)
    }

    func updateCrop(_ rect: CGRect) {
        guard canMutate, cropDraft != nil, rect.width >= 1, rect.height >= 1,
              imageBounds.contains(rect) else { return }
        cropDraft = rect
    }

    func setCropRatio(_ choice: ImageCropRatio) {
        guard canMutate, let cropDraft else { return }
        cropRatio = choice
        guard let ratio = choice.value(in: size) else { return }
        let width = min(cropDraft.width, cropDraft.height * ratio)
        let height = width / ratio
        updateCrop(CGRect(x: cropDraft.midX - width / 2, y: cropDraft.midY - height / 2,
                          width: width, height: height).integral.intersection(imageBounds))
    }

    func applyCrop() {
        guard canMutate, let cropDraft else { return }
        var result = state
        result.crop = cropDraft == imageBounds ? nil : cropDraft
        replace(with: result)
        tool = .select
    }

    func cancelCrop() { if cropDraft != nil { tool = .select } }

    func resetCrop() {
        guard canMutate, isEditing else { return }
        if cropDraft != nil {
            cropRatio = .free
            updateCrop(imageBounds)
        } else {
            var result = state
            result.crop = nil
            replace(with: result)
        }
    }

    private func replace(with value: ImageAnnotationState) {
        guard canMutate, state != value, (try? value.validated(in: size)) != nil else { return }
        let previous = state
        let grouping = !undoManager.isUndoing && !undoManager.isRedoing
        if grouping { undoManager.beginUndoGrouping() }
        undoManager.registerUndo(withTarget: self) { target in
            MainActor.assumeIsolated { target.replace(with: previous) }
        }
        state = value
        selection.formIntersection(Set(state.layers.map(\.id)))
        if grouping { undoManager.endUndoGrouping() }
        onChange?()
    }

    private func constrainedDirection(from start: CGPoint, to end: CGPoint) -> CGPoint {
        let dx = end.x - start.x, dy = end.y - start.y
        let angle = (atan2(dy, dx) / (.pi / 4)).rounded() * (.pi / 4)
        let x = cos(angle), y = sin(angle)
        let horizontal = abs(x) < 0.0001 ? CGFloat.infinity : (x < 0 ? start.x : size.width - start.x) / abs(x)
        let vertical = abs(y) < 0.0001 ? CGFloat.infinity : (y < 0 ? start.y : size.height - start.y) / abs(y)
        let length = min(hypot(dx, dy), horizontal, vertical)
        return clamped(CGPoint(x: start.x + x * length, y: start.y + y * length))
    }

    private func clamped(_ point: CGPoint) -> CGPoint {
        CGPoint(x: min(size.width, max(0, point.x)), y: min(size.height, max(0, point.y)))
    }

    private func rectangle(_ a: CGPoint, _ b: CGPoint) -> CGRect {
        CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(b.x - a.x), height: abs(b.y - a.y))
    }
}
