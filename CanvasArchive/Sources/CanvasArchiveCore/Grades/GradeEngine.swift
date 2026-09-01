import Foundation

// =============================================================================
// GradeEngine.swift
//
// Weighted course percentages (Canvas `assignment_groups` weighting, same
// algorithm Canvas itself uses to compute "Total") and country-specific
// GPA/WAM conversion. Pure, `Sendable`, no SwiftData/networking dependency —
// callers hand in plain value types, matching `SyncDiff`/`ContentHasher`'s
// existing pattern in this package (a namespace of pure functions, not an
// actor: there's no shared mutable state here for an actor to protect).
// =============================================================================

// MARK: - Weighted course percentage

public enum GradeEngine {

    /// One graded (or gradeable) item feeding into a course's weighted total.
    public struct ScoredItem: Sendable {
        /// Caller-supplied stable identity (e.g. the Canvas assignment id) —
        /// `WhatIfEngine` callers look items up by this rather than by array
        /// position, since a caller rebuilding `[WeightedGroup]` from a
        /// to-many relationship can't rely on that relationship enumerating
        /// in the same order across two separate reads.
        public var id: Int?
        public var pointsPossible: Double?
        public var score: Double?          // nil == not yet graded
        public var excused: Bool

        public init(id: Int? = nil, pointsPossible: Double?, score: Double?, excused: Bool = false) {
            self.id = id
            self.pointsPossible = pointsPossible
            self.score = score
            self.excused = excused
        }

        /// Counts toward the group's percentage only when it has a possible
        /// point value, isn't excused, and has actually been graded.
        var isGraded: Bool {
            !excused && score != nil && (pointsPossible ?? 0) > 0
        }
    }

    /// One `assignment_groups` bucket: Canvas's own weight (0–100, e.g. 20 ==
    /// 20% of the course) plus every item that falls in it.
    public struct WeightedGroup: Sendable {
        public var weightPercent: Double
        public var items: [ScoredItem]

        public init(weightPercent: Double, items: [ScoredItem]) {
            self.weightPercent = weightPercent
            self.items = items
        }

        /// `nil` when nothing in the group has been graded yet — Canvas
        /// excludes an empty-so-far group from the weighted total entirely
        /// (rather than counting it as 0%), and renormalizes the remaining
        /// groups' weights to fill the gap.
        var percent: Double? {
            let graded = items.filter(\.isGraded)
            guard !graded.isEmpty else { return nil }
            let earned = graded.reduce(0) { $0 + ($1.score ?? 0) }
            let possible = graded.reduce(0) { $0 + ($1.pointsPossible ?? 0) }
            guard possible > 0 else { return nil }
            return (earned / possible) * 100
        }
    }

    /// Canvas's own weighted-total algorithm: each group contributes its
    /// `weightPercent` share of its own internal percentage; a group with no
    /// graded work yet is dropped and the remaining weights renormalized to
    /// still sum to 100%, so an early-term "0% because nothing is graded"
    /// number never appears. Falls back to an unweighted points ratio across
    /// every item when the course has no assignment-group weights at all
    /// (`weightPercent` all zero — an ungrouped/unweighted course, which is
    /// common and not itself an error).
    public static func weightedCoursePercentage(groups: [WeightedGroup]) -> Double? {
        let totalWeight = groups.reduce(0) { $0 + $1.weightPercent }
        guard totalWeight > 0 else {
            return simplePercentage(items: groups.flatMap(\.items))
        }

        let graded = groups.compactMap { group -> (weight: Double, percent: Double)? in
            guard let p = group.percent else { return nil }
            return (group.weightPercent, p)
        }
        guard !graded.isEmpty else { return nil }

        let effectiveTotalWeight = graded.reduce(0) { $0 + $1.weight }
        guard effectiveTotalWeight > 0 else { return nil }
        let weightedSum = graded.reduce(0) { $0 + $1.weight * $1.percent }
        return weightedSum / effectiveTotalWeight
    }

    /// Ungrouped/unweighted fallback: total points earned over total points
    /// possible across every graded item, ignoring groups entirely.
    public static func simplePercentage(items: [ScoredItem]) -> Double? {
        let graded = items.filter(\.isGraded)
        guard !graded.isEmpty else { return nil }
        let earned = graded.reduce(0) { $0 + ($1.score ?? 0) }
        let possible = graded.reduce(0) { $0 + ($1.pointsPossible ?? 0) }
        guard possible > 0 else { return nil }
        return (earned / possible) * 100
    }
}

