//
//  CourseHomeView.swift
//  CanvasArchiveApp
//
//  Per-course shell. The left column mirrors the Canvas course navigation menu,
//  filtered to the tabs the student actually had (`course.tabs`), and drives a
//  detail pane. Adaptive: side-by-side on macOS / regular width, a pushable list
//  on iPhone.
//

import SwiftUI
import SwiftData
import CanvasArchiveCore

// MARK: - Section model

enum CourseSection: String, CaseIterable, Identifiable, Hashable {
    case home, modules, syllabus, announcements, discussions, assignments, whatIf, files, pages, calendar, groups, links

    var id: String { rawValue }

    var title: String {
        switch self {
        case .home: "Home"
        case .modules: "Modules"
        case .syllabus: "Syllabus"
        case .announcements: "Announcements"
        case .discussions: "Discussions"
        case .assignments: "Assignments"
        case .whatIf: "What-If"
        case .files: "Files"
        case .pages: "Pages"
        case .calendar: "Calendar"
        case .groups: "Groups"
        case .links: "Outside Links"
        }
    }

    var symbol: String {
        switch self {
        case .home: "house"
        case .modules: "square.stack.3d.up"
        case .syllabus: "doc.text"
        case .announcements: "megaphone"
        case .discussions: "bubble.left.and.bubble.right"
        case .assignments: "square.and.pencil"
        case .whatIf: "chart.line.uptrend.xyaxis"
        case .files: "folder"
        case .pages: "doc.richtext"
        case .calendar: "calendar"
        case .groups: "person.3"
        case .links: "link"
        }
    }

    /// Canvas `tabs` ids (`/api/v1/courses/:id/tabs`) that map here. Empty
    /// for `.whatIf` — it's an app-generated screen, not a Canvas nav tab, so
    /// its visibility is decided purely by `hasArchivedContent` instead.
    var canvasTabIDs: Set<String> {
        switch self {
        case .home: ["home"]
        case .modules: ["modules"]
        case .syllabus: ["syllabus"]
        case .announcements: ["announcements"]
        case .discussions: ["discussions"]
        case .assignments: ["assignments"]
        case .whatIf: []
        case .files: ["files"]
        case .pages: ["pages", "wiki"]
        case .calendar, .groups, .links: []      // shown only when the sync saved their pages
        }
    }
}

// MARK: - CourseHomeView

struct CourseHomeView: View {
    let courseID: PersistentIdentifier

    @Environment(\.modelContext) private var modelContext
    @Environment(AppEnvironment.self) private var env
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var hSize
    #endif
    @State private var selection: CourseSection? = .home
    @State private var zipError: String?

    private func courseFolder(_ course: Course) -> URL? {
        env.layout?.courseDirectory(courseCode: course.courseCode, canvasID: course.canvasID)
    }

    private var course: Course? {
        modelContext.model(for: courseID) as? Course
    }

    var body: some View {
        Group {
            if let course {
                layout(for: course)
                    .navigationTitle(course.name)
                    .onAppear {
                        CourseNews.markViewed(course.canvasID)
                        NotificationCenter.default.post(name: .courseViewed, object: nil)
                    }
                    #if os(macOS)
                    .toolbar {
                        Button {
                            guard let dir = courseFolder(course) else { return }
                            Task { zipError = await CourseZip.exportWithSavePanel(courseDir: dir, suggestedName: course.name) }
                        } label: {
                            Label("Export as Zip…", systemImage: "archivebox")
                        }
                        .help("Save this course's folder as one zip file.")
                    }
                    .alert("Couldn't export the course", isPresented: Binding(get: { zipError != nil },
                                                                             set: { if !$0 { zipError = nil } })) {
                        Button("OK", role: .cancel) {}
                    } message: { Text(zipError ?? "") }
                    #endif
                    #if os(iOS)
                    .navigationBarTitleDisplayMode(.inline)
                    #endif
            } else {
                EmptyStateView(title: "Course Unavailable",
                               message: "This course is no longer in the archive.",
                               systemImage: "book.closed")
            }
        }
    }

    // MARK: Layout

    @ViewBuilder private func layout(for course: Course) -> some View {
        let sections = visibleSections(for: course)
        #if os(iOS)
        if hSize == .compact {
            compact(sections: sections, course: course)
        } else {
            wide(sections: sections, course: course)
        }
        #else
        wide(sections: sections, course: course)
        #endif
    }

