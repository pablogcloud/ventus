import Foundation

/// Minimal fan-hardware surface the HardwareOwner drives. SMCClient conforms via
/// an adapter; tests inject a fake to exercise failure/hang/unreadable paths.
public protocol FanHardware: AnyObject {
    /// Number of fans reported by hardware (0 if unreadable).
    func fanCount() -> Int
    /// A missing count is different from a successfully read zero.
    func readableFanCount() -> Int?
    /// Synchronous adapters confirm the applied target. Asynchronous devices
    /// return the encoded target and implement FanTargetFeedback for readback.
    func forceReporting(_ fan: Int, rpm: Double) -> Double?
    /// A fan's hardware maximum RPM (nil if unreadable).
    func fanMax(_ fan: Int) -> Double?
    /// A fan's current mode: 0 = auto, 1 = forced (nil if unreadable).
    func readMode(_ fan: Int) -> UInt8?
    /// Sets target then forces mode — mode is forced ONLY if the target write
    /// succeeded. Returns overall success.
    @discardableResult func force(_ fan: Int, rpm: Double) -> Bool
    /// Returns a fan to auto (mode 0). Returns success.
    @discardableResult func toAuto(_ fan: Int) -> Bool
}

/// A controller with asynchronous target registers. The result of forceReporting
/// is the encoded command to confirm, not evidence that the register changed.
public protocol FanTargetFeedback: FanHardware {
    func readFanTarget(_ fan: Int) -> Float?
    @discardableResult func setFanTarget(_ fan: Int, rpm: Float) -> Bool
}

public extension FanHardware {
    func readableFanCount() -> Int? {
        let count = fanCount()
        return count > 0 ? count : nil
    }

    func forceReporting(_ fan: Int, rpm: Double) -> Double? {
        force(fan, rpm: rpm) ? rpm : nil
    }
}

/// Exclusive owner of the fan hardware. Every SMC control write in the system
/// flows through this one object on its own serial queue, so the control loop,
/// watchdog, shutdown handler, and XPC commands can never interleave writes and
/// nothing is ever held across a blocking kernel call.
///
/// Design (fixes the "watchdog deadlocks behind a stalled write" flaw):
/// - `submit(_:deadline:)` enqueues a command on the owner queue and waits up to
///   `deadline` for its real result. Callers NEVER touch hardware directly.
/// - A timeout bounds the caller's wait and expires queued control work.
///   It cannot cancel a kernel call in progress. The independent watchdog
///   escalates persistent stalls and launchd restarts into a verified release.
/// - `emergencyRestore` latches: afterwards every `apply`/`forceMax` is refused,
///   so a late control tick can never re-force fans after a rescue.
public final class HardwareOwner: @unchecked Sendable {
    public struct FanTarget: Sendable, Equatable {
        public let fan: Int
        public let rpm: Double
        public init(fan: Int, rpm: Double) {
            self.fan = fan
            self.rpm = rpm
        }
    }

    public enum Command: Sendable {
        /// Normal armed control: force each fan to its target.
        case apply([FanTarget])
        /// Thermal emergency: force EVERY fan to its own hardware max.
        case forceMaxAll
        /// Release all fans to Apple auto (no latch — used by disarm/set-auto).
        case restore
        /// Latch emergency stop and release all fans to auto. Refuses all further
        /// apply/forceMax until the process restarts.
        case emergencyRestore
    }

    public enum Result: Sendable, Equatable {
        case ok
        case refusedLatched
        case suspended
        /// No controllable fans exist on this Mac (e.g. MacBook Air). Control
        /// commands are a no-op; this is a normal state, not a failure.
        case noHardware
        case failed(String)
        case timedOut
    }

    private let hw: FanHardware
    private let logger: (String) -> Void
    private let queue = DispatchQueue(label: "com.formm.ventus.hwowner")
    private let stateLock = NSLock()
    private var latched = false
    private var suspended = false
    private var sleepID: UInt64 = 0
    private var generation: UInt64 = 0
    // A probed slot establishes a lower bound. Only a positive FNum can
    // establish that the inventory is complete for the current owner.
    private var reportedFanCount = 0
    private var expectedFanCount = 0
    private var verifiedFanless = false
    private var targets: [Int: Double] = [:]

