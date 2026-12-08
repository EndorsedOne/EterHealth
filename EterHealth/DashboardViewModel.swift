import Foundation
import Combine

/// Cancellation travels to the worker; no task ever captures a live store.
nonisolated private func dashboardCalculation<Value: Sendable>(
    _ operation: @escaping @Sendable () throws -> Value
) async throws -> Value {
    let worker = Task.detached(priority: .userInitiated) {
        try Task.checkCancellation()
        let value = try operation()
        try Task.checkCancellation()
        return value
    }
    return try await withTaskCancellationHandler {
        try await worker.value
    } onCancel: {
        worker.cancel()
    }
}

@MainActor
final class DashboardViewModel: ObservableObject {
    // Exactly one notification per completed result batch, not per field.
    @Published private var publication = 0
    private(set) var assessment: TwinAssessment?
    private(set) var plan: WeeklyPlanStatus?
    private(set) var performance: PerformanceSummary?
    private(set) var balance: TrainingBalance?
    private(set) var running: RunningPerformanceSummary?
    private(set) var goalDistances: [GoalDistance] = []
    private(set) var isLoadingPerformance = false
    // Reto 1 · curva de tendencias del día ya calculada. Se computa aquí, en el
    // refresco debounced del gemelo, y NUNCA dentro de body: build() recorre el
    // histórico y llama a PersonalBaselineEngine, justo el trabajo caro que el
    // reto 3 saca del primer render.
    private(set) var energyTimeline: EnergyTimelineEngine.Result?
    // La lectura de Salud contra la que se calculó Rendimiento. Mientras no
    // cambie, la caché es válida y no se recomputa — antes se tiraba a la basura
    // en CADA refresh() del gemelo (check-in, estilo de vida, foreground...),
    // así que volver a Rendimiento siempre lo recargaba desde cero.
    private struct PerformanceStamp: Equatable {
        let healthUpdated: Date?
        let healthWorkoutCount: Int
        let latestHealthWorkout: Date?
        let oldestHealthWorkout: Date?
        let importCount: Int
        let latestImport: Date?
        let reviewCount: Int
        let latestReview: Date?
        let goalSignature: String
    }
    private var performanceStamp: PerformanceStamp?
    private var performanceRequestStamp: PerformanceStamp?
    private var loadCache: (stamp: PerformanceStamp, summary: PerformanceSummary)?

    // TwinCore's engines no longer read GoalStore/LifestyleFactorStore/
    // InjuryStore/TwinStateStore internally — profile/events/activeInjuries/
    // calibration/personalAnchor join the `reviews` param this already had,
    // all read by ContentView (the caller) from their real stores. Bundled
    // into one TwinContext (PR1.5) and reused for every TwinCore call below
    // instead of repeating the same six labels three times.
    private(set) var postSessionThresholdPace: Double?
    private(set) var habitTodayMessage: HabitTodayMessage?
    private(set) var mesocycleReview: MesocycleReview?
    private(set) var anchorLiftTrends: [AnchorLiftTrend] = []
    private(set) var softerWeekSuggestion: String?
    private(set) var recentAdherence: BlockAdherenceSummary?

