import SwiftUI
import Charts

/// Distribución muscular (radar fuerza + capa de cardio) y volumen de fuerza
/// semanal. Vive en la pestaña Fuerza, que es su sitio temático — antes estaba
/// suelto en Rendimiento. Componente propio para que Fuerza lo componga sin
/// arrastrar toda la lógica de ContentView.
struct MuscleVolumeSection: View {
    @EnvironmentObject private var imports: ImportStore
    @EnvironmentObject private var health: HealthStore

    var body: some View {
        let calendar = Calendar.current
        let now = Date()
        let periodDays = 7.0
        let start = calendar.date(byAdding: .day, value: -7, to: now)!
        let previousStart = calendar.date(byAdding: .day, value: -14, to: now)!
        let current = Self.combinedMuscleDistribution(imports: imports, health: health, from: start, to: now)
        let previous = Self.combinedMuscleDistribution(imports: imports, health: health, from: previousStart, to: start)
        let cardio = Self.cardioMuscleStimulus(imports: imports, health: health, from: start, to: now)
        let targets = Self.cycleTargets(workouts: imports.workouts, now: now)
        let hasCardio = cardio.values.contains { $0 > 0 }
        let volume = imports.weeklyVolume()
        return VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 12) {
                HStack { VStack(alignment: .leading) { Text("Cobertura por regiones").font(.headline); Text("Series efectivas · últimos 7 días frente a los 7 anteriores").font(.caption).foregroundStyle(.secondary) }; Spacer() }
                MuscleRadar(current: current, previous: previous, cardio: cardio, targets: targets, periodDays: periodDays).frame(height: 285)
                HStack(spacing: 16) {
                    Label("Actual", systemImage: "circle.fill").foregroundStyle(.blue)
                    Label("Anterior", systemImage: "circle.fill").foregroundStyle(.gray)
                    if hasCardio { Label("Cardio", systemImage: "circle.dashed").foregroundStyle(.orange) }
                }.font(.caption).frame(maxWidth: .infinity)
                if hasCardio {
                    let legCardio = cardio["Piernas"] ?? 0
                    let legPercent = Int((legCardio / MuscleRadar.cardioReference("Piernas", periodDays: periodDays) * 100).rounded())
                    Text("El % de cada eje cuenta sólo fuerza. El radio naranja muestra la carga musculoesquelética del cardio con su propia referencia: piernas \(legPercent)%. Correr carga la pierna, pero no se acredita como volumen de hipertrofia.")
                        .font(.caption2).foregroundStyle(.secondary).lineSpacing(2)
                }
                Text("Cada eje agrupa músculos: Piernas combina cuádriceps, glúteos, isquios y gemelos; Brazos combina bíceps y tríceps. El porcentaje es la cobertura conjunta de la región, no el valor del músculo más trabajado.")
                    .font(.caption2).foregroundStyle(.secondary).lineSpacing(2)
                Text("Mismo objetivo muscular de 7 días que el resumen. Solo sesiones con detalle de ejercicios; superar el 100% no diagnostica fatiga ni sobrecarga.")
                    .font(.caption2).foregroundStyle(.secondary)
            }.cardStyle()
            VStack(alignment: .leading, spacing: 12) {
                Text("Volumen de fuerza").font(.headline)
                Text("Carga total semanal: peso × repeticiones").font(.caption).foregroundStyle(.secondary)
                if volume.isEmpty { Text("Importa una exportación de Hevy para ver el histórico.").font(.caption).foregroundStyle(.secondary).frame(height: 80) }
                else {
                    Chart(volume) { point in
                        BarMark(x: .value("Semana", point.date, unit: .weekOfYear), y: .value("Volumen", point.value))
                            .foregroundStyle(EterTheme.positive.gradient).cornerRadius(3)
                    }
                    .chartXAxis { AxisMarks(values: .automatic(desiredCount: 4)) { _ in AxisValueLabel(format: .dateTime.month(.abbreviated).day()) } }
                    .chartYAxis { AxisMarks(position: .leading) { _ in AxisGridLine().foregroundStyle(Color.primary.opacity(0.10)); AxisValueLabel() } }
                    .frame(height: 165)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Volumen semanal de fuerza")
                    .accessibilityValue(volume.map { "\($0.date.formatted(date: .abbreviated, time: .omitted)): \(Int($0.value.rounded())) kilogramos de volumen" }.joined(separator: ". "))
                }
            }.cardStyle()
        }
    }

    static func combinedMuscleDistribution(imports: ImportStore, health: HealthStore,
                                           from start: Date, to end: Date) -> [String: Double] {
        // A duration-only HealthKit session cannot supply measured set counts.
        // It still contributes to physiological load, not this volume ledger.
        MuscleCoverage.regions(MuscleCoverage.accumulated(imports.workouts, from: start, to: end))
    }

    static func muscleBucket(_ muscle: String) -> String {
        switch muscle {
        case "Cuádriceps", "Glúteos", "Isquios", "Gemelos": return "Piernas"
        case "Bíceps", "Tríceps": return "Brazos"
        default: return muscle
        }
    }

    /// Los mismos objetivos personales que usa StrengthSessionSummary,
    /// agregados únicamente donde la matriz combina varios músculos.
    static func cycleTargets(workouts: [ImportedWorkout], now: Date) -> [String: Double] {
        MuscleCoverage.regions(MuscleCoverage.personalTargets(workouts: workouts, now: now))
    }

    // Estímulo de PIERNA (y core) que la carrera, el ciclismo y el senderismo
    // dejan de verdad, en series-equivalentes, dibujado como capa aparte en el
    // radar. NO entra en combinedMuscleDistribution (ese cuenta hipertrofia);
    // reutiliza el mismo modelo de fatiga del gemelo (cardioMuscleLoad) para no
    // mezclar ni contar doble.
    static func cardioMuscleStimulus(imports: ImportStore, health: HealthStore,
                                     from start: Date, to end: Date) -> [String: Double] {
        var result: [String: Double] = [:]
        for workout in health.recentWorkouts where workout.date >= start && workout.date < end {
            guard !imports.isHealthKitMirror(workout) else { continue }
            let kind: PlannedSessionKind?
            switch workout.activity {
            case "Carrera": kind = workout.durationMinutes >= 75 ? .longRun : .easyRun
            case "Ciclismo": kind = .bike
            case "Senderismo": kind = .easyRun
            default: kind = nil
            }
            guard let kind else { continue }
            let load = TrainingPlanEngine.cardioMuscleLoad(
                for: kind,
                durationMinutes: workout.durationMinutes,
                elevationMeters: workout.elevationMeters ?? 0,
                elevationDescendedMeters: workout.elevationDescendedMeters ?? 0
            )
            for (muscle, sets) in load { result[muscleBucket(muscle), default: 0] += sets }
        }
        return result
    }
}
