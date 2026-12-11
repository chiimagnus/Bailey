// Bailey: SVG 1.1 embedded outline fonts. They are resources, not graphics.
package extension DOM {
    struct LegacyFont: Hashable {
        package var family: String
        package var unitsPerEm: Double
        package var ascent: Double
        package var descent: Double
        package var originX: Double
        package var originY: Double
        package var glyphs: [Glyph]
        package var kerning: [Kerning]

        package struct Glyph: Hashable {
            package var unicode: String?
            package var name: String?
            package var advance: Double
            package var path: String?
        }

        package struct Kerning: Hashable {
            package var leftUnicode: String?
            package var leftNames: String?
            package var rightUnicode: String?
            package var rightNames: String?
            package var value: Double
        }
    }
}

extension XMLParser {
    func parseLegacyFontFaces(within root: XML.Element) -> [DOM.FontFace] {
        var pending = [root]
        var faces = [DOM.FontFace]()
        while let element = pending.popLast() {
            if element.name != "font" {
                pending.append(contentsOf: element.children.reversed())
                continue
            }
            guard let face = element.children.first(where: { $0.name == "font-face" }),
                  let family = face.attributes["font-family"], !family.isEmpty else {
                LogSink.omit("font")
                continue
            }
            func number(_ value: String?, fallback: Double) -> Double {
                guard let value, let result = Double(value), result.isFinite else { return fallback }
                return result
            }
            let units = number(face.attributes["units-per-em"], fallback: 1000)
            guard units > 0 else { LogSink.omit("font-face"); continue }
            let advance = number(element.attributes["horiz-adv-x"], fallback: units)
            func glyph(_ node: XML.Element?) -> DOM.LegacyFont.Glyph {
                let attributes = node?.attributes ?? [:]
                if let node, !node.children.isEmpty { LogSink.omit("glyph") }
                return .init(unicode: attributes["unicode"], name: attributes["glyph-name"],
                             advance: number(attributes["horiz-adv-x"], fallback: advance),
                             path: attributes["d"])
            }
            var glyphs = [glyph(element.children.first(where: { $0.name == "missing-glyph" }))]
            for node in element.children where node.name == "glyph" {
                // The renderer lays out horizontal text. An explicitly vertical-only glyph is not a horizontal face.
                if node.attributes["orientation"] == "v" { LogSink.omit("glyph"); continue }
                if node.attributes["arabic-form"] != nil || node.attributes["lang"] != nil {
                    LogSink.omit("glyph")
                }
                glyphs.append(glyph(node))
            }
            let kerning = element.children.filter { $0.name == "hkern" }.compactMap { node -> DOM.LegacyFont.Kerning? in
                guard let value = node.attributes["k"].flatMap(Double.init), value.isFinite else {
                    LogSink.omit("hkern")
                    return nil
                }
                return .init(leftUnicode: node.attributes["u1"], leftNames: node.attributes["g1"],
                             rightUnicode: node.attributes["u2"], rightNames: node.attributes["g2"], value: value)
            }
            let font = DOM.LegacyFont(
                family: family, unitsPerEm: units,
                ascent: number(face.attributes["ascent"], fallback: units * 0.8),
                descent: abs(number(face.attributes["descent"], fallback: units * 0.2)),
                originX: number(element.attributes["horiz-origin-x"], fallback: 0),
                originY: number(element.attributes["horiz-origin-y"], fallback: 0),
                glyphs: glyphs, kerning: kerning)
            faces.append(.init(family: family, src: .legacy(font),
                               weight: face.attributes["font-weight"].flatMap(Self.parseFontFaceWeight) ?? 400...400,
                               style: face.attributes["font-style"].flatMap(DOM.FontStyle.init) ?? .normal))
        }
        return faces
    }
}
