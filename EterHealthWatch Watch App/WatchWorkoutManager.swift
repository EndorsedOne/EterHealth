import Foundation
import Combine
import HealthKit
import WatchConnectivity
import WidgetKit
import WatchKit

/// WatchConnectivity serializa los escalares numéricos como `NSNumber` con
/// frecuencia. No debemos confundir un tipo puenteado con la ausencia del dato:
/// en particular, perder `restEndsAt` deja el descanso visualmente en idle.
private nonisolated func watchDouble(_ value: Any?) -> Double? {
    if let value = value as? Double { return value }
    if let value = value as? NSNumber { return value.doubleValue }
    if let value = value as? Int { return Double(value) }
    return nil
}

private nonisolated func watchInt(_ value: Any?) -> Int? {
    if let value = value as? Int { return value }
    if let value = value as? NSNumber { return value.intValue }
    if let value = value as? Double, value.isFinite { return Int(value) }
    return nil
}

private struct WatchTwinPayload: Sendable {
    let readiness: Int?
    let state: String?
    let recommendation: String?
    let reason: String?
    let activity: String?
    let confidence: Int?
    let updatedAt: Date?
    let maximumHeartRate: Int?
    let hrv: Int?
    let restingHeartRate: Int?
    let sleepHours: Double?
    let energy: Int?
    let energyCurve: [Double]?
    let currentHour: Double?
    let caffeineCurve: [Double]?
    let caffeineNowMg: Double?
    let caffeineBedtimeMg: Double?

    nonisolated init(_ message: [String: Any]) {
        readiness = message["readiness"] as? Int
        state = message["readinessState"] as? String
        recommendation = message["recommendation"] as? String
        reason = message["recommendationReason"] as? String
        activity = message["recommendedActivity"] as? String
        confidence = message["baselineConfidence"] as? Int
        updatedAt = watchDouble(message["summaryUpdatedAt"]).map(Date.init(timeIntervalSince1970:))
        maximumHeartRate = message["maximumHeartRate"] as? Int
        hrv = message["hrv"] as? Int
        restingHeartRate = message["restingHeartRate"] as? Int
        sleepHours = message["sleepHours"] as? Double
        energy = message["energy"] as? Int
        energyCurve = message["energyCurve"] as? [Double]
        currentHour = message["currentHour"] as? Double
        caffeineCurve = message["caffeineCurve"] as? [Double]
        caffeineNowMg = message["caffeineNowMg"] as? Double
        caffeineBedtimeMg = message["caffeineBedtimeMg"] as? Double
    }

    nonisolated func canReplaceSummary(updatedAt current: Date?) -> Bool {
        guard let updatedAt, updatedAt.timeIntervalSince1970.isFinite else { return false }
        return current.map { updatedAt >= $0 } ?? true
    }
}

private struct WatchActivePayload: Sendable {
    let routine: String?
    let completedSets: Int?
    let restEndsAt: Date?
    let workoutID: String?
    let workoutDate: Date?
    let totalVolume: Double?
    let issuedAt: Date?
    let contextID: String?

    // Solo lo que el reloj muestra: descanso, resumen (series completadas y
    // volumen) e identidad de la sesión. El detalle serie a serie
    // (ejercicio/peso/repeticiones) ya no viaja; si un iPhone antiguo aún lo
    // envía, esas claves se ignoran sin más.
    nonisolated init(_ message: [String: Any]) {
        routine = message["routineName"] as? String
        completedSets = watchInt(message["completedSets"])
        restEndsAt = watchDouble(message["restEndsAt"]).map(Date.init(timeIntervalSince1970:))
        workoutID = message["workoutID"] as? String
        workoutDate = watchDouble(message["workoutDate"]).map(Date.init(timeIntervalSince1970:))
        totalVolume = watchDouble(message["totalVolume"])
        issuedAt = watchDouble(message["contextIssuedAt"]).map(Date.init(timeIntervalSince1970:))
        contextID = message["workoutContextID"] as? String
    }

    nonisolated func isDuplicate(of appliedID: String?) -> Bool {
        guard let contextID else { return false }
        return contextID == appliedID
    }
}

