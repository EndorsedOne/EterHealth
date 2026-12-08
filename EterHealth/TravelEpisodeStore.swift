import Foundation

// PR14. La persistencia de los episodios de viaje, FUERA de TwinCore — igual
// que GoalStore, InjuryStore o DailyCheckInStore. TwinCore recibe episodios
// como valores y nunca lee esto.
//
// Sin `static let shared`: el brief del proyecto prohíbe singletons nuevos, y
// ya existe el precedente de la forma correcta (HealthStore, ImportStore,
// DailyCheckInStore se crean en EterHealthApp como @StateObject y viajan por
// @EnvironmentObject). Los `.shared` que quedan en el repo son de antes de esa
// regla, no el patrón a copiar.
@MainActor
final class TravelEpisodeStore: ObservableObject {
    @Published private(set) var episodes: [TravelEpisode] = []
    @Published private(set) var persistenceIssue: String?
    @Published private(set) var canWriteArchive = false
    private let storageURL: URL
    private var lastReadData: Data?

    init(storageURL: URL? = nil) {
        self.storageURL = storageURL ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("travel-episodes.json")
        load()
    }

    func reloadFromDisk() { load() }

    /// Las tasas aprendidas de los propios episodios que este store ya tiene.
    ///
    /// Existe porque decidir "cuál es el viaje actual" con el PRIOR mientras
    /// el gemelo evalúa con las tasas aprendidas era un desacuerdo real: si la
    /// tasa aprendida es más LENTA que el prior, la readaptación aprendida
    /// dura más, el prior da el episodio por `.recovered` antes de tiempo y el
    /// store deja de pasárselo al motor — que se queda sin episodio mientras
    /// todavía quedaba desajuste que contar.
    ///
    /// Se resuelve aquí y no como parámetro porque TravelLearningEngine.profile
    /// es una función pura de `episodes`, que es justo lo que este store posee.
    /// Así todos los call sites lo heredan sin cambiar.
    private var learnedRates: ReentrainmentRates {
        TravelLearningEngine.profile(episodes: episodes).rates
    }

    /// Alta y edición son la misma operación, con el id como identidad — el
    /// mismo criterio que DailyCheckInStore.save aplica con el día.
    ///
    /// Guardarraíl: una medición ya guardada NUNCA se pierde por un save que
    /// no la traiga. El editor la arrastra explícitamente, pero eso depende de
    /// que cada call site se acuerde, y olvidarlo una vez ya costó borrar
    /// aprendizaje histórico al editar una nota. Aquí la pérdida es imposible
    /// por construcción: para borrar una medición hay que borrar el episodio.
    @discardableResult
    func save(_ episode: TravelEpisode) -> Bool {
        var incoming = episode
        incoming.synchronizeCanonicalDestination()
        if incoming.measuredOutcome == nil,
           let existing = episodes.first(where: { $0.id == episode.id })?.measuredOutcome {
            incoming.measuredOutcome = existing
        }
        var next = episodes.filter { $0.id != episode.id }
        next.append(incoming)
        return persist(next)
    }

    @discardableResult
    func delete(id: UUID) -> Bool {
        persist(episodes.filter { $0.id != id })
    }

    /// Cancelar no es borrar: un viaje que no ocurrió sigue siendo
    /// información (había una preparación, y puede haber señales alteradas por
    /// ella) y sobre todo NO debe contarse como episodio del que aprender. Por
    /// eso `isCancelled` es estado real y la fase terminal es `.cancelled`.
    func cancel(id: UUID) {
        guard var episode = episodes.first(where: { $0.id == id }) else { return }
        episode.isCancelled = true
        guard save(episode) else { return }
    }

    /// El viaje ACTUAL: el que sigue vivo en esta fecha. Cuando hay varios
    /// —dos viajes seguidos, o uno futuro dado de alta mientras se readapta
    /// del anterior— gana el que ya ha empezado; entre dos empezados, el más
    /// reciente. Nunca devuelve uno cancelado ni uno ya recuperado.
    ///
    /// Un solo sitio decide esto para que la tarjeta de "Viaje actual", la
    /// línea temporal y (en PR15) lo que llega al gemelo no puedan elegir
    /// episodios distintos.
    func currentEpisode(at date: Date = Date()) -> TravelEpisode? {
        let live = episodes.filter { $0.phase(at: date, rates: learnedRates).isActive }
        let started = live.filter { episode in
            guard let departure = episode.outboundDeparture else { return false }
            return departure <= date
        }
        if let mostRecentStarted = started.max(by: { ($0.outboundDeparture ?? .distantPast) < ($1.outboundDeparture ?? .distantPast) }) {
            return mostRecentStarted
        }
        // Ninguno empezado: el próximo por salir, que es el que la fase
        // `.preDeparture` describe.
        return live.min { ($0.outboundDeparture ?? .distantFuture) < ($1.outboundDeparture ?? .distantFuture) }
    }

