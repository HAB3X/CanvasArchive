import Testing
import Foundation
import WebKit
@testable import CanvasArchiveApp

@Suite("Offline content rules")
struct OfflineContentRulesTests {

    /// Compiles with WebKit itself: a rule WebKit rejects leaves every page blank.
    @Test("The network block compiles in WebKit")
    @MainActor
    func compiles() async throws {
        _ = try await OfflineContentRules.compiled()
    }
}
