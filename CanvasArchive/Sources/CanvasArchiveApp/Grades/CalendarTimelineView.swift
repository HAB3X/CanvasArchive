//
//  CalendarTimelineView.swift
//  CanvasArchiveApp
//
//  A real month-grid calendar (Outlook/Teams-style), not a flat list: pick a
//  month, dots on each day mark assignments due that day (colored by
//  submission status), tap a day to see its agenda below the grid.
//  Submission status: on-time / late / pending / overdue / extended,
//  respecting a per-assignment "approved extension" flag so a late-but-
//  excused submission doesn't read as a penalty.
//

import SwiftUI
import SwiftData
import UniformTypeIdentifiers
import CanvasArchiveCore
#if os(macOS)
import AppKit
#endif

/// File-scope so both the (main-actor) view and the (nonisolated) `FileDocument`
/// can name it without an actor-isolation warning.
let icsUTType = UTType(filenameExtension: "ics") ?? .plainText

struct CalendarTimelineView: View {
    var openCourse: (PersistentIdentifier) -> Void

    @Query(sort: \Course.name) private var courses: [Course]
    @State private var statusFilter: SubmissionStatus?
    @State private var showICSExporter = false
    @State private var icsDocument = ICSTextDocument(text: "")
    @State private var displayedMonth = Calendar.current.date(from: Calendar.current.dateComponents([.year, .month], from: .now)) ?? .now
    @State private var selectedDay = Calendar.current.startOfDay(for: .now)

    private enum SubmissionStatus: String, CaseIterable {
        case onTime = "Submitted On-Time"
        case late = "Submitted Late"
        case extended = "Extended"
        case pending = "Pending / Upcoming"
        case overdue = "Overdue"

        var tint: Color {
            switch self {
            case .onTime: Palette.ok
            case .late: Palette.bad
            case .extended: Palette.info
            case .pending: Palette.neutral
            case .overdue: Palette.warn
            }
        }
        var symbol: String {
            switch self {
            case .onTime: "checkmark.circle.fill"
            case .late: "exclamationmark.circle.fill"
            case .extended: "calendar.badge.clock"
            case .pending: "clock"
            case .overdue: "exclamationmark.triangle.fill"
            }
        }
    }

    private struct Row: Identifiable {
        var id: PersistentIdentifier { assignmentID }
        var assignmentID: PersistentIdentifier
        var courseID: PersistentIdentifier
        var courseName: String
        var title: String
        var dueAt: Date
        var status: SubmissionStatus
    }

    private var rows: [Row] {
        var out: [Row] = []
        for course in courses where course.outcome != .dropped {
            for a in course.assignments {
                guard let due = a.dueAt else { continue }
                out.append(Row(assignmentID: a.persistentModelID, courseID: course.persistentModelID,
                               courseName: course.name, title: a.name, dueAt: due,
                               status: status(for: a, dueAt: due)))
            }
        }
        return out.sorted { $0.dueAt < $1.dueAt }
    }

    private func status(for assignment: Assignment, dueAt: Date) -> SubmissionStatus {
        if let sub = assignment.submission, sub.submittedAt != nil {
            if sub.late {
                return assignment.hasApprovedExtension ? .extended : .late
            }
            return .onTime
        }
        if assignment.hasApprovedExtension { return .extended }
        return dueAt < .now ? .overdue : .pending
    }

    private var filteredRows: [Row] {
        guard let statusFilter else { return rows }
        return rows.filter { $0.status == statusFilter }
    }

    private var rowsByDay: [Date: [Row]] {
        Dictionary(grouping: filteredRows) { Calendar.current.startOfDay(for: $0.dueAt) }
    }

    private var selectedDayRows: [Row] {
        (rowsByDay[Calendar.current.startOfDay(for: selectedDay)] ?? []).sorted { $0.dueAt < $1.dueAt }
    }

    // MARK: Lock / unlock markers
    //
    // Independent of the due-date `Row` pipeline: an assignment's `lockAt` /
    // `unlockAt` are availability boundaries, not submission events, so they get
    // their own glyph and tint in the agenda and a small badge on the day cell.

    private enum MarkerKind {
        case lock, unlock
        var tint: Color { self == .lock ? Palette.warn : Palette.info }
        var symbol: String { self == .lock ? "lock.fill" : "lock.open.fill" }
        var label: String { self == .lock ? "Locks" : "Unlocks" }
    }

