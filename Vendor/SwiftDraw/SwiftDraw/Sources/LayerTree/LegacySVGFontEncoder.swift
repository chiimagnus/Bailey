// Bailey: convert SVG 1.1 outline resources to an in-memory OpenType/CFF face.
// CoreText remains responsible for shaping, positioning and drawing the glyphs.
#if canImport(CoreGraphics)
import Foundation
import SwiftDrawDOM

enum LegacySVGFontEncoder {
    private static let limit = 2 << 20
    private enum Invalid: Error { case font }

    static func encode(_ font: DOM.LegacyFont) -> Data? {
        try? build(font)
    }

    private struct Glyph {
        var program: Data
        var advance: Int
        var box: [Int]
    }

    private static func build(_ font: DOM.LegacyFont) throws -> Data {
        guard !font.glyphs.isEmpty, font.glyphs.count < 65000 else { throw Invalid.font }
        let scale = 1000 / font.unitsPerEm
        func metric(_ value: Double) throws -> Int {
            let scaled = (value * scale).rounded()
            guard scaled.isFinite, abs(scaled) <= 16383 else { throw Invalid.font }
            return Int(scaled)
        }
        let name = "SVGOutline-" + String(UInt(bitPattern: font.hashValue), radix: 16)
        var glyphs = [Glyph]()
        var scalarMap = [UInt32: Int]()
        var unicodeMap = [String: Int]()
        var nameMap = [String: Int]()
        var programBytes = 0
        for (id, source) in font.glyphs.enumerated() {
            let advance = try metric(source.advance)
            guard advance >= 0 else { throw Invalid.font }
            var program = Data()
            try operand(Double(advance), into: &program)
            var x = 0.0, y = 0.0
            var xs = [0.0], ys = [0.0]
            func point(_ p: LayerTree.Point) throws {
                let nx = (Double(p.x) - font.originX) * scale
                let ny = (Double(p.y) - font.originY) * scale
                try operand(nx - x, into: &program)
                try operand(ny - y, into: &program)
                x = nx; y = ny
                xs.append(x); ys.append(y)
            }
            if let sourcePath = source.path, !sourcePath.isEmpty {
                let path = try LayerTree.Builder.createPath(from: DOMXMLParser().parsePath(from: sourcePath))
                for segment in path.segments {
                    switch segment {
                    case .move(let p): try point(p); program.append(21)
                    case .line(let p): try point(p); program.append(5)
                    case .cubic(let p, let c1, let c2):
                        try point(c1); try point(c2); try point(p); program.append(8)
                    case .close: break // Type 2 contours close implicitly.
                    }
                    guard program.count <= limit else { throw Invalid.font }
                }
            }
            program.append(14)
            programBytes += program.count
            guard programBytes <= limit else { throw Invalid.font }
            let box = [floor(xs.min()!), floor(ys.min()!), ceil(xs.max()!), ceil(ys.max()!)]
            guard box.allSatisfy({ abs($0) <= 16383 }) else { throw Invalid.font }
            glyphs.append(.init(program: program, advance: advance, box: box.map(Int.init)))
            guard id != 0 else { continue }
            if let unicode = source.unicode, !unicode.isEmpty {
                if unicodeMap[unicode] == nil { unicodeMap[unicode] = id }
                if unicode.unicodeScalars.count == 1, let scalar = unicode.unicodeScalars.first,
                   scalarMap[scalar.value] == nil { scalarMap[scalar.value] = id }
            }
            if let glyphName = source.name, nameMap[glyphName] == nil { nameMap[glyphName] = id }
        }

        let box = [glyphs.map { $0.box[0] }.min()!, glyphs.map { $0.box[1] }.min()!,
                   glyphs.map { $0.box[2] }.max()!, glyphs.map { $0.box[3] }.max()!]
        let ascent = try metric(font.ascent), descent = try metric(font.descent)
        var tables = [String: Data]()
        tables["CFF "] = cff(name: name, glyphs: glyphs, box: box)
        var head = Data()
        head.u32(0x10000); head.u32(0x10000); head.u32(0); head.u32(0x5F0F3CF5)
        head.u16(3); head.u16(1000); head.append(Data(repeating: 0, count: 16))
        box.forEach { head.s16($0) }
        [0, 8, 2, 0, 0].forEach { head.u16($0) }
        tables["head"] = head
        var hhea = Data()
        hhea.u32(0x10000); hhea.s16(ascent); hhea.s16(-descent); hhea.s16(0)
        hhea.u16(glyphs.map(\.advance).max()!)
        hhea.s16(glyphs.map { $0.box[0] }.min()!)
        hhea.s16(glyphs.map { $0.advance - $0.box[2] }.min()!)
        hhea.s16(glyphs.map { $0.box[2] }.max()!)
        [1, 0, 0, 0, 0, 0, 0, 0].forEach { hhea.u16($0) }
        hhea.u16(glyphs.count); tables["hhea"] = hhea
        var hmtx = Data()
        for glyph in glyphs { hmtx.u16(glyph.advance); hmtx.s16(glyph.box[0]) }
        tables["hmtx"] = hmtx
        var maxp = Data(); maxp.u32(0x5000); maxp.u16(glyphs.count); tables["maxp"] = maxp
        tables["cmap"] = cmap(scalarMap)
        tables["name"] = names(family: name)
        var post = Data(); post.u32(0x30000); post.u32(0); post.s16(-100); post.s16(50)
        post.append(Data(repeating: 0, count: 20)); tables["post"] = post
        var os2 = Data()
        [0, glyphs.map(\.advance).reduce(0, +) / glyphs.count, 400, 5, 0].forEach { os2.u16($0) }
        os2.append(Data(repeating: 0, count: 22 + 10 + 16)); os2.append(contentsOf: "BAIL".utf8)
        os2.u16(0x40); os2.u16(Int(scalarMap.keys.min() ?? 0).clampedBMP)
        os2.u16(Int(scalarMap.keys.max() ?? 0).clampedBMP)
        os2.s16(ascent); os2.s16(-descent); os2.s16(0)
        os2.u16(max(0, max(ascent, box[3]))); os2.u16(max(0, max(descent, -box[1])))
        tables["OS/2"] = os2
        if let kern = try kerning(font, unicode: unicodeMap, names: nameMap, scale: scale) {
            tables["GPOS"] = kern
        }
        if let liga = ligatures(unicodeMap, scalarMap: scalarMap) { tables["GSUB"] = liga }
        let data = sfnt(tables)
        guard data.count <= limit else { throw Invalid.font }
        return data
    }

