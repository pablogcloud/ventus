import Foundation
@preconcurrency import VentusCore
import VentusIPC
import IOKit
import IOKit.pwr_mgt
import os.log

// From <IOKit/IOMessage.h> — not surfaced by the Swift IOKit module. Stable
// ABI values (iokit_common_msg(0x2xx/0x3xx)).
private let kVentusMessageCanSystemSleep: UInt32 = 0xE000_0270
private let kVentusMessageSystemWillSleep: UInt32 = 0xE000_0280
private let kVentusMessageSystemHasPoweredOn: UInt32 = 0xE000_0300

// MARK: - Global Logger

let logger = os.Logger(subsystem: "com.formm.ventus", category: "daemon")

func logMessage(_ message: String) {
    logger.log("\(message, privacy: .public)")
    if isatty(STDERR_FILENO) == 1 || CommandLine.arguments.count > 1 {
        fputs(message + "\n", stderr)
    }
}

// MARK: - Main Control Loop

final class DaemonController {
    private let state: DaemonState
    private let dryRun: Bool
    // .userInitiated, not .utility: under a saturating workload (a full Swift
    // build, a render, a game) a utility-QoS queue can be starved for tens of
    // seconds. That looked like a control-loop hang, so the watchdog killed the
    // daemon — losing the user's armed profile precisely when a fan controller
    // matters most. The loop is a sub-1%-CPU tick; the higher band costs
    // nothing and keeps it scheduled promptly under load.
    private let serialQueue = DispatchQueue(label: "com.formm.ventus.control-loop", qos: .userInitiated)
    private var controlLoopTimer: DispatchSourceTimer?
    private var previousControlTick: TimeInterval?
    private let watchdogQueue = DispatchQueue(label: "com.formm.ventus.watchdog", qos: .userInitiated)
    private var nextRestoreAt: TimeInterval = 0
    private var restoreFailures = 0
    private var nextSaveCheck: TimeInterval?
    private var saveRetryDelay: TimeInterval = 1
    private var appleAutoVerified = false
    private var wakeTicket: UInt64?
    private var lastPower: PowerReader.PowerReading?
    private var lastSensors: [SensorGroup: GroupReading] = [:]
    private static let maxRestoreFailures = 5
    /// Audit H3: frozen-sensor detection. Real sensors jitter every tick; a
    /// bit-identical full snapshot for this many consecutive armed ticks means
    /// the sensor pipeline is frozen and curves are flying blind.
    private var lastSensorSignature: [Double] = []
    private var frozenSensorTicks = 0
    /// Consecutive ticks with all critical sensor groups absent. A stale HID
    /// client (post-sleep, or a missed wake) reads empty for a beat after
    /// rebuild, so we reinit once, tolerate a short warm-up grace, and only
    /// treat it as a real failure (restore + disarm) once absence is SUSTAINED
    /// — never disarm armed mode on a single transient empty read.
    private var criticalAbsentTicks = 0
    private static let sensorFailureGraceTicks = 4   // ~ up to a few seconds
    private static let maxFrozenSensorTicks = 30
    // NSXPCListener.delegate is weak — both MUST be retained here or every
    // incoming connection is silently rejected after setupXPCServer() returns.
    private var xpcListener: NSXPCListener?
    private var xpcDelegate: VentusXPCServerDelegate?

    // CRITICAL: Retain signal sources and replace their default handlers (FIX #2)
    private var sigTermSource: DispatchSourceSignal?
    private var sigIntSource: DispatchSourceSignal?
    // Signals run on their OWN queue, never serialQueue — a stalled control loop
    // must not block SIGTERM cleanup.
    private let signalQueue = DispatchQueue(label: "com.formm.ventus.signals")

    // Audit H7: sleep/wake power management.
    private var powerConnection: io_connect_t = 0
    private var powerNotifier: IONotificationPortRef?
    private var powerNotifierObject: io_object_t = 0
    private let powerQueue = DispatchQueue(label: "com.formm.ventus.power")

    // Hardware ownership now lives entirely in state.hardwareOwner: it holds the
    // emergency latch and serializes all SMC writes on its own queue, so the
    // control loop, watchdog, and signal handler coordinate through submit() with
    // a deadline and never share a lock held across blocking I/O.

    convenience init(dryRun: Bool = false) throws {
        self.init(hardware: SMCClient(logger: logMessage), inputs: .live(), store: .system, dryRun: dryRun)
    }

