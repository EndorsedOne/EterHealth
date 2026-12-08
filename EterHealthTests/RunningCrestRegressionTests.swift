import XCTest
@testable import EterHealth

final class RunningCrestRegressionTests: XCTestCase {
    // Synthetic response, not a stored personal HealthKit trace. The second
    // work plateau has two maxima >40 s apart but <6 bpm recovery between
    // them. A small warm-up crest must not contaminate the cadence either.
    private func fourBlocks() -> [RunningSignalPoint] {
        let knots: [(Double, Double)] = [
            (0, 80), (140, 118), (300, 120), (530, 123), (590, 121),
            (660, 157), (720, 162), (780, 161), (900, 116),
            (984, 158), (1025, 154), (1070, 161), (1100, 158), (1200, 116),
            (1320, 157), (1383, 162), (1420, 160), (1500, 118),
            (1620, 160), (1689, 168), (1720, 160), (1830, 118), (2075, 105)
        ]
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        return stride(from: 0.0, through: 2075.0, by: 5).map { time in
            let i = knots.indices.dropLast().first { time >= knots[$0].0 && time <= knots[$0 + 1].0 }!
            let a = knots[i], b = knots[i + 1]
            let value = a.1 + (b.1 - a.1) * (time - a.0) / (b.0 - a.0)
            return RunningSignalPoint(date: start.addingTimeInterval(time), value: value)
        }
    }

    func testFourBlocksWithDoubleCrestAndWarmupAreFourNotNilOrFive() {
        let result = RunningSessionStructureEngine.detect(speed: [], heartRate: fourBlocks())
        XCTAssertEqual(result?.repetitions, 4)
        XCTAssertEqual(result?.kind, .repeatedIntervals)
        XCTAssertEqual(result?.confidence, .medium)
        XCTAssertEqual(result?.intervals.count, 4)
    }

    func testOneBroadPlateauWithSeveralLocalMaximaIsNotRepeatedWork() {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let heart = stride(from: 0, to: 2100, by: 5).map { second in
            let value: Double
            if second < 500 { value = 90 + Double(second) * 0.12 }
            else if second < 1700 { value = 158 + 2 * sin(Double(second) / 45) }
            else { value = max(100, 158 - Double(second - 1700) * 0.15) }
            return RunningSignalPoint(date: start.addingTimeInterval(Double(second)), value: value)
        }
        XCTAssertNil(RunningSessionStructureEngine.detect(speed: [], heartRate: heart))
    }
}