    /// El episodio que el GEMELO debe evaluar. No es lo mismo que
    /// `currentEpisode`, y confundirlos dejaba muerta la medición tardía:
    ///
    /// `currentEpisode` responde "cuál es mi viaje ahora" y excluye los
    /// recuperados, que es lo correcto para la tarjeta — un viaje terminado no
    /// es el viaje actual. Pero TravelImpactEngine sí sigue buscando la
    /// estabilidad de la vuelta dentro de la ventana de gracia aunque la fase
    /// ya haya cerrado (ver TravelEpisode.stabilityMeasurableUntil), y si el
    /// dashboard sólo inyecta `currentEpisode`, ese episodio nunca llega al
    /// motor y la medición tardía NO OCURRE EN USO REAL. El código estaba
    /// escrito y era inalcanzable.
    ///
    /// Prioridad: primero el activo, porque es el único que tiene impacto de
    /// verdad. Con un viaje activo y otro recuperado-pendiente a la vez se
    /// pierde la medición tardía del segundo — una esquina rara (dos viajes
    /// solapados) en la que preferir el impacto real es lo correcto.
    func episodeForEvaluation(at date: Date = Date()) -> TravelEpisode? {
        if let active = currentEpisode(at: date) { return active }
        return episodes
            .filter { episode in
                guard episode.phase(at: date, rates: learnedRates) == .recovered else { return false }
                return episode.stops.indices.contains { index in
                    (episode.stabilityMeasurableUntil(stopIndex: index, rates: learnedRates).map { date <= $0 }) ?? false
                }
            }
            .max { ($0.homeArrival ?? .distantPast) < ($1.homeArrival ?? .distantPast) }
    }

    /// Guarda la estabilidad que el motor acaba de confirmar, si la hay.
    ///
    /// Vive aquí y no en la vista a propósito: cuando esta decisión estaba
    /// dentro de ContentView no había forma de testear el recorrido completo
    /// (store → contexto → gemelo → persistencia), y el test que la cubría
    /// ejercía el motor en aislamiento — que es exactamente por lo que el
    /// camino muerto de la medición tardía pasó la revisión anterior.
    func recordStabilityIfConfirmed(_ impact: TravelImpact, at date: Date = Date()) {
        guard let stabilizedAt = impact.stabilizedAt,
              let episode = episodeForEvaluation(at: date) else { return }
        guard let stopIndex = episode.currentStopIndex(at: date), episode.stops.indices.contains(stopIndex),
              let anchor = episode.stops[stopIndex].arrival,
              stabilizedAt >= anchor else { return }
        recordStability(episodeID: episode.id, stopID: episode.stops[stopIndex].id,
                        days: stabilizedAt.timeIntervalSince(anchor) / 86_400,
                        confounders: impact.confounders, at: date)
    }

    /// Los episodios ya terminados, del más reciente al más antiguo — la
    /// entrada del histórico. Excluye los cancelados: no hay nada que medir en
    /// un viaje que no se hizo.
    func completedEpisodes(at date: Date = Date()) -> [TravelEpisode] {
        episodes.filter { $0.phase(at: date, rates: learnedRates) == .recovered }
            .sorted { ($0.homeArrival ?? .distantPast) > ($1.homeArrival ?? .distantPast) }
    }

    /// PR16: guarda los días reales hasta estabilidad de un tramo.
    ///
    /// La PRIMERA confirmación gana y las siguientes se ignoran. No es
    /// prudencia: "tres días seguidos dentro de banda" es un evento con fecha,
    /// y sobrescribirlo días después mediría otra cosa (cuántos días llevas
    /// estable, no cuántos tardaste). Los confusores se congelan aquí mismo
    /// porque dentro de seis meses el check-in de aquel día ya no estará en
    /// ninguna ventana que nadie consulte.
    func recordStability(episodeID: UUID, leg: TravelLeg, days: Double,
                         confounders: TravelConfounders, at date: Date = Date()) {
        guard let episode = episodes.first(where: { $0.id == episodeID }) else { return }
        let index = leg == .outbound ? 0 : episode.stops.count - 1
        guard episode.stops.indices.contains(index) else { return }
        recordStability(episodeID: episodeID, stopID: episode.stops[index].id,
                        days: days, confounders: confounders, at: date)
    }