    init(hardware: FanControllerHardware?, inputs: ControlInputs, store: ConfigStore, dryRun: Bool = false) {
        self.dryRun = dryRun
        state = DaemonState(hardware: hardware, inputs: inputs, store: store)
    }

    /// Run before opening the listener. A previous process could have left a
    /// forced target even if the first fan-count reading was unavailable.
    func restoreAtStartup() {
        guard !dryRun else { return }
        guard state.hardwareOwner != nil else {
            state.fault = "Fan interface unavailable"
            state.publishState()
            return
        }
        state.pendingRestore = true
        for _ in 0..<3 where state.pendingRestore { retryRestore() }
        state.publishState()
    }

    func run() {
        logMessage("[DaemonController] run() called, dryRun: \(dryRun)")
        if dryRun {
            runDryRun()
        } else {
            runDaemon()
        }
    }

    private func runDaemon() {
        logMessage("[Daemon] Starting in normal mode")

        // Register signal handlers
        setupSignalHandlers()

        restoreAtStartup()

        // Register for sleep/wake before driving fans.
        setupPowerNotifications()

        // Start the control loop
        startControlLoop()

        // Start watchdog on independent queue
        startWatchdog()

        // Block on RunLoop/dispatchMain
        dispatchMain()
    }

    // MARK: - XPC Server Setup

    private func setupXPCServer() {
        logMessage("[XPC] Setting up NSXPCListener for com.formm.ventus.daemon")

        let listener = NSXPCListener(machServiceName: "com.formm.ventus.daemon")
        let delegate = VentusXPCServerDelegate(controller: self)
        listener.delegate = delegate
        xpcListener = listener
        xpcDelegate = delegate
        listener.resume()

        logMessage("[XPC] Listener activated on com.formm.ventus.daemon")
    }

    // MARK: - Control Loop

    private func startControlLoop() {
        setupXPCServer()

        serialQueue.async { [weak self] in
            self?.runControlLoop()
        }
    }

    private func runControlLoop() {
        logMessage("[ControlLoop] Starting on serial queue")
        scheduleNextControlTick(1.0)
    }

    private func scheduleNextControlTick(_ tickS: Double) {
        let timer = DispatchSource.makeTimerSource(queue: serialQueue)
        self.controlLoopTimer = timer

        timer.setEventHandler { [weak self] in
            guard let self = self else { return }
            let newTickS = self.controlLoopStep()
            self.scheduleNextControlTick(newTickS)
        }

        let deadline = DispatchTime.now() + .milliseconds(Int(tickS * 1000))
        timer.schedule(deadline: deadline)
        timer.resume()
    }

    /// A synchronous step used by the timer and the isolated controller tests.
    func step() -> Double { serialQueue.sync { controlLoopStep() } }

    private func controlLoopStep() -> Double {
        let now = Date()
        let uptime = state.inputs.uptime()
        let controlInterval = previousControlTick.flatMap { uptime > $0 ? uptime - $0 : nil }
        previousControlTick = uptime
        state.heartbeatWatchdog.recordHeartbeat()
        let usage = getrusage()
        let cpuSeconds = Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec)
            + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1e6
        state.cpuWatchdog.recordSample(cpuSeconds, at: Date(timeIntervalSinceReferenceDate: uptime))

        if state.pendingRestore && uptime >= nextRestoreAt { retryRestore() }
        if state.hardwareOwner?.isSuspended == true && wakeTicket == nil {
            state.publishState(clearReadings: true)
            return 1
        }

        if let due = nextSaveCheck, uptime >= due { checkReleasedSettings() }

        var generation = state.hardwareOwner?.controlGeneration
        let sample = state.inputs.sensors()
        let sensors = sample.groups
        let power = state.inputs.power()
        lastPower = power
        lastSensors = sensors
        let thermal = state.inputs.thermal()
        let emergency = state.supervisor.thermalDecision(sensors: sensors, thermalState: thermal) == .forceMax
        let missing = sensors[.cpuPerf] == nil && sensors[.gpu] == nil && sensors[.soc] == nil
        let resolution = resolveProfile(power: power, sensors: sensors, now: now, settling: true)
        let count = state.fanCount
        var actuals: [Int: Double] = [:]
        for fan in 0..<count {
            if let rpm = state.hardware?.readFanActual(fan), rpm.isFinite, rpm >= 0 {
                actuals[fan] = Double(rpm)
            }
        }
        var requests: [CurveEngine.Explanation] = []
        var fresh = !missing
        defer {
            state.publishSample(sample, power: power, actuals: actuals, requests: requests,
                                resolution: resolution, emergency: emergency, valid: fresh)
        }

