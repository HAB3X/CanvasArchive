//
//  ModuleArrangement.swift
//  CanvasArchiveApp
//
//  The student's own order and names for a course's modules, kept on top of
//  Canvas's (which a sync never changes). A module Canvas adds later goes at
//  the end; one it removes is dropped from the order.
//

import SwiftUI
import CanvasArchiveCore

struct ModuleArrangement: Codable, Equatable {
    var order: [Int] = []
    var names: [Int: String] = [:]

    static func key(courseCanvasID: Int) -> String { "modules.arrangement.\(courseCanvasID)" }

    static func load(courseCanvasID: Int, defaults: UserDefaults = .standard) -> ModuleArrangement {
        defaults.data(forKey: key(courseCanvasID: courseCanvasID))
            .flatMap { try? JSONDecoder().decode(ModuleArrangement.self, from: $0) } ?? ModuleArrangement()
    }

    func save(courseCanvasID: Int, defaults: UserDefaults = .standard) {
        if self == ModuleArrangement() {
            defaults.removeObject(forKey: Self.key(courseCanvasID: courseCanvasID))
        } else {
            defaults.set(try? JSONEncoder().encode(self), forKey: Self.key(courseCanvasID: courseCanvasID))
        }
    }

    /// Canvas ids in display order: the student's order, then any module not
    /// in it by Canvas position.
    func arrangedIDs(canvas: [(id: Int, position: Int)]) -> [Int] {
        let present = Set(canvas.map(\.id))
        let mine = order.filter(present.contains)
        let rest = canvas.filter { !mine.contains($0.id) }.sorted { $0.position < $1.position }.map(\.id)
        return mine + rest
    }

    func arranged(_ modules: [Module]) -> [Module] {
        let byID = Dictionary(modules.map { ($0.canvasID, $0) }, uniquingKeysWith: { a, _ in a })
        return arrangedIDs(canvas: modules.map { ($0.canvasID, $0.position) }).compactMap { byID[$0] }
    }

    func name(of module: Module) -> String {
        names[module.canvasID].flatMap { $0.isEmpty ? nil : $0 } ?? module.name
    }
}

/// Sheet: drag modules into your own order and rename them.
struct ArrangeModulesSheet: View {
    let courseCanvasID: Int
    let modules: [Module]
    var onDone: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var ids: [Int] = []
    @State private var names: [Int: String] = [:]

    var body: some View {
        NavigationStack {
            List {
                ForEach(ids, id: \.self) { id in
                    if let module = modules.first(where: { $0.canvasID == id }) {
                        TextField(module.name, text: Binding(get: { names[id] ?? "" }, set: { names[id] = $0 }))
                            .accessibilityLabel("Name for \(module.name)")
                    }
                }
                .onMove { ids.move(fromOffsets: $0, toOffset: $1) }
            }
            .navigationTitle("Arrange Modules")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        let trimmed = names.compactMapValues { n -> String? in
                            let t = n.trimmingCharacters(in: .whitespacesAndNewlines)
                            return t.isEmpty ? nil : t
                        }
                        ModuleArrangement(order: ids, names: trimmed).save(courseCanvasID: courseCanvasID)
                        onDone()
                        dismiss()
                    }
                }
                ToolbarItem(placement: .automatic) {
                    Button("Use Canvas's Order and Names") {
                        ids = modules.sorted { $0.position < $1.position }.map(\.canvasID)
                        names = [:]
                    }
                }
            }
            .onAppear {
                let current = ModuleArrangement.load(courseCanvasID: courseCanvasID)
                ids = current.arranged(modules).map(\.canvasID)
                names = current.names
            }
        }
        .frame(minWidth: 420, minHeight: 420)
    }
}