    nonisolated static func calculateMesocycle(snapshots: [PlanSnapshot], workouts: [ImportedWorkout],
                          profile: AthletePlanProfile, health: HealthCalculationSnapshot, imports: ImportCalculationSnapshot,
                          plan: WeeklyPlanStatus?, cachedPerformance: PerformanceSummary?,
                          now: Date = Date()) -> (MesocycleReview?, [AnchorLiftTrend], String?, BlockAdherenceSummary, BlockAdherenceSummary, PerformanceSummary?) {
        let terms = profile.goals.filter(\.isActive).flatMap { goal -> [String] in
            switch goal.kind {
            case .benchPress: return ["bench press (barbell)", "press banca"]
            case .squat: return ["squat (barbell)", "sentadilla"]
            case .deadlift: return ["deadlift (barbell)", "peso muerto"]
            default: return []
            }
        }
        let progress = StrengthProgressEngine.summarize(workouts.filter { $0.start <= now }, now: now)
        let keyLifts = progress.exercises.filter { exercise in
            terms.contains { exercise.name.localizedCaseInsensitiveContains($0) }
        }
        let anchorLiftTrends = TrainingDecisionInsights.trends(keyLifts, now: now)
        let sessions = health.workoutHistory.filter {
            !imports.isHealthKitMirror($0) && !$0.source.localizedCaseInsensitiveContains("hevy")
        }
        let adherence = BlockAdherenceEngine.summarize(snapshots: snapshots,
            strengthDates: workouts.map(\.start) + sessions.filter { TrainingPlanEngine.isStrengthWorkout($0) }.map(\.date),
            aerobicDates: sessions.filter { !TrainingPlanEngine.isStrengthWorkout($0) }.map(\.date), days: 7, now: now)
        var softerWeekSuggestion: String?
        var evaluatedPerformance = cachedPerformance
        if adherence.restDaysWithTraining >= 2 && anchorLiftTrends.compactMap(\.changePercent).count >= 2 {
            let load = cachedPerformance ?? PerformanceEngine.summarize(health: health, imports: imports, now: now)
            evaluatedPerformance = load
            softerWeekSuggestion = TrainingDecisionInsights.softerWeekSuggestion(
                ratio: load.dual.governingRatio, trends: anchorLiftTrends,
                adherence: adherence, deloadActive: plan?.isDeload == true)
        }
        let mesocycleReview = MesocycleReviewEngine.review(
            anchor: snapshots.filter { $0.sessionKind != nil }.map(\.date).min(), now: now,
            exercises: keyLifts, deloadActive: plan?.isDeload == true)
        let block = BlockAdherenceEngine.summarize(snapshots: snapshots,
            strengthDates: workouts.map(\.start) + sessions.filter { TrainingPlanEngine.isStrengthWorkout($0) }.map(\.date),
            aerobicDates: sessions.filter { !TrainingPlanEngine.isStrengthWorkout($0) }.map(\.date), days: 28, now: now)
        return (mesocycleReview, anchorLiftTrends, softerWeekSuggestion, adherence, block, evaluatedPerformance)
    }

