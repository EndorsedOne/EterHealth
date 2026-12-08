import Foundation

// UI compatibility: copy values before entering the pure calculation overload.
extension TwinEngine {
    @MainActor static func assess(health: HealthStore, imports: ImportStore, checkIn: DailyCheckIn? = nil,
                       context: TwinContext, now: Date = Date()) -> TwinAssessment {
        assess(health: health.calculationSnapshot, imports: imports.calculationSnapshot, checkIn: checkIn, context: context, now: now)
    }
}

extension TwinEngine {
    @MainActor static func projectedMuscles(imports: ImportStore, health: HealthStore, hoursAhead: Double, now: Date = Date()) -> [MuscleReadiness] {
        projectedMuscles(imports: imports.calculationSnapshot, health: health.calculationSnapshot, hoursAhead: hoursAhead, now: now)
    }
}

extension TrainingPlanEngine {
    @MainActor static func daysSinceStrength(health: HealthStore, imports: ImportStore, now: Date) -> Double {
        daysSinceStrength(health: health.calculationSnapshot, imports: imports.calculationSnapshot, now: now)
    }
}

extension TrainingPlanEngine {
    @MainActor static func trackedLiftDaysSince(imports: ImportStore, profile: AthletePlanProfile, now: Date) -> Double? {
        trackedLiftDaysSince(imports: imports.calculationSnapshot, profile: profile, now: now)
    }
}

extension TrainingPlanEngine {
    @MainActor static func daysSince(_ activity: String, health: HealthStore, imports: ImportStore, now: Date) -> Double {
        daysSince(activity, health: health.calculationSnapshot, imports: imports.calculationSnapshot, now: now)
    }
}

extension TrainingPlanEngine {
    @MainActor static func hoursSinceLastCompleted(matching predicate: (HealthWorkout) -> Bool,
                                        health: HealthStore, imports: ImportStore, now: Date) -> Double? {
        hoursSinceLastCompleted(matching: predicate, health: health.calculationSnapshot, imports: imports.calculationSnapshot, now: now)
    }
}

extension TrainingPlanEngine {
    @MainActor static func weeklyMinutes(_ activity: String, health: HealthStore, imports: ImportStore, now: Date, windowDays: Double = 7) -> Double {
        weeklyMinutes(activity, health: health.calculationSnapshot, imports: imports.calculationSnapshot, now: now, windowDays: windowDays)
    }
}

extension TrainingPlanEngine {
    @MainActor static func recentWeeklyMinutesBaseline(_ activity: String, health: HealthStore, imports: ImportStore, now: Date) -> Double? {
        recentWeeklyMinutesBaseline(activity, health: health.calculationSnapshot, imports: imports.calculationSnapshot, now: now)
    }
}

extension TrainingPlanEngine {
    @MainActor static func status(health: HealthStore, imports: ImportStore, readiness: Int, muscles: [MuscleReadiness], checkIn: DailyCheckIn?,
                       context: TwinContext,
                       physiologicalAlert: PhysiologicalAlert? = nil,
                       // PR15: el impacto del viaje ya calculado, nunca el
                       // episodio en crudo. Si esta función lo recalculara
                       // habría dos estimaciones del mismo viaje —la de
                       // assess() y la de aquí— y podrían discrepar. Con
                       // default `.none` para que los call sites sin viaje
                       // (y los tests que no lo ejercen) sigan igual.
                       travel: TravelImpact = .none, now: Date = Date()) -> WeeklyPlanStatus {
        status(health: health.calculationSnapshot, imports: imports.calculationSnapshot, readiness: readiness, muscles: muscles, checkIn: checkIn, context: context, physiologicalAlert: physiologicalAlert, travel: travel, now: now)
    }
}

extension TrainingPlanEngine {
    @MainActor static func weekAhead(health: HealthStore, imports: ImportStore, checkIn: DailyCheckIn?,
                          context: TwinContext,
                          now: Date = Date(), days: Int = 7, override: DecisionOverride? = nil) -> [DayForecast] {
        weekAhead(health: health.calculationSnapshot, imports: imports.calculationSnapshot, checkIn: checkIn, context: context, now: now, days: days, override: override)
    }
}

