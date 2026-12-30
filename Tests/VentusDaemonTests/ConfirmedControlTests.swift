import XCTest
@testable import ventusd
@testable import VentusCore
import VentusIPC

/// Models the two independent target and mode registers recorded on an M2 Max.
/// An accepted preload can disappear when firmware switches to forced mode.
private final class FeedbackRig: FanControllerHardware, FanTargetFeedback {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    var url: URL { directory.appendingPathComponent("config.json") }
    var now: TimeInterval = 0
    var pressure: ThermalState = .nominal
    var modes: [UInt8] = [0, 0]
    var targets: [Float] = [0, 0]
    var minimum: [Float] = [1350, 1522]
    var tach: Float = 0
    var repairs = [Int]()
    var writes = [Int]()
    var dropFirst = true
    var rejectCorrection = false
    var ignoreCorrection = false
    var hideTarget = false
    var refuseRelease = false
    var ignoreMode = false
    var modeDelay = 0
    var onTargetRead: (() -> Void)?

    deinit { try? FileManager.default.removeItem(at: directory) }
    func fanCount() -> Int { 2 }
    func fanMax(_ fan: Int) -> Double? { fan == 0 ? 5349 : 5777 }
    func readFanActual(_ fan: Int) -> Float? { tach }
    func readMode(_ fan: Int) -> UInt8? {
        if modeDelay > 0 { modeDelay -= 1; return 0 }
        return modes[fan]
    }
    func readFanTarget(_ fan: Int) -> Float? {
        onTargetRead?()
        return hideTarget ? nil : targets[fan]
    }
    func forceReporting(_ fan: Int, rpm: Double) -> Double? {
        let bounded = max(minimum[fan], min(Float(fanMax(fan)!), Float(rpm)))
        writes.append(fan)
        if !dropFirst || modes[fan] == 1 { targets[fan] = bounded }
        if !ignoreMode { modes[fan] = 1 }
        return Double(bounded)
    }
    func force(_ fan: Int, rpm: Double) -> Bool { forceReporting(fan, rpm: rpm) != nil }
    func setFanTarget(_ fan: Int, rpm: Float) -> Bool {
        repairs.append(fan)
        guard modes[fan] == 1, !rejectCorrection else { return false }
        if !ignoreCorrection { targets[fan] = rpm }
        return true
    }
    func toAuto(_ fan: Int) -> Bool {
        guard !refuseRelease else { return false }
        modes[fan] = 0
        return true
    }
    func controller() -> DaemonController {
        let inputs = ControlInputs(sensors: {
            ([.cpuPerf: .init(max: 42, mean: 42, count: 1)], [(.cpuPerf, 42)])
        }, thermal: { self.pressure }, uptime: { self.now }, restart: { XCTFail("Unexpected escalation") })
        return DaemonController(hardware: self, inputs: inputs, store: ConfigStore(url: url), dryRun: false)
    }
    func recorded() throws -> Config {
        try JSONDecoder().decode(Config.self, from: Data(contentsOf: url))
    }
    func blockStorage() throws {
        try FileManager.default.removeItem(at: directory)
        try Data().write(to: directory)
    }
    func unblockStorage() throws { try FileManager.default.removeItem(at: directory) }
}

private extension DaemonController {
    var frame: TelemetrySnapshot { try! JSONDecoder().decode(TelemetrySnapshot.self, from: getStatusXPC()!) }
    var currentSettings: Config { try! JSONDecoder().decode(Config.self, from: getConfigXPC()!) }
}

final class FanConfirmationTests: XCTestCase {
    func testRealSMCUsesFeedback() {
        let productionDevice: FanHardware.Type = SMCClient.self
        XCTAssertTrue(productionDevice is FanTargetFeedback.Type)
    }

    func testInFlightTelemetryCannotExposeAnUnconfirmedFrame() {
        let h = FeedbackRig()
        let d = h.controller()
        _ = d.step()
        XCTAssertTrue(d.activateProfileXPC("performance").success)
        var checked = false
        h.onTargetRead = { [weak d] in
            guard !checked, let d else { return }
            checked = true
            let status = d.frame
            XCTAssertEqual(status.fans.count, 2)
            XCTAssertTrue(status.fans.allSatisfy { $0.effectiveRPM == nil })
            XCTAssertTrue(status.explanations.isEmpty)
        }
        _ = d.step()
        XCTAssertTrue(checked)
        XCTAssertEqual(d.frame.fans.compactMap(\.effectiveRPM), [1350, 1522])
    }

