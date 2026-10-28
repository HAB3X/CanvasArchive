import Testing
import Foundation
@testable import CanvasArchiveCore

@Suite("Offline isolation")
struct OfflineIsolationTests {

    @Test("A kept YouTube embed becomes a link card that loads nothing remote")
    func youTubeLinkCard() {
        let card = AssetPipeline.linkCard(title: "PASS intro", url: "https://www.youtube.com/watch?v=abc",
                                          label: "Watch on YouTube")
        #expect(!card.lowercased().contains("<iframe"))
        #expect(!card.contains("<img"))
        #expect(card.contains(#"href="https://www.youtube.com/watch?v=abc""#))
        #expect(card.contains("PASS intro"))
        #expect(card.contains("Watch on YouTube"))
    }
}