    /// Versión canónica multidestino: cada parada conserva su propia medida
    /// y sus confusores. Los slots antiguos se siguen rellenando como espejo
    /// para que copias y pantallas de versiones previas no pierdan información.
    func recordStability(episodeID: UUID, stopID: UUID, days: Double,
                         confounders: TravelConfounders, at date: Date = Date()) {
        guard days >= 0, var episode = episodes.first(where: { $0.id == episodeID }),
              let stopIndex = episode.stops.firstIndex(where: { $0.id == stopID }) else { return }
        var outcome = episode.measuredOutcome
            ?? TravelMeasuredOutcome(destinationStabilityDays: nil, homeStabilityDays: nil,
                                     confoundersRawValue: 0, lastMeasuredAt: date)
        var stopOutcomes = outcome.stopOutcomes ?? []
        guard !stopOutcomes.contains(where: { $0.stopID == stopID }) else { return }
        stopOutcomes.append(TravelStopMeasuredOutcome(
            stopID: stopID, stabilityDays: days,
            confoundersRawValue: confounders.rawValue, lastMeasuredAt: date
        ))
        outcome.stopOutcomes = stopOutcomes
        if stopIndex == 0, outcome.destinationStabilityDays == nil {
            outcome.destinationStabilityDays = days
        }
        if episode.returnsHome, stopIndex == episode.stops.count - 1,
           outcome.homeStabilityDays == nil {
            outcome.homeStabilityDays = days
        }
        // Unión y no reemplazo: si la ida estuvo confundida por alcohol y la
        // vuelta por enfermedad, el episodio arrastra las dos cosas.
        outcome.confoundersRawValue = TravelConfounders(rawValue: outcome.confoundersRawValue)
            .union(confounders).rawValue
        outcome.lastMeasuredAt = date
        episode.measuredOutcome = outcome
        guard save(episode) else { return }
        let confirmedStop = episode.stops[stopIndex]
        Task { await TravelAdaptationNotifier.notifyConfirmed(episode: episode, stop: confirmedStop) }
    }

    /// Infiere retroactivamente la estabilidad de los tramos de un viaje cuya
    /// ventana en vivo ya se cerró, a partir del histórico real de HRV, pulso en
    /// reposo, sueño y horario. Es la misma comprobación que en vivo
    /// (TravelImpactEngine.stabilizedDate), solo que mirando atrás: así un viaje
    /// pasado dado de alta con sus billetes SÍ aporta al aprendizaje en vez de
    /// cerrarse como "nadie confirmó estabilidad".
    ///
    /// Sólo actúa sobre tramos cuya ventana de gracia ya expiró (`< now`): los
    /// que siguen dentro los mide la ruta en vivo, con sus confusores reales del
    /// check-in. Los confusores del backfill quedan vacíos a propósito — el
    /// check-in de aquellos días ya no existe— así que un viaje reconstruido se
    /// asume limpio; el aprendizaje ya exige confusores vacíos para ser usable.
    func backfillStability(for episodeID: UUID, health: HealthStore, imports: ImportStore,
                           now: Date = Date()) async {
        guard let episode = episodes.first(where: { $0.id == episodeID }),
              let departure = episode.outboundDeparture, !episode.isCancelled else { return }
        let rates = learnedRates
        // Ventanas de gracia ya cerradas (pasadas). Si ninguna, la ruta en vivo
        // se encarga y aquí no hay nada que reconstruir.
        let pastWindows = episode.stops.indices
            .compactMap { episode.stabilityMeasurableUntil(stopIndex: $0, rates: rates) }
            .filter { $0 < now }
        guard let windowEnd = pastWindows.max() else { return }

        // 21 noches antes de salir para el ancla de horario habitual, hasta el
        // fin de la última ventana medible.
        let windowStart = departure.addingTimeInterval(-TravelImpactEngine.habitualBedtimeLookbackDays * 86_400)
        let fetched = await health.travelSignalWindow(start: windowStart, end: windowEnd)
        // Sin señales reales en esas fechas (Apple Salud ya no las tiene o el
        // reloj no estaba) no hay nada que inferir: se deja como estaba.
        guard !fetched.hrv.isEmpty || !fetched.sleep.isEmpty else { return }
        let signals = TravelSignalContext(
            baseline: PersonalBaselineEngine.travelProfile(
                sleep: fetched.sleep, hrv: fetched.hrv, resting: fetched.resting, before: departure
            ),
            sleepHistory: fetched.sleep, hrvHistory: fetched.hrv,
            restingHeartRateHistory: fetched.resting, sleepSchedule: fetched.schedule,
            confounders: .none
        )
        for outcome in TravelImpactEngine.retroactiveStability(episode: episode, signals: signals, rates: rates, now: now) {
            recordStability(episodeID: episode.id, stopID: outcome.stopID,
                            days: outcome.days, confounders: .none, at: now)
        }
    }

