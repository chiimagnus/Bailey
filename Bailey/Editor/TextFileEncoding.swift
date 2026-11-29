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
    static let utf8BOM = TextFileEncoding("UTF-8 BOM", .utf8, signature: [0xEF, 0xBB, 0xBF])
    static let utf16LEBOM = TextFileEncoding("UTF-16 LE (BOM)", .utf16LittleEndian, signature: [0xFF, 0xFE])
    static let utf16BEBOM = TextFileEncoding("UTF-16 BE (BOM)", .utf16BigEndian, signature: [0xFE, 0xFF])

    static let choices: [TextFileEncoding] = [
        .utf8, .utf8BOM, .utf16LEBOM, .utf16BEBOM,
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

    func encoded(_ text: String) -> Data? {
        guard let contents = text.data(using: foundation, allowLossyConversion: false),
              let recovered = String(data: contents, encoding: foundation),
              recovered.utf16.elementsEqual(text.utf16) else { return nil }
        return Data(signature) + contents
    }

    /// The loaded text must write back as exactly these original bytes before
    /// table edits are allowed. UTF-8 has one representation per scalar: compare
    /// the actual payload and BOM, without encoding and decoding a second copy.
    /// Foundation may strip a BOM even for an explicit BOM-less UTF-8 override.
    func preservesOriginalBytes(of text: String, in original: Data) -> Bool {
        // Foundation can consume a literal leading U+FEFF while decoding;
        // preserve the strict writer check for this exceptional payload.
        guard foundation == .utf8, !text.utf8.starts(with: Self.utf8BOM.signature) else {
            return encoded(text) == original
        }
        guard original.starts(with: signature) else { return false }
        var text = text
        return text.withUTF8 { units in
            guard units.count == original.count - signature.count else { return false }
            guard !units.isEmpty else { return true }
            return original.withUnsafeBytes { raw in
                memcmp(units.baseAddress!, raw.baseAddress!.advanced(by: signature.count), units.count) == 0
            }
        }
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
        let contents = signature.isEmpty ? bytes : Data(bytes.dropFirst(signature.count))
        guard let text = String(data: contents, encoding: foundation) else { return nil }
        if foundation == .utf16LittleEndian || foundation == .utf16BigEndian {
            guard !text.unicodeScalars.contains(where: { $0.value == 0 }) else { return nil }
        }
        // A strict UTF-8 decoder cannot map valid bytes to replacement characters.
        if foundation == .utf8 { return text }
        guard let roundtrip = text.data(using: foundation, allowLossyConversion: false),
              roundtrip == contents else { return nil }
        return text
    }

    private static func codingCookie(in bytes: Data) -> String? {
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
        guard let name = codingCookie(in: Data(text.utf8)) else { return false }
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
    }

    static func decode(
        _ bytes: Data, path: String, backend: WorkspaceBackend, override: TextFileEncoding? = nil
    ) async -> Result<Document, DecodeFailure> {
        // Scan the raw byte buffer at most once. UTF-16 is checked on decoded
        // scalars below; zero bytes there are not necessarily a NUL character.
        lazy var hasZeroByte: Bool = bytes.withUnsafeBytes {
            !$0.isEmpty && memchr($0.baseAddress!, 0, $0.count) != nil
        }
        let bom = bytes.starts(with: utf8BOM.signature) ? utf8BOM
            : bytes.starts(with: utf16LEBOM.signature) ? utf16LEBOM
            : bytes.starts(with: utf16BEBOM.signature) ? utf16BEBOM : nil
        let cookie = codingCookie(in: bytes)
        let chosen: TextFileEncoding
        if let override {
            chosen = override
        } else if let bom {
            chosen = bom
        } else if let cookie {
            if DelimitedTableIndex.Separator.preferred(for: path) != nil {
                guard !hasZeroByte else { return .failure(.binary) }
                if let text = utf8.decoded(bytes) {
                    return .success(Document(text: text, encoding: .utf8))
                }
            }
            guard let found = await declared(cookie, backend: backend) else {
                return .failure(.unsupportedEncoding(cookie))
            }
            chosen = found
        } else {
            chosen = .utf8
        }
        if chosen != utf16LEBOM && chosen != utf16BEBOM && hasZeroByte {
            return .failure(.binary)
        }
        if let text = chosen.decoded(bytes) {
            return .success(Document(text: text, encoding: chosen))
        }
        if hasZeroByte { return .failure(.binary) }
        if override == nil && cookie == nil && bom == nil {
            return .failure(.unknownEncoding)
        }
        return .failure(.invalidContents(chosen.name))
    }
}
