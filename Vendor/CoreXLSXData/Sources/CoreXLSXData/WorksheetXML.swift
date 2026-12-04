import Foundation
import XMLCoder

/// Decodes only already verified, bounded SpreadsheetML parts supplied by the caller.
public enum WorksheetXML {
  public static func decode<T: Decodable>(_ type: T.Type, from bytes: Data) throws -> T {
    let decoder = XMLDecoder()
    decoder.trimValueWhitespaces = false
    decoder.shouldProcessNamespaces = true
    return try decoder.decode(type, from: bytes)
  }
}
