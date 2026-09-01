//
//  SearchModel.swift
//  CanvasArchiveApp
//
//  Debounced full-text search over the archive's FTS5 index.
//

import Foundation
import Observation
import CanvasArchiveCore

@MainActor
@Observable
final class SearchModel {

    var query: String = ""
    var scopeCourseCanvasID: Int?

    private(set) var results: [SearchHit] = []
    private(set) var isSearching = false
    private(set) var lastError: String?

    private var index: (any FullTextIndexing)?
    private var debounceTask: Task<Void, Never>?

    func attach(index: (any FullTextIndexing)?) {
        self.index = index
    }

    /// Call on every keystroke / scope change. Debounces 250 ms, then queries the
    /// index off the main actor.
    func scheduleSearch() {
        debounceTask?.cancel()

        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2, let index else {
            results = []
            isSearching = false
            return
        }
        let scope = scopeCourseCanvasID

        debounceTask = Task { [self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }

            isSearching = true
            defer { isSearching = false }
            do {
                let hits = try await index.search(trimmed, courseCanvasID: scope, limit: 100)
                guard !Task.isCancelled else { return }
                self.results = hits
                self.lastError = nil
            } catch is CancellationError {
                // superseded
            } catch {
                self.lastError = error.localizedDescription
            }
        }
    }

    func clear() {
        query = ""
        results = []
        lastError = nil
        debounceTask?.cancel()
    }
}
