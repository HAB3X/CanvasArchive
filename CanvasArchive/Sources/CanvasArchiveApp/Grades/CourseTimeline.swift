//
//  CourseTimeline.swift
//  CanvasArchiveApp
//
//  Resolves when a course actually ran. Canvas's own `startAt`/`endAt` are
//  frequently absent (many institutions, including Griffith's trimesters,
//  don't set a course end date at all), which is why "is this course
//  finished?" can't just check `endAt` — that silently misclassifies every
//  course with no `endAt` as perpetually in-progress. This resolves, in
//  priority order: a per-course manual override, then the archive's
//  `TermDefinition` for that course's term string, then an automatic
//  estimate from `startAt` + the configured term length.
//

import Foundation
import CanvasArchiveCore

enum TermSystem: String, CaseIterable, Identifiable {
    case semester, trimester, custom
    var id: String { rawValue }

    var label: String {
        switch self {
        case .semester: "Semester"
        case .trimester: "Trimester"
        case .custom: "Custom"
        }
    }

    /// Typical teaching-period length. Griffith (and most AU trimester
    /// universities) run 12-week trimesters; semesters commonly run longer.
    var defaultWeeks: Int {
        switch self {
        case .semester: 18
        case .trimester: 12
        case .custom: 12
        }
    }
}

/// Global (archive-wide) term-system preference — a UI/estimation setting,
/// not archived data, same reasoning as `GradeCountryPreference`.
enum TermSystemPreference {
    static let systemKey = "terms.system"
    static let weeksKey = "terms.weeks"
    static let advancedKey = "terms.advancedMode"

    static var system: TermSystem {
        get { UserDefaults.standard.string(forKey: systemKey).flatMap(TermSystem.init(rawValue:)) ?? .trimester }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: systemKey) }
    }

    static var weeks: Int {
        let stored = UserDefaults.standard.integer(forKey: weeksKey)
        return stored > 0 ? stored : system.defaultWeeks
    }

    /// When on, Settings exposes exact start/end date editors per term and
    /// per course instead of relying on the automatic estimate.
    static var advancedMode: Bool {
        get { UserDefaults.standard.bool(forKey: advancedKey) }
        set { UserDefaults.standard.set(newValue, forKey: advancedKey) }
    }
}

enum CourseTimeline {
    struct Resolved {
        var start: Date?
        var end: Date?
        var originalEnd: Date?
        var source: Source

        enum Source { case courseOverride, termDefinition, canvasDates, estimated, unknown }
        var isExtended: Bool { originalEnd != nil }
    }

    enum Status { case upcoming, inProgress, completed }

    static func resolve(course: Course, termDefinitions: [TermDefinition]) -> Resolved {
        if course.customStartDate != nil || course.customEndDate != nil {
            return Resolved(start: course.customStartDate ?? course.startAt,
                            end: course.customEndDate,
                            originalEnd: course.originalEndDate,
                            source: .courseOverride)
        }

        if let termName = course.term,
           let def = termDefinitions.first(where: { $0.name == termName }),
           def.startDate != nil || def.endDate != nil {
            return Resolved(start: def.startDate ?? course.startAt,
                            end: def.endDate,
                            originalEnd: def.originalEndDate,
                            source: .termDefinition)
        }

        if let start = course.startAt, let end = course.endAt {
            return Resolved(start: start, end: end, originalEnd: nil, source: .canvasDates)
        }

        guard let start = course.startAt else {
            return Resolved(start: nil, end: nil, originalEnd: nil, source: .unknown)
        }
        let end = Calendar.current.date(byAdding: .day, value: TermSystemPreference.weeks * 7, to: start)
        return Resolved(start: start, end: end, originalEnd: nil, source: .estimated)
    }

    static func status(_ r: Resolved, now: Date = .now) -> Status {
        if let start = r.start, now < start { return .upcoming }
        if let end = r.end, now > end { return .completed }
        return .inProgress
    }

    /// 0–100, or `nil` when there isn't enough information to place `now`
    /// on the timeline (no start, or no end at all).
    static func percentElapsed(_ r: Resolved, now: Date = .now) -> Double? {
        guard let start = r.start, let end = r.end, end > start else { return nil }
        let total = end.timeIntervalSince(start)
        let elapsed = now.timeIntervalSince(start)
        return min(max(elapsed / total, 0), 1) * 100
    }
}