    func refresh(health: HealthStore, imports: ImportStore, checkIn: DailyCheckIn?,
                profile: AthletePlanProfile, events: [LifestyleEvent], reviews: [WorkoutReview],
                activeInjuries: [InjuryRecord], calibration: TwinCalibration, personalAnchor: PersonalReadinessAnchor,
                travel: TravelEpisode?, travelHistory: [TravelEpisode],
                basalMetabolicRateKcal: Double? = nil, snapshots: [PlanSnapshot] = []) async -> Bool {
        refreshGeneration += 1
        let generation = refreshGeneration
        let stamp = makePerformanceStamp(health: health, imports: imports, reviews: reviews, profile: profile)
        if performanceRequestStamp != stamp {
            performanceGeneration += 1
            isLoadingPerformance = false
        }
        let cachedPerformance = loadCache.flatMap { $0.stamp == stamp ? $0.summary : nil }
        let health = health.calculationSnapshot
        let imports = imports.calculationSnapshot
        guard let result = try? await dashboardCalculation({
            let context = TwinContext(profile: profile, events: events, reviews: reviews,
                                      activeInjuries: activeInjuries, calibration: calibration,
                                      personalAnchor: personalAnchor, travel: travel, travelHistory: travelHistory)
            let assessment = TwinEngine.assess(health: health, imports: imports, checkIn: checkIn, context: context)
            try Task.checkCancellation()
            let associations = HabitAssociationEngine.analyze(
                events: events, alcohol: health.alcoholHistory,
                hrv: health.hrvHistory, restingHeartRate: health.restingHeartRateHistory,
                sleep: health.sleepHistory,
                respiratoryRate: health.respiratoryRateHistory, wristTemperature: health.wristTemperatureHistory,
                deepShare: SleepArchitectureEngine.dailyDeepShareSeries(health.sleepStagesHistory),
                remShare: SleepArchitectureEngine.dailyRemShareSeries(health.sleepStagesHistory),
                sleepSchedule: health.sleepScheduleHistory, travelEpisodes: travelHistory)
            let habitNow = Date()
            let caffeineExposures = HabitAssociationEngine.caffeineOccurrences(
                events: events.filter { ($0.caffeineDate ?? $0.date) <= habitNow },
                sleepSchedule: health.sleepScheduleHistory)
            let habitTodayMessage = HabitAssociationEngine.todayMessage(
                associations: associations, events: events, caffeineExposures: caffeineExposures, now: habitNow)
            // Hoy must not depend on having visited Rendimiento first. Resolve
            // the same forecast inputs as TrainingPlanEngine, outside View.body.
            let postSessionThresholdPace: Double?
            if health.recentWorkouts.contains(where: { $0.activity == "Carrera" && Calendar.current.isDateInToday($0.date) }) {
                let summary = RunningPerformanceEngine.summarize(
                    workouts: health.workoutHistory, zones: health.runningHeartRateZones, reviews: reviews)
                postSessionThresholdPace = SessionClassification.thresholdPaceSecondsPerKm(
                    fiveK: summary.fiveK, tenK: summary.tenK)
            } else {
                postSessionThresholdPace = nil
            }
            let energyTimeline = EnergyTimelineEngine.build(
                assessment: assessment, health: health, imports: imports,
                checkIn: checkIn, lifestyle: events, travel: travel,
                basalMetabolicRateKcal: basalMetabolicRateKcal
            )
            try Task.checkCancellation()
            let plan = TrainingPlanEngine.status(
                health: health, imports: imports, readiness: assessment.score,
                muscles: assessment.muscles, checkIn: checkIn, context: context,
                physiologicalAlert: assessment.physiologicalAlert
            )
            let forecasts = TrainingPlanEngine.weekAhead(health: health, imports: imports, checkIn: checkIn, context: context, days: 14)
            try Task.checkCancellation()
            let mesocycle = Self.calculateMesocycle(snapshots: snapshots, workouts: imports.workouts,
                profile: profile, health: health, imports: imports, plan: plan, cachedPerformance: cachedPerformance)
            return (assessment, plan, habitTodayMessage, postSessionThresholdPace, energyTimeline, forecasts, mesocycle)
        }) else { return false }
        guard !Task.isCancelled, generation == refreshGeneration else { return false }
        publication += 1
        assessment = result.0
        plan = result.1
        habitTodayMessage = result.2
        postSessionThresholdPace = result.3
        energyTimeline = result.4
        forecasts = result.5
        mesocycleReview = result.6.0
        anchorLiftTrends = result.6.1
        softerWeekSuggestion = result.6.2
        recentAdherence = result.6.3
        blockAdherence = result.6.4
        if let load = result.6.5 { loadCache = (stamp, load) }
        revision += 1
        decisionSimulation = nil
        simulatedForecasts = nil
        muscleRecovery = nil
        return true
    }

    private var refreshGeneration = 0
    private(set) var revision = 0
    private var simulationGeneration = 0
    private(set) var decisionSimulation: DecisionSimulation?
    private(set) var simulatedForecasts: [TrainingPlanEngine.DayForecast]?
    private(set) var muscleRecovery: [MuscleRecoveryRow]?
    private var performanceGeneration = 0
    private(set) var forecasts: [TrainingPlanEngine.DayForecast] = []
    private(set) var blockAdherence: BlockAdherenceSummary?

    func refreshSimulation(_ decision: SimulatedDecision?, health: HealthStore, imports: ImportStore,
                           checkIn: DailyCheckIn?, context: TwinContext) async {
        simulationGeneration += 1
        let generation = simulationGeneration
        let revision = revision
        publication += 1
        decisionSimulation = nil
        simulatedForecasts = nil
        muscleRecovery = nil
        guard let decision else { return }
        let health = health.calculationSnapshot
        let imports = imports.calculationSnapshot
        guard let result = try? await dashboardCalculation({
            let simulation = DecisionSimulatorEngine.simulate(decision, health: health, imports: imports,
                checkIn: checkIn, profile: context.profile, events: context.events, reviews: context.reviews,
                activeInjuries: context.activeInjuries, calibration: context.calibration,
                personalAnchor: context.personalAnchor, travel: context.travel, travelHistory: context.travelHistory)
            let week = TrainingPlanEngine.weekAhead(health: health, imports: imports, checkIn: checkIn,
                context: context, override: simulation.weekAheadOverride)
            var recovery: [MuscleRecoveryRow]?
            if decision == .rest {
                let today = TwinEngine.projectedMuscles(imports: imports, health: health, hoursAhead: 0)
                let tomorrow = TwinEngine.projectedMuscles(imports: imports, health: health, hoursAhead: 24)
                let byName = Dictionary(uniqueKeysWithValues: tomorrow.map { ($0.name, $0.readiness) })
                recovery = today.map { MuscleRecoveryRow(name: $0.name, now: $0.readiness, tomorrow: byName[$0.name] ?? $0.readiness) }
                    .filter { $0.tomorrow > $0.now }
                    .sorted { ($0.tomorrow - $0.now) > ($1.tomorrow - $1.now) }
            }
            return (simulation, week, recovery)
        }) else { return }
        guard !Task.isCancelled, generation == simulationGeneration, revision == self.revision else { return }
        publication += 1
        decisionSimulation = result.0
        simulatedForecasts = result.1
        muscleRecovery = result.2
    }

