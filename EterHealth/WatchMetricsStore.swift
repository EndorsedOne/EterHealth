import Foundation
import WatchConnectivity

// WCSession's legacy reply closure is not annotated Sendable. It is an
// escaping, thread-safe transport callback, invoked once after MainActor
// resolves the authoritative state; no UI state crosses back to its queue.
private nonisolated struct WatchTransportReply: @unchecked Sendable {
    let handler: ([String: Any]) -> Void
}

private struct WatchMetricsPayload: Sendable {
    let heartRate: Double?
    let activeEnergy: Double?
    let elapsed: Double?
    let isRunning: Bool?
    let isPaused: Bool?
    let terminalAction: String?
    let terminalOutcome: String?
    let terminalWorkoutID: String?
    let workoutCommand: String?
    let reviewEffort: Int?
    let reviewPain: Bool?
    let reviewWorkoutID: String?
    let reviewWorkoutDate: Date?
    let workoutContextAckID: String?

    nonisolated init(_ message: [String: Any]) {
        func number(_ key: String) -> Double? {
            if let value = message[key] as? Double { return value }
            if let value = message[key] as? NSNumber { return value.doubleValue }
            if let value = message[key] as? Int { return Double(value) }
            return nil
        }
        heartRate = number("heartRate")
        activeEnergy = number("activeEnergy")
        elapsed = number("elapsed")
        isRunning = message["running"] as? Bool
        isPaused = message["paused"] as? Bool
        terminalAction = message["terminalAction"] as? String
        terminalOutcome = message["terminalOutcome"] as? String
        terminalWorkoutID = message["terminalWorkoutID"] as? String
        workoutCommand = message["workoutCommand"] as? String
        reviewEffort = (message["reviewEffort"] as? NSNumber)?.intValue ?? message["reviewEffort"] as? Int
        reviewPain = message["reviewPain"] as? Bool
        reviewWorkoutID = message["reviewWorkoutID"] as? String
        reviewWorkoutDate = number("reviewWorkoutDate").map(Date.init(timeIntervalSince1970:))
        workoutContextAckID = message["workoutContextAckID"] as? String
    }
}

enum WatchTerminalOutcome: String, Sendable {
    case savedByWatch
    case discardedByWatch
    case noActiveSession
    case watchSaveFailed
    case expiredAndDiscarded
}

@MainActor
final class WatchMetricsStore: NSObject, ObservableObject {
    // Instancia única: es el delegado de WCSession y la fuente de métricas en
    // vivo. Tenerla como singleton permite que la sesión de fuerza haga las
    // llamadas imperativas (enviar contexto, finalizar, descartar) SIN
    // observar el objeto —y por tanto sin reconstruir toda la vista cada vez
    // que llega un pulso—, mientras la cabecera y el puente del reloj sí lo
    // observan para pintarse.
    static let shared = WatchMetricsStore()

    // Métricas de ALTA FRECUENCIA: deliberadamente NO @Published. Llegan cada
    // segundo mientras el reloj graba; si fueran @Published, cada recepción
    // emitiría objectWillChange y repintaría cualquier vista que observe el
    // store —incluida, por caminos indirectos, la lista de ejercicios— una vez
    // por segundo, congelando la sesión. La cabecera las lee a 1 Hz con su
    // propio TimelineView, sin depender de la observación del store.
    var heartRate = 0.0
    var activeEnergy = 0.0
    var elapsed = 0.0
    var lastReceived: Date?
    // Estado de BAJA frecuencia: sí @Published, pero en receive() sólo se
    // reasignan cuando cambian de verdad, para no emitir por segundo.
    @Published var isRunning = false
    @Published var isPaused = false
    @Published var terminalAction: String?
    @Published var workoutCommand: String?
    private(set) var terminalOutcome: WatchTerminalOutcome?
    private(set) var terminalWorkoutID: String?
    private(set) var observedRunningWatchSession = false
    private var pendingTerminalPayload: [String: Any]?
    private var terminalRetryTask: Task<Void, Never>?

    override init() {
        super.init()
        guard WCSession.isSupported() else { return }
        WCSession.default.delegate = self
        WCSession.default.activate()
    }