    private static func operand(_ value: Double, into data: inout Data) throws {
        let fixed = (value * 65536).rounded()
        guard fixed.isFinite, fixed >= Double(Int32.min), fixed <= Double(Int32.max) else { throw Invalid.font }
        if value.rounded() == value, (-107...107).contains(value) {
            data.append(UInt8(Int(value) + 139))
        } else {
            data.append(255); data.u32(UInt32(bitPattern: Int32(fixed)))
        }
    }

    private static func index(_ objects: [Data]) -> Data {
        var result = Data(); result.u16(objects.count)
        guard !objects.isEmpty else { return result }
        result.append(4)
        var offset = 1
        result.u32(UInt32(offset))
        for item in objects { offset += item.count; result.u32(UInt32(offset)) }
        for item in objects { result.append(item) }
        return result
    }

    private static func cff(name: String, glyphs: [Glyph], box: [Int]) -> Data {
        let names = index([Data(name.utf8)])
        let strings = index((1..<glyphs.count).map { Data("g\($0)".utf8) })
        var charset = Data([0])
        for id in 1..<glyphs.count { charset.u16(390 + id) }
        func dict(_ charset: Int, _ chars: Int) -> Data {
            var result = Data()
            func number(_ n: Int) { result.append(29); result.u32(UInt32(bitPattern: Int32(n))) }
            box.forEach(number); result.append(5)
            number(charset); result.append(15)
            number(chars); result.append(17)
            return index([result])
        }
        let offset = 4 + names.count + dict(0, 0).count + strings.count + 2
        var result = Data([1, 0, 4, 4])
        result.append(names); result.append(dict(offset, offset + charset.count))
        result.append(strings); result.u16(0); result.append(charset)
        result.append(index(glyphs.map(\.program)))
        return result
    }

