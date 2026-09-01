//
//  QuickOpenView.swift
//  CanvasArchiveApp
//
//  Cmd+K: type a few letters of a course name/code, hit Return, land on it —
//  no more hunting through the sidebar for a specific course.
//

import SwiftUI
import SwiftData
import CanvasArchiveCore

struct QuickOpenView: View {
    let courses: [Course]
    let onSelect: (PersistentIdentifier) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @FocusState private var searchFocused: Bool

    private var results: [Course] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else {
            return courses.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        }
        return courses
            .filter { $0.name.localizedCaseInsensitiveContains(q) || $0.courseCode.localizedCaseInsensitiveContains(q) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: Spacing.s) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Jump to a course…", text: $query)
                    .textFieldStyle(.plain)
                    .focused($searchFocused)
                    .onSubmit { selectFirst() }
                Button("Esc") { dismiss() }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .keyboardShortcut(.cancelAction)
            }
            .font(.title3)
            .padding(Spacing.m)

            Divider()

            if results.isEmpty {
                Text("No matching courses").font(.callout).foregroundStyle(.secondary).padding()
            } else {
                List(results) { course in
                    Button {
                        onSelect(course.persistentModelID)
                        dismiss()
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(course.name).lineLimit(1).truncationMode(.tail)
                                if !course.courseCode.isEmpty {
                                    Text(course.courseCode).font(.caption).foregroundStyle(.secondary)
                                        .lineLimit(1).truncationMode(.tail)
                                }
                            }
                            Spacer(minLength: Spacing.s)
                            if course.isFavorite {
                                Image(systemName: "star.fill").foregroundStyle(.yellow).font(.caption)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                }
                .listStyle(.plain)
            }
        }
        .frame(minWidth: 460, idealHeight: 360, maxHeight: 420)
        .onAppear { searchFocused = true }
    }

    private func selectFirst() {
        guard let first = results.first else { return }
        onSelect(first.persistentModelID)
        dismiss()
    }
}
