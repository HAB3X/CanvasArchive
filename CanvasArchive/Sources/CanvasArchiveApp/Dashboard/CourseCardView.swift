//
//  CourseCardView.swift
//  CanvasArchiveApp
//

import SwiftUI
import SwiftData
import CanvasArchiveCore

struct CourseCardView: View {
    let course: Course
    var style: Style = .card
    let onOpen: () -> Void
    /// Multi-select mode (Dashboard bulk actions): when set, tapping the card
    /// toggles `isSelected` via `onToggleSelect` instead of opening the course.
    var isSelecting: Bool = false
    var isSelected: Bool = false
    var onToggleSelect: (() -> Void)? = nil
    var gradeCountry: GradeCountry = GradeCountryPreference.current

    enum Style { case card, row }

    /// Every grid card — course or the "Add More" placeholder — is pinned to
    /// this exact height. Without it, a bannered card's intrinsic height
    /// differs from a bannerless one, and LazyVGrid's default center
    /// alignment then floats the shorter cells mid-row, visually colliding
    /// with the taller neighboring card instead of sitting flush beside it.
    static let cardHeight: CGFloat = 280
    /// Fixed banner height. The banner MUST have a definite height: an
    /// `.aspectRatio(_, .fill)` on the resizable image with only a width
    /// constraint reports an inflated ideal width to `LazyVGrid`, which then
    /// sizes columns past their `maximum` and the right-hand cards spill off
    /// the window edge.
    static let bannerHeight: CGFloat = 96

    @Environment(AppEnvironment.self) private var env
    @Environment(\.modelContext) private var modelContext
    @State private var showMediaOverride = false
    /// Records a sync added or changed since the course was last opened.
    @State private var newCount = 0
    @State private var showDeleteConfirm = false
    @State private var showRedownloadConfirm = false
    @State private var showTimelineSheet = false

    @ViewBuilder private var newBadge: some View {
        if newCount > 0 {
            Text("\(newCount) new")
                .font(.caption2.weight(.semibold))
                .padding(.horizontal, 6).padding(.vertical, 2)
                .background(Capsule().fill(Color.accentColor))
                .foregroundStyle(.white)
                .accessibilityLabel("\(newCount) new or changed since you last opened this course")
        }
    }

    private func refreshNewCount() { newCount = CourseNews.count(in: course) }

    var body: some View {
        Group {
            switch style {
            case .card: cardBody
            case .row: rowBody
            }
        }
        .onAppear(perform: refreshNewCount)
        .onChange(of: course.syncMeta.lastFetchedAt) { _, _ in refreshNewCount() }
        .onReceive(NotificationCenter.default.publisher(for: .courseViewed)) { _ in refreshNewCount() }
        .sheet(isPresented: $showMediaOverride) {
            CourseMediaOverrideView(courseID: course.persistentModelID)
        }
        .sheet(isPresented: $showTimelineSheet) {
            CourseTimelineSheet(courseID: course.persistentModelID)
        }
        .confirmationDialog("Redownload \u{201C}\(course.name)\u{201D} from scratch?",
                            isPresented: $showRedownloadConfirm, titleVisibility: .visible) {
            Button("Redownload", role: .destructive) { redownloadCourse() }
        } message: {
            Text("Deletes everything currently downloaded for this course and re-syncs it fresh from Canvas — use this if something looks broken or incomplete.")
        }
        .confirmationDialog("Delete \u{201C}\(course.name)\u{201D} from this archive?",
                            isPresented: $showDeleteConfirm, titleVisibility: .visible) {
            Button("Delete Course", role: .destructive) { deleteCourse() }
        } message: {
            Text("Removes its pages, files, and everything downloaded from this archive. You'd need to sync it again from Canvas to get it back.")
        }
    }

    // MARK: Delete / redownload

    private func deleteCourse() {
        removeCourseData(course, layout: env.layout, modelContext: modelContext)
        try? modelContext.save()
    }

    private func redownloadCourse() {
        let canvasID = removeCourseData(course, layout: env.layout, modelContext: modelContext)
        try? modelContext.save()
        env.sync?.quickSync(courseCanvasIDs: [canvasID])
    }

