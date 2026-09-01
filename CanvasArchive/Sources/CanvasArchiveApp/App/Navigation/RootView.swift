//
//  RootView.swift
//  CanvasArchiveApp
//
//  Top-level shell. Chooses between the empty (`WelcomeView`) and loaded states,
//  attaches the archive `ModelContainer` on the loaded branch, and adapts between
//  a three-pane split (macOS / iPad) and a tab-based stack (iPhone).
//
//  Also hosts `SyncSheet` — the guided sync flow reached from the toolbar.
//

import SwiftUI
import SwiftData
import Combine
import CanvasArchiveCore

// MARK: - RootView

struct RootView: View {
    @Environment(AppEnvironment.self) private var env

    var body: some View {
        Group {
            if let container = env.modelContainer {
                LoadedRootView()
                    .modelContainer(container)
            } else {
                WelcomeView()
            }
        }
        .animation(.default, value: env.isArchiveOpen)
    }
}

// MARK: - Loaded shell

private enum RootNav: Hashable {
    case dashboard
    case search
    case course(PersistentIdentifier)
}

struct LoadedRootView: View {
    @Environment(AppEnvironment.self) private var env
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var hSize
    #endif

    @State private var nav: RootNav? = .dashboard
    @State private var compactPath: [PersistentIdentifier] = []
    @State private var search = SearchModel()
    @State private var showSync = false
    @State private var showSettings = false

    var body: some View {
        shell
            .task { search.attach(index: env.searchIndex) }
            .onReceive(NotificationCenter.default.publisher(for: .requestSync)) { _ in showSync = true }
            .sheet(isPresented: $showSync) {
                SyncSheet().environment(env)
                    .modelContainer(env.modelContainer!)
            }
            #if os(iOS)
            .sheet(isPresented: $showSettings) {
                NavigationStack { SettingsView() }
                    .environment(env)
                    .modelContainer(env.modelContainer!)
            }
            #endif
    }

    @ViewBuilder private var shell: some View {
        #if os(macOS)
        splitShell
        #else
        if hSize == .regular { splitShell } else { compactShell }
        #endif
    }

    // MARK: Split (macOS / iPad)

    private var splitShell: some View {
        NavigationSplitView {
            List(selection: $nav) {
                Label("Dashboard", systemImage: "square.grid.2x2").tag(RootNav.dashboard)
                Label("Search", systemImage: "magnifyingglass").tag(RootNav.search)

                Section("Courses") {
                    CourseSidebarList()
                }
            }
            .navigationTitle(env.archiveTitle.isEmpty ? "Archive" : env.archiveTitle)
            .toolbar { toolbarItems }
        } detail: {
            NavigationStack {
                detail(for: nav)
            }
        }
        .searchable(text: $search.query, prompt: "Search this archive")
        .onChange(of: search.query) { _, q in
            if !q.isEmpty { nav = .search }
            search.scheduleSearch()
        }
    }

    @ViewBuilder private func detail(for nav: RootNav?) -> some View {
        switch nav {
        case .dashboard, .none:
            DashboardView(openCourse: { self.nav = .course($0) })
        case .search:
            SearchResultsView(model: search)
        case .course(let id):
            CourseHomeView(courseID: id)
        }
    }

    // MARK: Compact (iPhone)

    private var compactShell: some View {
        TabView {
            NavigationStack(path: $compactPath) {
                DashboardView(openCourse: { compactPath.append($0) })
                    .navigationDestination(for: PersistentIdentifier.self) { CourseHomeView(courseID: $0) }
                    .toolbar { toolbarItems }
            }
            .tabItem { Label("Courses", systemImage: "square.grid.2x2") }

            NavigationStack {
                SearchRootView(model: search)
            }
            .tabItem { Label("Search", systemImage: "magnifyingglass") }

            NavigationStack { SettingsView() }
                .tabItem { Label("Settings", systemImage: "gearshape") }
        }
    }

    // MARK: Toolbar