        criticalAbsentTicks = missing ? criticalAbsentTicks + 1 : 0
        if missing && (criticalAbsentTicks == 1 || criticalAbsentTicks.isMultiple(of: 10)) {
            state.inputs.reinitialize()
        }
        let signature = sample.details.map(\.celsius)
        if !missing, signature == lastSensorSignature, !signature.isEmpty {
            frozenSensorTicks += 1
        } else {
            lastSensorSignature = signature
            frozenSensorTicks = 0
        }
        let frozen = frozenSensorTicks >= Self.maxFrozenSensorTicks
        fresh = !missing && !frozen
        if fresh, let ticket = wakeTicket {
            state.hardwareOwner?.resumeControl(after: ticket)
            generation = state.hardwareOwner?.controlGeneration
            wakeTicket = nil
        }
        if state.hardwareOwner == nil {
            state.fault = "Fan interface unavailable"
        } else if !state.pendingRestore {
            state.fault = missing ? "Temperature readings unavailable" : frozen ? "Temperature readings stopped changing" : nil
        }
        // Independent OS thermal pressure and remaining hot sensors must still win
        // during the missing-temperature grace interval and with a curve-less profile.
        if emergency && state.armed && (!frozen || thermal == .critical) {
            submit(.forceMaxAll, generation: generation)
            return state.config.engine.hotLoadedTickS
        }
        if !fresh {
            if state.armed && (frozen || criticalAbsentTicks >= Self.sensorFailureGraceTicks) {
                _ = releaseControl(reason: state.fault)
            }
            return missing && criticalAbsentTicks < Self.sensorFailureGraceTicks ? 1 : state.config.engine.coolIdleTickS
        }
        guard let profile = state.config.profiles[resolution.profileName] else {
            if state.armed { _ = releaseControl(reason: "Selected profile is missing") }
            return 1
        }

