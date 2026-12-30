import XCTest
@testable import ventusd
@testable import VentusCore
import VentusIPC

/// The controller, owner, config file, status encoding and rules all run unchanged.
private final class Rig: FanControllerHardware {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    var url: URL { directory.appendingPathComponent("config.json") }
    var modes: [UInt8]
    var actual: Float? = 2200
    var temp: Double? = 50
    var pressure: ThermalState = .nominal
    var now: TimeInterval = 0
    var failAuto = false
    var unreadable = false
    var noCount = false
    var modeProbes = 0
    var autoWrites = 0
    var commands: [Int: Double] = [:]
    var forceCalls = 0
    var restarts = 0
    var maxAvailable = true

    init(_ count: Int = 2) { modes = Array(repeating: 0, count: count) }
    deinit { try? FileManager.default.removeItem(at: directory) }

    func fanCount() -> Int { modes.count }
    func readableFanCount() -> Int? { noCount ? nil : modes.count }
    func fanMax(_ fan: Int) -> Double? {
        guard modes.indices.contains(fan), maxAvailable else { return nil }
        return fan == 0 ? 7000 : 6500
    }
    func readFanActual(_ fan: Int) -> Float? { actual }
    func readMode(_ fan: Int) -> UInt8? {
        modeProbes += 1
        return !unreadable && modes.indices.contains(fan) ? modes[fan] : nil
    }
    func toAuto(_ fan: Int) -> Bool {
        autoWrites += 1
        if !failAuto { modes[fan] = 0 }
        return !failAuto
    }
    func force(_ fan: Int, rpm: Double) -> Bool {
        guard modes.indices.contains(fan) else { return false }
        forceCalls += 1
        modes[fan] = 1
        commands[fan] = rpm
        return true
    }

    func controller(dry: Bool = false) -> DaemonController {
        let inputs = ControlInputs(sensors: { [unowned self] in
            guard let temp else { return ([:], []) }
            return ([.cpuPerf: .init(max: temp, mean: temp, count: 1)], [(.cpuPerf, temp)])
        }, thermal: { [unowned self] in pressure }, uptime: { [unowned self] in now },
           restart: { [unowned self] in restarts += 1 })
        return DaemonController(hardware: self, inputs: inputs, store: ConfigStore(url: url), dryRun: dry)
    }
}

private extension DaemonController {
    var status: TelemetrySnapshot { try! JSONDecoder().decode(TelemetrySnapshot.self, from: getStatusXPC()!) }
    var settings: Config { try! JSONDecoder().decode(Config.self, from: getConfigXPC()!) }
}

final class DaemonTests: XCTestCase {
    func testLegacyTimingMigratesOnlyOnLoadAndPreservesCustomSettings() throws {
        for (hot, idle, migratedHot, migratedIdle) in [(1.0, 12.0, 1.0, 5.0), (3, 1, 3, 3), (0.1, 4, 0.25, 4)] {
            let rig = Rig()
            var old = Config.defaultConfig()
            old.armed = true
            old.engine.hotLoadedTickS = hot
            old.engine.coolIdleTickS = idle
            old.pinnedProfile = "performance"
            old.rules.rules = [Rule(priority: 4, trigger: .onBattery, profileName: "quiet")]
            old.profiles["quiet"]?.curves[0] = FanCurve(inputMix: [.gpu: 1], points: [
                .init(temp: 30, rpm: 1550), .init(temp: 85, rpm: 3870)
            ])
            let bytes = try JSONEncoder().encode(old)
            try FileManager.default.createDirectory(at: rig.directory, withIntermediateDirectories: true)
            try bytes.write(to: rig.url)
            let d = rig.controller()
            XCTAssertFalse(d.setConfigXPC(bytes).success, "Only loaded legacy values may migrate")
            XCTAssertEqual(try Data(contentsOf: rig.url), bytes)
            old.armed = false
            old.engine.hotLoadedTickS = migratedHot
            old.engine.coolIdleTickS = migratedIdle
            let loaded = d.settings
            XCTAssertEqual(loaded.engine, old.engine)
            XCTAssertEqual(loaded.profiles["quiet"]?.curves[0], old.profiles["quiet"]?.curves[0])
            XCTAssertEqual(loaded.rules, old.rules)
            XCTAssertEqual(loaded.pinnedProfile, old.pinnedProfile)
            XCTAssertFalse(loaded.armed)
            XCTAssertTrue(d.disarmXPC().success)
            let saved = try JSONDecoder().decode(Config.self, from: Data(contentsOf: rig.url))
            XCTAssertTrue(saved == old, "Saving a migrated config lost user settings")
        }
    }

