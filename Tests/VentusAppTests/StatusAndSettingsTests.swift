import XCTest
import VentusCore
import VentusIPC
@testable import VentusApp

final class HistoryTests: XCTestCase {
    private func snapshot(_ seconds: Double, _ temperature: Double = 48) -> VentusIPC.TelemetrySnapshot {
        let time = Date(timeIntervalSinceReferenceDate: seconds)
        return .init(mode: "observe", activeProfile: "balanced", activeRule: nil,
                     timestamp: time, uptime: seconds,
                     sensors: [.init(groupName: "cpu_perf", maxTemp: temperature, meanTemp: temperature, count: 1)],
                     fans: [], packageWatts: 4, explanations: [], version: "test")
    }

    func testTenMinuteWindowPlateauGapsAndDuplicates() {
        var history = ThermalHistory()
        for t in stride(from: 0, through: 610, by: 5) { history.record(snapshot(Double(t))) }
        XCTAssertEqual(history.groups["cpu_perf"]?.count, 121)
        XCTAssertEqual(history.groups["cpu_perf"]?.first?.time, Date(timeIntervalSinceReferenceDate: 10))
        history.record(snapshot(610))
        XCTAssertEqual(history.groups["cpu_perf"]?.count, 121)
        history.record(snapshot(625))
        XCTAssertEqual(history.groups["cpu_perf"]?.last?.breakBefore, true)
        history.record(snapshot(627))
        XCTAssertEqual(history.groups["cpu_perf"]?.last?.breakBefore, false)
        history.record(nil)
        history.record(snapshot(629))
        XCTAssertEqual(history.groups["cpu_perf"]?.last?.breakBefore, true)
        history.record(snapshot(3))
        XCTAssertEqual(history.groups["cpu_perf"]?.count, 1)
    }

    func testNoHistoryAdvanceForControlOnlyEvents() {
        var history = ThermalHistory()
        var update = snapshot(5)
        update.sampleTime = update.timestamp
        history.record(update)
        update.timestamp = Date(timeIntervalSinceReferenceDate: 7)
        update.mode = "armed"
        history.record(update)
        XCTAssertEqual(history.groups["cpu_perf"]?.count, 1)
        update.mode = "recovery"
        XCTAssertFalse(update.controlDescription.contains("driving"))
        XCTAssertTrue(update.controlDescription.contains("Verifying"))
    }

    @MainActor
    func testHistoryPersistsWithNoDashboardAndBreaksOnReconnect() async {
        let observer = DaemonClientObserver(offline: true)
        observer.updateStatus(snapshot(1))
        observer.updateStatus(snapshot(2))
        observer.updateStatus(snapshot(2))
        XCTAssertEqual(observer.history.groups["cpu_perf"]?.count, 2)
        observer.disconnected()
        observer.updateStatus(snapshot(4))
        XCTAssertEqual(observer.history.groups["cpu_perf"]?.count, 3)
        XCTAssertTrue(observer.history.groups["cpu_perf"]!.last!.breakBefore)
    }

    func testMenuDigitsAndEfficiencyFallback() {
        var m = snapshot(0, 48.2)
        XCTAssertEqual(MenuTemperatures(m), MenuTemperatures(snapshot(1, 48.4)))
        XCTAssertNotEqual(MenuTemperatures(m), MenuTemperatures(snapshot(1, 48.7)))
        XCTAssertEqual(m.efficiencyGroup, "cpu_perf")
        m.sensors.append(.init(groupName: "cpu_eff", maxTemp: 33, meanTemp: 30, count: 2))
        XCTAssertEqual(m.temperature(for: m.efficiencyGroup), 30)
    }
}