    // MARK: Card

    private var cardBody: some View {
        Button(action: primaryAction) {
            VStack(alignment: .leading, spacing: 0) {
                if let bannerURL {
                    // Canonical "hero image that never affects layout": a rigid
                    // Color.clear takes exactly the cell width × bannerHeight,
                    // the image rides in an overlay (overlays don't size the
                    // parent) and is clipped to it. Anything else lets the
                    // resizable image report an oversized width and the grid
                    // cell grows past its column, overlapping the next card.
                    Color.clear
                        .frame(maxWidth: .infinity)
                        .frame(height: Self.bannerHeight)
                        .overlay {
                            LocalImageView(url: bannerURL)
                                .scaledToFill()
                        }
                        .clipped()
                        .allowsHitTesting(false)
                } else {
                    // No Canvas course image: a generated banner keeps every card alike.
                    GeneratedCourseBanner(canvasID: course.canvasID, courseCode: course.courseCode, name: course.name)
                        .frame(maxWidth: .infinity)
                        .frame(height: Self.bannerHeight)
                        .allowsHitTesting(false)
                }
                VStack(alignment: .leading, spacing: Spacing.s) {
                    HStack(alignment: .top) {
                        if isSelecting {
                            Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(isSelected ? Palette.info : Color.secondary)
                                .font(.title3)
                        }
                        Text(course.name)
                            .font(.cardTitle)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: Spacing.xs)
                        if !isSelecting { menu }
                    }
                    Text(subtitle)
                        .font(.cardCaption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    HStack(spacing: Spacing.xs) {
                        if let gradeText {
                            Text(gradeText)
                                .font(.callout.weight(.semibold))
                                .foregroundStyle(Palette.info)
                                .lineLimit(1)
                                .truncationMode(.tail)
                                .minimumScaleFactor(0.85)
                        }
                        if course.outcome != .active {
                            outcomeBadge
                        }
                    }
                    Spacer(minLength: Spacing.s)
                    HStack(spacing: Spacing.xs) {
                        SyncStatusPill(state: course.syncMeta.state,
                                       lastSyncedAt: course.syncMeta.lastFetchedAt)
                        newBadge
                        Spacer(minLength: Spacing.xs)
                        if course.isFavorite {
                            Image(systemName: "star.fill").foregroundStyle(.yellow).font(.caption)
                        }
                    }
                }
                .padding(Spacing.l)
                .frame(maxHeight: .infinity, alignment: .topLeading)
            }
            .frame(maxWidth: .infinity, minHeight: Self.cardHeight, maxHeight: Self.cardHeight, alignment: .topLeading)
            .background(Palette.cardBackground, in: RoundedRectangle(cornerRadius: Radius.m))
            .overlay(RoundedRectangle(cornerRadius: Radius.m).stroke(Palette.cardStroke))
            .clipShape(RoundedRectangle(cornerRadius: Radius.m))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var outcomeBadge: some View {
        let (text, color): (String, Color) = {
            switch course.outcome {
            case .active:  return ("Active", Color.secondary)
            case .passed:  return ("Passed", Palette.ok)
            case .dropped: return ("Dropped", Color.secondary)
            case .failed:  return ("Failed", Palette.bad)
            }
        }()
        return Text(text)
            .font(.caption2.weight(.semibold))
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, Spacing.xs)
            .padding(.vertical, 2)
            .foregroundStyle(color)
            .background(color.opacity(0.15), in: Capsule())
    }

    private func statusIcon(_ outcome: CourseOutcome) -> String {
        switch outcome {
        case .active: "checkmark.circle"
        case .passed: "checkmark.seal"
        case .dropped: "xmark.circle"
        case .failed: "exclamationmark.triangle"
        }
    }

    private var bannerURL: URL? {
        guard let path = course.bannerImageLocalPath else { return nil }
        return env.url(forRelativePath: path)
    }

    /// "78.4% · D · GPA 6.0" — `nil` until something in the course is graded.
    private var gradeText: String? {
        guard let percent = course.weightedPercentage else { return nil }
        let letter = GradeScaleEngine.label(for: percent, country: gradeCountry)
        var text = "\(percent.formatted(.number.precision(.fractionLength(1))))% · \(letter)"
        if let gpa = course.gpaPoints(country: gradeCountry) {
            text += " · GPA \(gpa.formatted(.number.precision(.fractionLength(1))))"
        }
        return text
    }

    // MARK: Row

    private var rowBody: some View {
        HStack(spacing: Spacing.m) {
            Button(action: primaryAction) {
                HStack(spacing: Spacing.m) {
                    if isSelecting {
                        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(isSelected ? Palette.info : Color.secondary)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(course.name).font(.headline).lineLimit(1).truncationMode(.tail)
                        Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if course.outcome != .active { outcomeBadge }
            if let gradeText {
                Text(gradeText)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Palette.info)
                    .lineLimit(1)
                    .fixedSize()
            }
            newBadge
            SyncStatusPill(state: course.syncMeta.state,
                           lastSyncedAt: course.syncMeta.lastFetchedAt,
                           showRelativeDate: false)
            if !isSelecting { menu }
        }
        .padding(.vertical, Spacing.xs)
    }

    private func primaryAction() {
        if isSelecting {
            onToggleSelect?()
        } else {
            onOpen()
        }
    }

    // MARK: Menu

    private var menu: some View {
        Menu {
            Button {
                env.sync?.quickSync(courseCanvasIDs: [course.canvasID])
            } label: {
                Label("Sync This Course", systemImage: "arrow.triangle.2.circlepath")
            }
            .disabled(env.sync == nil)

            Button {
                showMediaOverride = true
            } label: {
                Label("Media Settings…", systemImage: "slider.horizontal.3")
            }
            Button {
                showTimelineSheet = true
            } label: {
                Label("Timeline & Dates…", systemImage: "calendar.badge.clock")
            }

            Divider()
            Button {
                course.isFavorite.toggle()
            } label: {
                Label(course.isFavorite ? "Remove Favorite" : "Add Favorite",
                      systemImage: course.isFavorite ? "star.slash" : "star")
            }
            Menu {
                ForEach(CourseOutcome.allCases, id: \.rawValue) { outcome in
                    Button {
                        course.outcome = outcome
                    } label: {
                        if course.outcome == outcome {
                            Label(outcome.label, systemImage: "checkmark")
                        } else {
                            Text(outcome.label)
                        }
                    }
                }
            } label: {
                Label("Status: \(course.outcome.label)", systemImage: statusIcon(course.outcome))
            }

            Divider()
            Button {
                showRedownloadConfirm = true
            } label: {
                Label("Redownload (Start Fresh)…", systemImage: "arrow.clockwise")
            }

            Button(role: .destructive) {
                showDeleteConfirm = true
            } label: {
                Label("Delete Course…", systemImage: "trash")
            }
        } label: {
            Image(systemName: "ellipsis.circle")
                .foregroundStyle(.secondary)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
    }

    private var subtitle: String {
        [course.courseCode, course.term ?? ""]
            .filter { !$0.isEmpty }
            .joined(separator: " · ")
    }
}

/// Removes a course's on-disk folder and its SwiftData row (cascades to every
/// page/assignment/discussion/file/module under it) — shared by the per-card
/// menu (one course) and the Dashboard's multi-select bulk actions (many).
/// Caller saves the context and, for a redownload, kicks off the resync;
/// batching those lets a bulk operation do one save/one sync call instead of
/// one each per course. Returns the Canvas course id, read before deletion
/// since `course` isn't safe to touch afterward.
@discardableResult
func removeCourseData(_ course: Course, layout: (any ArchiveLayoutProviding)?, modelContext: ModelContext) -> Int {
    let canvasID = course.canvasID
    if let layout {
        let dir = layout.courseDirectory(courseCode: course.courseCode, canvasID: canvasID)
        try? FileManager.default.removeItem(at: dir)
    }
    modelContext.delete(course)
    return canvasID
}