extension TrainingPlanEngine {
    @MainActor static func dominantAerobicModality(health: HealthStore, imports: ImportStore,
                                                   now: Date = Date(), days: Int = 7) -> AerobicModality {
        dominantAerobicModality(health: health.calculationSnapshot, imports: imports.calculationSnapshot, now: now, days: days)
    }
}

extension TrainingPlanEngine {
    @MainActor static func urgentLiftPattern(imports: ImportStore, profile: AthletePlanProfile, now: Date) -> StrengthPattern? {
        urgentLiftPattern(imports: imports.calculationSnapshot, profile: profile, now: now)
    }
}

extension PerformanceEngine {
    @MainActor static func summarize(health: HealthStore, imports: ImportStore, now: Date = Date()) -> PerformanceSummary {
        summarize(health: health.calculationSnapshot, imports: imports.calculationSnapshot, now: now)
    }
}

extension PerformanceEngine {
    @MainActor static func balance(health: HealthStore, imports: ImportStore, context: TwinContext,
                        now: Date = Date()) -> TrainingBalance {
        balance(health: health.calculationSnapshot, imports: imports.calculationSnapshot, context: context, now: now)
    }
}

extension PersonalBaselineEngine {
    @MainActor static func profile(health: HealthStore, imports: ImportStore, now: Date = Date()) -> PersonalBaselineProfile {
        profile(health: health.calculationSnapshot, imports: imports.calculationSnapshot, now: now)
    }
}

extension EnergyTimelineEngine {
    @MainActor static func build(assessment: TwinAssessment, health: HealthStore, imports: ImportStore,
                      checkIn: DailyCheckIn?, lifestyle: [LifestyleEvent], travel: TravelEpisode? = nil,
                      basalMetabolicRateKcal: Double? = nil,
                      now: Date = Date()) -> Result {
        build(assessment: assessment, health: health.calculationSnapshot, imports: imports.calculationSnapshot, checkIn: checkIn, lifestyle: lifestyle, travel: travel, basalMetabolicRateKcal: basalMetabolicRateKcal, now: now)
    }
}

extension EnergyTimelineEngine {
    @MainActor static func energyModel(
        assessment: TwinAssessment, health: HealthStore, baseline: PersonalBaselineProfile,
        checkIn: DailyCheckIn?, lifestyle: [LifestyleEvent], now: Date,
        currentHour: Double, sleepStartHour: Double?, sleepEndHour: Double?,
        events: [EterWidgetEnergyEvent]
    ) -> EnergyModelResult {
        energyModel(assessment: assessment, health: health.calculationSnapshot, baseline: baseline, checkIn: checkIn, lifestyle: lifestyle, now: now, currentHour: currentHour, sleepStartHour: sleepStartHour, sleepEndHour: sleepEndHour, events: events)
    }
}

extension EnergyTimelineEngine {
    @MainActor static func energyEvents(health: HealthStore, imports: ImportStore, now: Date) -> [EterWidgetEnergyEvent] {
        energyEvents(health: health.calculationSnapshot, imports: imports.calculationSnapshot, now: now)
    }
}

extension DecisionSimulatorEngine {
    @MainActor static func simulate(_ decision: SimulatedDecision, health: HealthStore, imports: ImportStore, checkIn: DailyCheckIn?,
                        profile: AthletePlanProfile, events: [LifestyleEvent], reviews: [WorkoutReview],
                        activeInjuries: [InjuryRecord], calibration: TwinCalibration, personalAnchor: PersonalReadinessAnchor,
                        travel: TravelEpisode?, travelHistory: [TravelEpisode], now: Date = Date()) -> DecisionSimulation {
        simulate(decision, health: health.calculationSnapshot, imports: imports.calculationSnapshot, checkIn: checkIn, profile: profile, events: events, reviews: reviews, activeInjuries: activeInjuries, calibration: calibration, personalAnchor: personalAnchor, travel: travel, travelHistory: travelHistory, now: now)
    }
}

