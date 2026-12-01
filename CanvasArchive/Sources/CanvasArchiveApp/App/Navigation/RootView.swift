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
    case whatIf
    case calendar
    case stats
    case inbox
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
    @State private var showQuickOpen = false
    @State private var showQueue = false
    @State private var showWebSignIn = false

    @AppStorage("sync.autoSync") private var autoSyncEnabled = false
    @Query(sort: \Course.name) private var allCourses: [Course]

    var body: some View {
        shell
            .task { search.attach(index: env.searchIndex) }
            .task { await autoSyncLoop() }
            .task {
                switch env.takeAfterSetup() {
                case .chooseCourses: showSync = true
                case .signInAnotherWay: showSettings = true
                case nil: break
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .requestSync)) { _ in showSync = true }
            .onReceive(NotificationCenter.default.publisher(for: .requestSignIn)) { _ in
                // No address on record yet: only the settings sheet can take one.
                if env.canvasBaseURL != nil { showWebSignIn = true } else { showSettings = true }
            }
            .onReceive(NotificationCenter.default.publisher(for: .requestQuickOpen)) { _ in showQuickOpen = true }
            .onReceive(NotificationCenter.default.publisher(for: .requestDownloadQueue)) { _ in showQueue = true }
            .sheet(isPresented: $showSync) {
                SyncSheet().environment(env)
                    .modelContainer(env.modelContainer!)
            }
            .sheet(isPresented: $showSettings) {
                NavigationStack { SettingsView() }
                    .environment(env)
                    .modelContainer(env.modelContainer!)
            }
            .sheet(isPresented: $showQuickOpen) {
                QuickOpenView(courses: allCourses) { id in
                    nav = .course(id)
                    compactPath = [id]
                }
            }
            .sheet(isPresented: $showWebSignIn) {
                if let baseURL = env.canvasBaseURL {
                    CanvasSignInSheet(baseURL: baseURL) { showSettings = true }
                        .environment(env)
                }
            }
            .sheet(isPresented: $showQueue) {
                DownloadQueueView().environment(env)
                    .modelContainer(env.modelContainer!)
            }
            .alert("Sign-In Expired",
                   isPresented: Binding(get: { env.credentialNeedsAttention },
                                        set: { if !$0 { env.acknowledgeCredentialWarning() } })) {
                Button("Sign In Again") {
                    env.acknowledgeCredentialWarning()
                    NotificationCenter.default.post(name: .requestSignIn, object: nil)
                }
                Button("Later", role: .cancel) { env.acknowledgeCredentialWarning() }
            } message: {
                Text("Canvas has signed you out, which it does after a while. Sign in again to keep your archive up to date.")
            }
    }

    @ViewBuilder private var shell: some View {
        #if os(macOS)
        splitShell
        #else
        if hSize == .regular { splitShell } else { compactShell }
        #endif
    }

    // MARK: Split (macOS / iPad)

    /// `inbox/index.html`, written by the sync once the Inbox has been fetched.
    private var inboxPage: URL? {
        guard let root = env.archiveRoot else { return nil }
        let page = root.appendingPathComponent("inbox/index.html")
        return FileManager.default.fileExists(atPath: page.path) ? page : nil
    }

    private var splitShell: some View {
        NavigationSplitView {
            List(selection: $nav) {
                Label("Dashboard", systemImage: "square.grid.2x2").tag(RootNav.dashboard)
                Label("Search", systemImage: "magnifyingglass").tag(RootNav.search)
                Label("What-If", systemImage: "chart.line.uptrend.xyaxis").tag(RootNav.whatIf)
                Label("Calendar", systemImage: "calendar").tag(RootNav.calendar)
                Label("Stats", systemImage: "chart.bar.xaxis").tag(RootNav.stats)
                if inboxPage != nil {
                    Label("Inbox", systemImage: "tray").tag(RootNav.inbox)
                }

                Section("Courses") {
                    CourseSidebarList(organisations: false)
                }
                Section("Organisations") {
                    CourseSidebarList(organisations: true)
                }
            }
            .safeAreaInset(edge: .bottom) { VideoCompressionStatus(service: env.compression) }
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
        case .whatIf:
            DegreeWhatIfView()
        case .calendar:
            CalendarTimelineView(openCourse: { self.nav = .course($0) })
        case .stats:
            DegreeStatsView()
        case .inbox:
            if let inbox = inboxPage {
                LocalHTMLView(source: .file(inbox), readAccessRoot: env.archiveRoot)
                    .navigationTitle("Inbox")
            }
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

    // MARK: Auto-sync

    /// While the app is open, "Automatic daily sync" is this hourly check; the
    /// daily launchd job (DailySync.swift) covers the time it's closed. Both
    /// share the last-run date, so a day gets one sync.
    private func autoSyncLoop() async {
        #if os(macOS)
        DailySyncJob.refresh(enabled: autoSyncEnabled)
        #endif
        while !Task.isCancelled {
            checkAutoSyncIfDue()
            try? await Task.sleep(for: .seconds(3600))
        }
    }

    private func checkAutoSyncIfDue() {
        // `quickSync` itself no-ops if another sync is already in flight, so
        // this doesn't need to duplicate that guard — just skip while a
        // sync is visibly running so we don't get counted as a second one.
        guard autoSyncEnabled, env.isAuthenticated, let sync = env.sync, !sync.isRunning else { return }

        let key = DailySyncSchedule.lastRunKey
        guard DailySyncSchedule.isDue(lastRun: UserDefaults.standard.object(forKey: key) as? Date) else { return }

        let courseIDs = allCourses.filter(\.selectedForSync).map(\.canvasID)
        guard !courseIDs.isEmpty else { return }

        UserDefaults.standard.set(Date.now, forKey: key)
        sync.quickSync(courseCanvasIDs: courseIDs)
        Task {
            while sync.isBusy { try? await Task.sleep(for: .seconds(5)) }
            await SyncNotifier.notifyFinished(sync)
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
            Button { showSettings = true } label: { Label("Settings", systemImage: "gearshape") }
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
    let organisations: Bool
    @Query(sort: \Course.name) private var allCourses: [Course]
    private var courses: [Course] { allCourses.filter { $0.isOrganisation == organisations } }

    var body: some View {
        ForEach(courses) { course in
            Label(course.name, systemImage: "book")
                .lineLimit(1)
                .truncationMode(.tail)
                .tag(RootNav.course(course.persistentModelID))
        }
        if courses.isEmpty, !organisations {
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
    /// Feature 5 — expansion state of the post-sync "What changed" breakdown.
    @State private var whatChangedExpanded = true
    /// Video settings for this download, seeded from the archive's defaults.
    @State private var videoHeight = MediaPreferences.default.maxVideoHeight
    @State private var compressVideos = MediaPreferences.default.compressVideos
    @State private var saveLectureAudio = MediaPreferences.default.saveLectureAudio
    @State private var downloadYouTube = MediaPreferences.default.youtube == .downloadAndLocalize
    @State private var didSeedVideoSettings = false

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
        } else if coord.runState == .planning {
            // "Continue" / "Sync & Download All" was pressed: discovery + diff
            // against Canvas can take a while. Block the picker so it doesn't
            // look frozen.
            busyStep("Analyzing your courses…",
                     detail: "Checking Canvas for what's new since your last sync.")
        } else if let plan = coord.currentPlan {
            reviewStep(plan, coord: coord)
        } else {
            pickerStep(coord)
        }
    }

    private func busyStep(_ title: String, detail: String) -> some View {
        VStack(spacing: Spacing.m) {
            ProgressView().controlSize(.large)
            Text(title).font(.headline)
            Text(detail)
                .font(.callout).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(Spacing.xl)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // 1. Pick courses -----------------------------------------------------

    private func pickerStep(_ coord: SyncCoordinator) -> some View {
        VStack(spacing: 0) {
            if !env.isAuthenticated {
                authNotice
            }
            List {
                Section {
                    ForEach(mergedCourses.filter { !$0.isOrganisation }, id: \.canvasID) { courseToggle($0) }
                } header: {
                    HStack {
                        Text("Courses")
                        Spacer()
                        Button("Refresh from Canvas") { coord.loadCourses() }
                            .buttonStyle(.borderless)
                            .disabled(!env.isAuthenticated || coord.runState == .loadingCourses)
                    }
                }
                let organisations = mergedCourses.filter(\.isOrganisation)
                if !organisations.isEmpty {
                    Section("Organisations") {
                        ForEach(organisations, id: \.canvasID) { courseToggle($0) }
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
            VStack(spacing: Spacing.s) {
                HStack {
                    Text("\(selected.count) selected").foregroundStyle(.secondary)
                    Spacer()
                    Button("Continue") { coord.buildPlan(selected: Array(selected)) }
                        .buttonStyle(.borderedProminent)
                        .disabled(selected.isEmpty)
                }
                // Organisations (student hubs, tutorials) are left out; tick them to include.
                let courses = mergedCourses.filter { !$0.isOrganisation }
                Button {
                    let all = courses.map(\.canvasID)
                    selected = Set(all)
                    coord.syncAll(courseCanvasIDs: all)
                    NotificationCenter.default.post(name: .requestDownloadQueue, object: nil)
                } label: {
                    Label("Queue All Courses (\(courses.count))", systemImage: "arrow.down.circle.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(courses.isEmpty || !env.isAuthenticated)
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
            Section {
                Picker("Video quality", selection: $videoHeight) {
                    ForEach(VideoQuality.choices, id: \.height) { q in
                        Text(q.label).tag(q.height)
                    }
                }
                Toggle("Download YouTube videos", isOn: $downloadYouTube)
                Toggle("Compress videos after download", isOn: $compressVideos)
                Toggle("Also save an audio-only copy of each lecture", isOn: $saveLectureAudio)
            } header: {
                Text("Videos")
            } footer: {
                Text("Lecture and YouTube videos are saved at the closest quality at or below your choice. "
                     + "Compression re-encodes each one to HEVC and keeps it only if it is at least "
                     + "15% smaller; your course files are never changed.")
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
        .onAppear { seedVideoSettings() }
        .safeAreaInset(edge: .bottom) {
            HStack {
                Button("Back") { coord.reset() }
                Spacer()
                Button("Start Sync") { coord.startSync(media: saveVideoSettings()) }
                    .buttonStyle(.borderedProminent)
            }
            .padding()
            .background(.bar)
        }
    }

    /// This download's video settings, also saved as the archive's defaults so
    /// one-click course syncs and the next download start from them.
    private func saveVideoSettings() -> MediaPreferences? {
        guard let archive = env.currentArchiveRecord() else { return nil }
        var media = archive.mediaPreferences
        media.maxVideoHeight = videoHeight
        media.compressVideos = compressVideos
        media.saveLectureAudio = saveLectureAudio
        media.youtube = downloadYouTube ? .downloadAndLocalize : .embedLinkOnly
        archive.mediaPreferences = media
        return media
    }

    private func seedVideoSettings() {
        guard !didSeedVideoSettings, let media = env.currentArchiveRecord()?.mediaPreferences else { return }
        didSeedVideoSettings = true
        videoHeight = media.maxVideoHeight
        compressVideos = media.compressVideos
        saveLectureAudio = media.saveLectureAudio
        downloadYouTube = media.youtube == .downloadAndLocalize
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
                if run.unavailableCount > 0 {
                    LabeledContent("Not available from Canvas", value: "\(run.unavailableCount)")
                        .help("Linked files your teachers have restricted or deleted. Nothing went wrong; Canvas won't give them to you.")
                }
                LabeledContent("Duration",
                               value: run.finishedAt.timeIntervalSince(run.startedAt)
                                .formatted(.number.precision(.fractionLength(1))) + " s")
            }
            if !run.keptEdits.isEmpty {
                Section("Your edited files were kept") {
                    ForEach(run.keptEdits, id: \.self) { Text($0) }
                }
            }

            // Feature 5 — per-course "what changed". New/updated counts come
            // from the plan lines when present; otherwise fall back to the
            // items each course actually completed.
            let breakdown = coord.orderedPerCourse
            if !breakdown.isEmpty {
                Section {
                    DisclosureGroup(isExpanded: $whatChangedExpanded) {
                        ForEach(breakdown) { status in
                            let line = coord.currentPlan?.lines.first { $0.courseCanvasID == status.courseCanvasID }
                            VStack(alignment: .leading, spacing: 2) {
                                HStack {
                                    Text(status.courseName)
                                    Spacer()
                                    if status.stage == .failed {
                                        Text("failed").font(.caption2).foregroundStyle(Palette.bad)
                                    }
                                }
                                if let line {
                                    Text("\(line.newItems) new · \(line.updatedItems) updated · \(status.unitsCompleted) synced · \(Format.bytes(status.bytesDownloaded))")
                                        .font(.caption).foregroundStyle(.secondary)
                                } else {
                                    Text("\(status.unitsCompleted) of \(status.unitsTotal) items · \(Format.bytes(status.bytesDownloaded))")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                    } label: {
                        Text("What changed — \(breakdown.count) course\(breakdown.count == 1 ? "" : "s")")
                    }
                }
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
        var isOrganisation: Bool
    }

    private func courseToggle(_ row: CourseRow) -> some View {
        Toggle(isOn: binding(for: row.canvasID)) {
            VStack(alignment: .leading, spacing: 2) {
                Text(row.name)
                Text(row.subtitle).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    /// Union of already-tracked courses and anything discovery returned.
    private var mergedCourses: [CourseRow] {
        var rows: [Int: CourseRow] = [:]
        for c in trackedCourses {
            rows[c.canvasID] = CourseRow(canvasID: c.canvasID, name: c.name,
                                        subtitle: [c.courseCode, c.term ?? ""].filter { !$0.isEmpty }.joined(separator: " · "),
                                        isOrganisation: c.isOrganisation)
        }
        for d in coord?.discoveredCourses ?? [] {
            rows[d.canvasID] = CourseRow(canvasID: d.canvasID, name: d.name,
                                        subtitle: [d.courseCode, d.term ?? "", d.isTracked ? "" : "new"]
                                            .filter { !$0.isEmpty }.joined(separator: " · "),
                                        isOrganisation: d.isOrganisation)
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