        // Apple auto still has speed telemetry. Only release on a transition
        // (including the end of a thermal override), not every control tick.
        if profile.curves.isEmpty {
            if state.armed, !appleAutoVerified {
                if state.restoreAuto() {
                    appleAutoVerified = true
                } else {
                    _ = releaseControl(reason: "Apple control could not be verified", alreadyFailed: true)
                }
            }
            return state.config.engine.coolIdleTickS
        }
        guard count > 0 else { return state.config.engine.coolIdleTickS }
        guard actuals.count == count, Set(profile.curves.keys) == Set(0..<count) else {
            let reason = actuals.count != count ? "Fan speed feedback unavailable" : "Fan configuration changed"
            if state.armed { _ = releaseControl(reason: reason) }
            state.fault = reason
            return 1
        }
        var maximums: [Int: Double] = [:]
        if thermal == .serious {
            for fan in 0..<count {
                guard let limit = state.hardware?.fanMax(fan), limit.isFinite, limit > 0 else {
                    if state.armed { _ = releaseControl(reason: "Cannot determine fan limit") }
                    return 1
                }
                maximums[fan] = limit
            }
        }
        requests = state.curveEngine.compute(
            sensors: sensors, profile: profile, actualRPMs: actuals,
            now: Date(timeIntervalSinceReferenceDate: uptime), thermalState: thermal,
            packageWatts: power?.totalW, fanMaximums: maximums, parameters: state.config.engine,
            controlInterval: controlInterval
        )
        if state.armed {
            submit(.apply(requests.map { .init(fan: $0.fan, rpm: $0.targetRPM) }), generation: generation)
        }
        return state.curveEngine.suggestedTickS
    }

    private func submit(_ command: HardwareOwner.Command, generation: UInt64?) {
        guard let owner = state.hardwareOwner, !state.pendingRestore else { return }
        appleAutoVerified = false
        let result = owner.submit(command, deadline: 1, sampledGeneration: generation)
        switch result {
        case .ok, .suspended:
            return
        case .refusedLatched, .noHardware:
            _ = releaseControl(reason: "Fan control is unavailable")
        case .failed, .timedOut:
            // The owner already attempted bounded confirmation. Never wait for
            // another tick with a zero or stale forced target.
            logMessage("[ControlLoop] Unverified command \(result). Releasing all fans.")
            let reason: String
            if case .forceMaxAll = command { reason = "Maximum fan speed could not be confirmed" }
            else { reason = "Fan target could not be confirmed" }
            releaseControl(reason: reason)
        }
    }

    private func emergencyStop() {
        state.setArmed(false)
        state.pendingRestore = !state.emergencyRestore()
        state.fault = "Emergency stop. Restarting service."
        state.publishState(clearReadings: true)
        state.inputs.restart()
    }

    private func retryRestore() {
        if state.restoreAuto() {
            state.pendingRestore = false
            let old = state.config.profiles
            state.config.adaptStockProfiles(to: state.fanCount)
            if old != state.config.profiles { state.configRevision &+= 1 }
            restoreFailures = 0
            appleAutoVerified = true
            state.fault = nil
            state.publishState()
            return
        }
        restoreFailures += 1
        if state.fanControlAvailable && restoreFailures >= Self.maxRestoreFailures {
            emergencyStop()
        } else if !state.fanControlAvailable {
            // Unknown hardware is not a verified release. Bound probing without
            // forcing a launchd restart loop on an unavailable SMC.
            nextRestoreAt = state.inputs.uptime() + min(60, pow(2, Double(min(restoreFailures, 6))))
        }
    }

    @discardableResult
    private func releaseControl(reason: String? = nil, alreadyFailed: Bool = false) -> XPCResult {
        // Stopping control must always take precedence over a storage failure.
        state.setArmed(false)
        state.pendingRestore = true
        state.fault = reason
        state.configRevision &+= 1
        state.publishState()
        nextRestoreAt = 0
        if !alreadyFailed { retryRestore() }
        state.fault = reason
        if state.hardwareOwner?.isSuspended == true {
            // Arming already persisted the released configuration. DarkWake
            // can reject file operations, so verify the copy on the wake tick.
            nextSaveCheck = 0
        } else {
            checkReleasedSettings()
        }
        state.publishState()
        if state.pendingRestore { return .error("Fan release unverified. Retrying Apple control.") }
        if let error = state.saveFault { return .error(error) }
        return .ok()
    }

    /// Only the control queue owns this retry. Never retain a snapshot that
    /// could overwrite a later profile selection, curve edit or rule change.
    private func saveSettings(_ config: Config) throws {
        try state.store.save(config)
        nextSaveCheck = nil
        saveRetryDelay = 1
        state.saveFault = nil
    }

    private func checkReleasedSettings() {
        do {
            try saveSettings(state.config)
        } catch {
            let cause = error as NSError
            logMessage("[Config] Release save failed (\(cause.domain) \(cause.code)). Retrying in \(saveRetryDelay)s.")
            state.saveFault = "Fans released. Settings could not be saved. Retrying."
            nextSaveCheck = state.inputs.uptime() + saveRetryDelay
            saveRetryDelay = min(60, saveRetryDelay * 2)
        }
    }

    // MARK: - Watchdog Thread

    private func startWatchdog() {
        watchdogQueue.async { [weak self] in
            self?.runWatchdog()
        }
    }

    /// Staleness at which the watchdog hands fans back to Apple auto WITHOUT
    /// killing the daemon. Well under the stall threshold so thermal protection
    /// never depends on a 30s hang timer.
    private static let earlyRestoreS: TimeInterval = 8

    private func runWatchdog() {
        logMessage("[Watchdog] Starting independent watchdog thread")
        var earlyRestoreDone = false

        while true {
            Thread.sleep(forTimeInterval: 0.5)

            let now = Date()

            // Check control loop heartbeat. emergencyRestore is deadline-bounded
            // via the owner; whether or not it verifies in time, we ALWAYS exit —
            // death drops our forced-mode claim and launchd restarts us into the
            // startup restore. That die-and-restart is the always-available backstop.
            // Tiered response. The 95C thermal override lives INSIDE the control
            // loop, so a hung loop means no override — waiting the full stall
            // threshold before acting would leave fans pinned at a stale target
            // with no thermal protection. So:
            //   >= earlyRestoreS: hand the fans back to Apple auto immediately.
            //     Apple's own controller is thermally safe, this is reversible
            //     (the loop re-forces on its next tick), and it does NOT kill the
            //     daemon — so mere CPU starvation costs a brief handover instead
            //     of a self-kill loop that forgets the user's profile.
            //   >= stall threshold: genuine hang — emergency restore + exit so
            //     launchd restarts us into the startup restore.
            let stallTime = state.heartbeatWatchdog.secondsSinceHeartbeat(now: now)
            if stallTime >= Self.earlyRestoreS, state.getSnapshot().mode == "armed", !earlyRestoreDone {
                earlyRestoreDone = true
                logMessage("[Watchdog] Control loop stale \(String(format: "%.1f", stallTime))s — releasing fans to Apple auto (no exit)")
                let released = state.restoreAuto(deadline: 2)
                serialQueue.async { [weak self] in
                    guard let self else { return }
                    if !released { self.releaseControl(reason: "Watchdog handoff failed", alreadyFailed: true) }
                    self.state.publishState()
                }
            }
            if stallTime < Self.earlyRestoreS {
                earlyRestoreDone = false   // loop is healthy again
            }
            if state.heartbeatWatchdog.isStalled(now: now) {
                logMessage("[Watchdog] Control loop stalled \(String(format: "%.1f", stallTime))s — emergency restore + exit")
                state.emergencyRestore()
                exit(1)
            }

            // Check self-CPU usage
            if state.cpuWatchdog.isHighCPU(now: now) {
                let cpuPercent = state.cpuWatchdog.measureCPUPercent(now: now)
                logMessage("[Watchdog] Self-CPU high (\(String(format: "%.1f", cpuPercent * 100))%) — emergency restore + exit")
                state.emergencyRestore()
                exit(1)
            }
        }
    }

    // MARK: - Power and signals

    /// Audit H7: register for system sleep/wake. On will-sleep we restore fans
    /// to Apple auto and release the power assertion — never hold a forced
    /// target through an uncontrolled sleep where the control loop is frozen.
    /// The in-memory `armed` flag is preserved, so on wake the control loop's
    /// next tick re-establishes forced control automatically. SMC forced-fan
    /// state across sleep on Apple Silicon is undocumented; restoring first is
    /// the safe assumption either way.
    private func setupPowerNotifications() {
        var notifier: IONotificationPortRef?
        var notifierObject: io_object_t = 0
        let context = Unmanaged.passUnretained(self).toOpaque()
        let connection = IORegisterForSystemPower(context, &notifier, { refcon, _, messageType, argument in
            guard let refcon else { return }
            let controller = Unmanaged<DaemonController>.fromOpaque(refcon).takeUnretainedValue()
            controller.handlePowerMessage(type: messageType, argument: argument)
        }, &notifierObject)

        guard connection != MACH_PORT_NULL, let notifier else {
            logMessage("[Power] IORegisterForSystemPower failed — sleep/wake handling inactive")
            return
        }
        self.powerConnection = connection
        self.powerNotifier = notifier
        self.powerNotifierObject = notifierObject
        IONotificationPortSetDispatchQueue(notifier, powerQueue)
        logMessage("[Power] Registered for sleep/wake notifications")
    }

    /// Called on the independent power queue, including during a stalled tick.
    func prepareForSleep() {
        guard let owner = state.hardwareOwner else { return }
        owner.suspendControl()
        let released = state.restoreAuto(deadline: 2)
        serialQueue.async { [weak self] in
            guard let self else { return }
            self.wakeTicket = nil
            self.appleAutoVerified = released
            if !released {
                self.releaseControl(reason: "Sleep handoff unverified", alreadyFailed: true)
            }
            self.state.publishState(clearReadings: true)
        }
    }

    func prepareForWake() {
        let ticket = state.hardwareOwner?.suspensionID
        serialQueue.async { [weak self] in
            guard let self else { return }
            self.state.sessionContext = nil
            self.state.sessionContextAtUptime = nil
            self.lastPower = nil
            self.lastSensors = [:]
            self.state.inputs.reinitialize()
            self.state.curveEngine.reset()
            self.lastSensorSignature = []
            self.frozenSensorTicks = 0
            self.criticalAbsentTicks = 0
            self.wakeTicket = ticket
            if self.nextSaveCheck != nil { self.nextSaveCheck = 0 }
            // A new heartbeat requires a real tick. Stay suspended until a
            // freshly sampled set of critical readings is available.
        }
    }

    private func handlePowerMessage(type: UInt32, argument: UnsafeMutableRawPointer?) {
        switch type {
        case kVentusMessageSystemWillSleep:
            prepareForSleep()
            IOAllowPowerChange(powerConnection, Int(bitPattern: argument))
        case kVentusMessageCanSystemSleep:
            IOAllowPowerChange(powerConnection, Int(bitPattern: argument))
        case kVentusMessageSystemHasPoweredOn:
            prepareForWake()
        default:
            break
        }
    }

    private func setupSignalHandlers() {
        // Signal sources live on signalQueue (NOT serialQueue): a stalled control
        // loop must never delay SIGTERM cleanup. Replace the minimal init-time
        // handlers with ignored dispositions before activating dispatch sources.
        signal(SIGTERM, SIG_IGN)
        signal(SIGINT, SIG_IGN)

        let sigTermSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: signalQueue)
        let sigIntSource = DispatchSource.makeSignalSource(signal: SIGINT, queue: signalQueue)
        sigTermSource.setEventHandler { [weak self] in self?.handleSignal() }
        sigIntSource.setEventHandler { [weak self] in self?.handleSignal() }
        sigTermSource.resume()
        sigIntSource.resume()

        // Retain sources as properties so they are not freed.
        self.sigTermSource = sigTermSource
        self.sigIntSource = sigIntSource
    }

    private func handleSignal() {
        logMessage("[Signal] Caught SIGTERM/SIGINT — emergency restore + exit")
        state.emergencyRestore()
        exit(0)
    }

    // MARK: - XPC Methods

    func getStatusXPC() -> Data? { state.statusData() }

    func getConfigXPC() -> Data? {
        serialQueue.sync { try? JSONEncoder().encode(state.config) }
    }

    /// Validate and persist the exact settings before publishing a successful
    /// change. A settings write never changes the live arm flag by accident.
    private func commit(_ config: Config) -> XPCResult {
        do {
            try config.validate(fanCount: state.fanCount)
            if config != state.config || nextSaveCheck != nil { try saveSettings(config) }
        } catch {
            return .error("Cannot save settings: \(error)")
        }
        let wasArmed = state.armed
        let previous = state.config
        state.config = config
        if wasArmed != config.armed { state.setArmed(config.armed) }
        if previous != config { state.configRevision &+= 1 }
        if previous.pinnedProfile != config.pinnedProfile || previous.rules != config.rules ||
            state.ruleDamper.current.map({ config.profiles[$0.profileName] == nil }) == true {
            state.ruleDamper = RuleTransitionDamper()
        }
        let resolution = resolveProfile(power: lastPower, sensors: lastSensors, now: Date(), settling: true)
        state.publishState(resolution: resolution)
        return .ok()
    }

    func setConfigXPC(_ data: Data) -> XPCResult {
        guard var next = try? JSONDecoder().decode(Config.self, from: data) else { return .error("Invalid settings") }
        return serialQueue.sync {
            next.armed = state.armed
            return commit(next)
        }
    }

    func setCurvesXPC(_ data: Data) -> XPCResult {
        guard let changes = try? JSONDecoder().decode([CurveChange].self, from: data),
              !changes.isEmpty else { return .error("No valid curve changes") }
        return serialQueue.sync {
            var next = state.config
            for change in changes {
                guard next.profiles[change.profile]?.curves[change.fan] == change.expected else {
                    return .error("This curve changed elsewhere. Reload it before applying.")
                }
                next.profiles[change.profile]?.curves[change.fan] = change.replacement
            }
            return commit(next)
        }
    }

    func setProfileXPC(_ profileName: String) -> XPCResult {
        serialQueue.sync {
            var next = state.config
            next.pinnedProfile = profileName
            return commit(next)
        }
    }

    func setAutoProfileXPC() -> XPCResult {
        serialQueue.sync {
            var next = state.config
            next.pinnedProfile = nil
            return commit(next)
        }
    }

    func setRulesXPC(_ rulesData: Data) -> XPCResult {
        guard let rules = try? JSONDecoder().decode(RulesConfig.self, from: rulesData) else {
            return .error("Malformed rules")
        }
        return serialQueue.sync {
            var next = state.config
            next.rules = rules
            return commit(next)
        }
    }

    func setSessionContextXPC(_ contextData: Data) -> XPCResult {
        guard let context = try? JSONDecoder().decode(SessionContext.self, from: contextData) else {
            return .error("Malformed session context")
        }
        return serialQueue.sync {
            state.sessionContext = context
            state.sessionContextAtUptime = state.inputs.uptime()
            return .ok()
        }
    }

    func armXPC() -> XPCResult { serialQueue.sync { arm(profileName: nil) } }

    func activateProfileXPC(_ profileName: String) -> XPCResult {
        serialQueue.sync { arm(profileName: profileName) }
    }

    private func arm(profileName: String?) -> XPCResult {
        guard !dryRun, state.fanControlAvailable, let owner = state.hardwareOwner else {
            return .error("This Mac is in monitor-only mode.")
        }
        guard !owner.isLatched, !owner.isSuspended, !state.pendingRestore else {
            return .error("Cannot arm until the service confirms fan control is available.")
        }
        guard criticalAbsentTicks < Self.sensorFailureGraceTicks, frozenSensorTicks < Self.maxFrozenSensorTicks else {
            return .error("Waiting for fresh sensor readings.")
        }
        var next = state.config
        if let profileName {
            guard let profile = next.profiles[profileName], !profile.curves.isEmpty else {
                return .error("Select a control profile.")
            }
            next.pinnedProfile = profileName
        }
        next.armed = true
        return commit(next)
    }

    func disarmXPC() -> XPCResult {
        serialQueue.sync { releaseControl() }
    }

    func setAppleAutoXPC() -> XPCResult { disarmXPC() }

    /// Decides which profile should be running, and why. Called on
    /// `serialQueue` from both the live control step and the dry run so the two
    /// can never disagree.
    /// - Parameter settling: true only for the live control loop. The dry run
    ///   must observe the current decision without advancing the damper, or a
    ///   preview would consume the dwell the real loop is waiting on.
    private func resolveProfile(
        power: PowerReader.PowerReading?,
        sensors: [SensorGroup: GroupReading],
        now: Date,
        settling: Bool
    ) -> RuleEngine.Resolution {
        let uptime = state.inputs.uptime()
        let age = state.sessionContextAtUptime.map { uptime - $0 }
        let proposed = state.ruleEngine.resolve(
            config: state.config,
            session: state.sessionContext,
            sessionAgeS: age,
            gpuWatts: power?.gpuW,
            now: now
        )
        guard settling else { return state.ruleDamper.current ?? proposed }

        // How much more (or less) cooling the proposed profile asks for right
        // now, so an up-shift can skip the dwell.
        var coolingDelta: Double?
        if let applied = state.ruleDamper.current,
           let from = state.config.profiles[applied.profileName],
           let to = state.config.profiles[proposed.profileName],
           let hottest = sensors.values.map(\.max).max() {
            coolingDelta = to.peakRPM(atTemp: hottest) - from.peakRPM(atTemp: hottest)
        }
        return state.ruleDamper.settle(
            proposed, nowUptime: uptime, coolingDelta: coolingDelta
        )
    }

    private func runDryRun() {
        logMessage("[DryRun] Starting foreground observe mode")
        print("Ventus Daemon v\(VentusVersion.current) (--dry-run mode)")
        print("Press Ctrl-C to exit\n")
        fflush(stdout)

        for tickCount in 0 ..< 8 {
            let telemetry = dryRunControlStep()

            let sensorLine = telemetry.sensors.isEmpty
                ? "(no sensors)"
                : telemetry.sensors.map { "\($0.groupName):\(String(format: "%.0f", $0.maxTemp))°C" }.joined(separator: " ")
            let fanLine = telemetry.fans.isEmpty
                ? "(no fans)"
                : telemetry.fans.map { fan in
                    let observed = fan.measuredRPM.map { String(Int($0)) } ?? "--"
                    let preview = fan.requestedRPM.map { String(Int($0)) } ?? "--"
                    return "F\(fan.fanIndex):\(observed) (preview \(preview))"
                }.joined(separator: " ")
            let wattLine = telemetry.packageWatts.map { String(format: "%.0fW", $0) } ?? "N/A"

            print("[\(String(format: "%04d", tickCount))] Sensors: \(sensorLine) | Fans: \(fanLine) | Power: \(wattLine) | Mode: \(telemetry.mode)")
            fflush(stdout)

            Thread.sleep(forTimeInterval: 1.0)
        }

        logMessage("[DryRun] 8 ticks complete, exiting")
    }

    private func dryRunControlStep() -> TelemetrySnapshot {
        precondition(dryRun && !state.armed)
        _ = controlLoopStep()
        return state.getSnapshot()
    }
}