    private static func cmap(_ map: [UInt32: Int]) -> Data {
        var result = Data()
        result.u16(0); result.u16(2)
        result.u16(0); result.u16(4); result.u32(20)
        result.u16(3); result.u16(10); result.u32(20)
        result.u16(12); result.u16(0); result.u32(UInt32(16 + 12 * map.count))
        result.u32(0); result.u32(UInt32(map.count))
        for scalar in map.keys.sorted() {
            result.u32(scalar); result.u32(scalar); result.u32(UInt32(map[scalar]!))
        }
        return result
    }

    private static func names(family: String) -> Data {
        var result = Data(), strings = Data()
        let records = [(1, family), (2, "Regular"), (4, family), (6, family)]
        result.u16(0); result.u16(records.count); result.u16(6 + 12 * records.count)
        for (id, string) in records {
            let bytes = string.data(using: .utf16BigEndian)!
            [3, 1, 0x409, id, bytes.count, strings.count].forEach { result.u16($0) }
            strings.append(bytes)
        }
        result.append(strings)
        return result
    }

    private static func kerning(_ font: DOM.LegacyFont, unicode: [String: Int],
                                names: [String: Int], scale: Double) throws -> Data? {
        var pairs = [Int: [Int: Int]]()
        var count = 0
        func ids(_ characters: String?, _ glyphNames: String?) -> Set<Int> {
            var result = Set<Int>()
            if let characters {
                for value in characters.split(separator: ",", omittingEmptySubsequences: false) {
                    let key = String(value)
                    if let id = unicode[key] { result.insert(id) }
                    else if key.uppercased().hasPrefix("U+") {
                        let range = key.dropFirst(2).split(separator: "-")
                        let pattern = String(range.first ?? "")
                        let lo = UInt32(pattern.replacingOccurrences(of: "?", with: "0"), radix: 16)
                        let hi = UInt32(range.count == 2 ? String(range[1]) : pattern.replacingOccurrences(of: "?", with: "F"), radix: 16)
                        if let lo, let hi, lo <= hi {
                            for (string, id) in unicode where string.unicodeScalars.count == 1 {
                                if let scalar = string.unicodeScalars.first, (lo...hi).contains(scalar.value) {
                                    result.insert(id)
                                }
                            }
                        }
                    }
                }
            }
            if let glyphNames {
                for value in glyphNames.split(separator: ",") {
                    if let id = names[value.trimmingCharacters(in: .whitespaces)] { result.insert(id) }
                }
            }
            return result
        }
        for rule in font.kerning {
            let left = ids(rule.leftUnicode, rule.leftNames), right = ids(rule.rightUnicode, rule.rightNames)
            let adjustment = (-rule.value * scale).rounded()
            guard adjustment.isFinite, abs(adjustment) <= 32767 else { throw Invalid.font }
            for a in left {
                for b in right {
                    if pairs[a]?[b] == nil { count += 1 }
                    guard count <= 12000 else { LogSink.omit("hkern"); return nil }
                    if pairs[a]?[b] == nil { pairs[a, default: [:]][b] = Int(adjustment) }
                }
            }
        }
        guard !pairs.isEmpty else { return nil }
        let first = pairs.keys.sorted()
        var header = Data(), body = Data()
        let headerLength = 10 + 2 * first.count
        header.u16(1); header.u16(0); header.u16(4); header.u16(0); header.u16(first.count)
        for a in first {
            guard headerLength + body.count < 65536 else { LogSink.omit("hkern"); return nil }
            header.u16(headerLength + body.count)
            let values = pairs[a]!
            body.u16(values.count)
            for b in values.keys.sorted() { body.u16(b); body.s16(values[b]!) }
        }
        let coverage = headerLength + body.count
        guard coverage + 4 + 2 * first.count < 65536 else { LogSink.omit("hkern"); return nil }
        header.replaceSubrange(2..<4, with: [UInt8(coverage >> 8), UInt8(coverage & 255)])
        header.append(body); header.u16(1); header.u16(first.count)
        first.forEach { header.u16($0) }
        return layout(feature: "kern", lookupType: 2, subtable: header)
    }