    public init(hardware: FanHardware, logger: @escaping (String) -> Void = { _ in }) {
        hw = hardware
        self.logger = logger
        _ = refreshFanCount()
        logger("[HardwareOwner] Initialized, expected fan count: \(fanCount)")
    }

    public var fanCount: Int { stateLock.withLock { expectedFanCount } }
    public var hasControllableFans: Bool {
        stateLock.withLock { reportedFanCount > 0 && reportedFanCount == expectedFanCount }
    }
    public var isVerifiedFanless: Bool { stateLock.withLock { verifiedFanless } }
    public var isLatched: Bool { stateLock.withLock { latched } }
    public var isSuspended: Bool { stateLock.withLock { suspended } }
    public var issuedTargets: [Int: Double] { stateLock.withLock { targets } }

    // Once a slot is discovered it remains mandatory, even if FNum disappears.
    // Never hold stateLock across I/O. One count snapshot per command.
    @discardableResult
    public func refreshFanCount() -> Int {
        remember(hw.readableFanCount() ?? 0)
    }

    private func remember(_ count: Int, fromProbe: Bool = false) -> Int {
        stateLock.withLock {
            if !fromProbe { reportedFanCount = max(reportedFanCount, count) }
            expectedFanCount = max(expectedFanCount, count)
            if expectedFanCount > 0 { verifiedFanless = false }
            return expectedFanCount
        }
    }

    /// Inhibit commands before queuing the sleep restore. An older control tick
    /// cannot become valid again when the next wake clears the inhibition.
    public func suspendControl() {
        stateLock.withLock {
            suspended = true
            sleepID &+= 1
            generation &+= 1
        }
    }

    /// Sample this before reading sensors. A restore invalidates even those
    /// ticks that are still collecting their inputs when the handoff begins.
    public var controlGeneration: UInt64 { stateLock.withLock { generation } }
    public var suspensionID: UInt64 { stateLock.withLock { sleepID } }

    public func resumeControl(after id: UInt64) {
        stateLock.withLock {
            guard sleepID == id && suspended else { return }
            suspended = false
            generation &+= 1
        }
    }

    private final class Completion: @unchecked Sendable {
        let done = DispatchSemaphore(value: 0)
        var result: Result = .timedOut // Read only after a successful wait.
    }

    @discardableResult
    public func submit(_ command: Command, deadline: TimeInterval, sampledGeneration: UInt64? = nil) -> Result {
        let until = DispatchTime.now() + deadline
        let ticket = stateLock.withLock { () -> UInt64 in
            switch command {
            case .emergencyRestore:
                latched = true
                generation &+= 1
            case .restore:
                generation &+= 1
            case .apply, .forceMaxAll:
                return sampledGeneration ?? generation
            }
            return generation
        }
        let completion = Completion()
        queue.async { [self] in
            defer { completion.done.signal() }
            switch command {
            case .emergencyRestore, .restore:
                // A restore should still run if the submitting caller timed out.
                completion.result = restoreAllVerified()
            case .apply(let requested):
                completion.result = apply(requested, ticket: ticket, until: until)
            case .forceMaxAll:
                completion.result = apply(nil, ticket: ticket, until: until)
            }
        }
        guard completion.done.wait(timeout: until) == .success else {
            logger("[HardwareOwner] Command timed out after \(deadline)s")
            return .timedOut
        }
        return completion.result
    }

    private func refusal(_ ticket: UInt64, until: DispatchTime) -> Result? {
        stateLock.withLock {
            if latched { return .refusedLatched }
            if suspended || ticket != generation { return .suspended }
            if DispatchTime.now() >= until { return .timedOut }
            return nil
        }
    }

