//
//  ModuleProgressStore.swift
//  CanvasArchiveApp
//
//  Local, user-controlled module progress. Canvas's own completion flags are
//  frozen the moment the archive is taken — for an offline re-read they are
//  meaningless (everything tends to read as "already done"). Instead each course
//  keeps its own set of completed module-item ids in `UserDefaults`, as a JSON
//  `[String]` under `progress.<courseCanvasID>`, observed on the UI side by
//  `@AppStorage`. Nothing here touches the SwiftData model.
//

import Foundation
import CanvasArchiveCore

enum ModuleProgressStore {
    static func key(courseCanvasID: Int) -> String { "progress.\(courseCanvasID)" }

    /// Stable per-item token. Canvas module-item ids are unique within a course.
    static func identifier(for item: ModuleItem) -> String { String(item.canvasID) }

    // MARK: JSON <-> Set

    static func decode(_ json: String) -> Set<String> {
        guard let data = json.data(using: .utf8),
              let list = try? JSONDecoder().decode([String].self, from: data)
        else { return [] }
        return Set(list)
    }

    static func encode(_ set: Set<String>) -> String {
        guard let data = try? JSONEncoder().encode(set.sorted()),
              let json = String(data: data, encoding: .utf8)
        else { return "[]" }
        return json
    }

    // MARK: Reads

    static func completed(courseCanvasID: Int) -> Set<String> {
        decode(UserDefaults.standard.string(forKey: key(courseCanvasID: courseCanvasID)) ?? "[]")
    }

    static func isDone(courseCanvasID: Int, itemID: String) -> Bool {
        completed(courseCanvasID: courseCanvasID).contains(itemID)
    }

    /// `(done, total)` for a module, counting only navigable items.
    static func progress(for module: Module, courseCanvasID: Int) -> (done: Int, total: Int) {
        let ids = itemIDs(in: module)
        let set = completed(courseCanvasID: courseCanvasID)
        return (ids.filter(set.contains).count, ids.count)
    }

    static func itemIDs(in module: Module) -> [String] {
        module.items
            .filter { $0.kind != .subHeader }
            .map { String($0.canvasID) }
    }

    // MARK: Writes

    private static func write(_ set: Set<String>, courseCanvasID: Int) {
        UserDefaults.standard.set(encode(set), forKey: key(courseCanvasID: courseCanvasID))
    }

    static func set(_ done: Bool, courseCanvasID: Int, itemID: String) {
        var set = completed(courseCanvasID: courseCanvasID)
        if done { set.insert(itemID) } else { set.remove(itemID) }
        write(set, courseCanvasID: courseCanvasID)
    }

    static func toggle(courseCanvasID: Int, itemID: String) {
        set(!isDone(courseCanvasID: courseCanvasID, itemID: itemID),
            courseCanvasID: courseCanvasID, itemID: itemID)
    }

    /// Auto-complete on open. Never clears a manual un-tick on its own — it only
    /// ever adds — so the user stays in control from the checkbox.
    static func markDoneOnOpen(courseCanvasID: Int, itemID: String) {
        set(true, courseCanvasID: courseCanvasID, itemID: itemID)
    }

    static func markAll(_ itemIDs: [String], courseCanvasID: Int) {
        var set = completed(courseCanvasID: courseCanvasID)
        set.formUnion(itemIDs)
        write(set, courseCanvasID: courseCanvasID)
    }

    static func reset(_ itemIDs: [String], courseCanvasID: Int) {
        var set = completed(courseCanvasID: courseCanvasID)
        set.subtract(itemIDs)
        write(set, courseCanvasID: courseCanvasID)
    }
}
