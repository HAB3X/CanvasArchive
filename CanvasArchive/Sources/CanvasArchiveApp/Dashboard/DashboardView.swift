//
//  DashboardView.swift
//  CanvasArchiveApp
//
//  The archive landing screen: every course as a card grid or a compact list.
//

import SwiftUI
import SwiftData
import CanvasArchiveCore

struct DashboardView: View {
    /// Called when a course is chosen; the container decides how to navigate.
    var openCourse: (PersistentIdentifier) -> Void

    @Environment(AppEnvironment.self) private var env
    @Query(sort: \Course.name) private var courses: [Course]

    @AppStorage("dashboard.layout") private var layoutRaw = Layout.grid.rawValue
    @State private var termFilter: String?

    private enum Layout: String, CaseIterable { case grid, list }
    private var layout: Layout { Layout(rawValue: layoutRaw) ?? .grid }

    private let columns = [GridItem(.adaptive(minimum: 260, maximum: 360), spacing: Spacing.l)]

    var body: some View {
        Group {
            if courses.isEmpty {
                EmptyStateView(title: "No Courses Yet",
                               message: env.isAuthenticated
                                    ? "Run a sync to pull your courses into this archive."
                                    : "Sign in on the Settings screen, then run a sync.",
                               systemImage: "books.vertical") {
                    Button("Open Sync") {
                        NotificationCenter.default.post(name: .requestSync, object: nil)
                    }
                    .buttonStyle(.borderedProminent)
                }
            } else {
                content
            }
        }
        .navigationTitle("Dashboard")
        .toolbar { toolbar }
    }

    // MARK: Content

    @ViewBuilder private var content: some View {
        switch layout {
        case .grid:
            ScrollView {
                syncBanner.padding([.horizontal, .top])
                LazyVGrid(columns: columns, spacing: Spacing.l) {
                    ForEach(filteredCourses) { course in
                        CourseCardView(course: course) { openCourse(course.persistentModelID) }
                    }
                }
                .padding(Spacing.l)
            }
        case .list:
            List {
                syncBanner
                ForEach(filteredCourses) { course in
                    CourseCardView(course: course, style: .row) { openCourse(course.persistentModelID) }
                }
            }
        }
    }

    /// Slim in-place progress strip while a sync runs; otherwise nothing.
    @ViewBuilder private var syncBanner: some View {
        if let coord = env.sync, coord.isRunning {
            HStack(spacing: Spacing.s) {
                ProgressView(value: coord.progressFraction).frame(width: 120)
                Text(coord.phase?.label ?? "Syncing…").font(.caption)
                Spacer()
                Button("View") { NotificationCenter.default.post(name: .requestSync, object: nil) }
                    .buttonStyle(.borderless)
            }
            .padding(Spacing.s)
            .background(Palette.info.opacity(0.1), in: RoundedRectangle(cornerRadius: Radius.s))
        }
    }

    // MARK: Toolbar

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItem {
            Menu {
                Picker("Layout", selection: $layoutRaw) {
                    Label("Grid", systemImage: "square.grid.2x2").tag(Layout.grid.rawValue)
                    Label("List", systemImage: "list.bullet").tag(Layout.list.rawValue)
                }
                .pickerStyle(.inline)

                if !terms.isEmpty {
                    Divider()
                    Picker("Term", selection: $termFilter) {
                        Text("All Terms").tag(String?.none)
                        ForEach(terms, id: \.self) { term in
                            Text(term).tag(String?.some(term))
                        }
                    }
                }
            } label: {
                Label("View Options", systemImage: "line.3.horizontal.decrease.circle")
            }
        }
    }

    // MARK: Filtering

    private var terms: [String] {
        Set(courses.compactMap(\.term)).sorted()
    }

    private var filteredCourses: [Course] {
        let base = termFilter.map { term in courses.filter { $0.term == term } } ?? courses
        // Favorites first, then alphabetical.
        return base.sorted { a, b in
            if a.isFavorite != b.isFavorite { return a.isFavorite }
            return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
        }
    }
}