    func testOneMismatchedMaximumMustReleaseBothFans() {
        let h = FeedbackRig()
        h.targets[0] = 5349
        h.rejectCorrection = true
        h.pressure = .critical
        let d = h.controller()
        XCTAssertTrue(d.armXPC().success)
        _ = d.step()
        XCTAssertEqual(h.repairs, [1])
        XCTAssertEqual(h.modes, [0, 0])
        XCTAssertEqual(d.frame.mode, "observe")
        XCTAssertTrue(d.frame.fans.allSatisfy { $0.effectiveRPM == nil })
        XCTAssertTrue(d.frame.explanations.isEmpty)
        XCTAssertNotNil(d.frame.fault)
    }

    func testColdAndSpinningPreloadLossCorrectedInOneStep() {
        for mode: UInt8 in [0, 3] {
            let h = FeedbackRig()
            h.modes = [mode, mode]
            if mode == 0 { h.tach = 1700; h.targets = [1600, 1700] }
            let d = h.controller()
            XCTAssertTrue(d.activateProfileXPC("performance").success)
            _ = d.step()
            XCTAssertEqual(d.frame.mode, "armed")
            XCTAssertEqual(h.modes, [1, 1])
            XCTAssertEqual(h.writes, [0, 1])
            XCTAssertEqual(h.repairs.sorted(), [0, 1])
            XCTAssertEqual(d.frame.fans.compactMap(\.effectiveRPM), h.targets.map(Double.init))
            if mode == 3 {
                XCTAssertEqual(h.targets, h.minimum)
                XCTAssertTrue(d.frame.fans.allSatisfy { $0.requestedRPM! < $0.effectiveRPM! })
            }
            h.now += 2
            _ = d.step()
            XCTAssertEqual(h.repairs.count, 2, "Healthy refreshes do not rewrite targets again")
        }
    }

    func testMaximumAndDelayedModeSwitchUseTheSameVerification() {
        let h = FeedbackRig()
        h.modeDelay = 4
        h.pressure = .critical
        let d = h.controller()
        XCTAssertTrue(d.armXPC().success)
        _ = d.step()
        XCTAssertEqual(h.targets, [5349, 5777])
        XCTAssertEqual(d.frame.fans.compactMap(\.effectiveRPM), [5349, 5777])
        XCTAssertEqual(d.frame.explanations.map(\.winner), ["safety_override", "safety_override"])
    }

    func testStaleOrUnreadableTargetNeverBecomesEffective() {
        for hidden in [false, true] {
            let h = FeedbackRig()
            h.hideTarget = hidden
            h.ignoreCorrection = true
            let d = h.controller()
            XCTAssertTrue(d.armXPC().success)
            _ = d.step()
            XCTAssertEqual(h.modes, [0, 0])
            XCTAssertEqual(d.frame.mode, "observe")
            XCTAssertTrue(d.frame.fans.allSatisfy { $0.effectiveRPM == nil })
            XCTAssertNotNil(d.frame.fault)
            XCTAssertLessThanOrEqual(h.repairs.count, 2)
        }
    }

    func testUnforcedModeWithMatchingTargetDoesNotPass() {
        let h = FeedbackRig()
        h.ignoreMode = true
        h.dropFirst = false
        let owner = HardwareOwner(hardware: h)
        XCTAssertNotEqual(owner.submit(.forceMaxAll, deadline: 1), .ok)
        XCTAssertTrue(owner.issuedTargets.isEmpty)
        XCTAssertTrue(h.repairs.isEmpty)
    }

    func testCorrectionFailureDropsPreviouslyPublishedTargets() {
        let h = FeedbackRig()
        let owner = HardwareOwner(hardware: h)
        h.dropFirst = false
        XCTAssertEqual(owner.submit(.forceMaxAll, deadline: 1), .ok)
        XCTAssertEqual(owner.issuedTargets.count, 2)
        h.modes = [0, 0]
        h.targets[1] = 0
        h.dropFirst = true
        h.rejectCorrection = true
        XCTAssertNotEqual(owner.submit(.forceMaxAll, deadline: 1), .ok)
        XCTAssertTrue(owner.issuedTargets.isEmpty)
        XCTAssertEqual(h.repairs, [1])
    }

