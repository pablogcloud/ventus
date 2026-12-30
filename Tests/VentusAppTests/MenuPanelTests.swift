import AppKit
import XCTest
import VentusIPC
@testable import VentusApp

@MainActor
final class MenuPanelTests: XCTestCase {
    private static let prepareApp: Void = {
        _ = NSApplication.shared
        VentusTheme.registerFonts()
    }()

    func testButtonOwnsItsClickWhenMenuBarIsHostedByAnotherProcess() async {
        let frame = NSRect(x: 1223, y: 1089, width: 38, height: 24)
        let center = NSPoint(x: frame.midX, y: frame.midY)
        XCTAssertFalse(AppDelegate.dismissesPanel(.leftMouseDown, at: center, item: frame))
        XCTAssertTrue(AppDelegate.dismissesPanel(.leftMouseDown, at: NSPoint(x: 1210, y: 1100), item: frame))
        XCTAssertTrue(AppDelegate.dismissesPanel(.rightMouseDown, at: center, item: frame))
        XCTAssertTrue(AppDelegate.dismissesPanel(.leftMouseDown, at: center, item: nil))
    }

    private func connected(_ observer: DaemonClientObserver) {
        observer.updateStatus(.init(
            mode: "armed", activeProfile: "quiet", activeRule: nil, timestamp: Date(), uptime: 60,
            sensors: [.init(groupName: "cpu_perf", maxTemp: 48, meanTemp: 46, count: 8)],
            fans: [.init(fanIndex: 0, actualRPM: 1780, targetRPM: 1800),
                   .init(fanIndex: 1, actualRPM: 1670, targetRPM: 1700)],
            packageWatts: 12, explanations: [], version: "test", fanControlAvailable: true
        ))
        observer.setConnected(true)
    }

    func testColdPanelFitsAtFirstOpenAndOnReuse() async throws {
        _ = Self.prepareApp
        for isConnected in [false, true] {
            let observer = DaemonClientObserver(offline: true)
            if isConnected { connected(observer) }
            let panel = AppDelegate.makeMenuPanel(observer: observer, updates: PanelUpdates())
            defer { panel.close() }
            let content = try XCTUnwrap(panel.contentView)
            XCTAssertEqual(panel.frame.width, 330, accuracy: 1)
            XCTAssertGreaterThan(panel.frame.height, 80)
            for _ in 0..<2 {
                content.layoutSubtreeIfNeeded()
                panel.setContentSize(content.fittingSize)
                XCTAssertEqual(panel.frame.width, 330, accuracy: 1)
                XCTAssertGreaterThan(panel.frame.height, 80)
                XCTAssertEqual(panel.frame.height, content.fittingSize.height, accuracy: 1)
            }
        }
    }

    func testPanelTracksContentHeightAsTheServiceConnectsAndDisconnects() async throws {
        _ = Self.prepareApp
        let observer = DaemonClientObserver(offline: true)
        let panel = AppDelegate.makeMenuPanel(observer: observer, updates: PanelUpdates())
        defer { panel.close() }
        let host = try XCTUnwrap(panel.contentView)
        let initial = panel.frame.height
        connected(observer)
        for _ in 0..<50 where panel.frame.height <= initial {
            try await Task.sleep(for: .milliseconds(10))
            host.layoutSubtreeIfNeeded()
        }
        let connectedHeight = panel.frame.height
        XCTAssertGreaterThan(connectedHeight, initial)
        XCTAssertEqual(panel.frame.width, 330, accuracy: 1)
        XCTAssertEqual(connectedHeight, host.fittingSize.height, accuracy: 1)
        observer.disconnected()
        for _ in 0..<50 where panel.frame.height >= connectedHeight {
            try await Task.sleep(for: .milliseconds(10))
            host.layoutSubtreeIfNeeded()
        }
        XCTAssertLessThan(panel.frame.height, connectedHeight)
        XCTAssertGreaterThan(panel.frame.height, 80)
        XCTAssertEqual(panel.frame.height, host.fittingSize.height, accuracy: 1)
    }
}