    private struct Marker: Identifiable {
        let id: String
        var courseID: PersistentIdentifier
        var courseName: String
        var title: String
        var date: Date
        var kind: MarkerKind
    }

    /// Suppressed while a submission-status filter is active — those filters are
    /// about submissions, and lock/unlock markers aren't submissions.
    private var markers: [Marker] {
        guard statusFilter == nil else { return [] }
        var out: [Marker] = []
        for course in courses where course.outcome != .dropped {
            for a in course.assignments {
                let key = "\(a.persistentModelID)"
                if let lock = a.lockAt {
                    out.append(Marker(id: key + "#lock", courseID: course.persistentModelID,
                                      courseName: course.name, title: a.name, date: lock, kind: .lock))
                }
                if let unlock = a.unlockAt {
                    out.append(Marker(id: key + "#unlock", courseID: course.persistentModelID,
                                      courseName: course.name, title: a.name, date: unlock, kind: .unlock))
                }
            }
        }
        return out.sorted { $0.date < $1.date }
    }

    private var markersByDay: [Date: [Marker]] {
        Dictionary(grouping: markers) { Calendar.current.startOfDay(for: $0.date) }
    }

    private var selectedDayMarkers: [Marker] {
        (markersByDay[Calendar.current.startOfDay(for: selectedDay)] ?? []).sorted { $0.date < $1.date }
    }

