import XCTest
import Combine
@testable import EterHealth

@MainActor
final class DashboardCalculationTests: XCTestCase {
    nonisolated private static func onMainThread() -> Bool { Thread.isMainThread }
    private var context: TwinContext {
        TwinContext(profile: .angelDefault, events: [], reviews: [], activeInjuries: [],
                    calibration: .none, personalAnchor: .provisional)
    }

    func testSnapshotsDoNotFollowSubsequentStoreChanges() {
        let health = HealthStore()
        let imports = ImportStore(persistToDisk: false)
        health.hrvHistory = [TrendPoint(date: Date(), value: 55)]
        let healthCopy = health.calculationSnapshot
        let importCopy = imports.calculationSnapshot
        health.hrvHistory.removeAll()
        imports.addStrengthWorkout(title: "Fixture", start: Date(), end: Date(), exercises: [])
        XCTAssertEqual(healthCopy.hrvHistory.map(\.value), [55])
        XCTAssertTrue(importCopy.workouts.isEmpty)
    }

    func testBackgroundAssessmentPlanAndForecastMatchStoreEntryPoints() async {
        let health = HealthStore()
        let imports = ImportStore(persistToDisk: false)
        let now = Date(timeIntervalSince1970: 1_798_800_000)
        health.snapshot = HealthSnapshot(steps: 3500, activeEnergy: 220, exerciseMinutes: 20,
            heartRate: 62, restingHeartRate: 54, hrv: 55, sleepHours: 7.5)
        health.hrvHistory = (0..<21).map { TrendPoint(date: now.addingTimeInterval(Double(-$0) * 86400), value: 55) }
        let context = context
        let assessment = TwinEngine.assess(health: health, imports: imports, context: context, now: now)
        let plan = TrainingPlanEngine.status(health: health, imports: imports, readiness: assessment.score,
            muscles: assessment.muscles, checkIn: nil, context: context,
            physiologicalAlert: assessment.physiologicalAlert, now: now)
        let week = TrainingPlanEngine.weekAhead(health: health, imports: imports, checkIn: nil, context: context, now: now)
        let healthCopy = health.calculationSnapshot
        let importCopy = imports.calculationSnapshot
        let result = await Task.detached {
            let onMain = Self.onMainThread()
            let assessment = TwinEngine.assess(health: healthCopy, imports: importCopy, context: context, now: now)
            let plan = TrainingPlanEngine.status(health: healthCopy, imports: importCopy, readiness: assessment.score,
                muscles: assessment.muscles, checkIn: nil, context: context,
                physiologicalAlert: assessment.physiologicalAlert, now: now)
            let forecast = TrainingPlanEngine.weekAhead(health: healthCopy, imports: importCopy,
                checkIn: nil, context: context, now: now, days: 14)
            return (onMain, assessment.score, plan.nextSession, plan.targetStrength,
                    Array(forecast.prefix(7)).map(\.kind))
        }.value
        XCTAssertFalse(result.0)
        XCTAssertEqual(result.1, assessment.score)
        XCTAssertEqual(result.2, plan.nextSession)
        XCTAssertEqual(result.3, plan.targetStrength)
        XCTAssertEqual(result.4, week.map(\.kind))
    }

    func testCancelledRefreshDoesNotPublishPartialState() async {
        let dashboard = DashboardViewModel()
        let health = HealthStore()
        let imports = ImportStore(persistToDisk: false)
        let context = context
        let task = Task {
            await dashboard.refresh(health: health, imports: imports, checkIn: nil,
                profile: context.profile, events: [], reviews: [], activeInjuries: [],
                calibration: context.calibration, personalAnchor: context.personalAnchor,
                travel: nil, travelHistory: [])
        }
        task.cancel()
        let published = await task.value
        XCTAssertFalse(published)
        XCTAssertNil(dashboard.assessment)
        XCTAssertNil(dashboard.plan)
        XCTAssertTrue(dashboard.forecasts.isEmpty)
    }

    func testRefreshPublishesOneCompleteBatch() async {
        let dashboard = DashboardViewModel()
        var notifications = 0
        let token = dashboard.objectWillChange.sink { notifications += 1 }
        let context = context
        let applied = await dashboard.refresh(health: HealthStore(), imports: ImportStore(persistToDisk: false),
            checkIn: nil, profile: context.profile, events: [], reviews: [], activeInjuries: [],
            calibration: context.calibration, personalAnchor: context.personalAnchor,
            travel: nil, travelHistory: [])
        XCTAssertTrue(applied)
        XCTAssertEqual(notifications, 1)
        XCTAssertNotNil(dashboard.assessment)
        XCTAssertNotNil(dashboard.plan)
        XCTAssertNotNil(dashboard.recentAdherence)
        XCTAssertNotNil(dashboard.blockAdherence)
        XCTAssertEqual(dashboard.forecasts.count, 14)
        withExtendedLifetime(token) {}
    }
}
