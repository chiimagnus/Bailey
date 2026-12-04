import AppKit
import CoreGraphics
import CoreImage
import CoreText
import Foundation
import ImageIO
import UniformTypeIdentifiers
import Vision

nonisolated enum ImageAnnotationHighlightTargets {
    @concurrent static func recognize(_ image: CGImage, size: CGSize) async throws -> [CGRect] {
        var request = RecognizeTextRequest()
        request.recognitionLevel = .fast
        request.automaticallyDetectsLanguage = true
        let observations = try await request.perform(on: image)
        try Task.checkCancellation()
        return observations.prefix(512).compactMap { observation in
            // Fast recognition reports 0.5 for correctly recognized text as well.
            guard observation.confidence >= 0.5,
                  let candidate = observation.topCandidates(1).first,
                  !candidate.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            let points = [observation.topLeft, observation.topRight, observation.bottomLeft, observation.bottomRight]
            let xs = points.map(\.x), ys = points.map(\.y)
            guard let minX = xs.min(), let maxX = xs.max(), let minY = ys.min(), let maxY = ys.max() else {
                return nil
            }
            let rectangle = CGRect(x: minX * size.width, y: minY * size.height,
                width: (maxX - minX) * size.width, height: (maxY - minY) * size.height)
            guard rectangle.width > rectangle.height,
                  abs(observation.topLeft.y - observation.topRight.y) * size.height < rectangle.height / 2 else {
                return nil
            }
            return rectangle
        }
    }

    static func frame(from start: CGPoint, to end: CGPoint, in bounds: CGRect, targets: [CGRect]) -> CGRect? {
        let rows = targets.filter { line in
            let expanded = line.insetBy(dx: -line.height * 0.3, dy: -line.height * 0.35)
            return expanded.contains(start) && abs(start.y - end.y) <= line.height * 0.75
        }
        guard let line = rows.min(by: { abs($0.midY - start.y) < abs($1.midY - start.y) }) else { return nil }
        let width = abs(start.x - end.x)
        if width < line.height * 0.18 {
            return line.insetBy(dx: -2, dy: -2).integral.intersection(bounds)
        }
        let selected = CGRect(x: min(start.x, end.x), y: line.minY - 2,
                              width: width, height: line.height + 4)
        let region = selected.intersection(line.insetBy(dx: -2, dy: -2)).integral.intersection(bounds)
        return region.width >= 1 && region.height >= 1 ? region : nil
    }
}

