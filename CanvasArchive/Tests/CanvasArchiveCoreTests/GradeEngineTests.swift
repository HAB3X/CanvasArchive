import Testing
import Foundation
@testable import CanvasArchiveCore

@Suite("Grade engine")
struct GradeEngineTests {

    @Test("Weighted course percentage matches Canvas's own algorithm")
    func weightedPercentage() throws {
        // 20% quizzes (18/20 graded), 80% essays (75/100 graded).
        let groups = [
            GradeEngine.WeightedGroup(weightPercent: 20, items: [
                .init(pointsPossible: 20, score: 18)
            ]),
            GradeEngine.WeightedGroup(weightPercent: 80, items: [
                .init(pointsPossible: 100, score: 75)
            ])
        ]
        let percent = try #require(GradeEngine.weightedCoursePercentage(groups: groups))
        // 20% * 90 + 80% * 75 = 18 + 60 = 78
        #expect(abs(percent - 78.0) < 0.001)
    }

    @Test("An ungraded group is excluded and remaining weights renormalize")
    func ungradedGroupRenormalizes() throws {
        let groups = [
            GradeEngine.WeightedGroup(weightPercent: 50, items: [.init(pointsPossible: 10, score: 8)]),
            GradeEngine.WeightedGroup(weightPercent: 50, items: [.init(pointsPossible: 10, score: nil)])
        ]
        let percent = try #require(GradeEngine.weightedCoursePercentage(groups: groups))
        // Only the graded group counts, renormalized to 100% of itself: 80%.
        #expect(abs(percent - 80.0) < 0.001)
    }

    @Test("Falls back to a simple points ratio when there are no group weights")
    func unweightedFallback() throws {
        let groups = [
            GradeEngine.WeightedGroup(weightPercent: 0, items: [
                .init(pointsPossible: 10, score: 5),
                .init(pointsPossible: 10, score: 10)
            ])
        ]
        let percent = try #require(GradeEngine.weightedCoursePercentage(groups: groups))
        #expect(abs(percent - 75.0) < 0.001)
    }

    @Test("AU band classification")
    func auBands() {
        #expect(GradeScaleEngine.label(for: 90, country: .australia) == "HD")
        #expect(GradeScaleEngine.label(for: 78, country: .australia) == "D")
        #expect(GradeScaleEngine.label(for: 55, country: .australia) == "P")
        #expect(GradeScaleEngine.label(for: 30, country: .australia) == "F")
        #expect(GradeScaleEngine.gpaPoints(for: 90, country: .australia) == 7.0)
    }

    @Test("UK reports a classification label with no GPA number")
    func ukClassification() {
        #expect(GradeScaleEngine.label(for: 72, country: .unitedKingdom) == "First Class")
        #expect(GradeScaleEngine.gpaPoints(for: 72, country: .unitedKingdom) == nil)
        #expect(GradeCountry.unitedKingdom.gpaScaleMax == nil)
    }

    @Test("WAM is the equal-weighted mean of included courses, excluding dropped/excluded ones")
    func wamRollup() throws {
        let courses = [
            DegreeRollup.CourseMark(courseCanvasID: 1, percent: 80),
            DegreeRollup.CourseMark(courseCanvasID: 2, percent: 60),
            DegreeRollup.CourseMark(courseCanvasID: 3, percent: 100, isDropped: true),
            DegreeRollup.CourseMark(courseCanvasID: 4, percent: nil)
        ]
        let wam = try #require(DegreeRollup.wam(courses))
        #expect(abs(wam - 70.0) < 0.001)
    }
}

@Suite("What-if engine")
struct WhatIfEngineTests {

    @Test("Required score on a future item solves exactly")
    func requiredScoreExact() throws {
        // 50% midterm (already 80/100), 50% final (worth 100, not yet graded).
        // Currently at 40 weighted points from the midterm; need 85 overall.
        var groups = [
            GradeEngine.WeightedGroup(weightPercent: 50, items: [.init(pointsPossible: 100, score: 80)]),
            GradeEngine.WeightedGroup(weightPercent: 50, items: [.init(pointsPossible: 100, score: nil)])
        ]
        let result = try #require(WhatIfEngine.requiredScore(
            groups: groups, targetGroupIndex: 1, targetItemIndex: 0, targetPercent: 85))
        // 50%*80 + 50%*x = 85  =>  x = 90
        #expect(abs(result.requiredPoints - 90.0) < 0.01)
        #expect(result.isAchievable)

        // Sanity: plugging the solved score back in reproduces the target.
        groups[1].items[0].score = result.requiredPoints
        let achieved = try #require(GradeEngine.weightedCoursePercentage(groups: groups))
        #expect(abs(achieved - 85.0) < 0.01)
    }

    @Test("Unreachable target reports not achievable")
    func unreachableTarget() throws {
        let groups = [
            GradeEngine.WeightedGroup(weightPercent: 50, items: [.init(pointsPossible: 100, score: 40)]),
            GradeEngine.WeightedGroup(weightPercent: 50, items: [.init(pointsPossible: 100, score: nil)])
        ]
        let result = try #require(WhatIfEngine.requiredScore(
            groups: groups, targetGroupIndex: 1, targetItemIndex: 0, targetPercent: 95))
        // 50%*40 + 50%*x = 95  =>  x = 150, impossible on a 100-point item.
        #expect(!result.isAchievable)
        #expect(result.requiredPoints > 100)
    }

    @Test("Courses needed to raise WAM solves exactly and validates against projection")
    func coursesNeededExact() throws {
        let courses = [
            DegreeRollup.CourseMark(courseCanvasID: 1, percent: 60),
            DegreeRollup.CourseMark(courseCanvasID: 2, percent: 60)
        ]
        let k = try #require(WhatIfEngine.coursesNeeded(
            currentCourses: courses, targetWAM: 70, hypotheticalGradePercent: 90))
        let projection = WhatIfEngine.projectWAM(
            currentCourses: courses, hypotheticalCourseCount: k, hypotheticalGradePercent: 90)
        #expect(projection.projectedWAM >= 70 - 0.001)
    }

    @Test("A hypothetical grade at or below the target never reaches it")
    func impossibleToRaise() {
        let courses = [DegreeRollup.CourseMark(courseCanvasID: 1, percent: 50)]
        #expect(WhatIfEngine.coursesNeeded(currentCourses: courses, targetWAM: 70, hypotheticalGradePercent: 65) == nil)
    }

    @Test("Target already met needs zero more courses")
    func alreadyMet() {
        let courses = [DegreeRollup.CourseMark(courseCanvasID: 1, percent: 90)]
        #expect(WhatIfEngine.coursesNeeded(currentCourses: courses, targetWAM: 70, hypotheticalGradePercent: 95) == 0)
    }
}
