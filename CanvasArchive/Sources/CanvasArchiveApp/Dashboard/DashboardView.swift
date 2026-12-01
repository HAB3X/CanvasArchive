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
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \Course.name) private var courses: [Course]

    @AppStorage("dashboard.layout") private var layoutRaw = Layout.grid.rawValue
    @AppStorage("dashboard.sort") private var sortRaw = SortMode.name.rawValue
    @AppStorage(GradeCountryPreference.key) private var gradeCountryRaw = GradeCountry.australia.rawValue
    @State private var termFilter: String?
    @State private var groupFilter: String?
    @State private var groupingCourse: Course?
    @State private var groupName = ""

    private enum SortMode: String, CaseIterable {
        case name, gradeHighToLow, gradeLowToHigh, term
        var label: String {
            switch self {
            case .name: "Name (A–Z)"
            case .gradeHighToLow: "Grade (High to Low)"
            case .gradeLowToHigh: "Grade (Low to High)"
            case .term: "Term"
            }
        }
    }
    private var sortMode: SortMode { SortMode(rawValue: sortRaw) ?? .name }
    private var gradeCountry: GradeCountry { GradeCountry(rawValue: gradeCountryRaw) ?? .australia }

    @State private var isSelecting = false
    @State private var selectedCourseIDs: Set<PersistentIdentifier> = []
    @State private var showBulkRedownloadConfirm = false
    @State private var showBulkDeleteConfirm = false

    private enum Layout: String, CaseIterable { case grid, list }
    private var layout: Layout { Layout(rawValue: layoutRaw) ?? .grid }

    private let columns = [GridItem(.adaptive(minimum: 240, maximum: 340), spacing: Spacing.l, alignment: .top)]

    @AppStorage("dashboard.upcomingExpanded") private var upcomingExpanded = true

    var body: some View {
        VStack(spacing: 0) {
            globalSyncBar
            upcomingStrip
            dashboardBody
        }
        .alert("Group for \(groupingCourse?.name ?? "course")",
               isPresented: Binding(get: { groupingCourse != nil }, set: { if !$0 { groupingCourse = nil } })) {
            TextField("Group name, e.g. Finance", text: $groupName)
            Button("Save") { if let course = groupingCourse { setGroup(course, groupName) } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("File this course under a name of your own. Filter by it in View Options.")
        }
    }

    // MARK: Upcoming strip

    /// Assignments across every non-dropped course whose due date lands in the
    /// next 7 days. Sits between the sync bar and the course grid so "what's due
    /// soon" is visible without opening the calendar. Hidden when nothing is due.
    private struct UpcomingItem: Identifiable {
        let id: PersistentIdentifier
        let courseID: PersistentIdentifier
        let courseName: String
        let title: String
        let dueAt: Date
    }

    private var upcomingItems: [UpcomingItem] {
        let now = Date.now
        guard let horizon = Calendar.current.date(byAdding: .day, value: 7, to: now) else { return [] }
        var out: [UpcomingItem] = []
        for course in courses where course.outcome != .dropped {
            for a in course.assignments {
                guard let due = a.dueAt, due >= now, due <= horizon else { continue }
                out.append(UpcomingItem(id: a.persistentModelID,
                                        courseID: course.persistentModelID,
                                        courseName: course.name,
                                        title: a.name,
                                        dueAt: due))
            }
        }
        return out.sorted { $0.dueAt < $1.dueAt }
    }

    private func relativeDue(_ date: Date) -> String {
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .full
        return f.localizedString(for: date, relativeTo: .now)
    }

    @ViewBuilder private var upcomingStrip: some View {
        let items = upcomingItems
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: Spacing.xs) {
                Button {
                    withAnimation { upcomingExpanded.toggle() }
                } label: {
                    HStack(spacing: Spacing.s) {
                        Image(systemName: "clock.badge.exclamationmark")
                            .foregroundStyle(Palette.warn)
                        Text("Upcoming").font(.sectionHeader)
                        Text("\(items.count)")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                        Spacer()
                        Image(systemName: upcomingExpanded ? "chevron.up" : "chevron.down")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if upcomingExpanded {
                    ScrollView(.vertical) {
                        VStack(spacing: 0) {
                            ForEach(Array(items.prefix(25).enumerated()), id: \.element.id) { index, item in
                                Button { openCourse(item.courseID) } label: {
                                    HStack(spacing: Spacing.s) {
                                        VStack(alignment: .leading, spacing: 1) {
                                            Text(item.title)
                                                .font(.callout.weight(.medium))
                                                .lineLimit(1).truncationMode(.tail)
                                            Text(item.courseName)
                                                .font(.caption).foregroundStyle(.secondary)
                                                .lineLimit(1).truncationMode(.tail)
                                        }
                                        Spacer(minLength: Spacing.s)
                                        Text(relativeDue(item.dueAt))
                                            .font(.caption.weight(.medium))
                                            .foregroundStyle(Palette.warn)
                                            .lineLimit(1).fixedSize()
                                    }
                                    .padding(.vertical, Spacing.xs)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                if index < min(items.count, 25) - 1 { Divider() }
                            }
                        }
                    }
                    .frame(maxHeight: 176)
                }
            }
            .padding(.horizontal, Spacing.l)
            .padding(.vertical, Spacing.s)
            .background(.bar)
        }
    }

    /// Total-progress strip. Lives above the auth / empty / content switch so it
    /// stays put no matter what the course list does — deleting the course that
    /// is mid-download no longer makes the whole download UI vanish.
    @ViewBuilder private var globalSyncBar: some View {
        if let coord = env.sync, coord.isRunning || coord.queuedCourseCount > 0 {
            VStack(spacing: 4) {
                HStack(spacing: Spacing.s) {
                    Text(coord.phase?.label ?? "Syncing…")
                        .font(.caption.weight(.medium))
                    if coord.queuedCourseCount > 0 {
                        Text("+\(coord.queuedCourseCount) queued")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text("\(Int((coord.progressFraction * 100).rounded()))%")
                        .font(.caption.monospacedDigit())
                    if coord.bytesDownloaded > 0 {
                        Text("· \(Format.bytes(coord.bytesDownloaded))")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if let rate = coord.throughputLabel {
                        Text("· \(rate)")
                            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }
                    Button("Queue") {
                        NotificationCenter.default.post(name: .requestDownloadQueue, object: nil)
                    }
                    .buttonStyle(.borderless).font(.caption)
                }
                ProgressView(value: coord.progressFraction)
            }
            .padding(.horizontal, Spacing.l)
            .padding(.vertical, Spacing.s)
            .background(.bar)
        }
    }

    @ViewBuilder private var dashboardBody: some View {
        Group {
            if !env.isAuthenticated {
                EmptyStateView(title: "Sign In to Canvas",
                               message: "Sign in to start saving your courses into this archive.",
                               systemImage: "person.crop.circle.badge.exclamationmark") {
                    Button("Sign In to Canvas…") {
                        NotificationCenter.default.post(name: .requestSignIn, object: nil)
                    }
                    .buttonStyle(.borderedProminent)
                }
            } else if courses.isEmpty {
                EmptyStateView(title: "No Courses Yet",
                               message: "Run a sync to pull your courses into this archive.",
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
        .safeAreaInset(edge: .bottom) { bulkActionBar }
        .confirmationDialog("Redownload \(selectedCourseIDs.count) course(s) from scratch?",
                            isPresented: $showBulkRedownloadConfirm, titleVisibility: .visible) {
            Button("Redownload", role: .destructive) { bulkRedownload() }
        } message: {
            Text("Deletes everything currently downloaded for the selected courses and re-syncs them fresh from Canvas.")
        }
        .confirmationDialog("Delete \(selectedCourseIDs.count) course(s) from this archive?",
                            isPresented: $showBulkDeleteConfirm, titleVisibility: .visible) {
            Button("Delete", role: .destructive) { bulkDelete() }
        } message: {
            Text("Removes their pages, files, and everything downloaded from this archive.")
        }
    }

    // MARK: Content

    @ViewBuilder private var content: some View {
        switch layout {
        case .grid:
            ScrollView {
                LazyVGrid(columns: columns, spacing: Spacing.l) {
                    ForEach(filteredCourses) { course in
                        CourseCardView(course: course,
                                      onOpen: { openCourse(course.persistentModelID) },
                                      isSelecting: isSelecting,
                                      isSelected: selectedCourseIDs.contains(course.persistentModelID),
                                      onToggleSelect: { toggleSelection(course) },
                                      gradeCountry: gradeCountry)
                        .contextMenu { groupMenu(course) }
                    }
                    if !isSelecting { addMoreCoursesCard }
                }
                .padding(Spacing.l)
                // Pin the grid to the visible width and clip anything that
                // would otherwise draw under the sidebar / past the right edge.
                .frame(maxWidth: .infinity)
            }
            .scrollClipDisabled(false)
            .clipped()
        case .list:
            List {
                ForEach(filteredCourses) { course in
                    CourseCardView(course: course, style: .row,
                                  onOpen: { openCourse(course.persistentModelID) },
                                  isSelecting: isSelecting,
                                  isSelected: selectedCourseIDs.contains(course.persistentModelID),
                                  onToggleSelect: { toggleSelection(course) },
                                  gradeCountry: gradeCountry)
                    .contextMenu { groupMenu(course) }
                }
                if !isSelecting { addMoreCoursesRow }
            }
        }
    }

    // MARK: Course groups

    @ViewBuilder private func groupMenu(_ course: Course) -> some View {
        Button("Set Group…") { groupName = course.customGroup ?? ""; groupingCourse = course }
        if course.customGroup != nil {
            Button("Remove from Group \"\(course.customGroup ?? "")\"") { setGroup(course, "") }
        }
    }

    private func setGroup(_ course: Course, _ name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        course.customGroup = trimmed.isEmpty ? nil : String(trimmed.prefix(60))
        try? course.modelContext?.save()
        if groupFilter != nil, !groups.contains(groupFilter ?? "") { groupFilter = nil }
    }

    // MARK: Bulk selection

    private func toggleSelection(_ course: Course) {
        let id = course.persistentModelID
        if selectedCourseIDs.contains(id) { selectedCourseIDs.remove(id) }
        else { selectedCourseIDs.insert(id) }
    }

    @ViewBuilder private var bulkActionBar: some View {
        if isSelecting {
            HStack {
                Text(selectedCourseIDs.isEmpty ? "Select courses…" : "\(selectedCourseIDs.count) selected")
                    .font(.callout).foregroundStyle(.secondary)
                Spacer()
                Button("Redownload…") { showBulkRedownloadConfirm = true }
                    .disabled(selectedCourseIDs.isEmpty)
                Button("Delete…", role: .destructive) { showBulkDeleteConfirm = true }
                    .disabled(selectedCourseIDs.isEmpty)
            }
            .padding()
            .background(.bar)
        }
    }

    private func selectedCourses() -> [Course] {
        courses.filter { selectedCourseIDs.contains($0.persistentModelID) }
    }

    private func bulkRedownload() {
        let canvasIDs = selectedCourses().map { removeCourseData($0, layout: env.layout, modelContext: modelContext) }
        try? modelContext.save()
        selectedCourseIDs.removeAll()
        isSelecting = false
        env.sync?.quickSync(courseCanvasIDs: canvasIDs)
    }

    private func bulkDelete() {
        for course in selectedCourses() {
            removeCourseData(course, layout: env.layout, modelContext: modelContext)
        }
        try? modelContext.save()
        selectedCourseIDs.removeAll()
        isSelecting = false
    }

    // MARK: Toolbar

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .primaryAction) { degreeHeaderBadge }
        ToolbarItem {
            Button(isSelecting ? "Cancel" : "Select") {
                isSelecting.toggle()
                if !isSelecting { selectedCourseIDs.removeAll() }
            }
        }
        ToolbarItem {
            Menu {
                Picker("Layout", selection: $layoutRaw) {
                    Label("Grid", systemImage: "square.grid.2x2").tag(Layout.grid.rawValue)
                    Label("List", systemImage: "list.bullet").tag(Layout.list.rawValue)
                }
                .pickerStyle(.inline)

                Divider()
                Picker("Sort by", selection: $sortRaw) {
                    ForEach(SortMode.allCases, id: \.rawValue) { mode in
                        Text(mode.label).tag(mode.rawValue)
                    }
                }

                if !groups.isEmpty {
                    Divider()
                    Picker("Group", selection: $groupFilter) {
                        Text("All Groups").tag(String?.none)
                        ForEach(groups, id: \.self) { group in
                            Text(group).tag(String?.some(group))
                        }
                    }
                }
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

    /// The student's own course groups, A-Z.
    private var groups: [String] {
        Set(courses.compactMap(\.customGroup)).sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    private var filteredCourses: [Course] {
        let byTerm = termFilter.map { term in courses.filter { $0.term == term } } ?? courses
        let base = groupFilter.map { group in byTerm.filter { $0.customGroup == group } } ?? byTerm
        switch sortMode {
        case .name:
            // Favorites first, then alphabetical.
            return base.sorted { a, b in
                if a.isFavorite != b.isFavorite { return a.isFavorite }
                return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
            }
        case .gradeHighToLow:
            return base.sorted { gradeSortKey($0) > gradeSortKey($1) }
        case .gradeLowToHigh:
            return base.sorted { gradeSortKey($0) < gradeSortKey($1) }
        case .term:
            return base.sorted { ($0.startAt ?? .distantPast) > ($1.startAt ?? .distantPast) }
        }
    }

    /// Ungraded courses sort to the very bottom regardless of direction —
    /// "lowest grade" shouldn't mean "nothing graded yet."
    private func gradeSortKey(_ course: Course) -> Double {
        course.weightedPercentage ?? -1
    }

    // MARK: Degree-level header

    private var globalWAM: Double? { DegreeRollup.wam(courses.courseMarks()) }
    private var globalGPA: Double? { DegreeRollup.cumulativeGPA(courses.courseMarks(), country: gradeCountry) }

    @ViewBuilder private var degreeHeaderBadge: some View {
        if let wam = globalWAM {
            HStack(spacing: Spacing.s) {
                statPill(label: "WAM", value: wam.formatted(.number.precision(.fractionLength(1))))
                if let gpa = globalGPA {
                    statPill(label: "GPA", value: gpa.formatted(.number.precision(.fractionLength(2))))
                }
            }
        }
    }

    /// Each degree-level stat is its own capsule so WAM and GPA read as two
    /// distinct badges rather than merging into one undifferentiated block.
    private func statPill(label: String, value: String) -> some View {
        VStack(alignment: .center, spacing: 0) {
            Text(label).font(.caption2).foregroundStyle(.secondary)
            Text(value).font(.callout.weight(.semibold))
        }
        .padding(.horizontal, Spacing.s)
        .padding(.vertical, Spacing.xs)
        .background(Palette.cardBackground, in: Capsule())
        .overlay(Capsule().stroke(Palette.cardStroke))
    }

    // MARK: "+ Add More Courses"

    private var addMoreCoursesCard: some View {
        Button {
            NotificationCenter.default.post(name: .requestSync, object: nil)
        } label: {
            VStack(spacing: Spacing.s) {
                Image(systemName: "plus.circle.fill").font(.system(size: 32)).foregroundStyle(Palette.info)
                Text("Add / Sync More Courses")
                    .font(.callout.weight(.medium))
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                    .minimumScaleFactor(0.85)
            }
            .padding(.horizontal, Spacing.m)
            .frame(maxWidth: .infinity, minHeight: CourseCardView.cardHeight, maxHeight: CourseCardView.cardHeight)
            .background(Palette.cardBackground, in: RoundedRectangle(cornerRadius: Radius.m))
            .overlay(RoundedRectangle(cornerRadius: Radius.m)
                .strokeBorder(Palette.cardStroke, style: StrokeStyle(lineWidth: 1, dash: [5])))
        }
        .buttonStyle(.plain)
    }

    private var addMoreCoursesRow: some View {
        Button {
            NotificationCenter.default.post(name: .requestSync, object: nil)
        } label: {
            Label("Add / Sync More Courses", systemImage: "plus.circle.fill")
                .foregroundStyle(Palette.info)
        }
        .buttonStyle(.plain)
        .padding(.vertical, Spacing.xs)
    }
}
