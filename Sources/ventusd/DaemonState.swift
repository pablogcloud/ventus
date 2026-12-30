import Foundation
import VentusCore
import VentusIPC

protocol FanControllerHardware: FanHardware {
    func readFanActual(_ fan: Int) -> Float?
}
extension SMCClient: FanControllerHardware {}

/// The production service and test controller have the same decision and command paths.
struct ControlInputs {
    typealias Sensors = (groups: [SensorGroup: GroupReading], details: [(group: SensorGroup, celsius: Double)])
    var sensors: () -> Sensors
    var power: () -> PowerReader.PowerReading? = { nil }
    var reinitialize: () -> Void = {}
    var thermal: () -> ThermalState = getThermalState
    var uptime: () -> TimeInterval = ControlLoopWatchdog.uptimeSeconds
    var restart: () -> Void = { exit(1) }

    static func live() -> Self {
        let sensors = SensorReader(logger: logMessage)
        let power = PowerReader(logger: logMessage)
        return Self(sensors: sensors.detailedSnapshot, power: power.readPower, reinitialize: {
            sensors.reinitialize()
            power.reinitialize()
        })
    }
}

/// Owned by a single daemon and confined to its control queue after startup.
final class ConfigStore {
    let url: URL
    private var preserveOriginal = false
    static var system: ConfigStore {
        ConfigStore(url: URL(fileURLWithPath: "/Library/Application Support/Ventus/config.json"))
    }

    init(url: URL) { self.url = url }

    func load(fanCount: Int) -> Config {
        do {
            var config = try JSONDecoder().decode(Config.self, from: Data(contentsOf: url))
            // Older schema-1 releases accepted intervals outside the watchdog
            // budget. Migrate only on load. Interactive edits still use validate().
            if config.schemaVersion == 1 {
                let hot = min(5, max(0.25, config.engine.hotLoadedTickS))
                config.engine.hotLoadedTickS = hot
                config.engine.coolIdleTickS = min(5, max(hot, config.engine.coolIdleTickS))
            }
            config.adaptStockProfiles(to: fanCount)
            try config.validate(fanCount: fanCount)
            config.armed = false
            preserveOriginal = false
            return config
        } catch {
            // A later disarm or profile selection can save the fallback settings.
            // Preserve any file we could not load before that first replacement.
            preserveOriginal = true
            logMessage("[Config] Using defaults in observe mode: \(error.localizedDescription)")
            return .defaultConfig(fanCount: fanCount)
        }
    }

    func save(_ config: Config) throws {
        // Arming belongs to this process. Keep the durable copy ready for a
        // release before allowing the first write, even if storage later sleeps.
        var durable = config
        durable.armed = false
        let original: Data?
        do {
            original = try Data(contentsOf: url)
        } catch CocoaError.fileReadNoSuchFile {
            original = nil
        }
        if let data = original,
           let saved = try? JSONDecoder().decode(Config.self, from: data),
           saved == durable { return }
        if preserveOriginal, let original {
            let backup = url.deletingPathExtension().appendingPathExtension("backup-\(UUID().uuidString).json")
            try original.write(to: backup, options: .atomic)
            preserveOriginal = false
            logMessage("[Config] Preserved previous settings in \(backup.lastPathComponent)")
        }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(durable).write(to: url, options: .atomic)
        preserveOriginal = false
    }
}

/// Mutable control state is confined to the control queue. Power and watchdog
/// callbacks use the hardware owner and locked snapshots only.
final class DaemonState {
    let hardware: FanControllerHardware?
    let hardwareOwner: HardwareOwner?
    let inputs: ControlInputs
    let store: ConfigStore
    var config: Config
    var configRevision: UInt64 = 0
    var armed: Bool { config.armed }
    var fanCount: Int { hardwareOwner?.fanCount ?? 0 }
    var fanControlAvailable: Bool { hardwareOwner?.hasControllableFans == true }
    var pendingRestore = false
    var fault: String?
    var saveFault: String?
    var sessionContext: SessionContext?
    var sessionContextAtUptime: TimeInterval?
    let curveEngine = CurveEngine(logger: logMessage)
    let ruleEngine = RuleEngine { logMessage($0) }
    var ruleDamper = RuleTransitionDamper()
    let supervisor = SafetySupervisor { logMessage($0) }
    let heartbeatWatchdog = ControlLoopWatchdog(stallThresholdS: 30, logger: logMessage)
    let cpuWatchdog = SelfCPUWatchdog(logger: logMessage)
    private let start: TimeInterval
    private let instance = UUID()
    private let snapshotLock = NSLock()
    private var published: TelemetrySnapshot
    private var encoded: Data?

