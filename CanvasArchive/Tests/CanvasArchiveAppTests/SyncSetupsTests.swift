import Testing
import Foundation
import CanvasArchiveCore
@testable import CanvasArchiveApp

@Suite("Saved sync setups")
struct SyncSetupsTests {
    @Test("Saving under an existing name replaces it; setups survive a reload")
    func store() throws {
        let defaults = try #require(UserDefaults(suiteName: "SyncSetupsTests-\(UUID().uuidString)"))
        let archive = UUID()
        var noVideos = MediaPreferences.default
        noVideos.canvasStudio = .embedOnly
        var list = SyncSetupStore.upserting(SyncSetup(name: "Everything", courseCanvasIDs: [1, 2, 3], media: .default), into: [])
        list = SyncSetupStore.upserting(SyncSetup(name: "this term", courseCanvasIDs: [3], media: .default), into: list)
        list = SyncSetupStore.upserting(SyncSetup(name: "This term", courseCanvasIDs: [3, 4], media: noVideos), into: list)
        #expect(list.map(\.name) == ["Everything", "This term"])
        SyncSetupStore.save(list, archiveID: archive, defaults: defaults)
        let back = SyncSetupStore.load(archiveID: archive, defaults: defaults)
        #expect(back == list)
        #expect(back[1].media.canvasStudio == .embedOnly)
        #expect(SyncSetupStore.load(archiveID: UUID(), defaults: defaults).isEmpty)
    }
}