    private func makePerformanceStamp(health: HealthStore, imports: ImportStore,
                                      reviews: [WorkoutReview], profile: AthletePlanProfile) -> PerformanceStamp {
        return PerformanceStamp(
            healthUpdated: health.lastUpdated,
            // El archivo pasa de la siembra ligera de 30 días al histórico de
            // 365 días de forma diferida. Sellar sólo con lastUpdated podía
            // conservar un "Sin forecast" calculado antes de que llegara una
            // carrera antigua. La forma real del archivo también es parte de
            // la clave, sin volver a consultar HealthKit.
            healthWorkoutCount: health.workoutHistory.count,
            latestHealthWorkout: health.workoutHistory.map(\.date).max(),
            oldestHealthWorkout: health.workoutHistory.map(\.date).min(),
            importCount: imports.workoutCount,
            latestImport: imports.workouts.map(\.start).max(),
            reviewCount: reviews.count,
            latestReview: reviews.map(\.recordedAt).max(),
            goalSignature: profile.goals.map {
                "\($0.id.uuidString)|\($0.kind.rawValue)|\($0.targetValue ?? -1)|\($0.date?.timeIntervalSince1970 ?? -1)|\($0.isActive)"
            }.sorted().joined(separator: ";")
        )
    }

    func refreshPerformance(health: HealthStore, imports: ImportStore, reviews: [WorkoutReview],
                            context: TwinContext) async {
        // Ya calculado para esta misma lectura de Salud: nada que hacer. Sólo se
        // recomputa cuando health.lastUpdated cambia (datos nuevos) o si nunca
        // se calculó.
        let stamp = makePerformanceStamp(health: health, imports: imports, reviews: reviews, profile: context.profile)
        if performance != nil, balance != nil, running != nil,
           performanceStamp == stamp { return }
        if isLoadingPerformance, performanceRequestStamp == stamp { return }
        performanceGeneration += 1
        let generation = performanceGeneration
        publication += 1
        isLoadingPerformance = true
        performanceRequestStamp = stamp
        let cachedPerformance = loadCache.flatMap { $0.stamp == stamp ? $0.summary : nil }
        let health = health.calculationSnapshot
        let imports = imports.calculationSnapshot
        guard let result = try? await dashboardCalculation({
            let running = RunningPerformanceEngine.summarize(workouts: health.workoutHistory,
                zones: health.runningHeartRateZones, reviews: reviews)
            try Task.checkCancellation()
            let performance = cachedPerformance ?? PerformanceEngine.summarize(health: health, imports: imports)
            try Task.checkCancellation()
            let balance = PerformanceEngine.balance(health: health, imports: imports, context: context)
            let strength = StrengthProgressEngine.summarize(imports.workouts)
            let distances = GoalDistanceEngine.evaluate(goals: context.profile.goals, running: running,
                strength: strength, importedWorkouts: imports.workouts, healthWorkouts: health.workoutHistory)
            return (running, performance, balance, distances)
        }) else {
            if generation == performanceGeneration {
                publication += 1
                isLoadingPerformance = false
            }
            return
        }
        guard generation == performanceGeneration else { return }
        publication += 1
        isLoadingPerformance = false
        guard !Task.isCancelled else { return }
        running = result.0
        performance = result.1
        balance = result.2
        goalDistances = result.3
        performanceStamp = stamp
        loadCache = (stamp, result.1)
    }
}
