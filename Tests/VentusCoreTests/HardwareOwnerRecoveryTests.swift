import XCTest
@testable import VentusCore

final class HardwareOwnerRecoveryTests: XCTestCase {
    func testMaximumSurvivesIntermittentCount() {
        let hw = FakeFanHardware(count: 2)
        hw.mode = [0: 0, 1: 0]
        hw.fanCountReadings = [0, 2, 0]
        let owner = HardwareOwner(hardware: hw)
        XCTAssertEqual(owner.submit(.forceMaxAll, deadline: 1), .ok)
        XCTAssertEqual(hw.forceCalls, [0, 1])
        XCTAssertEqual(owner.submit(.forceMaxAll, deadline: 1), .ok)
        XCTAssertEqual(hw.forceCalls, [0, 1, 0, 1])
    }

    func testEarlierForceMakesBothFansMandatoryDuringRestore() {
        let hw = FakeFanHardware(count: 2)
        hw.fanCountReadings = [0, 2, 0]
        let owner = HardwareOwner(hardware: hw)
        XCTAssertEqual(owner.submit(.apply([.init(fan: 0, rpm: 2400), .init(fan: 1, rpm: 2600)]), deadline: 1), .ok)
        hw.unreadableModes = [1]
        guard case .failed = owner.submit(.restore, deadline: 2) else {
            return XCTFail("Unverified fan cannot count as released")
        }
        XCTAssertEqual(hw.mode[0], 0)
        hw.unreadableModes = []
        XCTAssertEqual(owner.submit(.restore, deadline: 2), .ok)
        XCTAssertEqual(hw.mode, [0: 0, 1: 0])
    }

    func testIncompleteOrInvalidCommandsAreNeverApplied() {
        let hw = FakeFanHardware(count: 2)
        let owner = HardwareOwner(hardware: hw)
        let a = HardwareOwner.FanTarget(fan: 0, rpm: 2400)
        for targets in [[], [a], [a,a], [a,.init(fan: 2, rpm: 2400)], [a,.init(fan: 1, rpm: .nan)]] {
            guard case .failed = owner.submit(.apply(targets), deadline: 1) else {
                return XCTFail("Missing or invalid fan target accepted")
            }
        }
        XCTAssertTrue(hw.forceCalls.isEmpty)
    }

    func testWatchdogHandoffInvalidatesTheTickStillSampling() {
        let hw = FakeFanHardware(count: 2)
        let owner = HardwareOwner(hardware: hw)
        let old = owner.controlGeneration
        XCTAssertEqual(owner.submit(.restore, deadline: 1), .ok)
        XCTAssertEqual(owner.submit(.forceMaxAll, deadline: 1, sampledGeneration: old), .suspended)
        XCTAssertTrue(hw.forceCalls.isEmpty)
        XCTAssertEqual(owner.submit(.forceMaxAll, deadline: 1, sampledGeneration: owner.controlGeneration), .ok)
    }

    func testWakeFromPreviousCycleCannotUndoNewSleep() {
        let hw = FakeFanHardware(count: 1)
        let owner = HardwareOwner(hardware: hw)
        owner.suspendControl()
        let first = owner.suspensionID
        owner.suspendControl()
        owner.resumeControl(after: first)
        XCTAssertTrue(owner.isSuspended)
        XCTAssertEqual(owner.submit(.forceMaxAll, deadline: 1), .suspended)
        XCTAssertTrue(hw.forceCalls.isEmpty)
        let stale = owner.controlGeneration
        owner.resumeControl(after: owner.suspensionID)
        XCTAssertEqual(owner.submit(.forceMaxAll, deadline: 1, sampledGeneration: stale), .suspended)
        XCTAssertEqual(owner.submit(.forceMaxAll, deadline: 1), .ok)
    }

    func testExpiredQueuedWriteCannotForceAfterABlockedCommand() {
        let hw = FakeFanHardware(count: 1)
        hw.hangSeconds = 0.25
        let owner = HardwareOwner(hardware: hw)
        XCTAssertEqual(owner.submit(.forceMaxAll, deadline: 0.08), .timedOut)
        XCTAssertEqual(owner.submit(.forceMaxAll, deadline: 0.05), .timedOut)
        XCTAssertEqual(owner.submit(.restore, deadline: 2), .ok)
        XCTAssertLessThanOrEqual(hw.forceCalls.count, 1)
        XCTAssertEqual(hw.mode[0], 0)
    }

    func testPartialSlotProbeCannotCertifyAnUnknownInventory() {
        let hw = FakeFanHardware(count: 2)
        hw.unreadableModes = [1]
        hw.fanCountReadings = [0, 0, 0, 0]
        let owner = HardwareOwner(hardware: hw)
        guard case .failed = owner.submit(.restore, deadline: 2) else {
            return XCTFail("One readable mode cannot establish the total number of fans")
        }
        // The envelope identifies fan 1 even when its mode cannot be read.
        XCTAssertEqual(hw.mode[0], 0)
        XCTAssertEqual(hw.mode[1], 0)
        XCTAssertFalse(owner.hasControllableFans)
        hw.unreadableModes = []
        guard case .failed = owner.submit(.restore, deadline: 2) else {
            return XCTFail("Verifying only discovered slots is insufficient without a reliable count")
        }
        guard case .failed = owner.submit(.forceMaxAll, deadline: 1) else {
            return XCTFail("Must not force when the full inventory is unknown")
        }
        XCTAssertTrue(hw.forceCalls.isEmpty)
        XCTAssertEqual(owner.submit(.restore, deadline: 2), .ok)
        XCTAssertTrue(owner.hasControllableFans)
    }

    func testUnknownCountAndHiddenEnvelopeNeverReportSuccess() {
        let hw = FakeFanHardware(count: 2)
        hw.unreadableModes = [1]
        hw.maxRPM.removeValue(forKey: 1)
        hw.fanCountReadings = [0, 0, 0]
        let owner = HardwareOwner(hardware: hw)
        for _ in 0..<2 {
            guard case .failed = owner.submit(.restore, deadline: 2) else {
                return XCTFail("Repeated partial probes do not establish fan count")
            }
        }
        XCTAssertEqual(hw.mode[1], 1)
        hw.unreadableModes = []
        XCTAssertEqual(owner.submit(.restore, deadline: 2), .ok)
        XCTAssertEqual(hw.mode[1], 0)
    }
}