    func testUnsupportedSettingsSurviveFirstSaveAndLaterChanges() throws {
        var invalid = Config.defaultConfig()
        invalid.pinnedProfile = "missing"
        for bytes in [Data("unreadable legacy settings".utf8), try JSONEncoder().encode(invalid)] {
            let rig = Rig()
            try FileManager.default.createDirectory(at: rig.directory, withIntermediateDirectories: true)
            try bytes.write(to: rig.url)
            let d = rig.controller()
            XCTAssertEqual(try Data(contentsOf: rig.url), bytes)
            XCTAssertFalse(d.settings.armed)
            XCTAssertTrue(d.activateProfileXPC("quiet").success)
            XCTAssertTrue(d.disarmXPC().success)
            XCTAssertTrue(d.setProfileXPC("performance").success)
            let files = try FileManager.default.contentsOfDirectory(at: rig.directory, includingPropertiesForKeys: nil)
            XCTAssertEqual(try files.filter { try Data(contentsOf: $0) == bytes }.count, 1)
            XCTAssertEqual(try JSONDecoder().decode(Config.self, from: Data(contentsOf: rig.url)).pinnedProfile, "performance")
        }
    }

    func testUnreadableSettingsNeverBlockFanReleaseOrGetReplaced() throws {
        let rig = Rig()
        try FileManager.default.createDirectory(at: rig.url, withIntermediateDirectories: true)
        let d = rig.controller()
        rig.modes = [1, 1]
        XCTAssertFalse(d.disarmXPC().success)
        XCTAssertEqual(rig.modes, [0, 0])
        XCTAssertFalse(d.settings.armed)
        XCTAssertFalse(d.activateProfileXPC("performance").success)
        var directory: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: rig.url.path, isDirectory: &directory))
        XCTAssertTrue(directory.boolValue)
    }

    func testRecoverySlewUsesOnlyTheLastControlInterval() throws {
        let rig = Rig()
        let d = rig.controller()
        XCTAssertTrue(d.armXPC().success)
        _ = d.step()
        rig.pressure = .critical
        rig.actual = 6000
        for t in 1...15 {
            rig.now = Double(t)
            rig.temp = 51 + Double(t) / 10
            _ = d.step()
            XCTAssertEqual(rig.commands, [0: 7000, 1: 6500])
        }
        rig.pressure = .nominal
        rig.temp = 45
        rig.now += 1
        _ = d.step()
        for fan in 0...1 {
            XCTAssertEqual(try XCTUnwrap(rig.commands[fan]), 5700, accuracy: 0.01)
        }
    }

    func testManualFailureRetriesBeforeRearming() {
        for apple in [false, true] {
            let rig = Rig()
            let d = rig.controller()
            XCTAssertTrue(d.armXPC().success)
            _ = d.step()
            XCTAssertEqual(rig.modes, [1, 1])
            rig.failAuto = true
            XCTAssertFalse((apple ? d.setAppleAutoXPC() : d.disarmXPC()).success)
            XCTAssertEqual(d.status.mode, "recovery")
            XCTAssertNotNil(d.status.fault)
            XCTAssertFalse(d.armXPC().success)
            XCTAssertFalse(d.activateProfileXPC("performance").success)
            rig.failAuto = false
            _ = d.step()
            XCTAssertEqual(d.status.mode, "observe")
            XCTAssertNil(d.status.fault)
            XCTAssertEqual(rig.modes, [0, 0])
            XCTAssertTrue(d.activateProfileXPC("performance").success)
            XCTAssertEqual(d.status.mode, "armed")
            XCTAssertEqual(d.status.activeProfile, "performance")
        }
    }

    func testPersistentRestoreFailureEscalatesAndLatches() {
        let rig = Rig()
        let d = rig.controller()
        XCTAssertTrue(d.armXPC().success)
        _ = d.step()
        rig.unreadable = true
        XCTAssertFalse(d.disarmXPC().success)
        for _ in 0..<4 { _ = d.step() }
        XCTAssertEqual(rig.restarts, 1)
        XCTAssertFalse(d.armXPC().success)
        XCTAssertEqual(d.status.mode, "recovery")
    }

    func testSingleFanAndDryRun() {
        let rig = Rig(1)
        let dry = rig.controller(dry: true)
        dry.restoreAtStartup()
        XCTAssertFalse(dry.armXPC().success)
        _ = dry.step()
        XCTAssertEqual(rig.forceCalls + rig.autoWrites, 0)
        let d = rig.controller()
        d.restoreAtStartup()
        XCTAssertTrue(d.armXPC().success)
        for _ in 1...8 { _ = d.step() }
        XCTAssertEqual(rig.restarts, 0)
        XCTAssertEqual(rig.forceCalls, 8)
        XCTAssertEqual(d.status.fans.map(\.fanIndex), [0])
        XCTAssertEqual(d.settings.profiles["balanced"]?.curves.count, 1)
    }

    func testFanlessIsDistinctFromUnknownCount() {
        let rig = Rig(0)
        let d = rig.controller()
        d.restoreAtStartup()
        let probes = rig.modeProbes
        XCTAssertFalse(d.armXPC().success)
        for _ in 0..<12 { _ = d.step() }
        XCTAssertEqual(rig.modeProbes, probes)
        XCTAssertTrue(d.status.fans.isEmpty)
        XCTAssertEqual(d.status.mode, "monitor")
        XCTAssertEqual(rig.autoWrites + rig.forceCalls, 0)
        rig.noCount = true
        let unknown = rig.controller()
        unknown.restoreAtStartup()
        XCTAssertEqual(unknown.status.mode, "recovery")
        let before = rig.modeProbes
        for _ in 0..<5 { _ = unknown.step() }
        XCTAssertEqual(rig.modeProbes, before)
        XCTAssertFalse(unknown.armXPC().success)
    }

    func testCriticalPrecedesSensorLossAndOverrideMatchesBothFans() {
        let rig = Rig()
        let d = rig.controller()
        XCTAssertTrue(d.armXPC().success)
        _ = d.step()
        rig.temp = nil
        rig.pressure = .critical
        for _ in 1...5 { _ = d.step() }
        XCTAssertEqual(rig.commands, [0: 7000, 1: 6500])
        XCTAssertEqual(d.status.fans.compactMap(\.effectiveRPM), [7000, 6500])
        XCTAssertEqual(d.status.explanations.map(\.winner), ["safety_override", "safety_override"])
        XCTAssertTrue(d.status.sensors.isEmpty)
        XCTAssertNil(d.status.sampleTime)
        rig.pressure = .nominal
        _ = d.step()
        XCTAssertEqual(d.status.mode, "observe")
        XCTAssertEqual(rig.modes, [0, 0])
    }

    func testAppleProfileThermalOverrideAndOnlyOneRelease() {
        let rig = Rig()
        let d = rig.controller()
        XCTAssertTrue(d.setProfileXPC("auto-apple").success)
        XCTAssertTrue(d.armXPC().success)
        rig.temp = 96
        _ = d.step()
        XCTAssertEqual(rig.commands, [0: 7000, 1: 6500])
        XCTAssertEqual(d.status.fans.count, 2)
        rig.temp = 50
        for _ in 0..<12 { _ = d.step() }
        XCTAssertEqual(rig.autoWrites, 2)
        XCTAssertTrue(d.status.fans.allSatisfy { $0.effectiveRPM == nil && $0.measuredRPM == 2200 })
    }

    func testMissingRPMReleasesInsteadOfRequestingMinimum() {
        let rig = Rig()
        let d = rig.controller()
        XCTAssertTrue(d.activateProfileXPC("performance").success)
        rig.temp = 80
        _ = d.step()
        XCTAssertEqual(rig.commands[0], 2500)
        rig.now += 1
        rig.actual = nil
        _ = d.step()
        XCTAssertEqual(rig.forceCalls, 2)
        XCTAssertEqual(rig.modes, [0, 0])
        XCTAssertEqual(d.status.mode, "observe")
        XCTAssertNil(d.status.fans[0].measuredRPM)
        rig.actual = 0
        _ = d.step()
        XCTAssertEqual(d.status.fans[0].measuredRPM, 0)
    }

    func testSeriousPressureUsesEachHardwareLimit() throws {
        let rig = Rig()
        let d = rig.controller()
        var c = d.settings
        let flat = FanCurve(inputMix: [.cpuPerf: 1], points: [.init(temp: 25, rpm: 2000), .init(temp: 95, rpm: 2000)])
        c.profiles["balanced"]?.curves = [0: flat, 1: flat]
        XCTAssertTrue(d.setConfigXPC(try JSONEncoder().encode(c)).success)
        XCTAssertTrue(d.armXPC().success)
        rig.pressure = .serious
        _ = d.step()
        XCTAssertEqual(rig.commands, [0: 5600, 1: 5200])
        rig.maxAvailable = false
        _ = d.step()
        XCTAssertEqual(rig.modes, [0, 0])
        XCTAssertEqual(d.status.mode, "observe")
    }

    func testSleepSuppressesCommandsUntilFreshWake() {
        let rig = Rig()
        let d = rig.controller()
        XCTAssertTrue(d.armXPC().success)
        _ = d.step()
        d.prepareForSleep()
        _ = d.step()
        XCTAssertEqual(d.status.mode, "suspended")
        XCTAssertFalse(d.armXPC().success)
        XCTAssertEqual(rig.modes, [0, 0])
        rig.temp = nil
        d.prepareForWake()
        _ = d.step()
        XCTAssertEqual(rig.modes, [0, 0])
        rig.temp = 54
        _ = d.step()
        XCTAssertEqual(rig.modes, [1, 1])
        XCTAssertEqual(d.status.mode, "armed")
    }

    func testMissingAndFrozenReadingsCannotMasqueradeAsLive() {
        let rig = Rig()
        let d = rig.controller()
        XCTAssertTrue(d.armXPC().success)
        _ = d.step()
        let old = d.status
        rig.temp = nil
        for _ in 0..<6 { _ = d.step() }
        XCTAssertEqual(d.status.mode, "observe")
        XCTAssertNotEqual(d.status.sequence, old.sequence)
        XCTAssertEqual(d.status.sensors.count, 0)
        XCTAssertNil(d.status.sampleTime)
        rig.temp = 55
        _ = d.step()
        XCTAssertNotNil(d.status.sampleTime)
        XCTAssertTrue(d.armXPC().success)
        for _ in 0..<31 { _ = d.step() }
        XCTAssertEqual(d.status.mode, "observe")
        XCTAssertNil(d.status.sampleTime)
        XCTAssertNotNil(d.status.fault)
    }

    func testSettingsOnlyChangeAfterSuccessfulAtomicSave() throws {
        let rig = Rig()
        let d = rig.controller()
        try Data().write(to: rig.directory)
        XCTAssertFalse(d.setProfileXPC("performance").success)
        XCTAssertNil(d.settings.pinnedProfile)
        XCTAssertFalse(d.armXPC().success)
        try FileManager.default.removeItem(at: rig.directory)
        XCTAssertTrue(d.activateProfileXPC("performance").success)
        _ = d.step()
        XCTAssertEqual(rig.controller().settings.pinnedProfile, "performance")
        XCTAssertEqual(rig.controller().status.mode, "observe")
        try FileManager.default.removeItem(at: rig.directory)
        try Data().write(to: rig.directory)
        XCTAssertFalse(d.disarmXPC().success)
        XCTAssertEqual(rig.modes, [0, 0])
        XCTAssertEqual(d.status.mode, "observe")
    }

    func testStaleCurvePatchAndMissingSlot() throws {
        let rig = Rig()
        let d = rig.controller()
        let original = d.settings
        let edit = CurveChange(profile: "quiet", fan: 0, expected: original.profiles["quiet"]!.curves[0]!,
                               replacement: original.profiles["performance"]!.curves[0]!)
        let payload = try JSONEncoder().encode([edit])
        XCTAssertTrue(d.activateProfileXPC("performance").success)
        _ = d.step()
        XCTAssertTrue(d.setRulesXPC(try JSONEncoder().encode(RulesConfig())).success)
        XCTAssertTrue(d.setCurvesXPC(payload).success)
        XCTAssertEqual(d.settings.pinnedProfile, "performance")
        XCTAssertTrue(d.settings.rules.rules.isEmpty)
        XCTAssertTrue(d.settings.armed)
        XCTAssertFalse(d.setCurvesXPC(payload).success)
        var sparse = d.settings
        sparse.profiles["performance"]?.curves.removeValue(forKey: 1)
        XCTAssertFalse(d.setConfigXPC(try JSONEncoder().encode(sparse)).success)
        _ = d.step()
        XCTAssertEqual(rig.forceCalls, 4)
    }

    func testRemovingWinningRuleAndProfileResolvesImmediately() throws {
        let rig = Rig()
        let d = rig.controller()
        var c = d.settings
        c.rules.rules = [.init(priority: 1, trigger: .onAC, profileName: "performance")]
        XCTAssertTrue(d.setSessionContextXPC(try JSONEncoder().encode(SessionContext())).success)
        XCTAssertTrue(d.setConfigXPC(try JSONEncoder().encode(c)).success)
        XCTAssertTrue(d.armXPC().success)
        _ = d.step()
        XCTAssertEqual(d.status.activeProfile, "performance")
        c.rules.rules = []
        c.profiles.removeValue(forKey: "performance")
        XCTAssertTrue(d.setConfigXPC(try JSONEncoder().encode(c)).success)
        _ = d.step()
        XCTAssertEqual(d.status.mode, "armed")
        XCTAssertEqual(d.status.activeProfile, "balanced")
    }

    func testFailedCriticalOverrideReleasesEveryFanImmediately() {
        let rig = Rig()
        let d = rig.controller()
        XCTAssertTrue(d.armXPC().success)
        _ = d.step()
        rig.maxAvailable = false
        rig.pressure = .critical
        _ = d.step()
        XCTAssertEqual(rig.modes, [0, 0])
        XCTAssertEqual(d.status.mode, "observe")
        XCTAssertNotNil(d.status.fault)
        XCTAssertTrue(d.status.fans.allSatisfy { $0.effectiveRPM == nil })
    }

    func testUnknownSlotCountNeverEnablesControlFromPartialEvidence() {
        let rig = Rig(2)
        rig.modes = [1, 1]
        rig.noCount = true
        XCTAssertNil(rig.fanMax(2))
        let d = rig.controller()
        d.restoreAtStartup()
        XCTAssertEqual(rig.modes, [0, 0])
        XCTAssertEqual(d.status.mode, "recovery")
        XCTAssertFalse(d.armXPC().success)
        XCTAssertFalse(d.status.isFanControlAvailable)
        rig.noCount = false
        rig.now = 61
        _ = d.step()
        XCTAssertEqual(d.status.mode, "observe")
        XCTAssertTrue(d.armXPC().success)
    }

    func testDelayedFanDetectionUsesTheCorrectProfileInventory() {
        let rig = Rig(0)
        rig.noCount = true
        let d = rig.controller()
        d.restoreAtStartup()
        XCTAssertEqual(d.status.mode, "recovery")
        rig.modes = [0]
        rig.noCount = false
        rig.now = 61
        _ = d.step()
        XCTAssertTrue(d.armXPC().success)
        _ = d.step()
        XCTAssertEqual(d.status.fans.count, 1)
        XCTAssertEqual(rig.modes, [1])
    }

    func testFailedSleepReleaseDoesNotRearmOnWake() {
        let rig = Rig()
        let d = rig.controller()
        XCTAssertTrue(d.armXPC().success)
        _ = d.step()
        rig.failAuto = true
        d.prepareForSleep()
        rig.failAuto = false
        d.prepareForWake()
        _ = d.step()
        XCTAssertEqual(rig.modes, [0, 0])
        XCTAssertEqual(d.status.mode, "observe")
    }

    func testEngineSettingsAffectControlTicks() throws {
        let rig = Rig()
        let d = rig.controller()
        var c = d.settings
        c.engine.coolIdleTickS = 2.5
        c.engine.hotLoadedTickS = 1.5
        c.engine.maxSlewRateRPMPerS = 50
        XCTAssertTrue(d.setConfigXPC(try JSONEncoder().encode(c)).success)
        XCTAssertEqual(d.step(), 2.5)
        rig.temp = 80
        XCTAssertTrue(d.activateProfileXPC("performance").success)
        XCTAssertEqual(d.step(), 1.5)
        XCTAssertEqual(rig.commands[0], 2250)
        let current = d.status
        XCTAssertTrue(d.disarmXPC().success)
        XCTAssertEqual(d.status.mode, "observe")
        XCTAssertEqual(d.status.sampleTime, current.sampleTime)
        XCTAssertNotEqual(d.status.sequence, current.sequence)
    }
}

