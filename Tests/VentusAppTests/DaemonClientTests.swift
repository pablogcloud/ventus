import Combine
import XCTest
import VentusCore
import VentusIPC
@testable import VentusApp

private func makeStatus(_ time: Double = 0) -> VentusIPC.TelemetrySnapshot {
    .init(mode: "observe", activeProfile: "balanced", activeRule: nil,
          timestamp: Date(timeIntervalSinceReferenceDate: time), uptime: time, sensors: [],
          fans: [], packageWatts: nil, explanations: [], version: "test")
}

private final class LocalService: NSObject, NSXPCListenerDelegate, VentusXPCProtocol {
    private let listener = NSXPCListener.anonymous()
    private let lock = NSLock()
    private var refusals: Int
    private var connections = 0
    private var latencies: [TimeInterval]
    private var received = 0
    var calls: Int { lock.withLock { received } }
    var attempts: Int { lock.withLock { connections } }

    init(refusals: Int = 0, latencies: [TimeInterval] = []) {
        self.refusals = refusals
        self.latencies = latencies
        super.init()
        listener.delegate = self
        listener.resume()
    }

    deinit { listener.invalidate() }

    func connection() -> NSXPCConnection { NSXPCConnection(listenerEndpoint: listener.endpoint) }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection conn: NSXPCConnection) -> Bool {
        let reject = lock.withLock {
            connections += 1
            return connections <= refusals
        }
        guard !reject else { return false }
        conn.exportedInterface = NSXPCInterface(with: VentusXPCProtocol.self)
        conn.exportedObject = self
        conn.resume()
        return true
    }

    func getStatus(reply: @escaping (Data) -> Void) {
        let delay = lock.withLock {
            received += 1
            return latencies.isEmpty ? 0 : latencies.removeFirst()
        }
        let data = try! JSONEncoder().encode(makeStatus())
        DispatchQueue.global().asyncAfter(deadline: .now() + delay) { reply(data) }
    }

    func getConfig(reply: @escaping (Data) -> Void) {
        reply(try! JSONEncoder().encode(Config.defaultConfig()))
    }

    private func ok(_ reply: (Data) -> Void) { reply(try! JSONEncoder().encode(XPCResult.ok())) }
    func disarm(reply: @escaping (Data) -> Void) { ok(reply) }
    func arm(reply: @escaping (Data) -> Void) { ok(reply) }
    func setAppleAuto(reply: @escaping (Data) -> Void) { ok(reply) }
    func setAutoProfile(reply: @escaping (Data) -> Void) { ok(reply) }
    func setProfile(_ profileName: String, reply: @escaping (Data) -> Void) { ok(reply) }
    func activateProfile(_ profileName: String, reply: @escaping (Data) -> Void) { ok(reply) }
    func setConfig(_ configData: Data, reply: @escaping (Data) -> Void) { ok(reply) }
    func setSessionContext(_ contextData: Data, reply: @escaping (Data) -> Void) { ok(reply) }
    func setRules(_ rulesData: Data, reply: @escaping (Data) -> Void) { ok(reply) }
    func setCurves(_ changes: Data, reply: @escaping (Data) -> Void) { ok(reply) }
}

final class DaemonClientTests: XCTestCase {
    @MainActor
    func testRejectedListenerCompletesAllRequests() async {
        let observer = DaemonClientObserver(offline: true)
        let service = LocalService(refusals: 5)
        let client = DaemonClient(observer: observer, timeout: 0.5, makeConnection: service.connection)
        client.openConnection()
        let status = await client.getStatus()
        XCTAssertNil(status)
        client.openConnection()
        let config = await client.getConfig()
        XCTAssertNil(config)
        client.openConnection()
        let saved = await client.setConfig(.defaultConfig())
        XCTAssertFalse(saved)
        client.openConnection()
        let released = await client.setAppleAuto()
        XCTAssertFalse(released)
        client.openConnection()
        let disarmed = await client.disarm()
        XCTAssertFalse(disarmed)
        let reconnected = await client.pollOnce()
        XCTAssertTrue(reconnected)
        XCTAssertTrue(observer.isConnected)
        XCTAssertNotNil(observer.config)
        XCTAssertEqual(service.attempts, 6)
    }

    @MainActor
    func testInitialFailureHasOnePollingLoopAndRecovers() async throws {
        let observer = DaemonClientObserver(offline: true)
        let service = LocalService(refusals: 1)
        let client = DaemonClient(observer: observer, timeout: 0.3, pollInterval: 0.03, makeConnection: service.connection)
        client.startPolling()
        client.startPolling()
        for _ in 0..<100 where !observer.isConnected || service.calls < 2 {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(observer.isConnected)
        XCTAssertGreaterThanOrEqual(service.calls, 2)
        XCTAssertEqual(service.attempts, 2)
    }

    @MainActor
    func testDeadlineCancellationAndLateReply() async throws {
        let observer = DaemonClientObserver(offline: true)
        let service = LocalService(latencies: [0.35, 0.35, 0])
        let client = DaemonClient(observer: observer, timeout: 0.12, makeConnection: service.connection)
        client.openConnection()
        let early = await client.getStatus()
        XCTAssertNil(early)
        XCTAssertFalse(client.hasConnection)
        client.openConnection()
        let pending = Task { await client.getStatus() }
        for _ in 0..<50 where service.calls < 2 { try await Task.sleep(for: .milliseconds(2)) }
        pending.cancel()
        let cancelled = await pending.value
        XCTAssertNil(cancelled)
        let recovered = await client.pollOnce()
        XCTAssertTrue(recovered)
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertTrue(observer.isConnected)
        XCTAssertEqual(service.attempts, 2)
    }

    @MainActor
    func testSlowPostMutationStatusDoesNotBlockDisarm() async throws {
        let observer = DaemonClientObserver(offline: true)
        let service = LocalService(latencies: [0.5])
        let client = DaemonClient(observer: observer, timeout: 1, makeConnection: service.connection)
        client.openConnection()
        let activated = await client.activateProfile("performance")
        XCTAssertTrue(activated)
        for _ in 0..<100 where service.calls == 0 { try await Task.sleep(for: .milliseconds(2)) }
        XCTAssertEqual(service.calls, 1)
        let disarmed = await client.disarm()
        XCTAssertTrue(disarmed)
        XCTAssertNil(observer.status, "The original slow status must still be pending")
    }

    @MainActor
    func testDistinctFramesAndWallClockReversal() async {
        let observer = DaemonClientObserver(offline: true)
        var count = 0
        let subscription = observer.$status.dropFirst().sink { _ in count += 1 }
        for t in stride(from: 0, to: 60, by: 2) {
            observer.updateStatus(makeStatus(Double(t / 5 * 5)))
        }
        XCTAssertEqual(count, 12)
        var first = makeStatus(56)
        first.instance = UUID()
        first.sequence = 100
        observer.updateStatus(first)
        var next = first
        next.timestamp = Date(timeIntervalSinceReferenceDate: 30)
        next.sequence = 101
        observer.updateStatus(next)
        observer.updateStatus(first)
        observer.updateStatus(next)
        XCTAssertEqual(count, 14)
        XCTAssertEqual(observer.status?.sequence, 101)
        withExtendedLifetime(subscription) {}
    }
}
