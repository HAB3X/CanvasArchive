import Testing
import Foundation
@testable import CanvasArchiveApp

@Suite("Your own module order and names")
struct ModuleArrangementTests {
    @Test("Your order first; modules Canvas added later follow by position; removed ones drop out")
    func order() {
        let mine = ModuleArrangement(order: [30, 10, 99], names: [10: "Start here"])
        let canvas = [(id: 10, position: 1), (id: 20, position: 2), (id: 30, position: 3), (id: 40, position: 0)]
        #expect(mine.arrangedIDs(canvas: canvas) == [30, 10, 40, 20])
        #expect(ModuleArrangement().arrangedIDs(canvas: canvas) == [40, 10, 20, 30])
    }

    @Test("Saved per course; the default leaves nothing behind")
    func store() throws {
        let defaults = try #require(UserDefaults(suiteName: "ModuleArrangementTests-\(UUID().uuidString)"))
        let a = ModuleArrangement(order: [2, 1], names: [1: "Mine"])
        a.save(courseCanvasID: 7, defaults: defaults)
        #expect(ModuleArrangement.load(courseCanvasID: 7, defaults: defaults) == a)
        ModuleArrangement().save(courseCanvasID: 7, defaults: defaults)
        #expect(defaults.object(forKey: ModuleArrangement.key(courseCanvasID: 7)) == nil)
    }
}