// MARK: - Country grading scales

/// The five English-speaking regions the spec asked for. Each converts a
/// 0–100 course percentage to that region's own scale; none of these
/// conversions are official/universal (every institution tweaks its own
/// bands), so treat the output as an estimate, not a transcript figure.
public enum GradeCountry: String, CaseIterable, Codable, Sendable, Identifiable {
    case australia, unitedStates, unitedKingdom, canada, newZealand

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .australia: "Australia (GPA 7.0 / WAM)"
        case .unitedStates: "United States (GPA 4.0)"
        case .unitedKingdom: "United Kingdom (Honours)"
        case .canada: "Canada (GPA 4.33)"
        case .newZealand: "New Zealand (GPA 9.0)"
        }
    }

    /// `nil` for the UK, which reports a classification label, not a number.
    public var gpaScaleMax: Double? {
        switch self {
        case .australia: 7.0
        case .unitedStates: 4.0
        case .unitedKingdom: nil
        case .canada: 4.33
        case .newZealand: 9.0
        }
    }
}

/// One row of a grading scale: the percentage floor it applies from, the
/// letter/label shown, and (where the country uses one) the GPA points.
public struct GradeBand: Sendable {
    public var minPercent: Double
    public var label: String
    public var gpaPoints: Double?

    public init(minPercent: Double, label: String, gpaPoints: Double?) {
        self.minPercent = minPercent
        self.label = label
        self.gpaPoints = gpaPoints
    }
}

public enum GradeScaleEngine {

    /// Bands, highest floor first — `band(for:country:)` walks down until it
    /// finds the first floor the percentage clears.
    public static func bands(for country: GradeCountry) -> [GradeBand] {
        switch country {
        case .australia:
            return [
                GradeBand(minPercent: 85, label: "HD", gpaPoints: 7.0),
                GradeBand(minPercent: 75, label: "D", gpaPoints: 6.0),
                GradeBand(minPercent: 65, label: "C", gpaPoints: 5.0),
                GradeBand(minPercent: 50, label: "P", gpaPoints: 4.0),
                GradeBand(minPercent: 0, label: "F", gpaPoints: 0.0)
            ]
        case .unitedStates:
            return [
                GradeBand(minPercent: 90, label: "A", gpaPoints: 4.0),
                GradeBand(minPercent: 87, label: "A-", gpaPoints: 3.7),
                GradeBand(minPercent: 83, label: "B+", gpaPoints: 3.3),
                GradeBand(minPercent: 80, label: "B", gpaPoints: 3.0),
                GradeBand(minPercent: 77, label: "B-", gpaPoints: 2.7),
                GradeBand(minPercent: 73, label: "C+", gpaPoints: 2.3),
                GradeBand(minPercent: 70, label: "C", gpaPoints: 2.0),
                GradeBand(minPercent: 67, label: "C-", gpaPoints: 1.7),
                GradeBand(minPercent: 63, label: "D+", gpaPoints: 1.3),
                GradeBand(minPercent: 60, label: "D", gpaPoints: 1.0),
                GradeBand(minPercent: 0, label: "F", gpaPoints: 0.0)
            ]
        case .unitedKingdom:
            return [
                GradeBand(minPercent: 70, label: "First Class", gpaPoints: nil),
                GradeBand(minPercent: 60, label: "2:1", gpaPoints: nil),
                GradeBand(minPercent: 50, label: "2:2", gpaPoints: nil),
                GradeBand(minPercent: 40, label: "Third Class", gpaPoints: nil),
                GradeBand(minPercent: 0, label: "Fail", gpaPoints: nil)
            ]
        case .canada:
            return [
                GradeBand(minPercent: 90, label: "A+", gpaPoints: 4.33),
                GradeBand(minPercent: 85, label: "A", gpaPoints: 4.0),
                GradeBand(minPercent: 80, label: "A-", gpaPoints: 3.7),
                GradeBand(minPercent: 77, label: "B+", gpaPoints: 3.3),
                GradeBand(minPercent: 73, label: "B", gpaPoints: 3.0),
                GradeBand(minPercent: 70, label: "B-", gpaPoints: 2.7),
                GradeBand(minPercent: 67, label: "C+", gpaPoints: 2.3),
                GradeBand(minPercent: 63, label: "C", gpaPoints: 2.0),
                GradeBand(minPercent: 60, label: "C-", gpaPoints: 1.7),
                GradeBand(minPercent: 57, label: "D+", gpaPoints: 1.3),
                GradeBand(minPercent: 53, label: "D", gpaPoints: 1.0),
                GradeBand(minPercent: 50, label: "D-", gpaPoints: 0.7),
                GradeBand(minPercent: 0, label: "F", gpaPoints: 0.0)
            ]
        case .newZealand:
            return [
                GradeBand(minPercent: 90, label: "A+", gpaPoints: 9.0),
                GradeBand(minPercent: 85, label: "A", gpaPoints: 8.0),
                GradeBand(minPercent: 80, label: "A-", gpaPoints: 7.0),
                GradeBand(minPercent: 75, label: "B+", gpaPoints: 6.0),
                GradeBand(minPercent: 70, label: "B", gpaPoints: 5.0),
                GradeBand(minPercent: 65, label: "B-", gpaPoints: 4.0),
                GradeBand(minPercent: 60, label: "C+", gpaPoints: 3.0),
                GradeBand(minPercent: 55, label: "C", gpaPoints: 2.0),
                GradeBand(minPercent: 50, label: "C-", gpaPoints: 1.0),
                GradeBand(minPercent: 0, label: "D/E", gpaPoints: 0.0)
            ]
        }
    }