    private func receive(_ payload: WatchMetricsPayload) {
        // Campos no publicados: se asignan libremente, no repintan nada.
        heartRate = payload.heartRate ?? heartRate
        activeEnergy = payload.activeEnergy ?? activeEnergy
        elapsed = payload.elapsed ?? elapsed
        // Publicados: sólo se reasignan si cambian de verdad, para que
        // objectWillChange NO se dispare en cada recepción (evita el repintado
        // por segundo de la sesión).
        if let running = payload.isRunning, running != isRunning { isRunning = running }
        if payload.isRunning == true { observedRunningWatchSession = true }
        if let paused = payload.isPaused, paused != isPaused { isPaused = paused }
        if let action = payload.terminalAction { terminalAction = action }
        if let outcome = payload.terminalOutcome.flatMap(WatchTerminalOutcome.init(rawValue:)) {
            terminalOutcome = outcome
            terminalWorkoutID = payload.terminalWorkoutID
            if payload.terminalWorkoutID == pendingTerminalPayload?["workoutID"] as? String {
                completeTerminalDelivery()
            }
        }
        if let command = payload.workoutCommand { workoutCommand = command }
        if let ack = payload.workoutContextAckID,
           ack == lastWorkoutPayload?["workoutContextID"] as? String {
            workoutAckTask?.cancel()
            // @Published emits even for nil -> nil. ACKs arrive on every
            // reconciliation round trip; they must not invalidate the UI.
            if lastWatchSyncError != nil { lastWatchSyncError = nil }
        }
        if let effort = payload.reviewEffort,
           let pain = payload.reviewPain,
           let workoutID = payload.reviewWorkoutID,
           let workoutDate = payload.reviewWorkoutDate {
            WorkoutReviewStore.shared.save(WorkoutReview(
                workoutID: workoutID, workoutDate: workoutDate, effort: effort,
                outcome: .asPlanned, muscleFeeling: max(1, 11 - effort),
                repsInReserve: max(0, 10 - effort), pain: pain, note: "Registrado desde Apple Watch",
                purpose: .training, recordedAt: Date()
            ))
        }
        lastReceived = Date()
    }

    func clearTerminalAction() { terminalAction = nil }
    func clearWorkoutCommand() { workoutCommand = nil }

