import XCTest
@testable import VentusCore

final class CurveRecoveryTests: XCTestCase {
    private let profile = Profile(name: "test", curves: [0: .init(
        inputMix: [.cpuPerf: 1],
        points: [.init(temp: 40, rpm: 2000), .init(temp: 80, rpm: 6000)]
    )], powerCurve: nil, emaTimeConstantS: 0.1, hysteresisGapC: 5, hysteresisDwellS: 20)

    func testRampDownRequiresAnUninterruptedDwellOutsideTheBand() {
        let engine = CurveEngine()
        func rpm(_ temp: Double, _ time: Double) -> Double {
            engine.compute(sensors: [.cpuPerf: GroupReading(max: temp, mean: temp, count: 1)],
                           profile: profile, actualRPMs: [0: 6000],
                           now: Date(timeIntervalSinceReferenceDate: time))[0].targetRPM
        }
        XCTAssertEqual(rpm(80, 0), 6000)
        XCTAssertEqual(rpm(79, 2), 6000, accuracy: 0.01)
        XCTAssertEqual(rpm(70, 4), 6000, accuracy: 0.01)
        XCTAssertEqual(rpm(78, 10), 6000, accuracy: 0.01)
        XCTAssertEqual(rpm(70, 21), 6000, accuracy: 0.01)
        XCTAssertEqual(rpm(70, 40), 6000, accuracy: 0.01)
        XCTAssertEqual(rpm(70, 41), 5700, accuracy: 0.01)
    }

    func testBackwardClockCannotInvertSmoothing() {
        let engine = CurveEngine()
        func raw(_ t: Double, _ temp: Double) -> Double {
            engine.compute(sensors: [.cpuPerf: .init(max: temp, mean: temp, count: 1)],
                           profile: profile, actualRPMs: [0: 3000],
                           now: Date(timeIntervalSinceReferenceDate: t))[0].tempCurveRPM
        }
        XCTAssertEqual(raw(100, 50), 3000)
        XCTAssertGreaterThanOrEqual(raw(96, 75), 3000)
    }

    func testConfigRejectsInvalidSchemaWeightsAndTimings() throws {
        var config = Config.defaultConfig()
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(config)) as? [String: Any])
        json["schemaVersion"] = 200
        let data = try JSONSerialization.data(withJSONObject: json)
        XCTAssertThrowsError(try JSONDecoder().decode(Config.self, from: data).validate())
        for mix in [[SensorGroup: Double](), [.cpuPerf: 0], [.cpuPerf: 1.5, .gpu: -0.5], [.cpuPerf: .infinity]] {
            XCTAssertThrowsError(try FanCurve(inputMix: mix, points: profile.curves[0]!.points).validate())
        }
        for interval in [-1, 0, .infinity, 60] as [Double] {
            config.engine.coolIdleTickS = interval
            XCTAssertThrowsError(try config.validate())
        }
    }

    func testConfigHourBoundsPreserveOvernightAndAllDayRules() throws {
        func checked(_ start: Int, _ end: Int) throws {
            var config = Config.defaultConfig()
            config.rules.rules = [Rule(priority: 1, trigger: .timeWindow(startHour: start, endHour: end),
                                      profileName: "quiet")]
            try config.validate()
        }
        XCTAssertNoThrow(try checked(23, 7))
        XCTAssertNoThrow(try checked(0, 24))
        for (start, end) in [(25, -1), (-1, 12), (24, 5), (9, 25), (12, -1)] {
            XCTAssertThrowsError(try checked(start, end))
        }
    }
}