    func testSleepCancelsPendingCorrection() {
        let h = FeedbackRig()
        let owner = HardwareOwner(hardware: h)
        h.onTargetRead = { [weak owner] in owner?.suspendControl() }
        XCTAssertEqual(owner.submit(.forceMaxAll, deadline: 1), .suspended)
        XCTAssertTrue(h.repairs.isEmpty)
        XCTAssertTrue(owner.issuedTargets.isEmpty)
        XCTAssertEqual(owner.submit(.restore, deadline: 1), .ok)
        XCTAssertEqual(h.modes, [0, 0])
    }

    func testDeadlineDuringReadCannotPublishOrRetry() {
        let h = FeedbackRig()
        let owner = HardwareOwner(hardware: h)
        h.onTargetRead = { Thread.sleep(forTimeInterval: 0.12) }
        XCTAssertEqual(owner.submit(.forceMaxAll, deadline: 0.04), .timedOut)
        XCTAssertEqual(owner.submit(.restore, deadline: 1), .ok)
        XCTAssertTrue(h.repairs.isEmpty)
        XCTAssertTrue(owner.issuedTargets.isEmpty)
    }
}

final class DisarmPersistenceTests: XCTestCase {
    func testWakeWithStorageStillBlockedDoesNotDropOrSpinOnTheFailure() throws {
        let h = FeedbackRig()
        let d = h.controller()
        XCTAssertTrue(d.activateProfileXPC("performance").success)
        d.prepareForSleep()
        _ = d.currentSettings
        try h.blockStorage()
        XCTAssertTrue(d.disarmXPC().success)
        for _ in 0..<3 { h.now += 5; _ = d.step() }
        XCTAssertNil(d.frame.fault)
        d.prepareForWake()
        _ = d.step()
        XCTAssertNotNil(d.frame.fault)
        h.now += 1
        _ = d.step()
        try h.unblockStorage()
        h.now += 1
        _ = d.step()
        XCTAssertNotNil(d.frame.fault, "Backoff still in effect")
        XCTAssertFalse(FileManager.default.fileExists(atPath: h.url.path))
        h.now += 1
        _ = d.step()
        XCTAssertNil(d.frame.fault)
        XCTAssertEqual(try h.recorded(), d.currentSettings)
        XCTAssertEqual(h.modes, [0, 0])
        XCTAssertFalse(d.currentSettings.armed)
    }