    public static func band(for percent: Double, country: GradeCountry) -> GradeBand {
        let sorted = bands(for: country).sorted { $0.minPercent > $1.minPercent }
        return sorted.first(where: { percent >= $0.minPercent }) ?? sorted.last!
    }

    public static func label(for percent: Double, country: GradeCountry) -> String {
        band(for: percent, country: country).label
    }

    /// `nil` for the UK (a classification label, not a GPA number).
    public static func gpaPoints(for percent: Double, country: GradeCountry) -> Double? {
        band(for: percent, country: country).gpaPoints
    }
}

// MARK: - Cumulative WAM / GPA rollups

public enum DegreeRollup {

    /// One course's contribution to a cumulative figure.
    public struct CourseMark: Sendable {
        public var courseCanvasID: Int
        public var percent: Double?     // nil == nothing graded yet, excluded
        public var isDropped: Bool
        /// A failed course still counts toward GPA/WAM (it's a real mark on
        /// the transcript, unlike a withdrawal) — carried here only so
        /// stats views can call out how many marks were fails.
        public var isFailed: Bool
        public var isExcludedByUser: Bool   // manual "GPA without this course" toggle

        public init(courseCanvasID: Int, percent: Double?, isDropped: Bool = false, isFailed: Bool = false, isExcludedByUser: Bool = false) {
            self.courseCanvasID = courseCanvasID
            self.percent = percent
            self.isDropped = isDropped
            self.isFailed = isFailed
            self.isExcludedByUser = isExcludedByUser
        }

        var included: Bool { percent != nil && !isDropped && !isExcludedByUser }
    }

    /// Equal-weighted mean of every included course's percentage. Canvas
    /// doesn't expose credit-point weightings per course, so equal weighting
    /// per course is the honest default — WAM at most institutions is
    /// actually credit-weighted, so treat this as an approximation.
    public static func wam(_ courses: [CourseMark]) -> Double? {
        let included = courses.filter(\.included)
        guard !included.isEmpty else { return nil }
        return included.reduce(0) { $0 + ($1.percent ?? 0) } / Double(included.count)
    }

    /// Equal-weighted mean of every included course's GPA points for `country`.
    /// `nil` for the UK (no numeric scale) or when no course has a
    /// convertible mark yet.
    public static func cumulativeGPA(_ courses: [CourseMark], country: GradeCountry) -> Double? {
        guard country.gpaScaleMax != nil else { return nil }
        let points = courses.filter(\.included).compactMap { mark in
            mark.percent.flatMap { GradeScaleEngine.gpaPoints(for: $0, country: country) }
        }
        guard !points.isEmpty else { return nil }
        return points.reduce(0, +) / Double(points.count)
    }
}