nonisolated enum ImageAnnotationDrawing {
    private static let filterContext = CIContext(options: [.cacheIntermediates: false])

    enum Format: String, CaseIterable, Sendable {
        case png, jpeg
        var type: UTType { self == .png ? .png : .jpeg }
        var fileExtension: String { self == .png ? "png" : "jpg" }
    }

    enum ColorSpace: String, CaseIterable, Sendable {
        case sRGB, displayP3
        var value: CGColorSpace? { CGColorSpace(name: self == .sRGB ? CGColorSpace.sRGB : CGColorSpace.displayP3) }
    }

    enum Background: String, CaseIterable, Sendable {
        case transparent, white, black
    }

    struct Options: Sendable {
        let width: Int
        let height: Int
        var format: Format = .png
        var colorSpace: ColorSpace = .sRGB
        var background: Background = .transparent
        var dpi: Double = 72
        var quality: Double = 0.9

        var isValid: Bool {
            width > 0 && height > 0 && width <= 32_768 && height <= 32_768 &&
                width <= RasterPreview.pixelLimit / height &&
                dpi.isFinite && (1...1_200).contains(dpi) &&
                quality.isFinite && (0...1).contains(quality) &&
                (format != .jpeg || background != .transparent)
        }
    }

    static func drawVector(_ layer: ImageAnnotationLayer, bounds: CGRect, in context: CGContext,
                           counterSettings: ImageAnnotationCounterSettings? = nil) {
        guard !layer.kind.filtersPixels else { return }
        context.saveGState()
        defer { context.restoreGState() }
        context.setStrokeColor(layer.color.cgColor)
        context.setFillColor(layer.color.cgColor)
        context.setLineWidth(layer.strokeWidth)
        context.setLineCap(.round)
        context.setLineJoin(.round)
        switch layer.kind {
        case .pen:
            if layer.start == layer.end, !layer.via.contains(where: { $0 != layer.start }) {
                let radius = layer.strokeWidth / 2
                context.fillEllipse(in: CGRect(x: layer.start.x - radius, y: layer.start.y - radius,
                                               width: layer.strokeWidth, height: layer.strokeWidth))
            } else {
                context.move(to: layer.start)
                for point in layer.via { context.addLine(to: point) }
                context.addLine(to: layer.end)
                context.strokePath()
            }
        case .freehandHighlighter:
            guard layer.hitBounds.intersects(context.boundingBoxOfClipPath),
                  let path = layer.highlighterInkPath else { return }
            context.setBlendMode(.multiply)
            context.setAlpha(0.30)
            context.addPath(path)
            context.fillPath()
        case .line:
            context.move(to: layer.start)
            context.addLine(to: layer.end)
            context.strokePath()
        case .arrow, .openArrow, .doubleArrow, .curvedArrow:
            if let path = layer.nativeArrowPath {
                context.addPath(path)
                context.fillPath()
                break
            }
            let control = layer.kind == .curvedArrow ? layer.curveControl : layer.start
            let endBase = arrowHead(at: layer.end, from: control,
                                   width: layer.strokeWidth, open: layer.kind == .openArrow, in: context)
            let startBase = layer.kind == .doubleArrow ?
                arrowHead(at: layer.start, from: layer.end, width: layer.strokeWidth, open: false, in: context) :
                layer.start
            context.move(to: startBase)
            if layer.kind == .curvedArrow {
                context.addQuadCurve(to: endBase, control: control)
            } else {
                context.addLine(to: layer.kind == .openArrow ? layer.end : endBase)
            }
            context.strokePath()
        case .rectangle:
            context.stroke(layer.bounds)
        case .filledRectangle:
            context.fill(layer.bounds)
        case .highlight:
            context.setBlendMode(.multiply)
            context.setAlpha(0.4)
            context.fill(layer.bounds)
        case .spotlight:
            context.setFillColor(CGColor(gray: 0, alpha: ImageAnnotationState.legacySpotlightOpacity))
            context.addRect(bounds)
            if let path = layer.spotlightPath { context.addPath(path) }
            context.fillPath(using: .evenOdd)
        case .blackout:
            context.setAllowsAntialiasing(false)
            context.setFillColor(CGColor(gray: 0, alpha: 1))
            context.fill(layer.bounds)
        case .ellipse:
            context.strokeEllipse(in: layer.bounds)
        case .text:
            let rect = layer.bounds
            let style = layer.textStyle ?? .plain
            let fill: CGColor?
            let foreground: CGColor
            switch style {
            case .darkLabel:
                fill = ImageAnnotationColor.black.cgColor
                foreground = ImageAnnotationColor.white.cgColor
            case .lightLabel:
                fill = ImageAnnotationColor.white.cgColor
                foreground = ImageAnnotationColor.black.cgColor
            case .colorLabel:
                fill = layer.color.cgColor
                foreground = (layer.color == .white || layer.color == .yellow ?
                    ImageAnnotationColor.black : .white).cgColor
            default:
                fill = nil
                foreground = layer.color.cgColor
            }
            if let fill {
                context.setFillColor(fill)
                context.addPath(CGPath(roundedRect: rect, cornerWidth: 4, cornerHeight: 4, transform: nil))
                context.fillPath()
            }
            let inset = style.inset(for: layer.fontSize)
            let textRect = rect.insetBy(dx: inset.width, dy: inset.height)
            guard !textRect.isEmpty else { return }
            let frame = CTFramesetterCreateFrame(
                CTFramesetterCreateWithAttributedString(attributed(layer.text, size: layer.fontSize,
                                                                   color: foreground, style: style)),
                CFRange(location: 0, length: 0), CGPath(rect: textRect, transform: nil), nil
            )
            if style == .box || style == .monoBox || style == .roundedBox {
                let isWhite = layer.color.cgColor == ImageAnnotationColor.white.cgColor
                let components = layer.color.cgColor.components!
                let background = isWhite ? ImageAnnotationColor.black.cgColor :
                    (style == .monoBox ? ImageAnnotationColor.white.cgColor :
                        CGColor(srgbRed: 0.94 + components[0] * 0.06, green: 0.94 + components[1] * 0.06,
                                blue: 0.94 + components[2] * 0.06, alpha: 1))
                context.saveGState()
                context.setFillColor(background)
                context.setShadow(offset: CGSize(width: 0, height: -2), blur: 4, color: CGColor(gray: 0, alpha: 0.18))
                if style == .roundedBox {
                    context.addPath(CGPath(roundedRect: rect, cornerWidth: rect.height / 2,
                                           cornerHeight: rect.height / 2, transform: nil))
                } else {
                    let lines = CTFrameGetLines(frame) as! [CTLine]
                    var origins = [CGPoint](repeating: .zero, count: lines.count)
                    if !lines.isEmpty { CTFrameGetLineOrigins(frame, CFRange(location: 0, length: 0), &origins) }
                    for (line, origin) in zip(lines, origins) {
                        var ascent: CGFloat = 0, descent: CGFloat = 0
                        let width = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, nil))
                        let lineRect = CGRect(x: textRect.minX + origin.x - 5,
                            y: textRect.minY + origin.y - descent - 1, width: width + 10, height: ascent + descent + 2)
                        context.addPath(CGPath(roundedRect: lineRect, cornerWidth: style == .box ? 3 : 0,
                                               cornerHeight: style == .box ? 3 : 0, transform: nil))
                    }
                }
                context.fillPath()
                context.restoreGState()
            }
            context.clip(to: rect)
            context.textMatrix = .identity
            CTFrameDraw(frame, context)
            if style == .outline {
                let fill = CTFramesetterCreateFrame(
                    CTFramesetterCreateWithAttributedString(attributed(layer.text, size: layer.fontSize,
                                                                       color: foreground, style: .standard)),
                    CFRange(location: 0, length: 0), CGPath(rect: textRect, transform: nil), nil)
                CTFrameDraw(fill, context)
            }
        case .number:
            let foreground = layer.color == .white ? ImageAnnotationColor.black.cgColor : ImageAnnotationColor.white.cgColor
            if let counterSettings {
                guard let badge = counterBadge(layer, settings: counterSettings, color: foreground) else { break }
                context.saveGState()
                context.setShadow(offset: CGSize(width: 0, height: -2), blur: 4, color: CGColor(gray: 0, alpha: 0.2))
                context.addPath(badge.path())
                context.fillPath()
                context.restoreGState()
                context.textMatrix = .identity
                let ink = CTLineGetBoundsWithOptions(badge.line, .useGlyphPathBounds)
                context.textPosition = CGPoint(x: badge.rect.midX - ink.midX, y: badge.rect.midY - ink.midY)
                CTLineDraw(badge.line, context)
                break
            }
            let rect = layer.bounds
            context.fillEllipse(in: rect)
            let line = CTLineCreateWithAttributedString(attributed(layer.text, size: rect.height * 0.52, color: foreground))
            var ascent: CGFloat = 0, descent: CGFloat = 0
            let width = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, nil))
            context.textMatrix = .identity
            context.textPosition = CGPoint(x: rect.midX - width / 2, y: rect.midY - (ascent - descent) / 2)
            CTLineDraw(line, context)
        case .blur, .pixelate: break
        }
    }

    private struct CounterBadge {
        let rect: CGRect
        let line: CTLine

        func path(padding: CGFloat = 0) -> CGPath {
            let bounds = rect.insetBy(dx: -max(0, padding), dy: -max(0, padding))
            return CGPath(roundedRect: bounds, cornerWidth: bounds.height / 2,
                          cornerHeight: bounds.height / 2, transform: nil)
        }
    }

    private static func counterBadge(_ layer: ImageAnnotationLayer, settings: ImageAnnotationCounterSettings,
                                     color: CGColor) -> CounterBadge? {
        guard layer.kind == .number, let ordinal = Int(layer.text), ordinal > 0,
              ordinal <= ImageAnnotationState.maximumLayers else { return nil }
        let title = settings.label(for: ordinal)
        let fontSize = CGFloat(settings.size.rawValue)
        let line = CTLineCreateWithAttributedString(attributed(title, size: fontSize, color: color, style: .standard))
        let diameter = settings.size.diameter
        let width = title.count == 1 ? diameter :
            max(diameter, ceil(CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil)) + fontSize * 0.8))
        let rect = CGRect(x: layer.start.x - width / 2, y: layer.start.y - diameter / 2,
                          width: width, height: diameter)
        return CounterBadge(rect: rect, line: line)
    }

    static func counterPath(_ layer: ImageAnnotationLayer, settings: ImageAnnotationCounterSettings,
                            padding: CGFloat = 0) -> CGPath? {
        counterBadge(layer, settings: settings, color: ImageAnnotationColor.black.cgColor)?.path(padding: padding)
    }

    private static func arrowHead(at tip: CGPoint, from previous: CGPoint, width: CGFloat,
                                  open: Bool, in context: CGContext) -> CGPoint {
        let dx = tip.x - previous.x, dy = tip.y - previous.y
        let length = hypot(dx, dy)
        guard length > 0 else { return tip }
        let head = min(length * 0.45, max(8, width * 4))
        let base = CGPoint(x: tip.x - dx / length * head, y: tip.y - dy / length * head)
        let half = head * 0.42
        context.move(to: CGPoint(x: base.x - dy / length * half, y: base.y + dx / length * half))
        context.addLine(to: tip)
        context.addLine(to: CGPoint(x: base.x + dy / length * half, y: base.y - dx / length * half))
        if open { context.strokePath() }
        else {
            context.closePath()
            context.fillPath()
        }
        return base
    }

    static func textSize(_ text: String, fontSize: CGFloat, within maximum: CGSize,
                         style: ImageAnnotationTextStyle = .plain) -> CGSize {
        let frame = CTFramesetterCreateWithAttributedString(
            attributed(text, size: fontSize, color: ImageAnnotationColor.black.cgColor, style: style)
        )
        let inset = style.inset(for: fontSize)
        let fitted = CTFramesetterSuggestFrameSizeWithConstraints(frame, CFRange(location: 0, length: 0), nil,
            CGSize(width: max(1, maximum.width - inset.width * 2), height: .greatestFiniteMagnitude), nil)
        return CGSize(width: min(maximum.width, max(1, ceil(fitted.width) + 2 + inset.width * 2)),
                      height: max(1, ceil(fitted.height) + 2 + inset.height * 2))
    }

    private static func attributed(_ text: String, size: CGFloat, color: CGColor,
                                   style: ImageAnnotationTextStyle = .plain) -> CFAttributedString {
        let font: CTFont
        switch style {
        case .standard, .outline, .box:
            font = NSFont.boldSystemFont(ofSize: size) as CTFont
        case .rounded, .roundedBox:
            let base = NSFont.boldSystemFont(ofSize: size)
            let descriptor = base.fontDescriptor.withDesign(.rounded) ?? base.fontDescriptor
            font = (NSFont(descriptor: descriptor, size: size) ?? base) as CTFont
        case .mono, .monoBox:
            font = NSFont.monospacedSystemFont(ofSize: size, weight: .bold) as CTFont
        case .bold:
            font = CTFontCreateWithName("HelveticaNeue-Bold" as CFString, size, nil)
        case .monospaced:
            font = CTFontCreateWithName("Menlo-Regular" as CFString, size, nil)
        default:
            font = CTFontCreateWithName("HelveticaNeue" as CFString, size, nil)
        }
        var attributes: [NSAttributedString.Key: Any] = [
            .init(kCTFontAttributeName as String): font,
            .init(kCTForegroundColorAttributeName as String): color,
        ]
        if style == .outline {
            attributes[.init(kCTStrokeWidthAttributeName as String)] = 12
            attributes[.init(kCTStrokeColorAttributeName as String)] = color == ImageAnnotationColor.white.cgColor ?
                ImageAnnotationColor.black.cgColor : ImageAnnotationColor.white.cgColor
        } else if style == .outlined {
            attributes[.init(kCTStrokeWidthAttributeName as String)] = -2
            attributes[.init(kCTStrokeColorAttributeName as String)] = CGColor(gray: 0, alpha: 1)
        }
        return NSAttributedString(string: text, attributes: attributes)
    }

    /// Temporary filter outlines are not exported. Until actual composited
    /// pixels arrive, obscure the affected region rather than show raw pixels
    /// as though a redaction had already been rendered.
    static func drawPending(_ state: ImageAnnotationState, bounds: CGRect, in context: CGContext,
                            after publishedLayers: Int = 0) {
        if publishedLayers == 0 { drawSpotlights(state, bounds: bounds, in: context) }
        for layer in state.layers.dropFirst(publishedLayers) {
            if layer.kind.filtersPixels {
                context.saveGState()
                context.setFillColor(CGColor(gray: 0.35, alpha: 1))
                context.fill(layer.bounds)
                context.restoreGState()
            } else if layer.kind != .blackout && (layer.kind != .spotlight || state.spotlightOpacity == nil) {
                drawVector(layer, bounds: bounds, in: context, counterSettings: state.counterSettings)
            }
        }
        drawBlackouts(state, bounds: bounds, in: context)
    }

    private static func drawSpotlights(_ state: ImageAnnotationState, bounds: CGRect, in context: CGContext) {
        guard let opacity = state.spotlightOpacity else { return }
        let visible = bounds.intersection(context.boundingBoxOfClipPath)
        guard !visible.isEmpty else { return }
        let holes = CGMutablePath()
        var hasSpotlights = false
        for layer in state.layers where layer.kind == .spotlight {
            hasSpotlights = true
            if layer.bounds.intersects(visible), let path = layer.spotlightPath { holes.addPath(path) }
        }
        guard hasSpotlights else { return }
        let outer = CGPath(rect: visible, transform: nil)
        context.saveGState()
        context.setFillColor(CGColor(gray: 0, alpha: opacity))
        context.addPath(holes.isEmpty ? outer : outer.subtracting(holes))
        context.fillPath()
        context.restoreGState()
    }

    private static func drawBlackouts(_ state: ImageAnnotationState, bounds: CGRect, in context: CGContext) {
        for layer in state.layers where layer.kind == .blackout {
            drawVector(layer, bounds: bounds, in: context)
        }
    }

    static func drawGuides(_ state: ImageAnnotationState, selection: Set<UUID>, editing: Bool,
                           magnification: CGFloat, accent: CGColor, in context: CGContext) {
        context.saveGState()
        defer { context.restoreGState() }
        guard editing else { return }
        let width = 1 / max(0.05, magnification)
        context.setStrokeColor(accent)
        context.setLineWidth(width)
        context.setLineDash(phase: 0, lengths: [4 * width, 3 * width])
        for layer in state.layers where selection.contains(layer.id) {
            let counter = state.counterSettings.flatMap { counterPath(layer, settings: $0) }
            let path = layer.nativeArrowPath ?? layer.spotlightPath ?? counter ?? layer.highlighterInkPath?.normalized()
            if let path {
                context.setLineDash(phase: 0, lengths: [])
                context.addPath(path)
                context.strokePath()
            } else if layer.kind.isRedaction {
                context.setLineDash(phase: 0, lengths: [])
                context.stroke(layer.bounds)
            } else {
                context.setLineDash(phase: 0, lengths: [4 * width, 3 * width])
                context.stroke(layer.hitBounds.insetBy(dx: -width * 2, dy: -width * 2))
            }
        }
        if selection.count == 1, let layer = state.layers.first(where: { selection.contains($0.id) }),
           layer.kind != .freehandHighlighter {
            let points = layer.kind.hasEndpoints ?
                [layer.start, layer.end] + (layer.arrowStyle == .curved ? [layer.arrowCurvePoint] : []) :
                (layer.bounds.width >= 1 && layer.bounds.height >= 1 ?
                    ImageCropDrag.handles(in: layer.bounds, cornersOnly: layer.kind.hasRoundCornerGrips).map(\.point) : [])
            drawGrips(points, unit: width, stroke: accent, context: context,
                      circular: layer.arrowStyle != nil || layer.kind.hasRoundCornerGrips)
        }
    }

    static func drawCrop(_ crop: CGRect, in bounds: CGRect, magnification: CGFloat, context: CGContext) {
        let unit = 1 / magnification
        context.saveGState()
        defer { context.restoreGState() }
        context.setFillColor(CGColor(gray: 0, alpha: 0.48))
        context.addRects([bounds, crop])
        context.fillPath(using: .evenOdd)

        context.setStrokeColor(CGColor(gray: 1, alpha: 0.55))
        context.setLineWidth(unit)
        context.stroke(crop.insetBy(dx: unit / 2, dy: unit / 2))
        for fraction: CGFloat in [1 / 3, 2 / 3] {
            let x = crop.minX + fraction * crop.width, y = crop.minY + fraction * crop.height
            context.move(to: CGPoint(x: x, y: crop.minY))
            context.addLine(to: CGPoint(x: x, y: crop.maxY))
            context.move(to: CGPoint(x: crop.minX, y: y))
            context.addLine(to: CGPoint(x: crop.maxX, y: y))
        }
        context.strokePath()
        drawGrips(ImageCropDrag.handles(in: crop).map(\.point), unit: unit,
                  stroke: CGColor(gray: 0, alpha: 0.65), context: context)
    }

    private static func drawGrips(_ points: [CGPoint], unit: CGFloat, stroke: CGColor, context: CGContext,
                                  circular: Bool = false) {
        context.setLineDash(phase: 0, lengths: [])
        context.setStrokeColor(circular ? CGColor(gray: 1, alpha: 1) : stroke)
        context.setFillColor(circular ? stroke : CGColor(gray: 1, alpha: 1))
        for point in points {
            let grip = CGRect(x: point.x - 3 * unit, y: point.y - 3 * unit, width: 6 * unit, height: 6 * unit)
            if circular {
                context.fillEllipse(in: grip)
                context.strokeEllipse(in: grip)
            } else {
                context.fill(grip)
                context.stroke(grip)
            }
        }
    }

    /// Both the onscreen filtered patch and the flat export use this renderer.
    /// The input patch uses the original image coordinate system, including EXIF.
    @concurrent static func preview(_ state: ImageAnnotationState, poster: RasterDetail.Patch,
                                    detail: RasterDetail.Patch?, region: CGRect,
                                    scale requestedScale: CGFloat, original: RasterDetail? = nil) async throws -> RasterDetail.Patch {
        try Task.checkCancellation()
        let region = region.intersection(poster.rect)
        guard !region.isEmpty, requestedScale.isFinite, requestedScale > 0 else {
            throw CocoaError(.fileReadCorruptFile)
        }
        var scale = min(requestedScale, 32_768 / region.width, 32_768 / region.height,
                        sqrt(CGFloat(RasterPreview.pixelLimit) / (region.width * region.height)))
        var transform = CGAffineTransform(scaleX: scale, y: scale)
        var pixels = region.applying(transform).integral
        if pixels.width > 32_768 || pixels.height > 32_768
            || pixels.width * pixels.height > CGFloat(RasterPreview.pixelLimit) {
            // Alignment can add less than two pixels to each dimension.
            // Solve (w*s+2)*(h*s+2) <= the pixel budget only when needed.
            let w = region.width, h = region.height
            let limit = CGFloat(RasterPreview.pixelLimit)
            scale = min(scale, 32_766 / w, 32_766 / h,
                        (limit - 4) / (w + h + sqrt((w - h) * (w - h) + limit * w * h)))
            transform = CGAffineTransform(scaleX: scale, y: scale)
            pixels = region.applying(transform).integral
        }
        let space = renderingSpace(of: poster.image)
        let layout = try RenderLayout(state, bounds: poster.rect, pixels: pixels,
                                      content: pixels.intersection(poster.rect.applying(transform)),
                                      transform: transform)
        let exactDetail: RasterDetail.Patch?
        if let original, detail?.rect.contains(layout.sourceRegion) != true {
            exactDetail = try await original.render(layout.sourceRegion)
        } else {
            exactDetail = detail
        }
        let image = try render(state, poster: poster, detail: exactDetail, layout: layout,
                               space: space, background: .transparent)
        return .init(image: image, rect: pixels.applying(transform.inverted()))
    }

    private static func renderingSpace(of image: CGImage) -> CGColorSpace {
        if let space = image.colorSpace, space.model == .rgb, space.supportsOutput { return space }
        return CGColorSpace(name: CGColorSpace.sRGB)!
    }

    @concurrent static func export(_ state: ImageAnnotationState, source: RasterDetail, options: Options) async throws -> Data {
        try Task.checkCancellation()
        guard options.isValid, let space = options.colorSpace.value else { throw WorkspaceError.tooLarge }
        let bounds = source.bounds
        _ = try state.validated(in: bounds.size)
        let region = state.crop ?? bounds
        let layout = try RenderLayout(state, bounds: bounds, region: region,
                                      width: options.width, height: options.height)
        let patch = try await source.render(layout.sourceRegion)
        try Task.checkCancellation()
        let workingSpace = renderingSpace(of: patch.image)
        var image = try render(state, poster: patch, detail: nil, layout: layout,
                               space: workingSpace, background: options.background)
        if workingSpace != space {
            image = try renderedImage(CIImage(cgImage: image),
                area: CGRect(x: 0, y: 0, width: image.width, height: image.height), space: space)
        }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, options.format.type.identifier as CFString, 1, nil)
        else { throw CocoaError(.fileWriteUnknown) }
        var properties: [CFString: Any] = [
            kCGImagePropertyOrientation: 1,
            kCGImagePropertyDPIWidth: options.dpi,
            kCGImagePropertyDPIHeight: options.dpi,
        ]
        if options.format == .jpeg {
            properties[kCGImageDestinationLossyCompressionQuality] = options.quality
        }
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw CocoaError(.fileWriteUnknown) }
        try Task.checkCancellation()
        return data as Data
    }

    /// Keep the output pixel grid anchored to the original image. A crop
    /// changes the output rectangle, not the phase of pixelation or blur.
    private struct RenderLayout {
        let pixels: CGRect
        let content: CGRect
        let working: CGRect
        let transform: CGAffineTransform
        let imageBounds: CGRect
        let sourceRegion: CGRect
        let filterRegions: [FilterRegion?]

        init(_ state: ImageAnnotationState, bounds: CGRect, region: CGRect,
             width: Int, height: Int) throws {
            guard width > 0, height > 0, width <= RasterPreview.pixelLimit / height else {
                throw WorkspaceError.tooLarge
            }
            let sx = CGFloat(width) / region.width, sy = CGFloat(height) / region.height
            let xScale = min(sx, sy)
            let yScale = xScale
            let tx = (CGFloat(width) - region.width * xScale) / 2 - region.minX * xScale
            let ty = (CGFloat(height) - region.height * yScale) / 2 - region.minY * yScale
            let ox = floor(tx), oy = floor(ty)
            let transform = CGAffineTransform(a: xScale, b: 0, c: 0, d: yScale,
                                              tx: tx - ox, ty: ty - oy)
            let pixels = CGRect(x: -ox, y: -oy, width: CGFloat(width), height: CGFloat(height))
            let content = region.applying(transform).intersection(pixels)
            try self.init(state, bounds: bounds, pixels: pixels, content: content, transform: transform)
        }

        init(_ state: ImageAnnotationState, bounds: CGRect, pixels: CGRect, content: CGRect,
             transform: CGAffineTransform) throws {
            let sourceBounds = bounds.applying(transform)
            let sourcePixels = sourceBounds.integral
            var required = content.integral.intersection(pixels)
            var regions = [FilterRegion?](repeating: nil, count: state.layers.count)

            // Work backwards through the ordered filters. Each predecessor
            // must produce every pixel a successor can sample, including
            // pixels outside the visible or exported crop.
            if state.hasFilters {
                let domain = CIImage(color: .black).cropped(to: sourcePixels)
                let input = domain.clampedToExtent()
                for index in state.layers.indices.reversed() {
                    try Task.checkCancellation()
                    let layer = state.layers[index]
                    guard layer.kind.filtersPixels else { continue }
                    let affected = layer.bounds.applying(transform).integral
                        .intersection(required).intersection(sourcePixels)
                    guard !affected.isEmpty else { continue }
                    let evaluation = layer.kind == .pixelate
                        ? pixelationCells(covering: affected, layer: layer, transform: transform)
                            .intersection(sourcePixels)
                        : affected
                    regions[index] = FilterRegion(output: affected, evaluation: evaluation)
                    let filter = ImageAnnotationDrawing.filtered(input, layer: layer, transform: transform)
                    var roi = filter.regionOfInterest(for: domain, in: evaluation)
                    if layer.kind == .pixelate {
                        // Core Image may omit the sampled cell center from
                        // a partial-cell ROI. Evaluate whole cells; include
                        // their interpolation neighbors in the source demand.
                        roi = roi.union(evaluation.insetBy(dx: -1, dy: -1))
                    }
                    roi = roi.integral.intersection(sourcePixels)
                    if !roi.isEmpty { required = required.union(roi) }
                }
            }
            guard !required.isEmpty, required.width <= 32_768, required.height <= 32_768,
                  required.width * required.height <= CGFloat(RasterPreview.pixelLimit) else {
                throw WorkspaceError.tooLarge
            }
            self.pixels = pixels
            self.content = content
            self.working = required
            self.transform = transform
            self.imageBounds = bounds
            let input = CIImage(color: .black).cropped(to: bounds)
            let resampled = ImageAnnotationDrawing.resample(input, transform: transform)
            let sourceRegion = resampled.regionOfInterest(for: input, in: required)
                .integral.intersection(bounds)
            guard !sourceRegion.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
            self.sourceRegion = sourceRegion
            self.filterRegions = regions
        }
    }

    private struct FilterRegion {
        let output: CGRect
        let evaluation: CGRect
    }

    private static func pixelationCells(covering rect: CGRect, layer: ImageAnnotationLayer,
                                        transform: CGAffineTransform) -> CGRect {
        let size = pixelationScale(layer, transform: transform)
        let x = floor((rect.minX - transform.tx) / size) * size + transform.tx
        let y = floor((rect.minY - transform.ty) / size) * size + transform.ty
        let maxX = ceil((rect.maxX - transform.tx) / size) * size + transform.tx
        let maxY = ceil((rect.maxY - transform.ty) / size) * size + transform.ty
        return CGRect(x: x, y: y, width: maxX - x, height: maxY - y).integral
    }

    private static func pixelationScale(_ layer: ImageAnnotationLayer, transform: CGAffineTransform) -> CGFloat {
        max(1, layer.redactionStrength * transform.a)
    }

    private static func filtered(_ input: CIImage, layer: ImageAnnotationLayer,
                                 transform: CGAffineTransform) -> CIImage {
        if layer.kind == .blur {
            input.applyingFilter("CIGaussianBlur",
                parameters: [kCIInputRadiusKey: max(1, layer.redactionStrength * transform.a)])
        } else {
            input.applyingFilter("CIPixellate", parameters: [
                kCIInputScaleKey: pixelationScale(layer, transform: transform),
                kCIInputCenterKey: CIVector(x: transform.tx, y: transform.ty)])
        }
    }

    /// The raster sampler and its source-demand calculation must be the same
    /// operation. Core Graphics' implicit high-quality resampler may choose
    /// different samples for an already-cropped CGImage.
    private static func resample(_ image: CIImage, transform: CGAffineTransform) -> CIImage {
        let clamped = image.clampedToExtent()
        let scaled: CIImage
        if transform.a == 1 && transform.d == 1 {
            scaled = clamped
        } else {
            scaled = clamped.applyingFilter("CILanczosScaleTransform", parameters: [
                kCIInputScaleKey: transform.d,
                kCIInputAspectRatioKey: transform.a / transform.d
            ])
        }
        return scaled.transformed(by: CGAffineTransform(translationX: transform.tx, y: transform.ty))
    }

    private static func drawBase(_ patch: RasterDetail.Patch, in context: CGContext,
                                 layout: RenderLayout, space: CGColorSpace) throws {
        let transform = layout.transform
        // Native one-to-one copies preserve exact input samples and avoid a
        // second bitmap allocation when there is no resampling to perform.
        if transform == .identity,
           patch.rect.width == CGFloat(patch.image.width), patch.rect.height == CGFloat(patch.image.height) {
            context.draw(patch.image, in: patch.rect)
            return
        }
        let patchTransform = CGAffineTransform(scaleX: patch.rect.width / CGFloat(patch.image.width),
                                              y: patch.rect.height / CGFloat(patch.image.height))
        let input = CIImage(cgImage: patch.image).transformed(by: patchTransform)
            .transformed(by: CGAffineTransform(translationX: patch.rect.minX, y: patch.rect.minY))
        let area = layout.working.intersection(patch.rect.applying(transform).integral)
        guard !area.isEmpty else { return }
        let scaled = resample(input, transform: transform)
        let pixels = try renderedImage(scaled, area: area, space: space)
        context.saveGState()
        context.concatenate(transform.inverted())
        context.interpolationQuality = .none
        context.draw(pixels, in: area)
        context.restoreGState()
    }

    /// Materialize into an owned bitmap only after Core Image reports completion.
    /// createCGImage can return a transparent image after a GPU command-buffer
    /// failure; its optional result does not report the render task's error.
    static func renderedImage(_ image: CIImage, area: CGRect, space: CGColorSpace) throws -> CGImage {
        try Task.checkCancellation()
        let context = try bitmap(area, space: space, background: .transparent)
        guard let data = context.data else { throw CocoaError(.fileReadCorruptFile) }
        let destination = CIRenderDestination(bitmapData: data, width: context.width, height: context.height,
                                              bytesPerRow: context.bytesPerRow, format: .RGBA8)
        destination.colorSpace = space
        destination.alphaMode = .premultiplied
        destination.isFlipped = true
        let task = try filterContext.startTask(toRender: image, from: area, to: destination, at: .zero)
        _ = try task.waitUntilCompleted()
        try Task.checkCancellation()
        guard let pixels = context.makeImage() else { throw CocoaError(.fileReadCorruptFile) }
        return pixels
    }

    private static func bitmap(_ pixels: CGRect, space: CGColorSpace,
                               background: Background) throws -> CGContext {
        guard let context = CGContext(data: nil, width: Int(pixels.width), height: Int(pixels.height),
                                      bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { throw WorkspaceError.tooLarge }
        if background != .transparent {
            let value: CGFloat = background == .white ? 1 : 0
            context.setFillColor(CGColor(srgbRed: value, green: value, blue: value, alpha: 1))
            context.fill(CGRect(origin: .zero, size: pixels.size))
        }
        context.translateBy(x: -pixels.minX, y: -pixels.minY)
        return context
    }

    private static func render(_ state: ImageAnnotationState, poster: RasterDetail.Patch,
                               detail: RasterDetail.Patch?, layout: RenderLayout,
                               space: CGColorSpace, background: Background) throws -> CGImage {
        let working = layout.working
        let transform = layout.transform
        let context = try bitmap(working, space: space, background: background)
        context.concatenate(transform)
        context.clip(to: layout.imageBounds)
        context.interpolationQuality = .none
        if let detail, detail.rect.contains(layout.sourceRegion) {
            try drawBase(detail, in: context, layout: layout, space: space)
        } else if let detail {
            context.saveGState()
            context.addRects([poster.rect, detail.rect])
            context.clip(using: .evenOdd)
            try drawBase(poster, in: context, layout: layout, space: space)
            context.restoreGState()
            try drawBase(detail, in: context, layout: layout, space: space)
        } else {
            try drawBase(poster, in: context, layout: layout, space: space)
        }
        drawSpotlights(state, bounds: layout.imageBounds, in: context)
        for (index, layer) in state.layers.enumerated() {
            try Task.checkCancellation()
            if !layer.kind.filtersPixels {
                if layer.kind != .blackout && (layer.kind != .spotlight || state.spotlightOpacity == nil) {
                    drawVector(layer, bounds: layout.imageBounds, in: context, counterSettings: state.counterSettings)
                }
                continue
            }
            guard let region = layout.filterRegions[index] else { continue }
            guard let snapshot = context.makeImage() else { throw CocoaError(.fileReadCorruptFile) }
            try autoreleasepool {
                let input = CIImage(cgImage: snapshot).transformed(by:
                    CGAffineTransform(translationX: working.minX, y: working.minY)).clampedToExtent()
                let output = filtered(input, layer: layer, transform: transform).cropped(to: region.evaluation)
                let patch = try renderedImage(output, area: region.evaluation, space: space)
                context.saveGState()
                context.concatenate(transform.inverted())
                context.clip(to: region.output)
                context.setBlendMode(.copy)
                context.draw(patch, in: region.evaluation)
                context.restoreGState()
            }
        }
        drawBlackouts(state, bounds: layout.imageBounds, in: context)
        try Task.checkCancellation()
        guard let image = context.makeImage() else { throw CocoaError(.fileReadCorruptFile) }
        if working == layout.pixels, layout.content == layout.pixels { return image }

        // Discard sampling halos only after composition. Letterbox space is
        // the requested background, never source pixels outside the crop.
        let output = try bitmap(layout.pixels, space: space, background: background)
        output.interpolationQuality = .none
        output.clip(to: layout.content)
        output.setBlendMode(.copy)
        output.draw(image, in: working)
        guard let result = output.makeImage() else { throw CocoaError(.fileReadCorruptFile) }
        return result
    }
}