extension TwinPhysiology {
    @MainActor static func derive(health: HealthStore, imports: ImportStore, muscleReadiness: [MuscleReadiness],
                       hrvDeviation: Double = 0, restingHeartRateDeviation: Double = 0,
                       sleepDebtHours: Double, illness: Bool,
                       travel: TravelImpact = .none, now: Date = Date()) -> TwinPhysiology {
        derive(health: health.calculationSnapshot, imports: imports.calculationSnapshot, muscleReadiness: muscleReadiness, hrvDeviation: hrvDeviation, restingHeartRateDeviation: restingHeartRateDeviation, sleepDebtHours: sleepDebtHours, illness: illness, travel: travel, now: now)
    }
}

extension PerformanceEngine {
    @MainActor static func dailyDualHistory(health: HealthStore, imports: ImportStore,
                                            days: Int = 84, now: Date = Date()) -> [DailyDualTraining] {
        dailyDualHistory(health: health.calculationSnapshot, imports: imports.calculationSnapshot, days: days, now: now)
    }
}

extension TrainingScenarioEngine {
    @MainActor static func simulate(health: HealthStore, imports: ImportStore, currentPace: ProgressionPace, weeks: Int = 8, now: Date = Date()) -> [TrainingScenario] {
        simulate(health: health.calculationSnapshot, imports: imports.calculationSnapshot, currentPace: currentPace, weeks: weeks, now: now)
    }
}

extension WorkoutPlanner {
    @MainActor static func propose(health: HealthStore, imports: ImportStore, checkIn: DailyCheckIn? = nil, context: TwinContext, now: Date = Date()) -> ProposedWorkout {
        propose(health: health.calculationSnapshot, imports: imports.calculationSnapshot, checkIn: checkIn, context: context, now: now)
    }
}

extension WorkoutPlanner {
    @MainActor static func proposal(for kind: PlannedSessionKind, pattern: StrengthPattern?, upperBodyOnlyToday: Bool,
                         block: TrainingBlock, isDeload: Bool, readiness: Int, rationale: String,
                         muscles: [MuscleReadiness], health: HealthStore, imports: ImportStore,
                         context: TwinContext, concurrentDay: ConcurrentDayGuidance? = nil,
                         now: Date = Date()) -> ProposedWorkout {
        proposal(for: kind, pattern: pattern, upperBodyOnlyToday: upperBodyOnlyToday, block: block, isDeload: isDeload, readiness: readiness, rationale: rationale, muscles: muscles, health: health.calculationSnapshot, imports: imports.calculationSnapshot, context: context, concurrentDay: concurrentDay, now: now)
    }
}

extension WorkoutPlanner {
    @MainActor static func session(for kind: PlannedSessionKind, pattern: StrengthPattern?, upperBodyOnlyToday: Bool,
                        block: TrainingBlock, isDeload: Bool, readiness: Int, rationale: String,
                        muscles: [MuscleReadiness], health: HealthStore, imports: ImportStore,
                        context: TwinContext, now: Date = Date()) -> ProposedWorkout {
        session(for: kind, pattern: pattern, upperBodyOnlyToday: upperBodyOnlyToday, block: block, isDeload: isDeload, readiness: readiness, rationale: rationale, muscles: muscles, health: health.calculationSnapshot, imports: imports.calculationSnapshot, context: context, now: now)
    }
}

extension WorkoutPlanner {
    @MainActor static func gym(for pattern: StrengthPattern, imports: ImportStore, light: Bool, muscles: [MuscleReadiness],
                    goals: [TrainingGoal]) -> ProposedWorkout {
        gym(for: pattern, imports: imports.calculationSnapshot, light: light, muscles: muscles, goals: goals)
    }
}

extension WorkoutPlanner {
    @MainActor static func intervalPrescription(phase: TrainingPhase, progress: Double, health: HealthStore, hrFloor: String,
                                     modality: QualitySessionModality = .flatIntervals,
                                     reviews: [WorkoutReview])
        -> (prescription: String, cue: String, basisNote: String) {
        intervalPrescription(phase: phase, progress: progress, health: health.calculationSnapshot, hrFloor: hrFloor, modality: modality, reviews: reviews)
    }
}