    private func wide(sections: [CourseSection], course: Course) -> some View {
        HStack(spacing: 0) {
            List(sections, selection: $selection) { section in
                Label(section.title, systemImage: section.symbol).tag(section)
            }
            .listStyle(.sidebar)
            .frame(minWidth: 180, idealWidth: 210, maxWidth: 260)

            Divider()

            NavigationStack {
                detail(selection ?? .home, course: course)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func compact(sections: [CourseSection], course: Course) -> some View {
        List(sections) { section in
            NavigationLink {
                detail(section, course: course)
                    .navigationTitle(section.title)
            } label: {
                Label(section.title, systemImage: section.symbol)
            }
        }
    }

    // MARK: Detail routing

    @ViewBuilder private func detail(_ section: CourseSection, course: Course) -> some View {
        switch section {
        case .home:
            courseHome(course)
        case .modules:
            ModuleListView(courseCanvasID: course.canvasID)
        case .syllabus:
            SyllabusView(courseID: course.persistentModelID)
        case .announcements:
            AnnouncementsListView(courseCanvasID: course.canvasID)
        case .discussions:
            DiscussionsListView(courseCanvasID: course.canvasID)
        case .assignments:
            AssignmentListView(courseCanvasID: course.canvasID)
        case .whatIf:
            CourseWhatIfView(courseID: course.persistentModelID)
        case .files:
            FilesTreeView(courseCanvasID: course.canvasID)
        case .pages:
            PagesListView(courseCanvasID: course.canvasID)
        case .calendar, .groups, .links:
            if let page = savedPage(section, course: course) {
                LocalHTMLView(source: .file(page), readAccessRoot: env.archiveRoot)
            }
        }
    }

    /// The page the sync wrote for a section that has no store entity.
    private func savedPage(_ section: CourseSection, course: Course) -> URL? {
        guard let layout = env.layout else { return nil }
        let dir = layout.courseDirectory(courseCode: course.courseCode, canvasID: course.canvasID)
        let page: URL
        switch section {
        case .calendar: page = layout.htmlDirectory(forCourseDir: dir, section: .calendar).appendingPathComponent("events.html")
        case .groups: page = layout.htmlDirectory(forCourseDir: dir, section: .groups).appendingPathComponent("index.html")
        case .links: page = layout.htmlDirectory(forCourseDir: dir, section: .links).appendingPathComponent("index.html")
        default: return nil
        }
        return FileManager.default.fileExists(atPath: page.path) ? page : nil
    }

    @ViewBuilder private func courseHome(_ course: Course) -> some View {
        VStack(spacing: 0) {
            ContinueBanner(course: course)
            homeBody(course)
        }
    }

    @ViewBuilder private func homeBody(_ course: Course) -> some View {
        if course.defaultView == "syllabus" {
            SyllabusView(courseID: course.persistentModelID)
        } else if let front = course.pages.first(where: { $0.isFrontPage }) {
            PageDetailView(pageID: front.persistentModelID)
        } else {
            ModuleListView(courseCanvasID: course.canvasID)
        }
    }

    // MARK: Tab visibility

    private func visibleSections(for course: Course) -> [CourseSection] {
        guard !course.tabs.isEmpty else {                                  // not yet synced
            return CourseSection.allCases.filter { ![.calendar, .groups].contains($0) || hasArchivedContent($0, course: course) }
        }
        let visibleIDs = Set(course.tabs.filter { !$0.isHidden }.map(\.canvasID))
        return CourseSection.allCases.filter { section in
            section == .home
                || !section.canvasTabIDs.isDisjoint(with: visibleIDs)
                || hasArchivedContent(section, course: course)
        }
    }

    /// Some institutions hide a default tab from the student nav (Griffith
    /// swaps "Assignments"/"Files" for custom-branded LTI equivalents like
    /// "Marks") without disabling the underlying content — the Assignments
    /// API still serves it, and we still archive it. Hiding the tab here too
    /// would make real, downloaded content unreachable in the app, so a
    /// section with content always stays visible regardless of what the
    /// institution's own nav bar shows.
    private func hasArchivedContent(_ section: CourseSection, course: Course) -> Bool {
        switch section {
        case .home: true
        case .modules: !course.modules.isEmpty
        case .syllabus: !(course.syllabusBodyLocalPath ?? "").isEmpty
        case .announcements: !course.announcements.isEmpty
        case .discussions: !course.discussions.isEmpty
        case .assignments: !course.assignments.isEmpty
        case .whatIf: !course.assignments.isEmpty
        case .files: !course.fileTree.isEmpty
        case .pages: !course.pages.isEmpty
        case .calendar, .groups, .links: savedPage(section, course: course) != nil
        }
    }
}

// MARK: - Resume where you left off

/// "Continue — <last item>" jump-back shown at the top of the course home.
/// Appears only once the reader has actually opened a module item in this
/// course (see `ResumeStore`); tapping it re-enters the module pager on that
/// item so Previous / Next keep working from there.
private struct ContinueBanner: View {
    let course: Course

    @AppStorage private var resumeRaw: String

    init(course: Course) {
        self.course = course
        _resumeRaw = AppStorage(wrappedValue: "",
                                ResumeStore.key(courseCanvasID: course.canvasID))
    }

    var body: some View {
        if let record = ResumeStore.decode(resumeRaw),
           let item = ResumeStore.resumeItem(in: course) {
            let items = ModuleListView.flatItems(for: course)
            VStack(spacing: 0) {
                NavigationLink {
                    ModuleItemPagerView(items: items, course: course,
                                        currentID: item.persistentModelID)
                } label: {
                    HStack(spacing: Spacing.s) {
                        Image(systemName: "arrow.uturn.forward.circle.fill")
                            .foregroundStyle(Palette.info)
                        VStack(alignment: .leading, spacing: Spacing.xxs) {
                            Text("Continue").font(.caption).foregroundStyle(.secondary)
                            Text(record.title).font(.callout.weight(.medium)).lineLimit(1)
                        }
                        Spacer(minLength: Spacing.s)
                        Image(systemName: "chevron.right")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, Spacing.l)
                    .padding(.vertical, Spacing.m)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                Divider()
            }
        }
    }
}