    private static func ligatures(_ unicode: [String: Int], scalarMap: [UInt32: Int]) -> Data? {
        var groups = [Int: [(Int, [Int])]]()
        for (string, id) in unicode where string.unicodeScalars.count > 1 {
            let ids = string.unicodeScalars.compactMap { scalarMap[$0.value] }
            guard ids.count == string.unicodeScalars.count, let first = ids.first else {
                LogSink.omit("glyph"); continue
            }
            groups[first, default: []].append((id, Array(ids.dropFirst())))
        }
        guard !groups.isEmpty else { return nil }
        let first = groups.keys.sorted()
        let headerLength = 6 + 2 * first.count
        var header = Data(), body = Data()
        header.u16(1); header.u16(0); header.u16(first.count)
        for a in first {
            let records = groups[a]!.sorted { $0.1.count > $1.1.count }
            guard headerLength + body.count < 65536, records.count < 32767 else {
                LogSink.omit("glyph"); return nil
            }
            header.u16(headerLength + body.count)
            var set = Data(), ligatures = Data()
            set.u16(records.count)
            for (id, rest) in records {
                let offset = 2 + 2 * records.count + ligatures.count
                guard offset < 65536, rest.count < 65535 else { LogSink.omit("glyph"); return nil }
                set.u16(offset); ligatures.u16(id); ligatures.u16(rest.count + 1)
                rest.forEach { ligatures.u16($0) }
            }
            set.append(ligatures); body.append(set)
        }
        let coverage = headerLength + body.count
        guard coverage + 4 + 2 * first.count < 65536 else { LogSink.omit("glyph"); return nil }
        header.replaceSubrange(2..<4, with: [UInt8(coverage >> 8), UInt8(coverage & 255)])
        header.append(body); header.u16(1); header.u16(first.count); first.forEach { header.u16($0) }
        return layout(feature: "liga", lookupType: 4, subtable: header)
    }

    private static func layout(feature: String, lookupType: Int, subtable: Data) -> Data {
        var script = Data()
        script.u16(2)
        script.append(contentsOf: "DFLT".utf8); script.u16(14)
        script.append(contentsOf: "latn".utf8); script.u16(14)
        [4, 0, 0, 0xFFFF, 1, 0].forEach { script.u16($0) }
        var features = Data(); features.u16(1); features.append(contentsOf: feature.utf8)
        [8, 0, 1, 0].forEach { features.u16($0) }
        var lookups = Data()
        [1, 4, lookupType, 0, 1, 8].forEach { lookups.u16($0) }
        lookups.append(subtable)
        var result = Data()
        result.u32(0x10000); result.u16(10); result.u16(10 + script.count)
        result.u16(10 + script.count + features.count)
        result.append(script); result.append(features); result.append(lookups)
        return result
    }

    private static func sfnt(_ tables: [String: Data]) -> Data {
        let keys = tables.keys.sorted(), n = keys.count
        let selector = Int(log2(Double(n))), searchRange = (1 << selector) * 16
        var result = Data("OTTO".utf8), body = Data()
        [n, searchRange, selector, n * 16 - searchRange].forEach { result.u16($0) }
        var headOffset = 0
        for key in keys {
            let data = tables[key]!
            let offset = 12 + 16 * n + body.count
            if key == "head" { headOffset = offset }
            result.append(contentsOf: key.utf8)
            result.u32(data.checksum); result.u32(UInt32(offset)); result.u32(UInt32(data.count))
            body.append(data); while body.count % 4 != 0 { body.append(0) }
        }
        result.append(body)
        var adjustment = Data(); adjustment.u32(0xB1B0AFBA &- result.checksum)
        result.replaceSubrange((headOffset + 8)..<(headOffset + 12), with: adjustment)
        return result
    }
}

private extension Int {
    var clampedBMP: Int { Swift.min(Swift.max(0, self), 65535) }
}

private extension Data {
    mutating func u16(_ value: Int) {
        let bits = UInt16(clamping: value)
        append(UInt8(bits >> 8)); append(UInt8(bits & 255))
    }
    mutating func s16(_ value: Int) { u16(Int(UInt16(bitPattern: Int16(clamping: value)))) }
    mutating func u32(_ value: UInt32) {
        append(UInt8(value >> 24)); append(UInt8((value >> 16) & 255))
        append(UInt8((value >> 8) & 255)); append(UInt8(value & 255))
    }
    var checksum: UInt32 {
        var sum: UInt32 = 0, word: UInt32 = 0
        for (i, byte) in enumerated() {
            word = (word << 8) | UInt32(byte)
            if i % 4 == 3 { sum = sum &+ word; word = 0 }
        }
        if count % 4 != 0 { sum = sum &+ (word << (8 * (4 - count % 4))) }
        return sum
    }
}
#endif
