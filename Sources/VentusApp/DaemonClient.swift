import Combine
import Foundation
import VentusCore
import VentusIPC
import os.log

let appLog = Logger(subsystem: "com.formm.ventus.app", category: "client")
typealias TelemetrySnapshot = VentusIPC.TelemetrySnapshot

@MainActor
final class DaemonClientObserver: NSObject, ObservableObject {
    @Published var status: TelemetrySnapshot?
    // Keep the window while the dashboard is closed. The published status
    // invalidates its view once, after this sample has been recorded.
    private(set) var history = ThermalHistory()
    @Published var isConnected = false
    @Published var config: Config?
    @Published var errorMessage: String?
    let offline: Bool
    private var client: DaemonClient?

    override convenience init() { self.init(offline: false) }

    init(offline: Bool) {
        self.offline = offline
        super.init()
        guard !offline else { return }
        let client = DaemonClient(observer: self)
        self.client = client
        client.startPolling()
    }

    func updateStatus(_ incoming: TelemetrySnapshot) {
        if let current = status {
            if let id = incoming.instance, current.instance == id,
               let new = incoming.sequence, let previous = current.sequence {
                guard new > previous else { return }
            } else if incoming.instance == current.instance && incoming.timestamp <= current.timestamp {
                return
            }
        }
        history.record(incoming)
        status = incoming
        if errorMessage != nil { errorMessage = nil }
    }

    func updateConfig(_ incoming: Config) {
        if config != incoming { config = incoming }
    }

    func setConnected(_ connected: Bool) {
        if isConnected != connected { isConnected = connected }
    }

    func disconnected() {
        setConnected(false)
        history.record(nil)
        if status != nil { status = nil }
        errorMessage = "Waiting for the Ventus service. Fan state is unverified."
    }

    func setProfile(_ name: String) async -> Bool {
        guard status?.isFanControlAvailable == true, let client else { return false }
        return await client.setProfile(name)
    }

    func activateProfile(_ name: String) async -> Bool {
        guard status?.isFanControlAvailable == true, let client else { return false }
        return await client.activateProfile(name)
    }

    func setAutoProfile() async -> Bool {
        guard status?.isFanControlAvailable == true, let client else { return false }
        return await client.setAutoProfile()
    }

    func setRules(_ rules: RulesConfig) async -> Bool {
        guard let client else { return false }
        return await client.setRules(rules)
    }

    func setCurves(_ changes: [CurveChange]) async -> Bool {
        guard status?.isFanControlAvailable == true, let client else { return false }
        return await client.setCurves(changes)
    }

    func pushSessionContext(_ context: SessionContext) async {
        _ = await client?.setSessionContext(context)
    }

    func disarm() async -> Bool { await client?.disarm() ?? false }
}

/// A reply, cancellation, disconnect or deadline can finish an operation.
/// Cancellation is allowed to arrive before the continuation is installed.
final class XPCReply: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Data?, Never>?
    private var finished = false

    func install(_ continuation: CheckedContinuation<Data?, Never>) -> Bool {
        let installed = lock.withLock {
            guard !finished else { return false }
            self.continuation = continuation
            return true
        }
        if !installed { continuation.resume(returning: nil) }
        return installed
    }

    func finish(_ data: Data?) {
        let waiting = lock.withLock { () -> CheckedContinuation<Data?, Never>? in
            guard !finished else { return nil }
            finished = true
            defer { continuation = nil }
            return continuation
        }
        waiting?.resume(returning: data)
    }
}

/// All connection changes are serialized by the main actor. Only the polling
/// task opens a new connection. A failed RPC never recursively starts a retry.
@MainActor
final class DaemonClient {
    private weak var observer: DaemonClientObserver?
    private let makeConnection: () -> NSXPCConnection
    private let timeout: TimeInterval
    private let pollInterval: TimeInterval
    private var connection: NSXPCConnection?
    private var generation: UInt64 = 0
    private var pending: [UUID: XPCReply] = [:]
    private var loadedRevision: UInt64?
    private var needsConfig = true
    private var pollTask: Task<Void, Never>?
    private var refreshTask: Task<Void, Never>?
    private var refreshAgain = false
    var hasConnection: Bool { connection != nil }