    @ToolbarContentBuilder private var toolbarItems: some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            Button { showSync = true } label: {
                Label("Sync", systemImage: "arrow.triangle.2.circlepath")
            }
        }
        #if os(macOS)
        ToolbarItem(placement: .automatic) {
            SettingsLink { Label("Settings", systemImage: "gearshape") }
        }
        #else
        ToolbarItem(placement: .topBarLeading) {
            Button { showSettings = true } label: { Label("Settings", systemImage: "gearshape") }
        }
        #endif
    }
}

/// Split out so the `@Query` re-runs independently of the shell's state.
private struct CourseSidebarList: View {
    @Query(sort: \Course.name) private var courses: [Course]

    var body: some View {
        ForEach(courses) { course in
            Label(course.name, systemImage: "book")
                .tag(RootNav.course(course.persistentModelID))
        }
        if courses.isEmpty {
            Text("No courses yet — run a sync")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

// MARK: - Sync sheet

struct SyncSheet: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    @Query(sort: \Course.name) private var trackedCourses: [Course]

    @State private var selected: Set<Int> = []
    @State private var didSeedSelection = false

    private var coord: SyncCoordinator? { env.sync }

    var body: some View {
        NavigationStack {
            Group {
                if let coord {
                    stepContent(coord)
                } else {
                    EmptyStateView(title: "Sync Unavailable",
                                   message: "No archive is open.",
                                   systemImage: "arrow.triangle.2.circlepath")
                }
            }
            .navigationTitle("Sync")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
            }
        }
        .frame(minWidth: 460, minHeight: 520)
        .onAppear(perform: seedSelectionIfNeeded)
    }

    // MARK: Steps

    @ViewBuilder private func stepContent(_ coord: SyncCoordinator) -> some View {
        if coord.runState == .finished, let run = coord.lastRun {
            summaryStep(run, coord: coord)
        } else if coord.isRunning {
            runningStep(coord)
        } else if let plan = coord.currentPlan {
            reviewStep(plan, coord: coord)
        } else {
            pickerStep(coord)
        }
    }

    // 1. Pick courses -----------------------------------------------------

    private func pickerStep(_ coord: SyncCoordinator) -> some View {
        VStack(spacing: 0) {
            if !env.isAuthenticated {
                authNotice
            }
            List {
                Section {
                    ForEach(mergedCourses, id: \.canvasID) { row in
                        Toggle(isOn: binding(for: row.canvasID)) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(row.name)
                                Text(row.subtitle).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                } header: {
                    HStack {
                        Text("Courses")
                        Spacer()
                        Button("Refresh from Canvas") { coord.loadCourses() }
                            .buttonStyle(.borderless)
                            .disabled(!env.isAuthenticated || coord.runState == .loadingCourses)
                    }
                }
                if coord.runState == .loadingCourses {
                    HStack { ProgressView(); Text("Contacting Canvas…").foregroundStyle(.secondary) }
                }
                if let err = coord.lastError {
                    Label(err, systemImage: "exclamationmark.triangle").foregroundStyle(.red)
                }
            }
        }
        .safeAreaInset(edge: .bottom) {
            HStack {
                Text("\(selected.count) selected").foregroundStyle(.secondary)
                Spacer()
                Button("Continue") { coord.buildPlan(selected: Array(selected)) }
                    .buttonStyle(.borderedProminent)
                    .disabled(selected.isEmpty)
            }
            .padding()
            .background(.bar)
        }
    }

    // 2. Review plan ----------------------------------------------------

    private func reviewStep(_ plan: SyncPlanSummary, coord: SyncCoordinator) -> some View {
        List {
            Section("Summary") {
                LabeledContent("Courses", value: "\(plan.courseCount)")
                LabeledContent("New items", value: "\(plan.newItems)")
                LabeledContent("Updated items", value: "\(plan.updatedItems)")
                LabeledContent("Assets", value: "\(plan.assetCount)")
                LabeledContent("Estimated download", value: Format.bytes(plan.estimatedBytes))
            }
            Section("Per course") {
                ForEach(plan.lines) { line in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(line.courseName)
                        Text("\(line.newItems) new · \(line.updatedItems) updated · \(Format.bytes(line.estimatedBytes))")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
        .safeAreaInset(edge: .bottom) {
            HStack {
                Button("Back") { coord.reset() }
                Spacer()
                Button("Start Sync") { coord.startSync() }
                    .buttonStyle(.borderedProminent)
            }
            .padding()
            .background(.bar)
        }
    }

    // 3. Running ------------------------------------------------------

    private func runningStep(_ coord: SyncCoordinator) -> some View {
        VStack(alignment: .leading, spacing: Spacing.l) {
            if let phase = coord.phase {
                Label(phase.label, systemImage: phase.symbolName).font(.headline)
            }
            ProgressView(value: coord.progressFraction)
            Text("\(Format.bytes(coord.bytesDownloaded)) downloaded")
                .font(.caption).foregroundStyle(.secondary)

            List(coord.orderedPerCourse) { status in
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(status.courseName)
                        Spacer()
                        Text(status.phase?.label ?? "Waiting")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    ProgressView(value: status.fraction)
                    if !status.detail.isEmpty {
                        Text(status.detail).font(.caption2).foregroundStyle(.secondary)
                    }
                }
            }
            .listStyle(.plain)
        }
        .padding()
        .safeAreaInset(edge: .bottom) {
            HStack {
                Spacer()
                Button("Cancel", role: .destructive) { coord.cancel() }
            }
            .padding()
            .background(.bar)
        }
    }

    // 4. Summary ----------------------------------------------------

    private func summaryStep(_ run: SyncRunResult, coord: SyncCoordinator) -> some View {
        List {
            Section {
                Label(run.wasCancelled ? "Sync cancelled" : "Sync complete",
                      systemImage: run.wasCancelled ? "xmark.circle" : "checkmark.seal")
                .font(.headline)
                .foregroundStyle(run.wasCancelled ? Palette.warn : Palette.ok)
            }
            Section("Results") {
                LabeledContent("Items discovered", value: "\(run.itemsDiscovered)")
                LabeledContent("Items updated", value: "\(run.itemsUpdated)")
                LabeledContent("Downloaded", value: Format.bytes(run.bytesDownloaded))
                LabeledContent("Requests", value: "\(run.requestCount)")
                LabeledContent("Failures", value: "\(run.failureCount)")
                LabeledContent("Duration",
                               value: run.finishedAt.timeIntervalSince(run.startedAt)
                                .formatted(.number.precision(.fractionLength(1))) + " s")
            }
        }
        .safeAreaInset(edge: .bottom) {
            HStack {
                Button("Sync More") { coord.reset() }
                Spacer()
                Button("Done") { coord.reset(); dismiss() }
                    .buttonStyle(.borderedProminent)
            }
            .padding()
            .background(.bar)
        }
    }

    // MARK: Support

    private var authNotice: some View {
        HStack(spacing: Spacing.s) {
            Image(systemName: "lock.fill")
            Text("Sign in on the Settings screen to fetch new content. You can still re-plan from local data.")
                .font(.caption)
            Spacer()
        }
        .padding()
        .background(Palette.warn.opacity(0.12))
    }

    private struct CourseRow: Identifiable {
        var id: Int { canvasID }
        var canvasID: Int
        var name: String
        var subtitle: String
    }

    /// Union of already-tracked courses and anything discovery returned.
    private var mergedCourses: [CourseRow] {
        var rows: [Int: CourseRow] = [:]
        for c in trackedCourses {
            rows[c.canvasID] = CourseRow(canvasID: c.canvasID, name: c.name,
                                        subtitle: [c.courseCode, c.term ?? ""].filter { !$0.isEmpty }.joined(separator: " · "))
        }
        for d in coord?.discoveredCourses ?? [] {
            rows[d.canvasID] = CourseRow(canvasID: d.canvasID, name: d.name,
                                        subtitle: [d.courseCode, d.term ?? "", d.isTracked ? "" : "new"]
                                            .filter { !$0.isEmpty }.joined(separator: " · "))
        }
        return rows.values.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    private func binding(for canvasID: Int) -> Binding<Bool> {
        Binding(
            get: { selected.contains(canvasID) },
            set: { isOn in
                if isOn { selected.insert(canvasID) } else { selected.remove(canvasID) }
            }
        )
    }

    private func seedSelectionIfNeeded() {
        guard !didSeedSelection else { return }
        didSeedSelection = true
        selected = Set(trackedCourses.filter(\.selectedForSync).map(\.canvasID))
    }
}