    func pause() { send(command: "pause") }
    func resume() { send(command: "resume") }
    func finishAndAwait(workoutID: String, timeout: TimeInterval = 5) async -> WatchTerminalOutcome? {
        terminalOutcome = nil
        terminalWorkoutID = nil
        // El timeout limita cuánto espera la UI, no quién escribe HealthKit.
        // Una orden que llegue tarde al Watch sigue debiendo guardar su builder.
        sendTerminal(command: "finish", workoutID: workoutID)
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if terminalWorkoutID == workoutID, let terminalOutcome {
                // workoutContext/finish usan applicationContext como red de
                // seguridad y desplazan temporalmente el resumen del widget.
                // Una vez confirmado el cierre, se restaura su fuente normal.
                clearActiveWorkoutContext()
                resendLastSummary()
                return terminalOutcome
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        // Un timeout sólo termina la espera de la pantalla. La orden sigue
        // siendo el estado prioritario hasta que el Watch confirme el cierre;
        // sustituirla aquí por el resumen del gemelo era precisamente lo que
        // dejaba una sesión grabando en el reloj.
        return nil
    }
    func discardAndAwait(workoutID: String, timeout: TimeInterval = 5) async -> WatchTerminalOutcome? {
        terminalOutcome = nil
        terminalWorkoutID = nil
        sendTerminal(command: "discard", workoutID: workoutID)
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if terminalWorkoutID == workoutID, let terminalOutcome {
                clearActiveWorkoutContext()
                resendLastSummary()
                return terminalOutcome
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        // Igual que al guardar: el timeout termina la espera, pero la orden
        // fiable conserva la prioridad y puede llegar después.
        return nil
    }

    // Último resumen enviado, para reenviarlo cuando el reloj aparezca.
    private var lastTwinPayload: [String: Any]?
    /// Mientras hay una sesión, este contexto tiene prioridad sobre el resumen
    /// del gemelo. WCSession sólo conserva UN applicationContext por dirección:
    /// reenviar el resumen al hacerse alcanzable el Watch sobrescribía antes la
    /// identidad y el descanso de la sesión que acababa de comenzar.
    private var lastWorkoutPayload: [String: Any]?
    private var workoutAckTask: Task<Void, Never>?
    /// Por qué no llegó el último envío. Visible para poder diagnosticar un
    /// reloj en "Esperando datos" sin adivinar.
    @Published private(set) var lastWatchSyncError: String?

    private func send(_ payload: [String: Any]) {
        let session = WCSession.default
        // `try?` a secas era el fallo silencioso que hizo esto difícil de
        // encontrar: updateApplicationContext LANZA si la sesión no está
        // activada todavía, o si el reloj no tiene la app instalada, y el
        // error se tiraba a la basura. Cada intento deja rastro.
        let diagnostic = "activation=\(session.activationState.rawValue) paired=\(session.isPaired) installed=\(session.isWatchAppInstalled) reachable=\(session.isReachable)"
        guard session.activationState == .activated else {
            lastWatchSyncError = "Sesión no activada todavía · \(diagnostic)"
            print("[éter/watch] envío descartado: \(lastWatchSyncError ?? "")")
            return
        }
        do {
            try session.updateApplicationContext(payload)
            lastWatchSyncError = nil
            print("[éter/watch] contexto enviado · \(diagnostic)")
        } catch {
            lastWatchSyncError = "\(error.localizedDescription) · \(diagnostic)"
            print("[éter/watch] updateApplicationContext falló: \(lastWatchSyncError ?? "")")
        }
        if session.isReachable { session.sendMessage(payload, replyHandler: nil) }
    }

    /// Reenvía el último resumen conocido. Si no hay ninguno todavía no se
    /// inventa uno: el iPhone lo produce en cuanto ContentView sincroniza.
    func resendLastSummary() {
        guard pendingTerminalPayload == nil, lastWorkoutPayload == nil else { return }
        guard let lastTwinPayload else { return }
        send(lastTwinPayload)
    }

    private func resendCurrentContext() {
        if let pendingTerminalPayload {
            deliverTerminalPayload(pendingTerminalPayload, enqueueReliably: false)
        } else if let lastWorkoutPayload {
            deliverWorkoutPayload(lastWorkoutPayload, enqueueReliably: false)
        } else {
            resendLastSummary()
        }
    }

    func updateTwinSummary(readiness: Int, state: String, recommendation: String, reason: String,
                           activity: String, confidence: Int, maximumHeartRate: Int?,
                           hrv: Int, restingHeartRate: Int, sleepHours: Double,
                           energy: Int, energyCurve: [Double], currentHour: Double,
                           caffeineCurve: [Double], caffeineNowMg: Double, caffeineBedtimeMg: Double,
                           updatedAt: Date = Date()) {
        let payload: [String: Any] = [
            "payloadType": "twinSummary",
            "readiness": readiness,
            "readinessState": state,
            "recommendation": recommendation,
            "recommendationReason": reason,
            "recommendedActivity": activity,
            "baselineConfidence": confidence,
            "hrv": hrv,
            "restingHeartRate": restingHeartRate,
            "sleepHours": sleepHours,
            "energy": energy,
            "energyCurve": energyCurve,
            "currentHour": currentHour,
            "caffeineCurve": caffeineCurve,
            "caffeineNowMg": caffeineNowMg,
            "caffeineBedtimeMg": caffeineBedtimeMg,
            "summaryUpdatedAt": updatedAt.timeIntervalSince1970
        ]
        var completedPayload = payload
        if let maximumHeartRate { completedPayload["maximumHeartRate"] = maximumHeartRate }
        // Se guarda para poder reenviarlo cuando el reloj aparezca: el
        // applicationContext persiste, pero sólo si ya se llegó a poner uno, y
        // un reloj que arranca después de que el iPhone enviara su último
        // contexto se quedaba en "Esperando datos" sin nada que pedirle.
        lastTwinPayload = completedPayload
        // WCSession conserva un único applicationContext. Durante una sesión
        // el descanso/identidad (o su orden terminal) son más importantes que
        // el resumen del gemelo, que queda cacheado para después.
        if lastWorkoutPayload == nil, pendingTerminalPayload == nil {
            send(completedPayload)
        }
    }

    /// El reloj solo consume del contexto el descanso, el resumen (series
    /// completadas y volumen) y la identidad de la sesión. El recorrido serie
    /// a serie —ejercicio, peso, repeticiones— se retiró del reloj (56e8f15) y
    /// vive únicamente en el iPhone, así que el payload ya no lo transporta. Se
    /// construye con una función pura y probada para que ese contrato no vuelva
    /// a arrastrar campos sin consumidor.
    func updateWorkoutContext(routine: String, workoutID: String, workoutDate: Date,
                              completedSets: Int, totalVolume: Double, restEndsAt: Date?,
                              forceDelivery: Bool = false) {
        let payload = Self.workoutContextPayload(
            routine: routine, workoutID: workoutID, workoutDate: workoutDate,
            completedSets: completedSets, totalVolume: totalVolume, restEndsAt: restEndsAt
        )
        // Red de seguridad contra el envío por pulsación: si el contenido es
        // idéntico al último enviado, no se manda. La firma que dispara esto ya
        // sólo depende de lo que el reloj muestra (ver
        // LiveStrengthWorkoutView.workoutContextSignature); esto cubre a
        // cualquier otro llamante presente o futuro.
        //
        // Importa sobre todo con el reloj NO alcanzable: ahí cada envío es un
        // `transferUserInfo`, que se encola en disco y se entrega más tarde.
        // Un mensaje por tecla llenaba esa cola de estados intermedios que
        // nadie iba a leer nunca.
        let signature = payload.keys.filter { $0 != "contextIssuedAt" && $0 != "workoutContextID" }.sorted()
            .map { "\($0)=\(payload[$0] ?? "")" }.joined(separator: "&")
        // `requestContext` llega DESPUÉS de que el Watch haya creado su
        // HKWorkoutSession. Aunque el contenido coincida con el que enviamos
        // antes de lanzar el reloj, hay que repetirlo: el manager del Watch
        // reinicia identidad/descanso al comenzar una sesión nueva.
        guard forceDelivery || signature != lastWorkoutContextSignature else { return }
        if let previousID = lastWorkoutPayload?["workoutID"] as? String, previousID != workoutID {
            pendingTerminalPayload = nil
            terminalRetryTask?.cancel()
        }
        // A late UI refresh must never resurrect an already closing session.
        guard pendingTerminalPayload?["workoutID"] as? String != workoutID else { return }
        let isNewWorkout = lastWorkoutPayload?["workoutID"] as? String != workoutID
        lastWorkoutContextSignature = signature
        lastWorkoutPayload = payload
        if isNewWorkout { observedRunningWatchSession = isRunning }
        deliverWorkoutPayload(payload, enqueueReliably: true)
        scheduleWorkoutContextRetries(for: payload)
    }

    /// El contexto de descanso necesita confirmación, no sólo "se intentó
    /// enviar". WatchConnectivity puede aceptar updateApplicationContext y
    /// perder el salto inmediato al cambiar la pantalla o la radio. El Watch
    /// responde con el ID que aplicó; mientras no llegue, repetimos el último
    /// estado por el canal inmediato/persistente.
    private func scheduleWorkoutContextRetries(for payload: [String: Any]) {
        guard let contextID = payload["workoutContextID"] as? String else { return }
        workoutAckTask?.cancel()
        workoutAckTask = Task { @MainActor [weak self] in
            guard let self else { return }
            for delay in [0.7, 1.5, 3.0] {
                try? await Task.sleep(for: .seconds(delay))
                guard !Task.isCancelled,
                      self.lastWorkoutPayload?["workoutContextID"] as? String == contextID else { return }
                self.deliverWorkoutPayload(payload, enqueueReliably: false)
            }
            guard !Task.isCancelled,
                  self.lastWorkoutPayload?["workoutContextID"] as? String == contextID else { return }
            self.lastWatchSyncError = "El Apple Watch no confirmó el contexto del entrenamiento."
        }
    }

    private func deliverWorkoutPayload(_ payload: [String: Any], enqueueReliably: Bool) {
        let session = WCSession.default
        // El descanso es ESTADO, no un evento efímero. `isReachable == true`
        // sólo significa que sendMessage puede intentarse; no garantiza que
        // llegue (la pantalla puede apagarse o cambiar la conectividad justo
        // después). Guardar también el último contexto hace que watchOS
        // entregue el countdown vigente al reactivar la app. Si el reloj no
        // está alcanzable, transferUserInfo conserva además la transición.
        do {
            try session.updateApplicationContext(payload)
            lastWatchSyncError = nil
        } catch {
            lastWatchSyncError = "No se pudo persistir el descanso: \(error.localizedDescription)"
            print("[éter/watch] workoutContext persistente falló: \(error)")
        }
        if session.isReachable {
            // WatchConnectivity invoca este callback en su NSOperationQueue,
            // no en MainActor. Pasar un closure creado dentro de este store
            // @MainActor provoca un SIGTRAP de aislamiento estricto.
            session.sendMessage(payload, replyHandler: nil,
                                errorHandler: Self.logWorkoutContextDeliveryError)
        }
        // El canal inmediato puede fallar aun cuando isReachable acababa de
        // devolver true. La cola fiable cubre esa carrera; contextIssuedAt hace
        // que el Watch ignore una copia antigua si llega después de otra nueva.
        if enqueueReliably {
            session.transferUserInfo(payload)
        }
    }

    /// Contrato del payload `workoutContext` (iPhone → reloj). Función pura para
    /// poder fijarlo en un test: solo descanso, resumen e identidad de sesión;
    /// nunca detalle de serie (ejercicio/peso/repeticiones), que el reloj ya no
    /// pinta.
    nonisolated static func workoutContextPayload(routine: String, workoutID: String, workoutDate: Date,
                                                  completedSets: Int, totalVolume: Double,
                                                  restEndsAt: Date?) -> [String: Any] {
        var payload: [String: Any] = [
            "payloadType": "workoutContext", "routineName": routine,
            "workoutID": workoutID, "workoutDate": workoutDate.timeIntervalSince1970,
            "completedSets": completedSets, "totalVolume": totalVolume,
            "contextIssuedAt": Date().timeIntervalSince1970,
            "workoutContextID": UUID().uuidString
        ]
        if let restEndsAt { payload["restEndsAt"] = restEndsAt.timeIntervalSince1970 }
        return payload
    }

    private var lastWorkoutContextSignature: String?

    private func clearActiveWorkoutContext() {
        lastWorkoutPayload = nil
        lastWorkoutContextSignature = nil
        workoutAckTask?.cancel()
        workoutAckTask = nil
    }

    private func send(command: String) {
        let payload: [String: Any] = ["command": command, "commandID": UUID().uuidString]
        if WCSession.default.isReachable {
            WCSession.default.sendMessage(payload, replyHandler: nil)
        } else {
            WCSession.default.transferUserInfo(payload)
        }
    }

    /// Finalizar o descartar no puede depender sólo de `isReachable`: puede
    /// cambiar justo cuando iOS presenta el resumen y desmonta la sesión. Se
    /// envía por el canal inmediato y también por la cola fiable. El reloj
    /// deduplica `commandID` y comprueba `workoutID`, por lo que una entrega
    /// tardía nunca puede cerrar el siguiente entrenamiento.
    private func sendTerminal(command: String, workoutID: String) {
        workoutAckTask?.cancel()
        let payload = Self.terminalCommandPayload(
            command: command, workoutID: workoutID, issuedAt: Date()
        )
        pendingTerminalPayload = payload
        deliverTerminalPayload(payload, enqueueReliably: true)
        scheduleTerminalRetries(for: payload)
    }

    nonisolated static func authoritativeWorkoutReply(terminal: [String: Any]?,
                                                       active: [String: Any]?) -> [String: Any] {
        terminal ?? active ?? [:]
    }

    private func replyToMetrics(_ payload: WatchMetricsPayload, reply: @escaping ([String: Any]) -> Void) {
        receive(payload)
        reply(Self.authoritativeWorkoutReply(terminal: pendingTerminalPayload, active: lastWorkoutPayload))
    }

    private func deliverTerminalPayload(_ payload: [String: Any], enqueueReliably: Bool) {
        let session = WCSession.default
        // Tres vías con la misma commandID. El Watch deduplica la orden:
        // - sendMessage: latencia mínima cuando está visible.
        // - transferUserInfo: entrega fiable aunque cambie la conectividad.
        // - applicationContext: último estado terminal para el caso en que el
        //   proceso del Watch esté vivo pero los mensajes anteriores se pierdan.
        // issuedAt/workoutID impiden que este contexto cierre otra sesión.
        do {
            try session.updateApplicationContext(payload)
        } catch {
            print("[éter/watch] orden terminal persistente falló: \(error)")
        }
        if enqueueReliably { session.transferUserInfo(payload) }
        if session.isReachable {
            session.sendMessage(payload, replyHandler: nil,
                                errorHandler: Self.logTerminalDeliveryError)
        }
    }

    /// Estos callbacks deben permanecer explícitamente fuera de MainActor:
    /// WCSession los ejecuta en una cola de utilidad propia. Son `internal`
    /// para que el test de regresión pueda invocarlos desde una cola de fondo.
    nonisolated static func logWorkoutContextDeliveryError(_ error: Error) {
        print("[éter/watch] workoutContext inmediato falló: \(error)")
    }

    nonisolated static func logTerminalDeliveryError(_ error: Error) {
        print("[éter/watch] orden terminal inmediata falló: \(error)")
    }

    private func scheduleTerminalRetries(for payload: [String: Any]) {
        guard let commandID = payload["commandID"] as? String else { return }
        terminalRetryTask?.cancel()
        terminalRetryTask = Task { @MainActor [weak self] in
            guard let self else { return }
            for delay in [0.5, 1.5, 3.0, 6.0, 12.0, 25.0] {
                try? await Task.sleep(for: .seconds(delay))
                guard !Task.isCancelled,
                      self.pendingTerminalPayload?["commandID"] as? String == commandID else { return }
                self.deliverTerminalPayload(payload, enqueueReliably: false)
            }
        }
    }

    private func completeTerminalDelivery() {
        pendingTerminalPayload = nil
        terminalRetryTask?.cancel()
        terminalRetryTask = nil
        clearActiveWorkoutContext()
        resendLastSummary()
    }

    nonisolated static func shouldSaveStrengthWorkoutOnPhone(
        outcome: WatchTerminalOutcome?, observedRunningWatchSession: Bool
    ) -> Bool {
        switch outcome {
        case .savedByWatch: false
        case .noActiveSession, .watchSaveFailed, .expiredAndDiscarded: true
        case .discardedByWatch: false
        case nil: !observedRunningWatchSession
        }
    }

    nonisolated static func terminalCommandPayload(command: String, workoutID: String,
                                                   issuedAt: Date) -> [String: Any] {
        [
            "command": command,
            "commandID": UUID().uuidString,
            "workoutID": workoutID,
            "issuedAt": issuedAt.timeIntervalSince1970
        ]
    }
}

extension WatchMetricsStore: WCSessionDelegate {
    // Pull/reconciliation channel: the Watch already reaches us for metrics.
    // Return authoritative state on that same round trip, not a second push
    // dependent on reachability/applicationContext delivery timing.
    nonisolated func session(_ session: WCSession, didReceiveMessage message: [String: Any],
                             replyHandler: @escaping ([String: Any]) -> Void) {
        let payload = WatchMetricsPayload(message)
        let reply = WatchTransportReply(handler: replyHandler)
        Task { @MainActor in replyToMetrics(payload, reply: reply.handler) }
    }
    // Estaba vacío: al activarse la sesión —lo que ocurre cuando el reloj
    // abre la app— el iPhone no enviaba nada, así que el reloj esperaba un
    // cambio en el iPhone que podía no llegar nunca.
    nonisolated func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?) {
        guard error == nil, activationState == .activated else { return }
        Task { @MainActor in resendCurrentContext() }
    }
    // Y no existía en absoluto: el reloj pasa a alcanzable justo al abrir su
    // app, que es exactamente el momento en que necesita el resumen.
    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        guard session.isReachable else { return }
        Task { @MainActor in resendCurrentContext() }
    }
    nonisolated func sessionDidBecomeInactive(_ session: WCSession) {}
    nonisolated func sessionDidDeactivate(_ session: WCSession) { session.activate() }
    nonisolated func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
        let payload = WatchMetricsPayload(message)
        Task { @MainActor in receive(payload) }
    }
    nonisolated func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        let payload = WatchMetricsPayload(applicationContext)
        Task { @MainActor in receive(payload) }
    }
    nonisolated func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any] = [:]) {
        let payload = WatchMetricsPayload(userInfo)
        Task { @MainActor in receive(payload) }
    }
}
