import XCTest
@testable import EterHealth

@MainActor
final class MuscleCoverageTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    func testCoverageColorBoundariesAreSharedAndNotRecoveryWarnings() {
        for percent in [0, 60, 75, 99] {
            XCTAssertEqual(MuscleCoverage.level(for: percent), .belowTarget)
        }
        XCTAssertEqual(MuscleCoverage.level(for: 100), .atTarget)
        for percent in [101, 135, 200] {
            XCTAssertEqual(MuscleCoverage.level(for: percent), .aboveTarget)
        }
    }

    private func workout(daysAgo: Int) -> ImportedWorkout {
        let start = Calendar.current.date(byAdding: .day, value: -daysAgo, to: now)!
            .addingTimeInterval(-3600)
        return ImportedWorkout(title: "Empuje", start: start, end: start.addingTimeInterval(1800),
            exercises: [ImportedExercise(name: "Bench Press (Barbell)", sets: 4, volume: 2400,
                totalReps: 40, averageWeight: 60,
                setDetails: (0..<4).map { _ in ImportedSet(weight: 60, reps: 10, type: "normal", rpe: nil) })],
            muscleSets: ["Pecho": 999]) // Stored legacy totals are never authoritative.
    }

    func testCoverageUsesSevenDaysAndEffectiveSetsNotTenDayPatternTotals() {
        let recent = workout(daysAgo: 1)
        let coverage = MuscleCoverage.snapshot(workouts: [recent, workout(daysAgo: 8), workout(daysAgo: -1)], now: now)
        XCTAssertEqual(MuscleCoverage.days, 7)
        XCTAssertEqual(coverage.sets["Pecho"], recent.effectiveMuscleSets["Pecho"])
        XCTAssertEqual(coverage.percentage(for: "Pecho"), MuscleCoverage.percentage(
            sets: recent.effectiveMuscleSets["Pecho", default: 0], target: coverage.targets["Pecho", default: 0]))
    }

    func testPercentageHasOneDenominatorAndCanExceedOneHundred() {
        XCTAssertEqual(MuscleCoverage.percentage(sets: 6, target: 10), 60)
        XCTAssertEqual(MuscleCoverage.percentage(sets: 10, target: 10), 100)
        XCTAssertEqual(MuscleCoverage.percentage(sets: 13.5, target: 10), 135)
        XCTAssertEqual(MuscleCoverage.percentage(sets: 0, target: 0), 0)
    }

    func testRadarUsesAggregatedPersonalTargetsNotAnIndependentRange() {
        let coverage = MuscleCoverage.snapshot(workouts: [workout(daysAgo: 1)], now: now)
        let targets = MuscleVolumeSection.cycleTargets(workouts: [workout(daysAgo: 1)], now: now)
        XCTAssertEqual(targets, MuscleCoverage.regions(coverage.targets))
        XCTAssertEqual(targets["Pecho"], coverage.targets["Pecho"])
        XCTAssertEqual(targets["Brazos"], coverage.targets["Bíceps", default: 0] + coverage.targets["Tríceps", default: 0])
    }

    func testEmptyHistoryDoesNotInventSets() {
        let coverage = MuscleCoverage.snapshot(workouts: [], now: now)
        XCTAssertTrue(coverage.sets.isEmpty)
        XCTAssertEqual(coverage.percentage(for: "Pecho"), 0)
    }

    func testPostSessionAndCoverageHaveIdenticalNumeratorsTargetsAndPercentages() {
        let session = workout(daysAgo: 0)
        let workouts = [session, workout(daysAgo: 2), workout(daysAgo: 8)]
        let summary = StrengthSessionSummary.make(for: session, allWorkouts: workouts, endedAt: now)
        let coverage = MuscleCoverage.snapshot(workouts: workouts, now: now)
        for row in summary.muscles {
            XCTAssertEqual(row.cycleSets, coverage.sets[row.muscle, default: 0])
            XCTAssertEqual(row.targetSets, coverage.targets[row.muscle, default: 0])
            XCTAssertEqual(row.cycleProgress, coverage.percentage(for: row.muscle))
        }
    }

    func testAdjacentWindowsNeverCountTheSameBoundarySessionTwice() {
        let recent = workout(daysAgo: 1)
        let boundary = recent.start
        XCTAssertTrue(MuscleCoverage.accumulated([recent], from: boundary.addingTimeInterval(-86400), to: boundary).isEmpty)
        XCTAssertEqual(MuscleCoverage.accumulated([recent], from: boundary, to: now), recent.effectiveMuscleSets)
    }
}