struct WatchWorkoutSummary: Sendable {
    let workoutID: String?
    let workoutDate: Date
    let routine: String
    let duration: TimeInterval
    let energy: Double
    let averageHeartRate: Double
    let maximumHeartRate: Double
    let zoneSeconds: [Int]
    let completedSets: Int
    let totalVolume: Double
}

@MainActor
final class WatchWorkoutManager: NSObject, ObservableObject {
    static let shared = WatchWorkoutManager()
    @Published var heartRate = 0.0
    @Published var activeEnergy = 0.0
    @Published var elapsed = 0.0
    @Published var isRunning = false
    @Published var isPaused = false
    @Published var errorMessage: String?
    @Published var readiness: Int?
    @Published var readinessState = "Esperando datos"
    @Published var recommendation = "Entrenamiento de fuerza"
    @Published var recommendationReason = "Abre Éter en el iPhone para sincronizar el estado del gemelo."
    @Published var recommendedActivity = "strength"
    @Published var baselineConfidence = 0
    @Published var summaryUpdatedAt: Date?
    @Published var connectionState = "Conectando"
    @Published var phoneReachable = false
    @Published var maximumHeartRate: Int?
    @Published var hrv: Int?
    @Published var restingHeartRate: Int?
    @Published var sleepHours: Double?
    @Published var routineName = "Entrenamiento"
    @Published var completedSets = 0
    @Published var restEndsAt: Date?
    // When the CURRENT rest window actually started — distinct from
    // restEndsAt, and deliberately NOT reset on every phone re-sync: a
    // ±15s adjustment changes restEndsAt but is still the same rest
    // period, so the progress bar should keep growing from where it was,
    // not snap back to empty. Only reset when a genuinely new rest window
    // begins (the previous one was inactive/expired).
    @Published private(set) var restStartedAt: Date?
    @Published var totalVolume = 0.0
    @Published var completedSummary: WatchWorkoutSummary?
    private var alertedRestEnd: Date?

    private let healthStore = HKHealthStore()
    private var session: HKWorkoutSession?
    private var builder: HKLiveWorkoutBuilder?
    private var timer: Timer?
    private var startedAt: Date?
    private var workoutID: String?
    private var workoutDate: Date?
    private var handledCommandIDs: Set<String> = []
    private var lastAppliedWorkoutContextAt: Date?
    private var lastAppliedWorkoutContextID: String?
    private var heartRateSum = 0.0
    private var heartRateSamples = 0
    private var peakHeartRate = 0.0
    private var zoneSeconds = Array(repeating: 0, count: 5)

    override init() {
        super.init()
        if WCSession.isSupported() {
            WCSession.default.delegate = self
            WCSession.default.activate()
        }
    }