// MARK: - Thermal State

func getThermalState() -> ThermalState {
    let processInfo = ProcessInfo.processInfo
    switch processInfo.thermalState {
    case .nominal:
        return .nominal
    case .fair:
        return .fair
    case .serious:
        return .serious
    case .critical:
        return .critical
    @unknown default:
        return .nominal
    }
}

func getrusage() -> rusage {
    var ru = rusage()
    Darwin.getrusage(RUSAGE_SELF, &ru)
    return ru
}

// MARK: - XPC Server Delegate

class VentusXPCServerDelegate: NSObject, NSXPCListenerDelegate {
    let controller: DaemonController

    init(controller: DaemonController) {
        self.controller = controller
    }

    /// Authorized iff the peer is root, its effective gid is the admin group, or
    /// its user is a member of the admin group. Fails closed on lookup failure.
    static func peerIsAuthorized(uid: uid_t, gid: gid_t) -> Bool {
        if uid == 0 { return true }
        guard let adminGroup = getgrnam("admin") else { return false }
        let adminGID = adminGroup.pointee.gr_gid
        if gid == adminGID { return true }
        // Check explicit membership list (gr_mem) for the peer's user name.
        guard let pw = getpwuid(uid), let namePtr = pw.pointee.pw_name else { return false }
        let peerName = String(cString: namePtr)
        var memPtr = adminGroup.pointee.gr_mem
        while let entry = memPtr?.pointee {
            if String(cString: entry) == peerName { return true }
            memPtr = memPtr?.advanced(by: 1)
        }
        // Also honor the user's primary gid being admin.
        return pw.pointee.pw_gid == adminGID
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection newConnection: NSXPCConnection) -> Bool {
        logMessage("[XPC] New connection attempt")

        // Authorize the CONNECTING PEER, not the daemon. effectiveUserIdentifier
        // is the peer's euid as seen by the kernel; getuid() here would be the
        // daemon's own (root) and authorize everyone.
        let peerUID = newConnection.effectiveUserIdentifier
        let peerGID = newConnection.effectiveGroupIdentifier
        if !Self.peerIsAuthorized(uid: peerUID, gid: peerGID) {
            logMessage("[XPC] REJECTED connection from uid=\(peerUID) gid=\(peerGID) (not root/admin)")
            return false
        }
        logMessage("[XPC] ACCEPTED connection from uid=\(peerUID)")

        let exportedObject = VentusXPCServiceImpl(controller: controller)
        newConnection.exportedInterface = NSXPCInterface(with: VentusXPCProtocol.self)
        newConnection.exportedObject = exportedObject

        newConnection.resume()
        return true
    }
}

