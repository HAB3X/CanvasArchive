//
//  SearchResultsView.swift
//  CanvasArchiveApp
//
//  Grouped full-text results. Tapping a hit resolves `SearchHit.deepLinkPath`
//  (archive-root-relative) and opens it in the appropriate local viewer.
//

import SwiftUI
import SwiftData
import CanvasArchiveCore

// MARK: - iPhone tab wrapper

struct SearchRootView: View {
    @Bindable var model: SearchModel

    var body: some View {
        SearchResultsView(model: model)
            .searchable(text: $model.query, prompt: "Search this archive")
            .onChange(of: model.query) { _, _ in model.scheduleSearch() }
            .navigationTitle("Search")
    }
}

// MARK: - Results

struct SearchResultsView: View {
    let model: SearchModel

    @Environment(AppEnvironment.self) private var env
    @Query private var courses: [Course]

    @State private var openTarget: IdentifiedURL?

    var body: some View {
        Group {
            if model.query.trimmingCharacters(in: .whitespaces).count < 2 {
                EmptyStateView(title: "Search Your Archive",
                               message: "Find pages, assignments, announcements, discussions and files across every synced course. Everything is matched offline.",
                               systemImage: "magnifyingglass")
            } else if model.isSearching && model.results.isEmpty {
                ProgressView("Searching…")
            } else if model.results.isEmpty {
                EmptyStateView(title: "No Matches",
                               message: "Nothing in this archive matches “\(model.query)”.",
                               systemImage: "questionmark.folder")
            } else {
                resultList
            }
        }
        .navigationTitle("Search")
        .sheet(item: $openTarget) { target in
            NavigationStack {
                DeepLinkViewer(url: target.url)
                    .navigationTitle(target.url.lastPathComponent)
                    #if os(iOS)
                    .navigationBarTitleDisplayMode(.inline)
                    #endif
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Done") { openTarget = nil }
                        }
                    }
            }
        }
    }

    private var resultList: some View {
        List {
            ForEach(groupedByCourse, id: \.key) { group in
                Section(courseName(for: group.key)) {
                    ForEach(group.value) { hit in
                        Button { open(hit) } label: { row(hit) }
                            .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    private func row(_ hit: SearchHit) -> some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            HStack {
                Text(hit.title).font(.headline)
                Spacer()
                Badge(text: hit.kind.capitalized, tint: Palette.info)
            }
            Text(AttributedString(fts5Snippet: hit.snippet))
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .lineLimit(3)
        }
        .padding(.vertical, Spacing.xxs)
    }

    // MARK: Grouping

    private var groupedByCourse: [(key: Int, value: [SearchHit])] {
        Dictionary(grouping: model.results, by: \.courseCanvasID)
            .map { (key: $0.key, value: $0.value.sorted { $0.rank > $1.rank }) }
            .sorted { courseName(for: $0.key) < courseName(for: $1.key) }
    }

    private func courseName(for canvasID: Int) -> String {
        courses.first { $0.canvasID == canvasID }?.name ?? "Course \(canvasID)"
    }

    // MARK: Deep link

    private func open(_ hit: SearchHit) {
        guard let url = env.url(forRelativePath: hit.deepLinkPath) else { return }
        openTarget = IdentifiedURL(url: url)
    }
}

/// `sheet(item:)` needs an `Identifiable`; wrap the resolved file URL.
struct IdentifiedURL: Identifiable {
    let url: URL
    var id: String { url.absoluteString }
}

// MARK: - Deep-link viewer routing

/// Picks a local viewer for an archive file URL by extension. Shared by search
/// and (via `AssetLinkButton`) the course screens.
struct DeepLinkViewer: View {
    let url: URL
    @Environment(AppEnvironment.self) private var env

    var body: some View {
        switch category {
        case .html:
            LocalHTMLView(source: .file(url), readAccessRoot: env.archiveRoot)
        case .video:
            MediaPlayerView(content: .localVideo(url))
        case .other:
            QuickLookPreview(url: url)
        }
    }

    private enum Category { case html, video, other }
    private var category: Category {
        switch url.pathExtension.lowercased() {
        case "html", "htm", "xhtml": .html
        case "mp4", "mov", "m4v": .video
        default: .other
        }
    }
}