    func testLegacyArmedFlagClearedBeforeControlAndNoRedundantReleaseWrite() throws {
        let h = FeedbackRig()
        var previous = Config.defaultConfig()
        previous.armed = true
        previous.pinnedProfile = "quiet"
        try FileManager.default.createDirectory(at: h.directory, withIntermediateDirectories: true)
        try JSONEncoder().encode(previous).write(to: h.url)
        let d = h.controller()
        XCTAssertFalse(d.currentSettings.armed)
        XCTAssertTrue(d.armXPC().success)
        previous.armed = false
        XCTAssertEqual(try h.recorded(), previous)
        let bytes = try Data(contentsOf: h.url)
        let inode = try FileManager.default.attributesOfItem(atPath: h.url.path)[.systemFileNumber] as? NSNumber
        XCTAssertNotNil(inode)
        XCTAssertTrue(d.disarmXPC().success)
        XCTAssertEqual(try Data(contentsOf: h.url), bytes)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: h.url.path)[.systemFileNumber] as? NSNumber, inode)
    }

    func testSleepDisarmIsAlreadyDurableWithoutAccessToTheDirectory() throws {
        let h = FeedbackRig()
        h.dropFirst = false
        let d = h.controller()
        XCTAssertTrue(d.activateProfileXPC("performance").success)
        _ = d.step()
        XCTAssertTrue(d.currentSettings.armed)
        XCTAssertFalse(try h.recorded().armed)
        let copy = try Data(contentsOf: h.url)
        d.prepareForSleep()
        _ = d.currentSettings // Queue barrier for the asynchronous sleep notification.
        XCTAssertEqual(d.frame.mode, "suspended")
        try h.blockStorage()
        defer { try? FileManager.default.removeItem(at: h.directory) }
        XCTAssertTrue(d.disarmXPC().success)
        XCTAssertFalse(d.currentSettings.armed)
        XCTAssertEqual(h.modes, [0, 0])
        XCTAssertNil(d.frame.fault)
        try h.unblockStorage()
        d.prepareForWake()
        _ = d.step()
        XCTAssertEqual(d.frame.mode, "observe")
        XCTAssertFalse(try h.recorded().armed)
        XCTAssertEqual(try h.recorded().pinnedProfile, "performance")
        XCTAssertEqual(try JSONDecoder().decode(Config.self, from: copy), try h.recorded())
        XCTAssertEqual(h.modes, [0, 0])
    }

    func testSuspendedExplicitEditStillNeedsDurableStorage() throws {
        let h = FeedbackRig()
        let d = h.controller()
        XCTAssertTrue(d.activateProfileXPC("performance").success)
        d.prepareForSleep()
        _ = d.currentSettings
        XCTAssertTrue(d.setProfileXPC("quiet").success)
        XCTAssertFalse(try h.recorded().armed)
        XCTAssertEqual(try h.recorded().pinnedProfile, "quiet")
        try h.blockStorage()
        XCTAssertFalse(d.setProfileXPC("balanced").success)
        XCTAssertTrue(d.setAppleAutoXPC().success)
        try h.unblockStorage()
        d.prepareForWake()
        _ = d.step()
        XCTAssertEqual(try h.recorded().pinnedProfile, "quiet")
        XCTAssertFalse(try h.recorded().armed)
    }

    func testFailedAwakeSaveSurvivesHealthySamplesAndRetries() throws {
        let h = FeedbackRig()
        let d = h.controller()
        XCTAssertTrue(d.activateProfileXPC("performance").success)
        try h.blockStorage()
        XCTAssertFalse(d.disarmXPC().success)
        XCTAssertNotNil(d.frame.fault)
        XCTAssertEqual(d.frame.mode, "observe")
        XCTAssertEqual(h.modes, [0, 0])
        _ = d.step()
        XCTAssertNotNil(d.frame.fault)
        try h.unblockStorage()
        _ = d.step()
        XCTAssertFalse(FileManager.default.fileExists(atPath: h.url.path))
        h.now += 2
        _ = d.step()
        XCTAssertNil(d.frame.fault)
        XCTAssertEqual(try h.recorded(), d.currentSettings)
    }

    func testLaterCommitSupersedesFailedReleaseWithoutStaleReplay() throws {
        let h = FeedbackRig()
        let d = h.controller()
        XCTAssertTrue(d.activateProfileXPC("performance").success)
        try h.blockStorage()
        XCTAssertFalse(d.setAppleAutoXPC().success)
        XCTAssertFalse(d.armXPC().success)
        try h.unblockStorage()
        XCTAssertTrue(d.activateProfileXPC("quiet").success)
        h.now += 120
        _ = d.step()
        XCTAssertNil(d.frame.fault)
        XCTAssertTrue(d.currentSettings.armed)
        XCTAssertFalse(try h.recorded().armed)
        XCTAssertEqual(try h.recorded().pinnedProfile, "quiet")
        XCTAssertEqual(d.frame.activeProfile, "quiet")
    }

    func testHiddenSaveFaultOutlastsHardwareRecovery() throws {
        let h = FeedbackRig()
        let d = h.controller()
        XCTAssertTrue(d.armXPC().success)
        h.modes = [1, 1]
        h.refuseRelease = true
        try h.blockStorage()
        XCTAssertFalse(d.disarmXPC().success)
        XCTAssertEqual(d.frame.mode, "recovery")
        h.refuseRelease = false
        _ = d.step()
        XCTAssertEqual(h.modes, [0, 0])
        XCTAssertEqual(d.frame.mode, "observe")
        XCTAssertNotNil(d.frame.fault)
        try h.unblockStorage()
        h.now += 3
        _ = d.step()
        XCTAssertNil(d.frame.fault)
        XCTAssertEqual(try h.recorded(), d.currentSettings)
    }
}
