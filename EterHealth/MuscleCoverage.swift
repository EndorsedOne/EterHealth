import Foundation

/// Presentation contract shared by coverage, radar and post-session summaries.
/// 100% always means effective muscle sets / personal MAV over seven days.
/// This is volume coverage, not a fatigue or recovery assessment.
struct MuscleCoverage {
    enum Level { case belowTarget, atTarget, aboveTarget }

    static func level(for percentage: Int) -> Level {
        if percentage < 100 { return .belowTarget }
        if percentage == 100 { return .atTarget }
        return .aboveTarget
    }

    static let days = 7
    let sets: [String: Double]
    let targets: [String: Double]

    func percentage(for muscle: String) -> Int {
        Self.percentage(sets: sets[muscle, default: 0], target: targets[muscle, default: 0])
    }

    static func percentage(sets: Double, target: Double) -> Int {
        guard sets.isFinite, target.isFinite, target > 0 else { return 0 }
        return Int((max(0, sets) / target * 100).rounded())
    }

    static func accumulated(_ workouts: [ImportedWorkout], from start: Date, to end: Date) -> [String: Double] {
        var result: [String: Double] = [:]
        for workout in workouts where workout.start >= start && workout.start < end {
            for (muscle, sets) in workout.effectiveMuscleSets where sets.isFinite && sets > 0 {
                result[muscle, default: 0] += sets
            }
        }
        return result
    }

    static func regions(_ values: [String: Double]) -> [String: Double] {
        var result: [String: Double] = [:]
        for (muscle, value) in values {
            let region: String
            switch muscle {
            case "Cuádriceps", "Glúteos", "Isquios", "Gemelos": region = "Piernas"
            case "Bíceps", "Tríceps": region = "Brazos"
            default: region = muscle
            }
            result[region, default: 0] += value
        }
        return result
    }

    static func snapshot(workouts: [ImportedWorkout], now: Date = Date()) -> Self {
        let start = Calendar.current.date(byAdding: .day, value: -days, to: now) ?? now
        return Self(sets: accumulated(workouts, from: start, to: now), targets: personalTargets(workouts: workouts, now: now))
    }

    static func personalTargets(workouts: [ImportedWorkout], now: Date) -> [String: Double] {
        let context = VolumeLandmarkLearning.context(workouts: workouts, now: now)
        let names = ["Pecho", "Espalda", "Hombros", "Bíceps", "Tríceps", "Cuádriceps", "Glúteos", "Isquios", "Gemelos", "Core"]
        let targets = Dictionary(uniqueKeysWithValues: names.map { name in
            (name, MuscleVolumeLandmarkTable.landmarks(for: name, learned: context.learnedMRV,
                sustained: context.sustainedWeeklySets).mav)
        })
        return targets
    }
}
