import XCTest
import WatchConnectivity
import Combine
@testable import EterHealth

/// Fija el contrato del payload `workoutContext` (iPhone → reloj). El reloj se
/// simplificó en 56e8f15: ya no pinta el recorrido serie a serie, así que ese
/// detalle no debe volver a viajar por WCSession. Este test evita que un
/// cambio futuro reintroduzca campos sin consumidor en el reloj.
final class WatchMetricsStoreTests: XCTestCase {
    @MainActor
    func testRepeatedAcknowledgementsDoNotPublishUIChanges() async {
        let store = WatchMetricsStore()
        store.updateWorkoutContext(routine: "Test", workoutID: "test|123",
            workoutDate: Date(timeIntervalSince1970: 123), completedSets: 1,
            totalVolume: 100, restEndsAt: Date().addingTimeInterval(120))
        let contextID: String? = await withCheckedContinuation { continuation in
            store.session(WCSession.default, didReceiveMessage: [:], replyHandler: { reply in
                continuation.resume(returning: reply["workoutContextID"] as? String)
            })
        }
        guard let contextID else { return XCTFail("Expected an active workout context") }
        // The first ACK may legitimately clear a delivery error. Later ones
        // must not emit nil -> nil notifications or repaint ContentView.
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            store.session(WCSession.default, didReceiveMessage: ["workoutContextAckID": contextID], replyHandler: { _ in
                continuation.resume()
            })
        }
        var changes = 0
        let observation = store.objectWillChange.sink { changes += 1 }
        for _ in 0..<3 {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                store.session(WCSession.default, didReceiveMessage: ["workoutContextAckID": contextID], replyHandler: { _ in
                    continuation.resume()
                })
            }
        }
        XCTAssertEqual(changes, 0)
        observation.cancel()
    }

    func testMetricsReplyCarriesRestAndTerminalAlwaysWins() {
        let active = payload()
        let rest = WatchMetricsStore.authoritativeWorkoutReply(terminal: nil, active: active)
        XCTAssertNotNil(rest["restEndsAt"])
        let terminal = WatchMetricsStore.terminalCommandPayload(command: "finish", workoutID: "Empuje A|123", issuedAt: Date())
        let reply = WatchMetricsStore.authoritativeWorkoutReply(terminal: terminal, active: active)
        XCTAssertEqual(reply["command"] as? String, "finish")
        XCTAssertNil(reply["restEndsAt"])
        XCTAssertTrue(WatchMetricsStore.authoritativeWorkoutReply(terminal: nil, active: nil).isEmpty)
    }

    private func payload(restEndsAt: Date? = Date(timeIntervalSince1970: 1_000)) -> [String: Any] {
        WatchMetricsStore.workoutContextPayload(
            routine: "Empuje A",
            workoutID: "Empuje A|123",
            workoutDate: Date(timeIntervalSince1970: 123),
            completedSets: 4,
            totalVolume: 1_250,
            restEndsAt: restEndsAt
        )
    }

    func testCarriesOnlyWhatTheWatchConsumes() {
        let keys = Set(payload().keys)
        XCTAssertEqual(keys, ["payloadType", "routineName", "workoutID",
                              "workoutDate", "completedSets", "totalVolume", "restEndsAt",
                              "contextIssuedAt", "workoutContextID"])
    }

    func testNeverCarriesPerSetDetail() {
        let keys = Set(payload().keys)
        for forbidden in ["exerciseName", "setNumber", "totalSets", "setWeight", "setReps"] {
            XCTAssertFalse(keys.contains(forbidden),
                           "El contexto de entrenamiento no debe transportar '\(forbidden)': el reloj ya no pinta el recorrido serie a serie (56e8f15).")
        }
    }

    func testResumenEIdentidadLleganAlReloj() {
        let p = payload()
        XCTAssertEqual(p["payloadType"] as? String, "workoutContext")
        XCTAssertEqual(p["completedSets"] as? Int, 4)
        XCTAssertEqual(p["totalVolume"] as? Double, 1_250)
        XCTAssertEqual(p["workoutID"] as? String, "Empuje A|123")
        XCTAssertNotNil(p["workoutContextID"] as? String)
    }

    func testDescansoSoloCuandoLoHay() {
        XCTAssertNotNil(payload(restEndsAt: Date())["restEndsAt"])
        XCTAssertNil(payload(restEndsAt: nil)["restEndsAt"],
                     "Sin descanso activo, la clave no debe estar presente (no un 0 que el reloj interprete como temporizador).")
    }

    func testTerminalCommandCarriesIdentityWithoutDiscardDeadline() {
        let issuedAt = Date(timeIntervalSince1970: 10_000)
        let payload = WatchMetricsStore.terminalCommandPayload(
            command: "finish", workoutID: "Empuje A|123",
            issuedAt: issuedAt
        )

        XCTAssertEqual(payload["command"] as? String, "finish")
        XCTAssertEqual(payload["workoutID"] as? String, "Empuje A|123")
        XCTAssertEqual(payload["issuedAt"] as? Double, 10_000)
        XCTAssertNil(payload["fallbackDeadline"],
                     "El timeout del iPhone nunca debe ordenar al Watch descartar un builder válido.")
        XCTAssertNotNil(payload["commandID"] as? String)
    }

    func testTerminalCommandWithoutFallbackHasNoDeadline() {
        let payload = WatchMetricsStore.terminalCommandPayload(
            command: "discard", workoutID: "Empuje A|123",
            issuedAt: Date(timeIntervalSince1970: 10_000)
        )
        XCTAssertNil(payload["fallbackDeadline"])
    }

    func testPhoneDoesNotWriteHealthKitAfterAmbiguousWatchTimeout() {
        XCTAssertFalse(WatchMetricsStore.shouldSaveStrengthWorkoutOnPhone(
            outcome: nil, observedRunningWatchSession: true
        ))
        XCTAssertTrue(WatchMetricsStore.shouldSaveStrengthWorkoutOnPhone(
            outcome: nil, observedRunningWatchSession: false
        ))
    }

    func testPhoneOnlyFallsBackAfterDefinitiveWatchFailure() {
        XCTAssertFalse(WatchMetricsStore.shouldSaveStrengthWorkoutOnPhone(
            outcome: .savedByWatch, observedRunningWatchSession: true
        ))
        XCTAssertTrue(WatchMetricsStore.shouldSaveStrengthWorkoutOnPhone(
            outcome: .noActiveSession, observedRunningWatchSession: true
        ))
        XCTAssertTrue(WatchMetricsStore.shouldSaveStrengthWorkoutOnPhone(
            outcome: .watchSaveFailed, observedRunningWatchSession: true
        ))
    }

    func testWatchConnectivityErrorCallbacksRunOffMainActor() async {
        let error = NSError(domain: "WatchMetricsStoreTests", code: 1)
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                WatchMetricsStore.logWorkoutContextDeliveryError(error)
                WatchMetricsStore.logTerminalDeliveryError(error)
                continuation.resume()
            }
        }
    }
}
