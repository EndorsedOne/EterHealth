import Foundation

/// Value-only inputs. Captured on MainActor, then owned by a calculation task.
/// No HealthKit queries, ObservableObjects, persistence or live store references.
nonisolated struct HealthCalculationSnapshot: Sendable {
    let snapshot: HealthSnapshot
    let hrvHistory: [TrendPoint]
    let restingHeartRateHistory: [TrendPoint]
    let sleepHistory: [TrendPoint]
    let sleepScheduleHistory: [NightlySleepSchedule]
    let sleepStagesHistory: [NightlySleepStages]
    let sleepStages: SleepStages
    let workoutHistory: [HealthWorkout]
    let recentWorkouts: [HealthWorkout]
    let heartRateZones: [HeartRateZone]
    let runningHeartRateZones: [HeartRateZone]
    let alcoholHistory: [AlcoholSample]
    let respiratoryRateHistory: [TrendPoint]
    let wristTemperatureHistory: [TrendPoint]
    let todayActiveEnergySamples: [TrendPoint]
    let todayBasalEnergySamples: [TrendPoint]
    let todayHRVSamples: [TrendPoint]
    let todayHeartRateSamples: [TrendPoint]
    let todayStepSamples: [TrendPoint]

    @MainActor init(_ health: HealthStore) {
        snapshot = health.snapshot
        hrvHistory = health.hrvHistory
        restingHeartRateHistory = health.restingHeartRateHistory
        sleepHistory = health.sleepHistory
        sleepScheduleHistory = health.sleepScheduleHistory
        sleepStagesHistory = health.sleepStagesHistory
        sleepStages = health.sleepStages
        workoutHistory = health.workoutHistory
        recentWorkouts = health.recentWorkouts
        heartRateZones = health.heartRateZones
        runningHeartRateZones = health.runningHeartRateZones
        alcoholHistory = health.alcoholHistory
        respiratoryRateHistory = health.respiratoryRateHistory
        wristTemperatureHistory = health.wristTemperatureHistory
        todayActiveEnergySamples = health.todayActiveEnergySamples
        todayBasalEnergySamples = health.todayBasalEnergySamples
        todayHRVSamples = health.todayHRVSamples
        todayHeartRateSamples = health.todayHeartRateSamples
        todayStepSamples = health.todayStepSamples
    }

    func currentHeartRateZoneBoundaries(profile: AthletePlanProfile) -> HeartRateZoneBoundaries? {
        if let manual = profile.manualHeartRateZones { return manual }
        let configuredMaximum = profile.maximumHeartRate.map(Double.init)
        let ageBasedMaximum = profile.birthDate.map { birthDate -> Double in
            let age = Calendar.current.dateComponents([.year], from: birthDate, to: Date()).year ?? 40
            return 208.0 - 0.7 * Double(age)
        }
        guard let effectiveMax = configuredMaximum ?? ageBasedMaximum else { return nil }
        let recentResting = restingHeartRateHistory.suffix(14).map(\.value)
        let restingHR = recentResting.isEmpty ? Double(snapshot.restingHeartRate) : recentResting.reduce(0, +) / Double(recentResting.count)
        let reserve = max(1, effectiveMax - restingHR)
        func bound(_ fraction: Double) -> Int { Int((restingHR + reserve * fraction).rounded()) }
        return HeartRateZoneBoundaries(z1z2: bound(0.60), z2z3: bound(0.70), z3z4: bound(0.80), z4z5: bound(0.90))
    }
}

nonisolated struct ImportCalculationSnapshot: Sendable {
    let workouts: [ImportedWorkout]
    let reviews: [WorkoutReview]
    var workoutCount: Int { workouts.count }
    @MainActor init(_ imports: ImportStore) {
        workouts = imports.workouts
        reviews = WorkoutReviewStore.shared.reviews
    }

    func isHealthKitMirror(_ workout: HealthWorkout, startTolerance: TimeInterval = 3 * 60,
                           durationTolerance: TimeInterval = 8 * 60) -> Bool {
        guard workout.activity == "Fuerza" || workout.activity == "Fuerza funcional" else { return false }
        return workouts.contains { imported in
            let importedDuration = imported.end.timeIntervalSince(imported.start)
            let healthDuration = workout.durationMinutes * 60
            return abs(imported.start.timeIntervalSince(workout.date)) <= startTolerance &&
                   abs(importedDuration - healthDuration) <= durationTolerance
        }
    }
}

extension HealthStore {
    var calculationSnapshot: HealthCalculationSnapshot { HealthCalculationSnapshot(self) }
}
extension ImportStore {
    var calculationSnapshot: ImportCalculationSnapshot { ImportCalculationSnapshot(self) }
}
