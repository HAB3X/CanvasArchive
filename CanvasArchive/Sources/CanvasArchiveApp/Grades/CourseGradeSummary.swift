//
//  CourseGradeSummary.swift
//  CanvasArchiveApp
//
//  Bridges SwiftData `Course`/`Assignment`/`AssignmentGroup` into
//  `GradeEngine`'s pure value types. Kept in the App target (not Core)
//  because it reads `@Model` objects directly — Core's engine only ever
//  sees plain structs, by design (see Sync/IncrementalSyncEngine.swift's own
//  "a `@Model` never crosses a concurrency boundary" rule).
//

import Foundation
import CanvasArchiveCore

extension Course {
    /// Every assignment folded into `GradeEngine.WeightedGroup`s. Ungrouped
    /// assignments (no `assignment_group_id` — some courses genuinely have
    /// none) land in a synthetic zero-weight group so they don't silently
    /// vanish from the percentage if some, but not all, assignments in the
    /// course belong to a real weighted group.
    private var weightedGroups: [GradeEngine.WeightedGroup] {
        func item(for assignment: Assignment) -> GradeEngine.ScoredItem {
            GradeEngine.ScoredItem(id: assignment.canvasID,
                                   pointsPossible: assignment.pointsPossible,
                                   score: assignment.submission?.score,
                                   excused: assignment.submission?.excused ?? false)
        }

        var groups = assignmentGroups.map { g in
            GradeEngine.WeightedGroup(weightPercent: g.weightPercent, items: g.assignments.map(item))
        }
        let ungrouped = assignments.filter { $0.assignmentGroup == nil }
        if !ungrouped.isEmpty {
            groups.append(GradeEngine.WeightedGroup(weightPercent: 0, items: ungrouped.map(item)))
        }
        return groups
    }

    /// The Canvas-weighted course percentage (0–100), or `nil` when nothing
    /// in the course has been graded yet.
    var weightedPercentage: Double? {
        GradeEngine.weightedCoursePercentage(groups: weightedGroups)
    }

    func letterGrade(country: GradeCountry) -> String? {
        weightedPercentage.map { GradeScaleEngine.label(for: $0, country: country) }
    }

    func gpaPoints(country: GradeCountry) -> Double? {
        weightedPercentage.flatMap { GradeScaleEngine.gpaPoints(for: $0, country: country) }
    }

    /// For the course-level What-If screen: the same groups, but as mutable
    /// indices the caller can plug a hypothetical score into before calling
    /// `WhatIfEngine.requiredScore` or re-running `GradeEngine.weightedCoursePercentage`.
    var whatIfGroups: [GradeEngine.WeightedGroup] { weightedGroups }
}

extension Array where Element == Course {
    /// Builds the `DegreeRollup.CourseMark` list every degree-level view
    /// (Dashboard header, Stats, What-If) needs — one line instead of each
    /// view re-deriving it.
    func courseMarks(excluding excludedIDs: Set<Int> = []) -> [DegreeRollup.CourseMark] {
        map { course in
            DegreeRollup.CourseMark(courseCanvasID: course.canvasID,
                                    percent: course.weightedPercentage,
                                    isDropped: course.isDropped,
                                    isFailed: course.isFailed,
                                    isExcludedByUser: excludedIDs.contains(course.canvasID))
        }
    }
}

/// Global "which country's scale am I looking at" preference — a UI
/// preference, not archived data, so `@AppStorage` (UserDefaults) is the
/// right persistence, not a SwiftData model: it isn't part of the portable
/// archive and shouldn't travel with it or need a schema migration to change.
enum GradeCountryPreference {
    static let key = "grades.country"

    static var current: GradeCountry {
        get { UserDefaults.standard.string(forKey: key).flatMap(GradeCountry.init(rawValue:)) ?? .australia }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: key) }
    }
}