    /// Pasa el backfill por todos los episodios con algún tramo pasado sin medir.
    /// Barato en régimen permanente: al medir un tramo su ventana pasa a nil y
    /// deja de entrar aquí, así que no repite trabajo ni consulta HealthKit dos
    /// veces por el mismo tramo.
    func backfillAllPending(health: HealthStore, imports: ImportStore, now: Date = Date()) async {
        let pending = episodes.filter { episode in
            !episode.isCancelled &&
            episode.stops.indices.contains { index in
                (episode.stabilityMeasurableUntil(stopIndex: index, rates: learnedRates).map { $0 < now }) ?? false
            }
        }.map(\.id)
        for id in pending { await backfillStability(for: id, health: health, imports: imports, now: now) }
    }

    @discardableResult
    func restore(_ restored: [TravelEpisode]) -> Bool {
        let ids = Set(restored.map(\.id))
        return persist(episodes.filter { !ids.contains($0.id) } + restored)
    }

    private func persist(_ proposed: [TravelEpisode]) -> Bool {
        guard canWriteArchive else { return false }
        let sorted = proposed.sorted { ($0.outboundDeparture ?? .distantPast) > ($1.outboundDeparture ?? .distantPast) }
        do {
            let existing = try VersionedFileArchive.readIfPresent(storageURL)
            guard existing == lastReadData else { throw VersionedFileArchive.ArchiveError.changedExternally }
            let encoded = try JSONEncoder().encode(sorted)
            guard try JSONDecoder().decode([TravelEpisode].self, from: encoded) == sorted else {
                throw VersionedFileArchive.ArchiveError.verificationFailed
            }
            if existing == encoded { episodes = sorted; return true }
            if let existing { try VersionedFileArchive.preserve(existing, beside: storageURL) }
            // Preserve the verified next state too, including the first save.
            try VersionedFileArchive.preserve(encoded, beside: storageURL)
            try encoded.write(to: storageURL, options: .atomic)
            guard try Data(contentsOf: storageURL) == encoded else {
                throw VersionedFileArchive.ArchiveError.verificationFailed
            }
            lastReadData = encoded
            episodes = sorted // Publish only after a verified durable write.
            persistenceIssue = nil
            return true
        } catch {
            canWriteArchive = false
            persistenceIssue = "No se pudo guardar el historial de viajes. Escritura y copias bloqueadas para protegerlo. \(error.localizedDescription)"
            return false
        }
    }

    private func load() {
        canWriteArchive = false
        do {
            guard let data = try VersionedFileArchive.readIfPresent(storageURL) else {
                // Missing on first use is different from a failed read or an
                // archive that disappeared while this store was alive.
                guard lastReadData == nil, try !VersionedFileArchive.hasVersions(beside: storageURL) else {
                    throw VersionedFileArchive.ArchiveError.changedExternally
                }
                episodes = []; persistenceIssue = nil; canWriteArchive = true
                return
            }
            do {
                let decoded = try JSONDecoder().decode([TravelEpisode].self, from: data)
                episodes = decoded; lastReadData = data
                persistenceIssue = nil; canWriteArchive = true
            } catch {
                // Salvage valid records for read-only display, never rewrite a
                // partial array over the original. Unknown fields/values stay
                // in the untouched original and its immutable version.
                let preservation = Result { try VersionedFileArchive.preserve(data, beside: storageURL) }
                if episodes.isEmpty, let records = try? JSONSerialization.jsonObject(with: data) as? [Any] {
                    episodes = records.compactMap { record in
                        guard let item = try? JSONSerialization.data(withJSONObject: record, options: .fragmentsAllowed) else { return nil }
                        return try? JSONDecoder().decode(TravelEpisode.self, from: item)
                    }
                }
                let versionNote: String
                switch preservation {
                case .success: versionNote = "Se ha conservado una copia del archivo original."
                case .failure: versionNote = "No se pudo crear una copia adicional; el original no se ha modificado."
                }
                persistenceIssue = "No se pudo leer todo el historial de viajes. Modo solo lectura; guardado y copias bloqueados. \(versionNote)"
            }
        } catch {
            persistenceIssue = "No se pudo abrir el historial de viajes; no se considera vacío. Guardado y copias bloqueados. \(error.localizedDescription)"
        }
    }
}