final class RulesSaveTests: XCTestCase {
    @MainActor
    func testCoalescesAndSerializesEvenWhenAcknowledgementIsSlow() async throws {
        let writer = RuleSaveQueue()
        var inFlight = 0
        var written: [Int] = []
        var confirmed: [Int] = []
        func enqueue(_ value: Int) {
            var rules = Config.defaultConfig().rules
            rules.gameGPUWattsThreshold = Double(value)
            writer.enqueue(rules, delay: .milliseconds(10)) { rules in
                inFlight += 1
                XCTAssertEqual(inFlight, 1)
                written.append(Int(rules.gameGPUWattsThreshold!))
                try? await Task.sleep(for: .milliseconds(70))
                inFlight -= 1
                return true
            } completed: { rules, _ in
                confirmed.append(Int(rules.gameGPUWattsThreshold!))
            }
        }
        enqueue(1)
        enqueue(2)
        for _ in 0..<100 where written.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        enqueue(3)
        enqueue(4)
        for _ in 0..<100 where writer.isBusy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(written, [2, 4])
        XCTAssertEqual(confirmed, [4])
        XCTAssertFalse(writer.isBusy)
    }
}

private final class OfflineProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        XCTFail("Disabled updater requested a network connection")
        client?.urlProtocol(self, didFailWithError: URLError(.cancelled))
    }
    override func stopLoading() {}
}

private final class UpdateFixtureProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url, url == UpdateChecker.manifestURL,
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let fixture = #"{"version":"999999.0","url":"https://iventus.app/updates.html"}"#
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(fixture.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

final class UpdatePreferenceTests: XCTestCase {
    @MainActor
    func testReopeningRetainedPanelRespectsThrottleAndOptOut() async throws {
        let suite = "test.ventus.\(UUID().uuidString)"
        let prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [UpdateFixtureProtocol.self]
        let session = URLSession(configuration: cfg)
        defer { session.invalidateAndCancel() }
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        var now = start
        var attempts = 0
        let updates = PanelUpdates {
            attempts += 1
            return await UpdateChecker.check(session: session, now: now, defaults: prefs)
        }
        XCTAssertNil(updates.refresh(enabled: true, offline: true))
        XCTAssertNil(updates.refresh(enabled: false, offline: false))
        let first = try XCTUnwrap(updates.refresh(enabled: true, offline: false))
        let repeated = try XCTUnwrap(updates.refresh(enabled: true, offline: false))
        await first.value
        await repeated.value
        XCTAssertEqual(attempts, 1)
        guard case .updateAvailable = updates.outcome else { return XCTFail("Missing update") }
        let known = updates.outcome
        now = start.addingTimeInterval(21_599)
        await updates.refresh(enabled: true, offline: false)?.value
        XCTAssertEqual(prefs.object(forKey: UpdateChecker.lastCheckKey) as? Date, start)
        XCTAssertEqual(updates.outcome, known)
        now = start.addingTimeInterval(21_600)
        await updates.refresh(enabled: true, offline: false)?.value
        XCTAssertEqual(prefs.object(forKey: UpdateChecker.lastCheckKey) as? Date, now)
        XCTAssertEqual(attempts, 3)
        XCTAssertNil(updates.refresh(enabled: false, offline: false))
        XCTAssertNil(updates.outcome)
    }

    @MainActor
    func testOptOutDiscardsALateResult() async throws {
        let updates = PanelUpdates { .upToDate }
        let request = try XCTUnwrap(updates.refresh(enabled: true, offline: false))
        XCTAssertNil(updates.refresh(enabled: false, offline: false))
        await request.value
        XCTAssertNil(updates.outcome)
    }

    func testDisabledCheckerLeavesNoRequestOrTimestamp() async throws {
        let suite = "test.ventus.\(UUID().uuidString)"
        let prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        XCTAssertTrue(UpdateChecker.isEnabled(in: prefs))
        prefs.set(false, forKey: UpdateChecker.defaultsKey)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [OfflineProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let result = await UpdateChecker.check(session: session, defaults: prefs)
        XCTAssertNil(result)
        XCTAssertNil(prefs.object(forKey: UpdateChecker.lastCheckKey))
    }
}