// MARK: - XPC Service Implementation

final class VentusXPCServiceImpl: NSObject, VentusXPCProtocol {
    private let controller: DaemonController

    init(controller: DaemonController) {
        self.controller = controller
    }

    // Keep the connection's delivery order. The controller serializes mutations
    // across clients. A status read only takes the snapshot lock.
    func getStatus(reply: @escaping (Data) -> Void) {
        reply(controller.getStatusXPC() ?? Data())
    }

    func getConfig(reply: @escaping (Data) -> Void) {
        reply(controller.getConfigXPC() ?? Data())
    }

    private func encode(_ result: XPCResult) -> Data {
        (try? JSONEncoder().encode(result)) ?? Data()
    }

    func activateProfile(_ value: String, reply: @escaping (Data) -> Void) {
        reply(encode(controller.activateProfileXPC(value)))
    }

    func setCurves(_ value: Data, reply: @escaping (Data) -> Void) {
        reply(encode(controller.setCurvesXPC(value)))
    }

    func setConfig(_ value: Data, reply: @escaping (Data) -> Void) {
        reply(encode(controller.setConfigXPC(value)))
    }

    func setProfile(_ value: String, reply: @escaping (Data) -> Void) {
        reply(encode(controller.setProfileXPC(value)))
    }

    func setAutoProfile(reply: @escaping (Data) -> Void) {
        reply(encode(controller.setAutoProfileXPC()))
    }

    func setRules(_ value: Data, reply: @escaping (Data) -> Void) {
        reply(encode(controller.setRulesXPC(value)))
    }

    func setSessionContext(_ value: Data, reply: @escaping (Data) -> Void) {
        reply(encode(controller.setSessionContextXPC(value)))
    }

    func arm(reply: @escaping (Data) -> Void) {
        reply(encode(controller.armXPC()))
    }

    func disarm(reply: @escaping (Data) -> Void) {
        reply(encode(controller.disarmXPC()))
    }

    func setAppleAuto(reply: @escaping (Data) -> Void) {
        reply(encode(controller.setAppleAutoXPC()))
    }
}