    init(observer: DaemonClientObserver, timeout: TimeInterval = 5, pollInterval: TimeInterval = 2,
         makeConnection: @escaping () -> NSXPCConnection = {
             NSXPCConnection(machServiceName: "com.formm.ventus.daemon", options: .privileged)
         }) {
        self.observer = observer
        self.timeout = timeout
        self.pollInterval = pollInterval
        self.makeConnection = makeConnection
    }

    deinit {
        pollTask?.cancel()
        refreshTask?.cancel()
        connection?.invalidate()
        pending.values.forEach { $0.finish(nil) }
    }

    func startPolling() {
        guard pollTask == nil else { return }
        pollTask = Task { [weak self] in
            var delay = 0.0
            while !Task.isCancelled, let self, self.observer != nil {
                let ok = await self.pollOnce()
                delay = ok ? self.pollInterval : min(8, max(self.pollInterval, delay * 2))
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            }
        }
    }

    func pollOnce() async -> Bool {
        if connection == nil { openConnection() }
        return await refresh()
    }

    func openConnection() {
        guard connection == nil else { return }
        generation &+= 1
        let id = generation
        let new = makeConnection()
        new.remoteObjectInterface = NSXPCInterface(with: VentusXPCProtocol.self)
        let disconnected: @Sendable () -> Void = { [weak self] in
            Task { @MainActor in self?.disconnect(id) }
        }
        new.invalidationHandler = disconnected
        new.interruptionHandler = disconnected
        connection = new
        needsConfig = true
        new.resume()
    }

    private func disconnect(_ id: UInt64) {
        guard generation == id, let old = connection else { return }
        generation &+= 1
        connection = nil
        old.invalidationHandler = nil
        old.interruptionHandler = nil
        old.invalidate()
        pending.values.forEach { $0.finish(nil) }
        pending.removeAll()
        loadedRevision = nil
        observer?.disconnected()
    }

    private typealias Invocation = (VentusXPCProtocol, @escaping (Data) -> Void) -> Void

    private func request<T: Decodable>(_ type: T.Type, _ invoke: Invocation) async -> T? {
        guard let connection, !Task.isCancelled else { return nil }
        let epoch = generation
        let key = UUID()
        let reply = XPCReply()
        pending[key] = reply
        defer { pending.removeValue(forKey: key) }
        let deadline = DispatchWorkItem { reply.finish(nil) }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: deadline)
        defer { deadline.cancel() }