    func requestAuthorization() async -> Bool {
        guard HKHealthStore.isHealthDataAvailable(),
              let heartRate = HKQuantityType.quantityType(forIdentifier: .heartRate),
              let energy = HKQuantityType.quantityType(forIdentifier: .activeEnergyBurned) else { return false }
        do {
            try await healthStore.requestAuthorization(toShare: [HKObjectType.workoutType(), energy], read: [heartRate, energy])
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    func start(configuration suppliedConfiguration: HKWorkoutConfiguration? = nil) async {
        // Si quedó una sesión viva de un intento anterior (el iPhone se
        // reinstaló, se cerró o perdió la conexión sin finalizarla ni
        // descartarla), se DESCARTA en silencio antes de empezar. Antes había
        // un `guard !isRunning` que se limitaba a bloquear la nueva: aquel
        // HKWorkoutSession seguía vivo y acababa guardándose en Apple Salud
        // como un entrenamiento fantasma de 1 min. Silencioso a propósito: NO
        // se envía terminalAction, para no cerrar la sesión nueva del iPhone.
        if isRunning || session != nil || builder != nil {
            session?.end()
            builder?.discardWorkout()
            session = nil
            builder = nil
            timer?.invalidate()
            timer = nil
            isRunning = false
            isPaused = false
        }
        guard await requestAuthorization() else { return }
        heartRate = 0
        activeEnergy = 0
        elapsed = 0
        completedSummary = nil
        // Una sesión nueva nunca hereda identidad ni descanso de la anterior.
        // Si el contexto nuevo se retrasa, conservar el workoutID viejo hace
        // que la orden de finalizar se rechace por pertenecer a "otra" sesión.
        workoutID = nil
        workoutDate = nil
        routineName = "Entrenamiento"
        completedSets = 0
        totalVolume = 0
        restEndsAt = nil
        restStartedAt = nil
        lastAppliedWorkoutContextAt = nil
        lastAppliedWorkoutContextID = nil
        heartRateSum = 0
        heartRateSamples = 0
        peakHeartRate = 0
        zoneSeconds = Array(repeating: 0, count: 5)
        errorMessage = nil
        let configuration = suppliedConfiguration ?? HKWorkoutConfiguration()
        if suppliedConfiguration == nil {
            configuration.activityType = .traditionalStrengthTraining
            configuration.locationType = .indoor
        }
        do {
            let session = try HKWorkoutSession(healthStore: healthStore, configuration: configuration)
            let builder = session.associatedWorkoutBuilder()
            builder.dataSource = HKLiveWorkoutDataSource(healthStore: healthStore, workoutConfiguration: configuration)
            session.delegate = self
            builder.delegate = self
            self.session = session
            self.builder = builder
            let start = Date()
            startedAt = start
            session.startActivity(with: start)
            try await builder.beginCollection(at: start)
            isRunning = true
            isPaused = false
            startTimer()
            sendPhoneCommand("requestContext", requiresPhone: false)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func startRecommendation() async {
        let configuration = HKWorkoutConfiguration()
        configuration.activityType = .traditionalStrengthTraining
        configuration.locationType = .indoor
        await start(configuration: configuration)
    }

    func togglePause() {
        guard let session else { return }
        if isPaused { session.resume() } else { session.pause() }
    }

    func finish(requestedWorkoutID: String? = nil) async {
        guard let session, let builder else {
            sendMetrics(terminalAction: "finish", terminalOutcome: "noActiveSession",
                        terminalWorkoutID: requestedWorkoutID ?? workoutID)
            return
        }
        let end = Date()
        let summary = WatchWorkoutSummary(
            workoutID: workoutID, workoutDate: workoutDate ?? startedAt ?? end,
            routine: routineName, duration: elapsed, energy: activeEnergy,
            averageHeartRate: heartRateSamples > 0 ? heartRateSum / Double(heartRateSamples) : 0,
            maximumHeartRate: peakHeartRate, zoneSeconds: zoneSeconds,
            completedSets: completedSets, totalVolume: totalVolume
        )
        session.end()
        let saved: Bool
        do {
            try await builder.endCollection(at: end)
            _ = try await builder.finishWorkout()
            saved = true
        } catch {
            errorMessage = error.localizedDescription
            saved = false
        }
        timer?.invalidate()
        timer = nil
        isRunning = false
        isPaused = false
        sendMetrics(terminalAction: "finish",
                    terminalOutcome: saved ? "savedByWatch" : "watchSaveFailed",
                    terminalWorkoutID: requestedWorkoutID ?? workoutID)
        completedSummary = summary
        self.session = nil
        self.builder = nil
        startedAt = nil
        workoutID = nil
        workoutDate = nil
        restEndsAt = nil
        restStartedAt = nil
    }

    func saveReview(effort: Int, pain: Bool) {
        guard let summary = completedSummary else { return }
        if let workoutID = summary.workoutID {
            let payload: [String: Any] = [
                "reviewEffort": effort, "reviewPain": pain,
                "reviewWorkoutID": workoutID,
                "reviewWorkoutDate": summary.workoutDate.timeIntervalSince1970
            ]
            let connection = WCSession.default
            if connection.isReachable { connection.sendMessage(payload, replyHandler: nil) }
            else { connection.transferUserInfo(payload) }
        }
        completedSummary = nil
    }

    func dismissSummary() { completedSummary = nil }

    func discard(requestedWorkoutID: String? = nil, notifyPhoneAction: Bool = true) {
        guard let session, let builder else {
            sendMetrics(terminalAction: notifyPhoneAction ? "discard" : nil,
                        terminalOutcome: "noActiveSession",
                        terminalWorkoutID: requestedWorkoutID ?? workoutID)
            return
        }
        let confirmedWorkoutID = requestedWorkoutID ?? workoutID
        session.end()
        builder.discardWorkout()
        timer?.invalidate()
        timer = nil
        isRunning = false
        isPaused = false
        // Una cancelación iniciada en el iPhone necesita una confirmación
        // dirigida, igual que Guardar. Sin workoutID/outcome el teléfono
        // desmontaba su vista sin poder saber si el Watch había obedecido.
        sendMetrics(terminalAction: notifyPhoneAction ? "discard" : nil,
                    terminalOutcome: "discardedByWatch",
                    terminalWorkoutID: confirmedWorkoutID)
        self.session = nil
        self.builder = nil
        startedAt = nil
        workoutID = nil
        workoutDate = nil
        restEndsAt = nil
        restStartedAt = nil
    }

    private func startTimer() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(timeInterval: 1, target: self, selector: #selector(updateElapsedTime), userInfo: nil, repeats: true)
    }

    @objc private func updateElapsedTime() {
        guard let startedAt, isRunning else { return }
        elapsed = Date().timeIntervalSince(startedAt)
        if let end = restEndsAt, end <= Date(), alertedRestEnd != end {
            alertedRestEnd = end
            restEndsAt = nil
            restStartedAt = nil
            // watchOS couples this notification haptic with the user's sound
            // settings, so it is noticeable without forcing a custom audio
            // file or ignoring silent-mode preferences.
            WKInterfaceDevice.current().play(.notification)
        }
        if !isPaused && heartRate > 0 {
            heartRateSum += heartRate
            heartRateSamples += 1
            peakHeartRate = max(peakHeartRate, heartRate)
            zoneSeconds[currentHeartZone - 1] += 1
        }
        sendMetrics()
    }

    private var currentHeartZone: Int {
        let maximum = Double(maximumHeartRate ?? max(170, Int(heartRate.rounded()) + 5))
        let fraction = heartRate / max(1, maximum)
        return fraction < 0.60 ? 1 : fraction < 0.70 ? 2 : fraction < 0.80 ? 3 : fraction < 0.90 ? 4 : 5
    }

    private func update(_ statistics: HKStatistics?) {
        guard let statistics else { return }
        switch statistics.quantityType.identifier {
        case HKQuantityTypeIdentifier.heartRate.rawValue:
            heartRate = statistics.mostRecentQuantity()?.doubleValue(for: HKUnit.count().unitDivided(by: .minute())) ?? heartRate
        case HKQuantityTypeIdentifier.activeEnergyBurned.rawValue:
            activeEnergy = statistics.sumQuantity()?.doubleValue(for: .kilocalorie()) ?? activeEnergy
        default: break
        }
        // NO se transmite aquí a propósito. HealthKit entrega muestras varias
        // veces por segundo; enviar en cada una inundaba el iPhone de mensajes
        // WCSession (un Task @MainActor + repintados por cada uno) y congelaba
        // la sesión de fuerza. Los valores se actualizan localmente para la
        // pantalla del reloj, y el Timer de 1 s (updateElapsedTime) los
        // transmite al iPhone a ~1 Hz, que es de sobra para pulso y calorías.
    }

    private func sendMetrics(terminalAction: String? = nil, terminalOutcome: String? = nil,
                             terminalWorkoutID: String? = nil) {
        var payload: [String: Any] = ["heartRate": heartRate, "activeEnergy": activeEnergy, "elapsed": elapsed, "running": isRunning, "paused": isPaused]
        if let terminalAction { payload["terminalAction"] = terminalAction }
        if let terminalOutcome { payload["terminalOutcome"] = terminalOutcome }
        if let terminalWorkoutID { payload["terminalWorkoutID"] = terminalWorkoutID }
        let connection = WCSession.default
        if connection.isReachable {
            connection.sendMessage(payload, replyHandler: receiveAuthoritativeReply)
        } else if terminalAction != nil {
            // Terminal actions must survive a temporary iPhone/Watch disconnect.
            connection.transferUserInfo(payload)
        }
        try? connection.updateApplicationContext(payload)
    }

    // Explicitly nonisolated: WCSession callbacks run on its own queue, not
    // MainActor. receive parses immutable payloads before hopping to the UI.
    nonisolated private func receiveAuthoritativeReply(_ message: [String: Any]) {
        guard !message.isEmpty else { return }
        receive(message)
    }
}

extension WatchWorkoutManager: HKWorkoutSessionDelegate {
    nonisolated func workoutSession(_ workoutSession: HKWorkoutSession, didChangeTo toState: HKWorkoutSessionState, from fromState: HKWorkoutSessionState, date: Date) {
        Task { @MainActor in
            isPaused = toState == .paused
            isRunning = toState == .running || toState == .paused
            sendMetrics()
        }
    }

    nonisolated func workoutSession(_ workoutSession: HKWorkoutSession, didFailWithError error: Error) {
        Task { @MainActor in errorMessage = error.localizedDescription }
    }
}

extension WatchWorkoutManager: HKLiveWorkoutBuilderDelegate {
    nonisolated func workoutBuilderDidCollectEvent(_ workoutBuilder: HKLiveWorkoutBuilder) {}

    nonisolated func workoutBuilder(_ workoutBuilder: HKLiveWorkoutBuilder, didCollectDataOf collectedTypes: Set<HKSampleType>) {
        Task { @MainActor in
            for type in collectedTypes.compactMap({ $0 as? HKQuantityType }) {
                update(workoutBuilder.statistics(for: type))
            }
        }
    }
}

extension WatchWorkoutManager: WCSessionDelegate {
    nonisolated func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?) {
        Task { @MainActor in
            phoneReachable = session.isReachable
            connectionState = error == nil && activationState == .activated ? "Sincronizado" : "Sin conexión"
            if let error { errorMessage = error.localizedDescription }
        }
    }

    nonisolated func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
        receive(message)
    }

    nonisolated func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any] = [:]) {
        receive(userInfo)
    }

