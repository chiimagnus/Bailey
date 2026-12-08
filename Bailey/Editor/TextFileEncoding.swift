import CoreFoundation
import Foundation

/// The disk encoding belongs to the file, not to the native editor's UTF-16 storage.
nonisolated struct TextFileEncoding: Hashable, Sendable {
    let name: String
    private let rawValue: UInt
    private let signature: [UInt8]

    private init(_ name: String, _ encoding: String.Encoding, signature: [UInt8] = []) {
        self.name = name
        rawValue = encoding.rawValue
        self.signature = signature
    }

    static let utf8 = TextFileEncoding("UTF-8", .utf8)
    static let gbk = TextFileEncoding.windows(codePage: 936)!
    static let gb18030 = TextFileEncoding.iana("GB18030")!
    static let shiftJIS = TextFileEncoding("Shift-JIS", .shiftJIS)
    static let windows1252 = TextFileEncoding("Windows-1252", .windowsCP1252)
    static let latin1 = TextFileEncoding.iana("ISO-8859-1")!
    static let utf16LE = TextFileEncoding("UTF-16 LE", .utf16LittleEndian)
    static let utf16BE = TextFileEncoding("UTF-16 BE", .utf16BigEndian)
    static let utf8BOM = TextFileEncoding("UTF-8 BOM", .utf8, signature: [0xEF, 0xBB, 0xBF])
    static let utf16LEBOM = TextFileEncoding("UTF-16 LE (BOM)", .utf16LittleEndian, signature: [0xFF, 0xFE])
    static let utf16BEBOM = TextFileEncoding("UTF-16 BE (BOM)", .utf16BigEndian, signature: [0xFE, 0xFF])

    static let choices: [TextFileEncoding] = [
        .utf8, .utf8BOM, .utf16LE, .utf16LEBOM, .utf16BE, .utf16BEBOM,
        .gbk, .gb18030, .shiftJIS, .windows1252, .latin1,
    ]

    private static func iana(_ name: String) -> TextFileEncoding? {
        let value = CFStringConvertIANACharSetNameToEncoding(name as CFString)
        guard value != kCFStringEncodingInvalidId else { return nil }
        let foundation = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(value))
        return TextFileEncoding(name, foundation)
    }

    private static func windows(codePage: UInt32) -> TextFileEncoding? {
        if codePage == 65001 { return .utf8 }
        let value = CFStringConvertWindowsCodepageToEncoding(codePage)
        guard value != kCFStringEncodingInvalidId else { return nil }
        let foundation = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(value))
        let name = codePage == 936 ? "GBK (CP936)" : "Windows-\(codePage)"
        return TextFileEncoding(name, foundation)
    }

    private var foundation: String.Encoding { .init(rawValue: rawValue) }
    var hasSignature: Bool { !signature.isEmpty }
    var supportsGitTextPatch: Bool { !hasSignature && !isUTF16 }
    private var isUTF16: Bool { foundation == .utf16LittleEndian || foundation == .utf16BigEndian }

    func encoded(_ text: String) -> Data? {
        if foundation == .utf8 {
            // The native Swift string is already valid UTF-8. Its decoder
            // consumes an initial BOM, so that scalar cannot round-trip as text.
            guard text.unicodeScalars.first?.value != 0xfeff else { return nil }
            if signature.isEmpty { return Data(text.utf8) }
            var bytes = Data(signature)
            bytes.reserveCapacity(signature.count + text.utf8.count)
            bytes.append(contentsOf: text.utf8)
            return bytes
        }
        guard let contents = text.data(using: foundation, allowLossyConversion: false),
              let recovered = String(data: contents, encoding: foundation),
              recovered.utf16.elementsEqual(text.utf16) else { return nil }
        return Data(signature) + contents
    }

    /// Compare exact UTF-16 code units, not Swift's canonically equivalent
    /// String equality. Bounded NSString reads avoid allocating/encoding a
    /// second complete UTF-8 document on the main actor.
    static func hasIdenticalCodeUnits(_ lhs: String, _ rhs: String) -> Bool {
        let left = lhs as NSString
        let right = rhs as NSString
        guard left.length == right.length else { return false }
        guard left.length > 0 else { return true }
        let chunkSize = 65_536
        var leftBuffer = [unichar](repeating: 0, count: chunkSize)
        var rightBuffer = [unichar](repeating: 0, count: chunkSize)
        return leftBuffer.withUnsafeMutableBufferPointer { leftUnits in
            rightBuffer.withUnsafeMutableBufferPointer { rightUnits in
                var position = 0
                while position < left.length {
                    let count = min(chunkSize, left.length - position)
                    let range = NSRange(location: position, length: count)
                    left.getCharacters(leftUnits.baseAddress!, range: range)
                    right.getCharacters(rightUnits.baseAddress!, range: range)
                    guard memcmp(leftUnits.baseAddress!, rightUnits.baseAddress!,
                                 count * MemoryLayout<unichar>.size) == 0 else { return false }
                    position += count
                }
                return true
            }
        }
    }

    enum SaveEncodingFailure: Error, Sendable {
        case contradictsDeclaration
        case cannotRoundTrip
    }

    struct EncodedSave: Sendable {
        let bytes: Data
        let version: WorkspaceFileVersion
    }

    /// One frozen attempted save, retained by its document until the actual
    /// publication is known. The upload bytes need not survive the attempt.
    struct Publication: Sendable {
        let path: String
        let text: String
        let encoding: TextFileEncoding
        let explicit: Bool
        let changesText: Bool
        let previous: WorkspaceFileVersion
        let version: WorkspaceFileVersion
    }

    /// The frozen native text is immutable; prepare its full encoding, strict
    /// round trip, declaration check and new content hash off the main actor.
    @concurrent static func prepareSave(
        _ text: String, as chosen: TextFileEncoding, path: String, checkDeclaration: Bool
    ) async -> Result<EncodedSave, SaveEncodingFailure> {
        if checkDeclaration, DelimitedTableIndex.Separator.preferred(for: path) == nil,
           contradictsDeclaration(text, chosen: chosen) {
            return .failure(.contradictsDeclaration)
        }
        guard let bytes = chosen.encoded(text) else { return .failure(.cannotRoundTrip) }
        return .success(EncodedSave(bytes: bytes, version: WorkspaceFileVersion(data: bytes)))
    }

    func decoded(_ bytes: Data) -> String? {
        guard bytes.starts(with: signature) else { return nil }
        let contents = bytes.dropFirst(signature.count)
        guard let text = String(data: contents, encoding: foundation) else { return nil }
        if isUTF16 {
            guard !text.unicodeScalars.contains(where: { $0.value == 0 }) else { return nil }
        }
        // A strict UTF-8 decoder cannot map valid bytes to replacement characters.
        if foundation == .utf8 { return text }
        guard let roundtrip = text.data(using: foundation, allowLossyConversion: false),
              roundtrip == contents else { return nil }
        return text
    }

    private static func codingCookie(in bytes: some Collection<UInt8>) -> String? {
        // Python's declaration must occur in one of the first two physical lines.
        let head = bytes.prefix(512).split(separator: 10, omittingEmptySubsequences: false).prefix(2)
        let expression = try? NSRegularExpression(
            pattern: #"^\s*#.*?coding\s*[:=]\s*([-\w.]+)"#, options: .caseInsensitive
        )
        for line in head {
            let ascii = String(decoding: line, as: UTF8.self)
            let range = NSRange(ascii.startIndex..<ascii.endIndex, in: ascii)
            if let match = expression?.firstMatch(in: ascii, range: range),
               let name = Range(match.range(at: 1), in: ascii) {
                return String(ascii[name]).lowercased()
            }
        }
        return nil
    }

    private static func contradictsDeclaration(_ text: String, chosen: TextFileEncoding) -> Bool {
        guard let name = codingCookie(in: text.utf8) else { return false }
        switch name.replacingOccurrences(of: "_", with: "-") {
        case "mbcs":
            return chosen != .gbk && !chosen.name.hasPrefix("Windows-")
        case "utf-8", "utf8":
            return chosen != .utf8 && chosen != .utf8BOM
        case "gbk", "gb2312", "cp936", "windows-936": return chosen != .gbk
        case "gb18030": return chosen != .gb18030
        case "shift-jis", "shiftjis", "cp932": return chosen != .shiftJIS
        case "cp1252", "windows-1252": return chosen != .windows1252
        case "latin-1", "iso-8859-1": return chosen != .latin1
        default: return true
        }
    }

    private static func declared(_ name: String, backend: WorkspaceBackend) async -> TextFileEncoding? {
        switch name.replacingOccurrences(of: "_", with: "-") {
        case "utf-8", "utf8": return .utf8
        case "gbk", "gb2312", "cp936", "windows-936": return .gbk
        case "gb18030": return .gb18030
        case "shift-jis", "shiftjis", "cp932": return .shiftJIS
        case "cp1252", "windows-1252": return .windows1252
        case "latin-1", "iso-8859-1": return .latin1
        case "mbcs":
            // MBCS is the *remote Windows machine's* ANSI code page, not the Mac's locale.
            let result = try? await backend.run(
                argv: ["powershell.exe", "-NoProfile", "-NonInteractive", "-Command",
                       "[System.Text.Encoding]::Default.CodePage"],
                cwd: nil, env: nil, stdin: nil, timeout: 12
            )
            guard let result, result.status == 0,
                  let number = UInt32(String(decoding: result.stdout, as: UTF8.self)
                      .trimmingCharacters(in: .whitespacesAndNewlines)) else { return nil }
            return windows(codePage: number)
        default: return nil
        }
    }

    enum DecodeFailure: Error, Sendable {
        case binary
        case unknownEncoding
        case unsupportedEncoding(String)
        case invalidContents(String)

        var message: String {
            switch self {
            case .binary: String(localized: "Binary file", table: "Workspace")
            case .unknownEncoding:
                String(localized: "Unknown text encoding. Choose an encoding to reopen.", table: "Workspace")
            case .unsupportedEncoding(let label):
                String(localized: "Cannot determine declared encoding: \(label). Choose an encoding.", table: "Workspace")
            case .invalidContents(let label):
                String(localized: "File bytes are not valid \(label) text.", table: "Workspace")
            }
        }
    }

    struct Document: Sendable {
        let text: String
        let encoding: TextFileEncoding
        let preservesOriginalBytes: Bool
        var usesMachineCodePage = false
    }

    private func document(_ bytes: Data) -> Document? {
        guard let text = decoded(bytes) else { return nil }
        // Legacy decoders already compare the round-tripped payload. Strict UTF-8
        // preserves every byte except a consumed BOM; if a literal leading U+FEFF
        // survives, use the writer's actual strict round trip for that content.
        let exact = foundation != .utf8 || (text.utf8.count == bytes.count - signature.count &&
            (!text.utf8.starts(with: Self.utf8BOM.signature) || encoded(text) == bytes))
        return Document(text: text, encoding: self, preservesOriginalBytes: exact)
    }

    private static func isTextControl(_ scalar: Unicode.Scalar) -> Bool {
        let code = scalar.value
        return (0x7F...0x9F).contains(code) || (code < 0x20 && code != 9 && code != 10 && code != 12 && code != 13)
    }

    private static func inferredUTF16(_ bytes: Data) -> Document? {
        guard bytes.count >= 6, bytes.count.isMultiple(of: 2) else { return nil }
        // A few zeros, or zeros equally distributed across both bytes of a
        // code unit, are not evidence for UTF-16. Look for actual ASCII units.
        let count = min(bytes.count, 8_192)
        let lanes: (little: Int, big: Int) = bytes.withUnsafeBytes { (data: UnsafeRawBufferPointer) in
            func asciiText(_ byte: UInt8) -> Bool {
                (32...126).contains(byte) || byte == 9 || byte == 10 || byte == 13
            }
            var little = 0, big = 0
            for i in stride(from: 0, to: count, by: 2) {
                if data[i + 1] == 0 && asciiText(data[i]) { little += 1 }
                if data[i] == 0 && asciiText(data[i + 1]) { big += 1 }
            }
            return (little, big)
        }
        let evidence = max(lanes.little, lanes.big)
        let opposite = min(lanes.little, lanes.big)
        guard evidence >= 3, evidence * 4 >= count / 2, evidence > opposite * 4 else { return nil }
        let encoding: Self = lanes.little > lanes.big ? .utf16LE : .utf16BE
        guard let document = encoding.document(bytes),
              !document.text.unicodeScalars.contains(where: isTextControl) else { return nil }
        return document
    }

    private static let legacy = [gb18030, gbk, shiftJIS, windows1252, latin1]
    private static func isC1(_ byte: UInt8) -> Bool { (0x80...0x9F).contains(byte) }

    private static func inferredLegacy(_ bytes: Data) -> Document? {
        // Seek the first non-ASCII byte even after a large ASCII header.
        guard let firstHigh = bytes.withUnsafeBytes({ (buffer: UnsafeRawBufferPointer) in
            buffer.firstIndex { $0 >= 0x80 }
        }) else { return nil }
        let start = bytes.startIndex + max(0, firstHigh - 512)
        let sample = bytes[start...].prefix(32_768)
        // Only a bounded sample may end mid-character. Back up by at most
        // three bytes; a truncated *file* still fails the exact decoder.
        let trimLimit = sample.endIndex < bytes.endIndex ? 3 : 0
        let accepted = (0...trimLimit).lazy.compactMap { trim -> (Document, Int)? in
            let prefix = sample.dropLast(trim)
            guard let document = legacySample(prefix),
                  !document.text.unicodeScalars.contains(where: isTextControl) else { return nil }
            return (document, prefix.endIndex)
        }.first
        guard let (prefix, end) = accepted else { return nil }
        if start == bytes.startIndex && end == bytes.endIndex { return prefix }

        let encoding: Self
        if prefix.encoding == .gbk, hasGB18030Sequence(after: end - bytes.startIndex, in: bytes) {
            encoding = .gb18030
        } else if prefix.encoding == .latin1,
                  bytes.withUnsafeBytes({ (buffer: UnsafeRawBufferPointer) in buffer.contains(where: isC1) }) {
            // Only C1 distinguishes this Western subset; the evidence may be
            // beyond the sample. The full decoder still rejects invalid bytes.
            encoding = .windows1252
        } else {
            encoding = prefix.encoding
        }
        guard let full = encoding.document(bytes),
              !full.text.unicodeScalars.contains(where: isTextControl) else { return nil }
        return full
    }

    private static func legacySample(_ sample: Data) -> Document? {
        // The public Foundation detector suggests a codec, not confidence.
        let detected = NSString.stringEncoding(for: sample, encodingOptions: [
            .suggestedEncodingsKey: legacy.map(\.rawValue), .useOnlySuggestedEncodingsKey: true,
            .allowLossyKey: false, .likelyLanguageKey: "und",
        ], convertedString: nil, usedLossyConversion: nil)
        guard let proposed = legacy.first(where: { $0.rawValue == detected }) else { return nil }
        let proposesWestern = proposed == .latin1 || proposed == .windows1252
        if !proposesWestern, let document = proposed.document(sample) {
            return hasCJKEvidence(document.text, sample: sample, encoding: proposed) ? document : nil
        }
        let western = sample.contains(where: isC1) ? windows1252 : latin1
        guard let document = western.document(sample),
              hasWesternEvidence(document.text, windows: western == .windows1252) else { return nil }
        if proposesWestern { return document }
        // Smart opening quotes + ASCII can mislead detection into Shift-JIS.
        // Override only a failed decode with a balanced Windows quote pair.
        guard let start = document.text.firstIndex(of: "“"),
              let end = document.text.lastIndex(of: "”"), start < end,
              document.text[start..<end].contains(where: { $0.isASCII && $0.isLetter }) else { return nil }
        return document
    }

    private static func hasGB18030Sequence(after offset: Int, in bytes: Data) -> Bool {
        // The prefix was strict GBK, so its end is a code unit boundary.
        // Find a four-byte sequence without transcoding the full file twice.
        bytes.withUnsafeBytes { (data: UnsafeRawBufferPointer) in
            var i = offset
            while i + 1 < data.count {
                let first = data[i]
                if first <= 0x80 { i += 1; continue }
                guard first <= 0xFE else { return false }
                let next = data[i + 1]
                if (0x30...0x39).contains(next) {
                    return i + 3 < data.count && (0x81...0xFE).contains(data[i + 2]) && (0x30...0x39).contains(data[i + 3])
                }
                guard (0x40...0xFE).contains(next), next != 0x7F else { return false }
                i += 2
            }
            return false
        }
    }

    private static func hasCJKEvidence(_ text: String, sample: Data, encoding: Self) -> Bool {
        let letters = cjkEvidence(text)
        guard letters.han + letters.kana >= 5 else { return false }
        let other: Self = encoding == .shiftJIS ? .gb18030 : .shiftJIS
        guard let alternative = other.decoded(sample) else { return true }
        let rival = cjkEvidence(alternative)
        guard rival.han + rival.kana >= 5 else { return true }
        // Two plausible CJK readings are indistinguishable by round trip
        // alone. Full-width kana give independent Japanese evidence.
        return encoding == .shiftJIS && letters.kana >= 2 && rival.kana == 0
    }

    private static func cjkEvidence(_ text: String) -> (han: Int, kana: Int) {
        var han = 0, kana = 0
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF, 0x20000...0x323AF: han += 1
            case 0x3041...0x3096, 0x30A1...0x30FA: kana += 1
            default: break
            }
        }
        return (han, kana)
    }

    private static func hasWesternEvidence(_ text: String, windows: Bool) -> Bool {
        func asciiLetter(_ value: UInt32) -> Bool { (65...90).contains(value) || (97...122).contains(value) }
        var evidence = 0, asciiWords = 0
        for word in text.split(whereSeparator: { !$0.isLetter }) {
            let scalars = word.unicodeScalars
            let ascii = scalars.lazy.filter { asciiLetter($0.value) }.prefix(2).count
            guard ascii > 0 else { continue }
            if ascii == 2 { asciiWords += 1 }
            var precededByAccent = false
            var accents = 0
            for scalar in scalars {
                if asciiLetter(scalar.value) {
                    precededByAccent = false
                } else {
                    if precededByAccent { accents = 0; break }
                    precededByAccent = true
                    accents += 1
                }
            }
            evidence += accents
            if evidence >= 2 { return true }
        }
        // Curly quotes and other Windows-only punctuation may be the only
        // non-ASCII in otherwise Latin text. An isolated high byte is not.
        return windows && asciiWords >= 2 &&
            text.unicodeScalars.lazy.filter { $0.value > 0xFF }.prefix(2).count == 2
    }

    @concurrent static func decode(
        _ bytes: Data, path: String, backend: WorkspaceBackend, override: TextFileEncoding? = nil
    ) async -> Result<Document, DecodeFailure> {
        lazy var hasZeroByte: Bool = bytes.withUnsafeBytes {
            !$0.isEmpty && memchr($0.baseAddress!, 0, $0.count) != nil
        }
        let bom = bytes.starts(with: utf8BOM.signature) ? utf8BOM
            : bytes.starts(with: utf16LEBOM.signature) ? utf16LEBOM
            : bytes.starts(with: utf16BEBOM.signature) ? utf16BEBOM : nil
        let chosen: TextFileEncoding
        var usesMachineCodePage = false
        if let override {
            chosen = override
        } else if let bom {
            chosen = bom
        } else if let cookie = codingCookie(in: bytes) {
            if DelimitedTableIndex.Separator.preferred(for: path) != nil {
                guard !hasZeroByte else { return .failure(.binary) }
                if let document = utf8.document(bytes) { return .success(document) }
            }
            guard let found = await declared(cookie, backend: backend) else {
                return .failure(.unsupportedEncoding(cookie))
            }
            chosen = found
            usesMachineCodePage = cookie == "mbcs"
        } else {
            if hasZeroByte {
                return inferredUTF16(bytes).map(Result.success) ?? .failure(.binary)
            }
            if let document = utf8.document(bytes) { return .success(document) }
            if let document = inferredLegacy(bytes) { return .success(document) }
            return .failure(.unknownEncoding)
        }
        if !chosen.isUTF16 && hasZeroByte { return .failure(.binary) }
        if var document = chosen.document(bytes) {
            document.usesMachineCodePage = usesMachineCodePage
            return .success(document)
        }
        return hasZeroByte ? .failure(.binary) : .failure(.invalidContents(chosen.name))
    }
}
