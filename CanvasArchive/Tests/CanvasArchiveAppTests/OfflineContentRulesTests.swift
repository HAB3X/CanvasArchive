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

@Suite("Generated course banners")
struct GeneratedCourseBannerTests {
    @Test("The banner shows the course code, or the name's initials")
    func shortCode() {
        #expect(CourseBannerStyle.shortCode(courseCode: "Econometric Analysis (2315AFE_3255)", name: "") == "2315AFE")
        #expect(CourseBannerStyle.shortCode(courseCode: "1008GBS_3241/GBS108_2242", name: "") == "1008GBS")
        #expect(CourseBannerStyle.shortCode(courseCode: "Respect at Griffith", name: "Respect at Griffith") == "RAG")
    }

    @Test("Each course keeps its own colour")
    func hue() {
        #expect(CourseBannerStyle.hue(for: 27747) == CourseBannerStyle.hue(for: 27747))
        #expect(CourseBannerStyle.hue(for: 27747) != CourseBannerStyle.hue(for: 32983))
        #expect((0..<1).contains(CourseBannerStyle.hue(for: 32983)))
    }
}