    nonisolated func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        receive(applicationContext)
    }

    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        let reachable = session.isReachable
        Task { @MainActor in
            phoneReachable = reachable
            connectionState = reachable ? "iPhone conectado" : "Datos guardados"
        }
    }

    nonisolated private func receive(_ message: [String: Any]) {
        if message["payloadType"] as? String == "workoutContext" {
            let payload = WatchActivePayload(message)
            Task { @MainActor in apply(payload) }
        } else if message["payloadType"] as? String == "twinSummary" || message["readiness"] != nil {
            let payload = WatchTwinPayload(message)
            Task { @MainActor in apply(payload) }
        } else {
            receiveCommand(message)
        }
    }

    private func apply(_ payload: WatchTwinPayload) {
        // Multiple WCSession transports can deliver an older summary last.
        // Never roll back today's decision or re-date it with an undated payload.
        guard payload.canReplaceSummary(updatedAt: summaryUpdatedAt) else { return }
        readiness = payload.readiness ?? readiness
        readinessState = payload.state ?? readinessState
        recommendation = payload.recommendation ?? recommendation
        recommendationReason = payload.reason ?? recommendationReason
        recommendedActivity = payload.activity ?? recommendedActivity
        baselineConfidence = payload.confidence ?? baselineConfidence
        summaryUpdatedAt = payload.updatedAt ?? summaryUpdatedAt
        maximumHeartRate = payload.maximumHeartRate ?? maximumHeartRate
        hrv = payload.hrv ?? hrv
        restingHeartRate = payload.restingHeartRate ?? restingHeartRate
        sleepHours = payload.sleepHours ?? sleepHours
        persistWidgetSnapshot(payload)
        connectionState = "Sincronizado"
    }

    private func persistWidgetSnapshot(_ payload: WatchTwinPayload) {
        guard let defaults = UserDefaults(suiteName: "group.com.angelmartinez.eterhealth") else { return }
        if let value = payload.energy { defaults.set(value, forKey: "watch.energy") }
        if let value = payload.energyCurve { defaults.set(value, forKey: "watch.energyCurve") }
        if let value = payload.currentHour { defaults.set(value, forKey: "watch.currentHour") }
        if let value = payload.caffeineCurve { defaults.set(value, forKey: "watch.caffeineCurve") }
        if let value = payload.caffeineNowMg { defaults.set(value, forKey: "watch.caffeineNowMg") }
        if let value = payload.caffeineBedtimeMg { defaults.set(value, forKey: "watch.caffeineBedtimeMg") }
        defaults.set(payload.updatedAt ?? Date(), forKey: "watch.updatedAt")
        WidgetCenter.shared.reloadAllTimelines()
    }

    private func apply(_ payload: WatchActivePayload) {
        if let issuedAt = payload.issuedAt,
           let lastAppliedWorkoutContextAt,
           issuedAt < lastAppliedWorkoutContextAt { return }
        // The same context arrives via push, reliable delivery and the 1 Hz
        // metrics reply. Re-ACK it (a previous ACK may have been lost), but
        // never reassign every @Published field for an already applied ID.
        if payload.isDuplicate(of: lastAppliedWorkoutContextID) {
            acknowledgeWorkoutContext(payload.contextID)
            return
        }
        if let issuedAt = payload.issuedAt { lastAppliedWorkoutContextAt = issuedAt }
        routineName = payload.routine ?? routineName
        completedSets = payload.completedSets ?? completedSets
        let now = Date()
        let wasResting = restEndsAt.map { $0 > now } ?? false
        let willRest = payload.restEndsAt.map { $0 > now } ?? false
        if payload.restEndsAt == nil, let previousEnd = restEndsAt,
           previousEnd <= now, alertedRestEnd != previousEnd {
            alertedRestEnd = previousEnd
            WKInterfaceDevice.current().play(.notification)
        }
        if willRest && !wasResting { restStartedAt = now; alertedRestEnd = nil }
        else if !willRest { restStartedAt = nil }
        restEndsAt = payload.restEndsAt
        workoutID = payload.workoutID ?? workoutID
        workoutDate = payload.workoutDate ?? workoutDate
        totalVolume = payload.totalVolume ?? totalVolume
        lastAppliedWorkoutContextID = payload.contextID
        // El ACK significa "aplicado", no sólo "recibido". Antes un contexto
        // antiguo podía confirmarse y hacer que el iPhone dejara de reenviar el
        // descanso vigente aunque el Watch lo hubiese descartado.
        acknowledgeWorkoutContext(payload.contextID)
    }

    private func acknowledgeWorkoutContext(_ contextID: String?) {
        guard let contextID else { return }
        let payload: [String: Any] = ["workoutContextAckID": contextID]
        let connection = WCSession.default
        if connection.isReachable {
            connection.sendMessage(payload, replyHandler: nil)
        } else {
            connection.transferUserInfo(payload)
        }
    }

    func startRest(seconds: Int = 120) {
        let now = Date()
        restStartedAt = now
        restEndsAt = now.addingTimeInterval(TimeInterval(seconds))
        alertedRestEnd = nil
        sendPhoneCommand("restStart:\(seconds)", requiresPhone: false)
    }

    func skipRest() {
        restEndsAt = nil
        restStartedAt = nil
        sendPhoneCommand("skipRest")
    }

    // Positive to add time, negative to subtract — mirrors Hevy's own
    // -15s/+15s rest-adjust buttons. Sent to the phone (the source of
    // truth for restEndsAt) rather than applied locally, so both devices
    // keep showing the same countdown instead of quietly drifting apart.
    func adjustRest(seconds: Int) {
        guard let end = restEndsAt else { return }
        let adjusted = end.addingTimeInterval(TimeInterval(seconds))
        if adjusted <= Date() {
            skipRest()
        } else {
            restEndsAt = adjusted
            alertedRestEnd = nil
            sendPhoneCommand("restAdjust:\(seconds)", requiresPhone: false)
        }
    }

    private func sendPhoneCommand(_ command: String, requiresPhone: Bool = true) {
        let payload: [String: Any] = ["workoutCommand": command, "commandID": UUID().uuidString]
        let connection = WCSession.default
        guard connection.isReachable else {
            if requiresPhone {
                errorMessage = "Abre Éter en el iPhone para realizar esta acción desde el reloj."
            } else {
                connection.transferUserInfo(payload)
            }
            return
        }
        connection.sendMessage(payload, replyHandler: nil)
    }

    nonisolated private func receiveCommand(_ message: [String: Any]) {
        guard let command = message["command"] as? String else { return }
        Task { @MainActor in
            if command == "finish" || command == "discard" {
                // A delayed close for this exact session must not expire:
                // connectivity can disappear for more than five minutes.
                // Identity + temporal matching below protect newer sessions.
                // Las órdenes terminales fiables llevan siempre la identidad
                // de la sesión. Exigir coincidencia evita que una copia
                // diferida cierre un entrenamiento posterior.
                if let targetWorkoutID = message["workoutID"] as? String {
                    if let workoutID {
                        if targetWorkoutID != workoutID {
                            guard terminalTargetIsCurrent(targetWorkoutID, message: message) else { return }
                            self.workoutID = targetWorkoutID
                        }
                    } else if isRunning, let startedAt {
                        // El contexto puede llegar unas décimas después del
                        // arranque. El ID contiene el mismo `startedAt`, así
                        // que aún podemos identificar la sesión sin aceptar
                        // una orden destinada a otro entrenamiento.
                        let targetStart = targetWorkoutID.split(separator: "|").last.flatMap { Double($0) }
                        let issuedAt = watchDouble(message["issuedAt"]).map(Date.init(timeIntervalSince1970:))
                        // Si el contexto se perdió, la orden aún puede
                        // identificarse temporalmente: la sesión del Watch
                        // comenzó después que la del iPhone y antes que la
                        // orden. Una orden vieja nunca puede cerrar una sesión
                        // nueva porque startedAt sería posterior a issuedAt.
                        guard let targetStart, let issuedAt,
                              targetStart <= startedAt.timeIntervalSince1970 + 2,
                              startedAt <= issuedAt.addingTimeInterval(2),
                              startedAt.timeIntervalSince1970 - targetStart < 120 else { return }
                        self.workoutID = targetWorkoutID
                    }
                }
            }
            if let commandID = message["commandID"] as? String {
                guard handledCommandIDs.insert(commandID).inserted else { return }
                // Mantener el conjunto acotado; sólo cubre el duplicado entre
                // sendMessage y transferUserInfo de la misma orden terminal.
                if handledCommandIDs.count > 32 { handledCommandIDs = [commandID] }
            }
            switch command {
            case "pause" where !isPaused: togglePause()
            case "resume" where isPaused: togglePause()
            case "finish":
                let target = message["workoutID"] as? String
                // La entrega fiable puede tardar. Si este builder corresponde
                // a la sesión solicitada, siempre se intenta guardar: un plazo
                // del iPhone sólo limita su espera, nunca autoriza a descartar.
                await finish(requestedWorkoutID: target)
            case "discard":
                discard(requestedWorkoutID: message["workoutID"] as? String,
                        notifyPhoneAction: false)
            default: break
            }
        }
    }

    private func terminalTargetIsCurrent(_ targetWorkoutID: String, message: [String: Any]) -> Bool {
        guard isRunning, let startedAt,
              let targetStart = targetWorkoutID.split(separator: "|").last.flatMap({ Double($0) }),
              let issuedTimestamp = watchDouble(message["issuedAt"]) else { return false }
        let issuedAt = Date(timeIntervalSince1970: issuedTimestamp)
        return targetStart <= startedAt.timeIntervalSince1970 + 2
            && startedAt <= issuedAt.addingTimeInterval(2)
            && startedAt.timeIntervalSince1970 - targetStart < 120
    }
}