    var body: some View {
        Group {
            if rows.isEmpty && markers.isEmpty {
                EmptyStateView(title: "No Due Dates Yet",
                               message: "Assignments with a due date will show up here once courses are synced.",
                               systemImage: "calendar")
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: Spacing.l) {
                        monthHeader
                        monthGrid
                        Divider()
                        agendaSection
                    }
                    .padding(Spacing.l)
                }
            }
        }
        .navigationTitle("Calendar")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItem {
                Menu {
                    Picker("Status", selection: $statusFilter) {
                        Text("All").tag(SubmissionStatus?.none)
                        ForEach(SubmissionStatus.allCases, id: \.self) { s in
                            Text(s.rawValue).tag(SubmissionStatus?.some(s))
                        }
                    }
                } label: {
                    Label("Filter", systemImage: "line.3.horizontal.decrease.circle")
                }
            }
            ToolbarItem {
                Button(action: exportDates) {
                    Label("Export Dates (.ics)", systemImage: "square.and.arrow.up")
                }
                .disabled(rows.isEmpty && !hasAnyLockDate)
            }
        }
        #if !os(macOS)
        .fileExporter(isPresented: $showICSExporter,
                      document: icsDocument,
                      contentType: icsUTType,
                      defaultFilename: "CanvasArchive") { _ in }
        #endif
    }

    // MARK: .ics export

    private var hasAnyLockDate: Bool {
        courses.contains { c in c.outcome != .dropped && c.assignments.contains { $0.lockAt != nil } }
    }

    private func icsExportItems() -> [ICSExporter.DueItem] {
        var out: [ICSExporter.DueItem] = []
        for course in courses where course.outcome != .dropped {
            let code = course.courseCode.isEmpty ? course.name : course.courseCode
            for a in course.assignments where a.dueAt != nil || a.lockAt != nil {
                out.append(ICSExporter.DueItem(assignmentID: a.canvasID,
                                               courseCode: code,
                                               assignmentName: a.name,
                                               dueAt: a.dueAt,
                                               lockAt: a.lockAt))
            }
        }
        return out
    }

    private func icsText() -> String {
        ICSExporter().calendar(items: icsExportItems(), includeLockDates: true, dtStamp: .now)
    }

    private func exportDates() {
        #if os(macOS)
        let panel = NSSavePanel()
        panel.title = "Export Dates"
        panel.nameFieldStringValue = "CanvasArchive.ics"
        panel.allowedContentTypes = [icsUTType]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        try? Data(icsText().utf8).write(to: url)
        PlatformBridge.revealInFileBrowser(url)
        #else
        icsDocument = ICSTextDocument(text: icsText())
        showICSExporter = true
        #endif
    }

    // MARK: Month header

    private var monthHeader: some View {
        HStack(spacing: Spacing.s) {
            Text(displayedMonth.formatted(.dateTime.month(.wide).year()))
                .font(.title3.weight(.semibold))
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: Spacing.s)
            Button("Today") { jumpToToday() }
                .buttonStyle(.bordered)
                .lineLimit(1)
            HStack(spacing: 0) {
                Button { changeMonth(by: -1) } label: { Image(systemName: "chevron.left") }
                    .padding(.horizontal, Spacing.s)
                Button { changeMonth(by: 1) } label: { Image(systemName: "chevron.right") }
                    .padding(.horizontal, Spacing.s)
            }
            .buttonStyle(.borderless)
        }
        .frame(maxWidth: .infinity)
    }

    private func changeMonth(by delta: Int) {
        if let d = Calendar.current.date(byAdding: .month, value: delta, to: displayedMonth) {
            displayedMonth = d
        }
    }

    private func jumpToToday() {
        displayedMonth = Calendar.current.date(from: Calendar.current.dateComponents([.year, .month], from: .now)) ?? .now
        selectedDay = Calendar.current.startOfDay(for: .now)
    }

    // MARK: Month grid

    private let dayCellHeight: CGFloat = 64
    private let gridColumns = Array(repeating: GridItem(.flexible(), spacing: 4), count: 7)

    private var weekdaySymbols: [String] {
        let cal = Calendar.current
        let symbols = cal.shortWeekdaySymbols
        let offset = cal.firstWeekday - 1
        return Array(symbols[offset...] + symbols[..<offset])
    }

    /// `nil` entries are leading/trailing blanks so the grid always shows
    /// complete weeks.
    private var daysInGrid: [Date?] {
        let cal = Calendar.current
        guard let range = cal.range(of: .day, in: .month, for: displayedMonth),
              let firstOfMonth = cal.date(from: cal.dateComponents([.year, .month], from: displayedMonth))
        else { return [] }
        let firstOfMonthWeekday = cal.component(.weekday, from: firstOfMonth)
        let leadingBlanks = (firstOfMonthWeekday - cal.firstWeekday + 7) % 7
        var days: [Date?] = Array(repeating: nil, count: leadingBlanks)
        for offset in range {
            if let date = cal.date(byAdding: .day, value: offset - 1, to: firstOfMonth) {
                days.append(date)
            }
        }
        while days.count % 7 != 0 { days.append(nil) }
        return days
    }

    private var monthGrid: some View {
        VStack(spacing: Spacing.xs) {
            HStack(spacing: 4) {
                ForEach(weekdaySymbols, id: \.self) { symbol in
                    Text(symbol)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                        .frame(maxWidth: .infinity)
                }
            }
            LazyVGrid(columns: gridColumns, spacing: 4) {
                ForEach(Array(daysInGrid.enumerated()), id: \.offset) { _, date in
                    if let date {
                        dayCell(date)
                    } else {
                        Color.clear.frame(height: dayCellHeight)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity)
    }

    private func dayCell(_ date: Date) -> some View {
        let cal = Calendar.current
        let isToday = cal.isDateInToday(date)
        let isSelected = cal.isDate(date, inSameDayAs: selectedDay)
        let dayRows = rowsByDay[cal.startOfDay(for: date)] ?? []
        let dayMarkers = markersByDay[cal.startOfDay(for: date)] ?? []
        let maxDots = 3

        return Button {
            selectedDay = cal.startOfDay(for: date)
        } label: {
            VStack(spacing: 3) {
                Text("\(cal.component(.day, from: date))")
                    .font(.caption.weight(isToday ? .bold : .regular))
                    .foregroundStyle(isToday ? Palette.info : .primary)
                    .lineLimit(1)
                HStack(spacing: 2) {
                    ForEach(Array(dayRows.prefix(maxDots).enumerated()), id: \.offset) { _, row in
                        Circle().fill(row.status.tint).frame(width: 5, height: 5)
                    }
                    if dayRows.count > maxDots {
                        Text("+\(dayRows.count - maxDots)")
                            .font(.system(size: 8, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    if !dayMarkers.isEmpty {
                        Image(systemName: dayMarkers.contains { $0.kind == .lock } ? "lock.fill" : "lock.open.fill")
                            .font(.system(size: 7, weight: .bold))
                            .foregroundStyle(dayMarkers.contains { $0.kind == .lock } ? Palette.warn : Palette.info)
                    }
                }
                .frame(height: 8)
            }
            .frame(maxWidth: .infinity, minHeight: dayCellHeight, maxHeight: dayCellHeight)
            .background(isSelected ? Palette.info.opacity(0.18) : (isToday ? Palette.info.opacity(0.08) : Color.clear),
                       in: RoundedRectangle(cornerRadius: Radius.s))
            .overlay(RoundedRectangle(cornerRadius: Radius.s)
                .stroke(isSelected ? Palette.info : Color.clear, lineWidth: 1.5))
        }
        .buttonStyle(.plain)
    }

    // MARK: Agenda (selected day)

    @ViewBuilder private var agendaSection: some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            Text(selectedDay.formatted(date: .complete, time: .omitted))
                .font(.headline)
                .lineLimit(1)
                .truncationMode(.tail)
            if selectedDayRows.isEmpty && selectedDayMarkers.isEmpty {
                Text("Nothing due this day.")
                    .font(.callout).foregroundStyle(.secondary)
            } else {
                ForEach(selectedDayRows) { row in
                    agendaRow(row)
                }
                ForEach(selectedDayMarkers) { marker in
                    markerRow(marker)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// A lock / unlock availability boundary — deliberately styled apart from a
    /// due-date `agendaRow` (lock glyph, dashed border, no submission badge).
    private func markerRow(_ marker: Marker) -> some View {
        Button {
            openCourse(marker.courseID)
        } label: {
            HStack(alignment: .top, spacing: Spacing.m) {
                Image(systemName: marker.kind.symbol)
                    .foregroundStyle(marker.kind.tint)
                    .frame(width: 20)
                VStack(alignment: .leading, spacing: 2) {
                    Text(marker.title)
                        .font(.callout.weight(.medium)).foregroundStyle(.primary)
                        .lineLimit(2).truncationMode(.tail)
                    Text(marker.courseName)
                        .font(.caption).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.tail)
                }
                Spacer(minLength: Spacing.s)
                VStack(alignment: .trailing, spacing: 2) {
                    Text(marker.date.formatted(date: .omitted, time: .shortened))
                        .font(.caption).lineLimit(1)
                    Badge(text: marker.kind.label, systemImage: marker.kind.symbol, tint: marker.kind.tint)
                        .lineLimit(1)
                        .fixedSize()
                }
            }
            .padding(Spacing.s)
            .background(marker.kind.tint.opacity(0.06), in: RoundedRectangle(cornerRadius: Radius.s))
            .overlay(RoundedRectangle(cornerRadius: Radius.s)
                .strokeBorder(marker.kind.tint.opacity(0.4), style: StrokeStyle(lineWidth: 1, dash: [4])))
        }
        .buttonStyle(.plain)
    }

    private func agendaRow(_ row: Row) -> some View {
        Button {
            openCourse(row.courseID)
        } label: {
            HStack(alignment: .top, spacing: Spacing.m) {
                Image(systemName: row.status.symbol)
                    .foregroundStyle(row.status.tint)
                    .frame(width: 20)
                VStack(alignment: .leading, spacing: 2) {
                    Text(row.title)
                        .font(.callout.weight(.medium)).foregroundStyle(.primary)
                        .lineLimit(2).truncationMode(.tail)
                    Text(row.courseName)
                        .font(.caption).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.tail)
                }
                Spacer(minLength: Spacing.s)
                VStack(alignment: .trailing, spacing: 2) {
                    Text(row.dueAt.formatted(date: .omitted, time: .shortened))
                        .font(.caption).lineLimit(1)
                    Badge(text: row.status.rawValue, tint: row.status.tint)
                        .lineLimit(1)
                        .fixedSize()
                }
            }
            .padding(Spacing.s)
            .background(Palette.cardBackground, in: RoundedRectangle(cornerRadius: Radius.s))
        }
        .buttonStyle(.plain)
    }
}

/// Minimal text-backed `FileDocument` so the iOS `fileExporter` can write the
/// generated iCalendar payload. macOS routes through `NSSavePanel` instead.
struct ICSTextDocument: FileDocument {
    static var readableContentTypes: [UTType] { [icsUTType, .plainText] }
    static var writableContentTypes: [UTType] { [icsUTType] }

    var text: String
    init(text: String) { self.text = text }

    init(configuration: ReadConfiguration) throws {
        if let data = configuration.file.regularFileContents {
            text = String(decoding: data, as: UTF8.self)
        } else {
            text = ""
        }
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: Data(text.utf8))
    }
}
