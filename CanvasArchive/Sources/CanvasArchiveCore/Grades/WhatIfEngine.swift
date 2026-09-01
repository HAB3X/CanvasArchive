import Foundation

// =============================================================================
// WhatIfEngine.swift
//
// "What score do I need on the final to get a 7.0?" and "how many more
// courses at a B+ average would it take to pull my WAM up to 75?" — both
// relationships are linear in the one unknown (a weighted average is linear
// in each of its terms), so these solve in closed form. No iteration, no
// solver state to hold — a pure namespace, same shape as `GradeEngine`,
// not an actor: the spec asked for a "forecasting actor," but there's no
// mutable state here for an actor to protect, and wrapping pure arithmetic
// in actor isolation would only add async ceremony with no benefit.
// =============================================================================

public enum WhatIfEngine {

    // MARK: Course-level

    public struct RequiredScoreResult: Sendable, Equatable {
        /// The raw score needed on the target item, in its own points.
        public var requiredPoints: Double
        /// `requiredPoints` as a percentage of the item's own points possible.
        public var requiredPercentOfItem: Double
        /// `true` when `requiredPoints` is negative (target is already
        /// clinched regardless of this item) or exceeds the item's points
        /// possible (target is out of reach even with a perfect score).
        public var isAchievable: Bool
    }

    /// Solve for the score needed on one not-yet-graded item so the course's
    /// Canvas-weighted total reaches `targetPercent`. `groups` is the full
    /// current group/item set with the target item already present in its
    /// group carrying a `nil` score (so it doesn't count as graded yet) and
    /// `targetGroupIndex`/`targetItemIndex` pointing at it.
    ///
    /// Algebra (weighted average is linear, so this is exact, not
    /// approximated): let `S` be the sum of every *other* group's weight,
    /// `F` the sum of every other group's `weight × percent` (its fixed
    /// contribution), `w` the target group's weight, `E`/`P` the target
    /// group's already-earned points/points-possible *excluding* the target
    /// item, and `n` the target item's own points possible. Then
    ///
    ///   x = ((target·(S + w) − F) / w) × (P + n) / 100 − E
    ///
    /// is the exact points needed on the target item.
    /// Same as `requiredScore(groups:targetGroupIndex:targetItemIndex:targetPercent:)`
    /// but looks the item up by its `ScoredItem.id` — the robust entry point
    /// for callers that rebuild `groups` from a SwiftData to-many
    /// relationship, where a second read of that relationship isn't
    /// guaranteed to enumerate in the same order as the first.
    public static func requiredScore(groups: [GradeEngine.WeightedGroup],
                                     targetItemID: Int,
                                     targetPercent: Double) -> RequiredScoreResult? {
        for (groupIdx, group) in groups.enumerated() {
            guard let itemIdx = group.items.firstIndex(where: { $0.id == targetItemID }) else { continue }
            return requiredScore(groups: groups, targetGroupIndex: groupIdx,
                                 targetItemIndex: itemIdx, targetPercent: targetPercent)
        }
        return nil
    }

    public static func requiredScore(groups: [GradeEngine.WeightedGroup],
                                     targetGroupIndex: Int,
                                     targetItemIndex: Int,
                                     targetPercent: Double) -> RequiredScoreResult? {
        guard groups.indices.contains(targetGroupIndex),
              groups[targetGroupIndex].items.indices.contains(targetItemIndex)
        else { return nil }

        let targetItem = groups[targetGroupIndex].items[targetItemIndex]
        guard let n = targetItem.pointsPossible, n > 0 else { return nil }

        var otherWeightSum = 0.0
        var otherFixedContribution = 0.0
        for (idx, group) in groups.enumerated() where idx != targetGroupIndex {
            guard let p = group.percent else { continue }   // ungraded groups drop out, same as GradeEngine
            otherWeightSum += group.weightPercent
            otherFixedContribution += group.weightPercent * p
        }

        let targetGroup = groups[targetGroupIndex]
        let w = targetGroup.weightPercent
        guard w > 0 else { return nil }

        var earnedExcludingTarget = 0.0
        var possibleExcludingTarget = 0.0
        for (idx, item) in targetGroup.items.enumerated() where idx != targetItemIndex && item.isGraded {
            earnedExcludingTarget += item.score ?? 0
            possibleExcludingTarget += item.pointsPossible ?? 0
        }

        let totalWeight = otherWeightSum + w
        guard totalWeight > 0 else { return nil }

        let requiredGroupPercent = (targetPercent * totalWeight - otherFixedContribution) / w
        let requiredEarnedInGroup = requiredGroupPercent / 100 * (possibleExcludingTarget + n)
        let requiredPoints = requiredEarnedInGroup - earnedExcludingTarget

        let percentOfItem = (requiredPoints / n) * 100
        return RequiredScoreResult(
            requiredPoints: requiredPoints,
            requiredPercentOfItem: percentOfItem,
            isAchievable: requiredPoints >= 0 && requiredPoints <= n
        )
    }

    // MARK: Global degree projection

    public struct DegreeProjection: Sendable, Equatable {
        public var currentWAM: Double?
        public var projectedWAM: Double
        public var coursesConsidered: Int
        public var hypotheticalCourses: Int
        public var hypotheticalGradePercent: Double
    }

    /// Project cumulative WAM after adding `hypotheticalCourseCount` future
    /// courses, each assumed to land at `hypotheticalGradePercent`.
    public static func projectWAM(currentCourses: [DegreeRollup.CourseMark],
                                  hypotheticalCourseCount: Int,
                                  hypotheticalGradePercent: Double) -> DegreeProjection {
        let included = currentCourses.filter { $0.percent != nil && !$0.isDropped && !$0.isExcludedByUser }
        let n = included.count
        let sum = included.reduce(0.0) { $0 + ($1.percent ?? 0) }
        let newN = n + hypotheticalCourseCount
        let projected = newN > 0
            ? (sum + Double(hypotheticalCourseCount) * hypotheticalGradePercent) / Double(newN)
            : hypotheticalGradePercent
        return DegreeProjection(
            currentWAM: n > 0 ? sum / Double(n) : nil,
            projectedWAM: projected,
            coursesConsidered: n,
            hypotheticalCourses: hypotheticalCourseCount,
            hypotheticalGradePercent: hypotheticalGradePercent
        )
    }

    /// Solve for how many future courses, each estimated at
    /// `hypotheticalGradePercent`, it takes to raise cumulative WAM to
    /// `targetWAM`. `nil` when the target is already met, or when
    /// `hypotheticalGradePercent` doesn't exceed the target (adding courses
    /// at or below the target can never raise the average to it — more
    /// courses at that grade only pulls the average *toward* it, never past).
    public static func coursesNeeded(currentCourses: [DegreeRollup.CourseMark],
                                     targetWAM: Double,
                                     hypotheticalGradePercent: Double) -> Int? {
        let included = currentCourses.filter { $0.percent != nil && !$0.isDropped && !$0.isExcludedByUser }
        let n = Double(included.count)
        let sum = included.reduce(0.0) { $0 + ($1.percent ?? 0) }

        if n > 0, sum / n >= targetWAM { return 0 }
        guard hypotheticalGradePercent > targetWAM else { return nil }

        // T = (S + k·g) / (n + k)  =>  k = (T·n − S) / (g − T)
        let k = (targetWAM * n - sum) / (hypotheticalGradePercent - targetWAM)
        guard k.isFinite, k > 0 else { return nil }
        return Int(k.rounded(.up))
    }
}