    // Nil requests the per-fan hardware maximum. An empty list is never success.
    private func apply(_ requested: [FanTarget]?, ticket: UInt64, until: DispatchTime) -> Result {
        if let reason = refusal(ticket, until: until) { return reason }
        let count = refreshFanCount()
        guard count > 0 else { return .noHardware }
        guard hasControllableFans else { return .failed("fan inventory incomplete") }
        if let requested {
            guard requested.count == count, Set(requested.map(\.fan)) == Set(0..<count),
                  requested.allSatisfy({ $0.rpm.isFinite && $0.rpm >= 0 }) else {
                return .failed("incomplete or invalid fan target set")
            }
        }
        var failures: [Int] = []
        var expected: [Int: Double] = [:]
        stateLock.withLock { targets.removeAll(keepingCapacity: true) }
        for index in 0..<count {
            let fan = requested?[index].fan ?? index
            let rpm = requested?[index].rpm ?? hw.fanMax(fan)
            if let reason = refusal(ticket, until: until) { return reason }
            guard let rpm, rpm.isFinite, requested != nil || rpm > 0,
                  let applied = hw.forceReporting(fan, rpm: rpm), applied.isFinite, applied >= 0 else {
                failures.append(fan)
                continue
            }
            expected[fan] = applied
        }
        guard failures.isEmpty else { return .failed("force failed on fans \(failures)") }
        if let registers = hw as? FanTargetFeedback,
           let failure = confirm(expected, using: registers, ticket: ticket, until: until) {
            return failure
        }
        // Commit the complete set together. A concurrent handoff or an expired
        // kernel call must not publish targets after control has been revoked.
        return stateLock.withLock {
            if latched { return .refusedLatched }
            if suspended || ticket != generation { return .suspended }
            if DispatchTime.now() >= until { return .timedOut }
            targets = expected
            return .ok
        }
    }

    // The SMC can acknowledge the preload while keeping the old register until
    // forced mode takes effect. Start every fan before polling, then reissue
    // only a mismatched target, once, without changing mode or waiting a tick.
    private func confirm(_ expected: [Int: Double], using registers: FanTargetFeedback,
                         ticket: UInt64, until: DispatchTime) -> Result? {
        let start = DispatchTime.now()
        let retryAfter = start + .milliseconds(100)
        let limit = min(until, start + .milliseconds(800))
        var corrected = Set<Int>()
        while true {
            var matched = true
            for fan in 0..<expected.count {
                if let reason = refusal(ticket, until: limit) { return reason }
                guard let rpm = expected[fan], registers.readMode(fan) == 1,
                      let actual = registers.readFanTarget(fan), actual.isFinite else {
                    matched = false
                    continue
                }
                if actual == Float(rpm) { continue }
                matched = false
                guard DispatchTime.now() >= retryAfter, corrected.insert(fan).inserted else { continue }
                if let reason = refusal(ticket, until: limit) { return reason }
                guard registers.setFanTarget(fan, rpm: Float(rpm)) else {
                    return .failed("target correction failed on fan \(fan)")
                }
            }
            if matched { return nil }
            if let reason = refusal(ticket, until: limit) { return reason }
            usleep(25_000)
        }
    }

    private func restoreAllVerified() -> Result {
        let liveCount = hw.readableFanCount()
        var count = remember(liveCount ?? 0)
        if !hasControllableFans {
            // A failing read must never be taken as evidence of a fanless Mac.
            // Probe slots before accepting repeated explicit zero readings.
            let discovered = (0 ..< 10).filter { fan in
                if hw.readMode(fan) != nil { return true }
                guard let maximum = hw.fanMax(fan) else { return false }
                return maximum.isFinite && maximum > 0
            }
            if let last = discovered.last {
                count = remember(last + 1, fromProbe: true)
            } else if count == 0 && liveCount == 0 {
                let second = hw.readableFanCount()
                let third = hw.readableFanCount()
                count = remember(max(second ?? 0, third ?? 0))
                if second == 0 && third == 0 && count == 0 {
                    stateLock.withLock { verifiedFanless = expectedFanCount == 0 }
                    if isVerifiedFanless { return .noHardware }
                }
            }
            guard count > 0 else { return .failed("fan count unknown; cannot certify") }
        }

        // Attempt release even when a known slot's mode cannot be read. Write
        // all slots before the first verification delay. A stale auto reading
        // immediately after a force must never suppress a needed write.
        for fan in 0..<count {
            _ = hw.toAuto(fan)
        }
        var pending = Set(0..<count)
        for attempt in 0..<6 {
            pending = pending.filter { hw.readMode($0) != 0 }
            if pending.isEmpty { break }
            if attempt < 5 {
                usleep(100_000)
                for fan in pending.sorted() { _ = hw.toAuto(fan) }
            }
        }
        stateLock.withLock {
            targets = targets.filter { pending.contains($0.key) }
        }
        guard hasControllableFans else { return .failed("fan count unknown; cannot certify") }
        guard pending.isEmpty, fanCount == count else {
            return .failed("restore could not verify fans \(pending.sorted())")
        }
        return .ok
    }
}