private final class StatusListener: NSObject, NSXPCListenerDelegate {
    let controller: DaemonController
    init(_ controller: DaemonController) { self.controller = controller }
    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection conn: NSXPCConnection) -> Bool {
        conn.exportedInterface = NSXPCInterface(with: VentusXPCProtocol.self)
        conn.exportedObject = VentusXPCServiceImpl(controller: controller)
        conn.resume()
        return true
    }
}

final class DaemonServiceTests: XCTestCase {
    func testReadinessRequiresMatchingPIDVersionAndFreshHealthyStatus() throws {
        let rig = Rig()
        let d = rig.controller()
        func accepts(_ status: TelemetrySnapshot, pid: Int32 = 42) throws -> Bool {
            ServiceCheck.accepts(try JSONEncoder().encode(status), expectedPID: 42, peerPID: pid)
        }
        XCTAssertFalse(try accepts(d.status))
        _ = d.step()
        XCTAssertTrue(try accepts(d.status))
        XCTAssertFalse(try accepts(d.status, pid: 41))
        var old = d.status
        old.sampleTime = Date().addingTimeInterval(-60)
        XCTAssertFalse(try accepts(old))
        old = d.status
        old.mode = "recovery"
        XCTAssertFalse(try accepts(old))
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: d.getStatusXPC()!) as? [String: Any])
        object["version"] = "0.0.0"
        XCTAssertFalse(ServiceCheck.accepts(try JSONSerialization.data(withJSONObject: object), expectedPID: 42, peerPID: 42))

        let listener = NSXPCListener.anonymous()
        let service = StatusListener(d)
        listener.delegate = service
        listener.resume()
        defer { listener.invalidate() }
        withExtendedLifetime(service) {
            XCTAssertTrue(ServiceCheck.run(pid: getpid(), connection: NSXPCConnection(listenerEndpoint: listener.endpoint)))
            XCTAssertFalse(ServiceCheck.run(pid: getpid() + 1, connection: NSXPCConnection(listenerEndpoint: listener.endpoint)))
        }
    }
}
