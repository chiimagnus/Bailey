import Foundation
import XCTest
@testable import Bailey

extension WorkspaceBackend {
    /// Fixtures that do not create documents must not simulate exclusive publication.
    func writeNewFile(path: String, data: Data) async throws {
        XCTFail("Unexpected exclusive file creation in \(Self.self): \(path)")
        throw CocoaError(.fileWriteUnknown)
    }
}