    init(hardware: FanControllerHardware?, inputs: ControlInputs, store: ConfigStore) {
        self.hardware = hardware
        self.inputs = inputs
        self.store = store
        start = inputs.uptime()
        let owner = hardware.map { HardwareOwner(hardware: $0, logger: logMessage) }
        hardwareOwner = owner
        if let owner {
            for _ in 0..<2 { owner.refreshFanCount() }
        }
        let count = owner?.fanCount ?? 0
        config = store.load(fanCount: count)
        published = TelemetrySnapshot(
            mode: count > 0 ? "observe" : "monitor", activeProfile: config.pinnedProfile ?? "balanced",
            activeRule: nil, timestamp: Date(), uptime: 0, sensors: [], fans: [], packageWatts: nil,
            explanations: [], version: VentusVersion.current, fanControlAvailable: count > 0
        )
        publishState()
    }

    func getSnapshot() -> TelemetrySnapshot { snapshotLock.withLock { published } }

    func statusData() -> Data? {
        snapshotLock.withLock {
            if let encoded { return encoded }
            encoded = try? JSONEncoder().encode(published)
            return encoded
        }
    }

    private func publish(_ update: (inout TelemetrySnapshot) -> Void) {
        var snap = getSnapshot()
        update(&snap)
        snap.mode = pendingRestore ? "recovery" : !fanControlAvailable ? "monitor" :
            hardwareOwner?.isSuspended == true ? "suspended" : armed ? "armed" : "observe"
        snap.fanControlAvailable = fanControlAvailable
        snap.fault = pendingRestore ? "Fan release unverified. Retrying Apple control." : (fault ?? saveFault)
        snap.instance = instance
        snap.configRevision = configRevision
        snap.sequence = (snap.sequence ?? 0) &+ 1
        snap.timestamp = Date()
        snap.uptime = max(0, inputs.uptime() - start)
        snapshotLock.withLock {
            published = snap
            encoded = nil
        }
    }

    /// Publish control changes immediately without advancing the sensor timestamp.
    func publishState(resolution: RuleEngine.Resolution? = nil, clearReadings: Bool = false) {
        publish { snap in
            if let resolution {
                snap.activeProfile = resolution.profileName
                snap.activeRule = resolution.ruleLabel
            }
            if clearReadings {
                snap.sensors = []
                snap.sensorTemps = []
                snap.sampleTime = nil
                snap.packageWatts = nil
            }
            if !armed || pendingRestore || hardwareOwner?.isSuspended == true || hardwareOwner?.issuedTargets.isEmpty == true {
                snap.explanations = []
                snap.fans = snap.fans.map {
                    .init(fanIndex: $0.fanIndex, actualRPM: clearReadings ? nil : $0.measuredRPM, targetRPM: nil)
                }
            }
        }
    }

    func publishSample(_ sample: ControlInputs.Sensors, power: PowerReader.PowerReading?,
                       actuals: [Int: Double], requests: [CurveEngine.Explanation],
                       resolution: RuleEngine.Resolution, emergency: Bool = false,
                       valid: Bool = true) {
        let issued = armed && !pendingRestore && hardwareOwner?.isSuspended != true ? hardwareOwner?.issuedTargets ?? [:] : [:]
        publish { snap in
            snap.activeProfile = resolution.profileName
            snap.activeRule = resolution.ruleLabel
            snap.sampleTime = valid ? Date() : nil
            snap.sensors = valid ? sample.groups.map {
                .init(groupName: $0.key.rawValue, maxTemp: $0.value.max, meanTemp: $0.value.mean, count: $0.value.count)
            }.sorted { $0.groupName < $1.groupName } : []
            snap.sensorTemps = valid ? sample.details.map { .init(group: $0.group.rawValue, celsius: $0.celsius) } : []
            snap.packageWatts = power?.totalW
            snap.fans = (0..<fanCount).map { fan in
                let requested = requests.first { $0.fan == fan }
                return .init(fanIndex: fan, actualRPM: actuals[fan],
                             targetRPM: issued[fan], requestedRPM: requested?.targetRPM)
            }
            snap.explanations = snap.fans.compactMap { fan in
                guard let target = fan.effectiveRPM else { return nil }
                let request = requests.first { $0.fan == fan.fanIndex }
                let reason = emergency ? "safety_override" : request?.winner ?? "holding"
                return .init(fan: fan.fanIndex, targetRPM: target, winner: reason)
            }
        }
    }

    func setArmed(_ armed: Bool) {
        config.armed = armed
        supervisor.setArmed(armed)
    }

    @discardableResult
    func restoreAuto(deadline: TimeInterval = 3) -> Bool {
        guard let owner = hardwareOwner else { return false }
        let result = owner.submit(.restore, deadline: deadline)
        if result == .ok || (result == .noHardware && owner.isVerifiedFanless) { return true }
        logMessage("[DaemonState] Restore failed: \(result)")
        return false
    }

    @discardableResult
    func emergencyRestore(deadline: TimeInterval = 2) -> Bool {
        guard let owner = hardwareOwner else { return false }
        let result = owner.submit(.emergencyRestore, deadline: deadline)
        logMessage("[DaemonState] Emergency restore: \(result)")
        return result == .ok || (result == .noHardware && owner.isVerifiedFanless)
    }
}