        let data: Data? = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard reply.install(continuation) else { return }
                guard let proxy = connection.remoteObjectProxyWithErrorHandler({ _ in
                    reply.finish(nil)
                }) as? VentusXPCProtocol else {
                    reply.finish(nil)
                    return
                }
                invoke(proxy) { reply.finish($0) }
            }
        } onCancel: {
            reply.finish(nil)
        }
        guard !Task.isCancelled, generation == epoch else { return nil }
        guard let data, let result = try? JSONDecoder().decode(type, from: data) else {
            disconnect(epoch)
            return nil
        }
        return result
    }

    func getStatus() async -> TelemetrySnapshot? {
        await request(TelemetrySnapshot.self) { $0.getStatus(reply: $1) }
    }

    func getConfig() async -> Config? {
        await request(Config.self) { $0.getConfig(reply: $1) }
    }

    private func refresh() async -> Bool {
        guard let snapshot = await getStatus(), let observer else { return false }
        observer.updateStatus(snapshot)
        guard let latest = observer.status else { return false }
        let revision = latest.configRevision
        if needsConfig || loadedRevision != revision {
            guard let config = await getConfig() else { return false }
            if observer.status?.configRevision == revision {
                observer.updateConfig(config)
                loadedRevision = revision
                needsConfig = false
            }
        }
        observer.setConnected(true)
        return true
    }

    /// A status read must never hold the next user action behind a lost reply.
    private func scheduleRefresh() {
        if refreshTask != nil {
            refreshAgain = true
            return
        }
        refreshTask = Task { [weak self] in
            guard let self else { return }
            repeat {
                self.refreshAgain = false
                _ = await self.refresh()
            } while self.refreshAgain && !Task.isCancelled
            self.refreshTask = nil
        }
    }

    private func control(_ invoke: Invocation) async -> Bool {
        let result = await request(XPCResult.self, invoke)
        if result != nil {
            needsConfig = true
            scheduleRefresh()
        }
        if let error = result?.error { observer?.errorMessage = error }
        return result?.success == true
    }

    func setProfile(_ name: String) async -> Bool {
        await control { $0.setProfile(name, reply: $1) }
    }

    func activateProfile(_ name: String) async -> Bool {
        await control { $0.activateProfile(name, reply: $1) }
    }

    func setAutoProfile() async -> Bool {
        await control { $0.setAutoProfile(reply: $1) }
    }

    func disarm() async -> Bool {
        await control { $0.disarm(reply: $1) }
    }

    func setAppleAuto() async -> Bool {
        await control { $0.setAppleAuto(reply: $1) }
    }

    func setConfig(_ config: Config) async -> Bool {
        guard let data = try? JSONEncoder().encode(config) else { return false }
        return await control { $0.setConfig(data, reply: $1) }
    }

    func setCurves(_ changes: [CurveChange]) async -> Bool {
        guard let data = try? JSONEncoder().encode(changes) else { return false }
        return await control { $0.setCurves(data, reply: $1) }
    }

    func setRules(_ rules: RulesConfig) async -> Bool {
        guard let data = try? JSONEncoder().encode(rules) else { return false }
        return await control { $0.setRules(data, reply: $1) }
    }

    func setSessionContext(_ context: SessionContext) async -> Bool {
        guard let data = try? JSONEncoder().encode(context) else { return false }
        let result = await request(XPCResult.self) { $0.setSessionContext(data, reply: $1) }
        return result?.success == true
    }
}

extension TelemetrySnapshot {
    var efficiencyGroup: String {
        temperature(for: "cpu_eff") == nil ? "cpu_perf" : "cpu_eff"
    }

    var controlDescription: String {
        switch mode {
        case "recovery": return "Verifying return to Apple control"
        case "suspended": return "Control paused"
        case "monitor": return "Monitoring only"
        case "observe": return "Apple auto. Pick a profile to take control."
        case "armed":
            if fault != nil { return "Check fan status" }
            if fans.contains(where: { $0.effectiveRPM != nil }) { return "Ventus is driving your fans" }
            return activeProfile == "auto-apple" ? "Apple manages fan speed" : "Waiting for the next reading"
        default: return "Fan control unverified"
        }
    }

    /// Headline temperature for a group: the GROUP MEAN, because that is the
    /// value the daemon's curve engine actually blends to drive the fans
    /// (CurveEngine.updateEMA uses GroupReading.mean). Showing the group max
    /// here made the panel/dashboard disagree with the menu bar (which shows
    /// the mean) — the same "CPU" label reporting two different numbers — and
    /// made the reading jump on transient single-sensor spikes.
    func temperature(for groupName: String) -> Double? {
        sensors.first { $0.groupName == groupName }?.meanTemp
    }

    /// Hottest individual reading WITHIN one group. Use for anything
    /// safety-relevant: the daemon's 95C override triggers on the hottest
    /// sensor, so status indicators must track this, not the mean.
    func peakTemperature(for groupName: String) -> Double? {
        sensors.first { $0.groupName == groupName }?.maxTemp
    }

    /// Hottest INDIVIDUAL reading across all groups. Only for surfaces that
    /// explicitly say "peak"; never mix this with the headline numbers above.
    var hottestTemperature: Double? {
        sensors.map(\.maxTemp).max()
    }

    /// All individual readings for a sensor group (empty when the daemon
    /// predates per-sensor telemetry).
    func temps(for groupName: String) -> [Double] {
        sensorTemps?.filter { $0.group == groupName }.map(\.celsius) ?? []
    }
}

struct MenuTemperatures: Equatable {
    let cpu: Double?
    let gpu: Double?

    init(_ snapshot: TelemetrySnapshot?) {
        cpu = snapshot?.temperature(for: "cpu_perf")?.rounded(.toNearestOrEven)
        gpu = snapshot?.temperature(for: "gpu")?.rounded(.toNearestOrEven)
    }
}
