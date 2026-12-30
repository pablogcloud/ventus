import Foundation
import os

/// Safety state machine that sits above the curve engine.
/// Enforces hard override, observe/armed gating, and watchdogs.
/// Thread-safe: all mutable state protected by internal locks.
public final class SafetySupervisor: Sendable {
    /// Thermal emergency: any sensor ≥95°C or thermal state critical.
    private let thermalThresholdC = 95.0

    private struct State: Sendable {
        var armed: Bool
        var thermalOverride = false
        var lastHeartbeatUptime: TimeInterval?
    }

    private let state: OSAllocatedUnfairLock<State>
    private let logger: @Sendable (String) -> Void

    public init(armed: Bool = false, logger: @escaping @Sendable (String) -> Void = { _ in }) {
        state = OSAllocatedUnfairLock(initialState: State(armed: armed))
        self.logger = logger
    }

    public func setArmed(_ newArmed: Bool) {
        state.withLock { $0.armed = newArmed }
        logger("[SafetySupervisor] Armed mode: \(newArmed)")
    }

    public func canWrite() -> Bool {
        state.withLock { $0.armed && !$0.thermalOverride }
    }

    public func recordHeartbeat(_ now: Date) {
        state.withLock { $0.lastHeartbeatUptime = ControlLoopWatchdog.uptimeSeconds() }
    }

    public func isControlLoopStalled(now: Date, threshold: TimeInterval = 10.0) -> Bool {
        state.withLock {
            guard let last = $0.lastHeartbeatUptime else { return false }
            return ControlLoopWatchdog.uptimeSeconds() - last > threshold
        }
    }

    public func updateThermalOverride(sensors: [SensorGroup: GroupReading], thermalState: ThermalState) {
        _ = thermalDecision(sensors: sensors, thermalState: thermalState)
    }

    public func getSafetyOverrideRPM(maxRPM: Double, sensors: [SensorGroup: GroupReading], thermalState: ThermalState) -> Double {
        thermalDecision(sensors: sensors, thermalState: thermalState) == .forceMax ? maxRPM : 0
    }

    /// Explicit thermal decision. Callers MUST branch on this, never on
    /// "RPM > 0" — a valid fan curve may legitimately end at 0 RPM, which would
    /// alias with "no emergency" and silently disable the override.
    public enum ThermalDecision: Equatable, Sendable {
        case normal
        case forceMax
    }

    /// Evaluates thermal state into an explicit decision (no sentinel value).
    public func thermalDecision(sensors: [SensorGroup: GroupReading], thermalState: ThermalState) -> ThermalDecision {
        let peak = sensors.values.lazy.map(\.max).max() ?? 0
        let emergency = peak >= thermalThresholdC || thermalState == .critical
        let changed = state.withLock { state in
            let previous = state.thermalOverride
            state.thermalOverride = emergency
            return previous != emergency
        }
        if changed {
            logger(emergency ? "[SafetySupervisor] Thermal override, peak \(peak) C" :
                "[SafetySupervisor] Thermal override cleared")
        }
        return emergency ? .forceMax : .normal
    }
}

// MARK: - Watchdog Helper

/// Watchdog: monitors heartbeat to detect stalled control loop.
/// Thread-safe: all state protected by lock.
public final class ControlLoopWatchdog: Sendable {
    private let stallThresholdS: TimeInterval
    /// Seconds on the UPTIME clock, NOT wall clock. CLOCK_UPTIME_RAW is
    /// monotonic and does not advance while the system is asleep — the whole
    /// point here. With wall-clock `Date()`, a 5-minute sleep looked like a
    /// 5-minute control-loop stall the instant the Mac woke, so the watchdog
    /// killed the daemon on EVERY wake (1436 times in one log). launchd
    /// restarted it, and startup forces observe mode, so the user's armed
    /// profile was silently forgotten after every sleep.
    private let lastHeartbeat: OSAllocatedUnfairLock<TimeInterval>

    /// Monotonic seconds since boot, EXCLUDING time spent asleep.
    public static func uptimeSeconds() -> TimeInterval {
        TimeInterval(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1_000_000_000
    }

    public init(stallThresholdS: TimeInterval = 10.0, logger: @escaping (String) -> Void = { _ in }) {
        self.stallThresholdS = stallThresholdS
        lastHeartbeat = OSAllocatedUnfairLock(initialState: Self.uptimeSeconds())
    }

    /// Records a heartbeat from the control loop (no parameter — uses current time).
    public func recordHeartbeat() {
        lastHeartbeat.withLock { $0 = Self.uptimeSeconds() }
    }

    /// Checks if the loop is stalled. `now` is accepted for source
    /// compatibility but ignored: staleness is measured on the sleep-excluding
    /// uptime clock so sleep can never be mistaken for a stall.
    public func isStalled(now: Date) -> Bool {
        secondsSinceHeartbeat(now: now) > stallThresholdS
    }

    /// Returns seconds since last heartbeat (uptime clock, excludes sleep).
    public func secondsSinceHeartbeat(now: Date) -> TimeInterval {
        lastHeartbeat.withLock { Self.uptimeSeconds() - $0 }
    }
}

// MARK: - Self-CPU Watchdog

/// Monitors daemon's own CPU usage via rusage deltas.
/// Trips if sustained >5% over 60 seconds.
/// Thread-safe: all state protected by lock.
public final class SelfCPUWatchdog: Sendable {
    private let cpuThreshold = 0.05
    private let windowS = 60.0
    private let samples = OSAllocatedUnfairLock(initialState: [(timestamp: Date, rusageSecs: Double)]())

    public init(logger: @escaping (String) -> Void = { _ in }) {}

    /// Records a CPU usage sample (accumulated user + system seconds from rusage).
    public func recordSample(_ rusageSecs: Double, at now: Date) {
        samples.withLock { readings in
            readings.append((now, rusageSecs))

            // Keep only samples within the window
            let cutoff = now.addingTimeInterval(-windowS)
            readings.removeAll { $0.timestamp < cutoff }
        }
    }

    /// Checks if the daemon is using >5% CPU sustained over the window.
    public func isHighCPU(now: Date) -> Bool {
        return samples.withLock { readings in
            guard readings.count >= 2 else { return false }

            let oldest = readings.first!
            let newest = readings.last!

            let elapsedS = newest.timestamp.timeIntervalSince(oldest.timestamp)
            guard elapsedS >= windowS * 0.8 else { return false }  // Need most of window

            let cpuUsageS = newest.rusageSecs - oldest.rusageSecs
            let cpuPercent = cpuUsageS / elapsedS
            return cpuPercent > cpuThreshold
        }
    }

    /// Returns the measured CPU percent (for logging/debugging).
    public func measureCPUPercent(now: Date) -> Double {
        return samples.withLock { readings in
            guard readings.count >= 2 else { return 0 }

            let oldest = readings.first!
            let newest = readings.last!

            let elapsedS = newest.timestamp.timeIntervalSince(oldest.timestamp)
            guard elapsedS > 0 else { return 0 }

            let cpuUsageS = newest.rusageSecs - oldest.rusageSecs
            return cpuUsageS / elapsedS
        }
    }
}
