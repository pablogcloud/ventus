import AppKit
import XCTest
@testable import VentusApp

@MainActor
final class WindowControlsTests: XCTestCase {
    func testMenuSetupPreservesWindowShortcutsWithoutOpeningAWindow() async throws {
        let app = NSApplication.shared
        let visible = Set(app.windows.filter(\.isVisible).map(ObjectIdentifier.init))
        let menu = VentusApp.makeMainMenu()
        XCTAssertEqual(Set(app.windows.filter(\.isVisible).map(ObjectIdentifier.init)), visible)
        let items = menu.items.compactMap(\.submenu).flatMap(\.items)
        let shortcuts = [
            "1": #selector(AppDelegate.showDashboard(_:)),
            "w": #selector(NSWindow.performClose(_:)),
            "m": #selector(NSWindow.performMiniaturize(_:)),
            "q": #selector(NSApplication.terminate(_:)),
            "v": #selector(NSText.paste(_:))
        ]
        for (key, action) in shortcuts {
            let matches = items.filter { $0.keyEquivalent == key && $0.keyEquivalentModifierMask == .command }
            XCTAssertEqual(matches.count, 1, "Command-\(key)")
            XCTAssertEqual(matches.first?.action, action)
        }
    }

    func testDashboardReservesNativeButtonAreaAtEachSize() async throws {
        _ = NSApplication.shared
        VentusTheme.registerFonts()
        let window = AppDelegate.makeDashboard(observer: DaemonClientObserver(offline: true))
        defer { window.close() }
        XCTAssertTrue(window.styleMask.isSuperset(of: [.titled, .closable, .miniaturizable, .resizable]))
        XCTAssertFalse(window.styleMask.contains(.fullSizeContentView))
        XCTAssertFalse(window.isReleasedWhenClosed)
        let host = try XCTUnwrap(window.contentView)
        let frame = try XCTUnwrap(host.superview)
        for size in [NSSize(width: 920, height: 720), NSSize(width: 780, height: 620)] {
            window.setContentSize(size)
            frame.layoutSubtreeIfNeeded()
            let content = host.convert(host.bounds, to: nil)
            var lastX: CGFloat = 0
            for type: NSWindow.ButtonType in [.closeButton, .miniaturizeButton, .zoomButton] {
                let button = try XCTUnwrap(window.standardWindowButton(type))
                XCTAssertTrue(button.isEnabled)
                XCTAssertFalse(button.isHiddenOrHasHiddenAncestor)
                XCTAssertGreaterThan(button.alphaValue, 0)
                let area = button.convert(button.bounds, to: nil)
                XCTAssertGreaterThan(area.width, 8)
                XCTAssertGreaterThan(area.height, 8)
                XCTAssertGreaterThan(area.minX, lastX)
                lastX = area.maxX
                XCTAssertGreaterThanOrEqual(area.minY, content.maxY)
                let center = frame.convert(NSPoint(x: area.midX, y: area.midY), from: nil)
                let hit = try XCTUnwrap(frame.hitTest(center))
                XCTAssertTrue(hit === button || hit.isDescendant(of: button))
            }
        }
    }

    func testFullHeightOfMenuItemBelongsToTheToggle() async {
        for origin in [NSPoint.zero, NSPoint(x: -1728, y: 220)] {
            let screen = NSRect(origin: origin, size: NSSize(width: 1728, height: 1117))
            let visible = NSRect(x: origin.x, y: origin.y + 81, width: 1728, height: 1003)
            let item = NSRect(x: origin.x + 1223, y: screen.maxY - 28, width: 38, height: 23)
            let area = AppDelegate.menuHitArea(item, screen: screen, visible: visible)
            for offset: CGFloat in [0, 1.5, 16, 31.5, 32.5] {
                let click = NSPoint(x: item.midX, y: screen.maxY - offset)
                XCTAssertFalse(AppDelegate.dismissesPanel(.leftMouseDown, at: click, item: area))
            }
            for outside in [NSPoint(x: item.minX - 7, y: item.midY),
                            NSPoint(x: item.maxX + 7, y: screen.maxY - 1),
                            NSPoint(x: item.midX, y: visible.maxY - 5)] {
                XCTAssertTrue(AppDelegate.dismissesPanel(.leftMouseDown, at: outside, item: area))
            }
            XCTAssertTrue(AppDelegate.dismissesPanel(.rightMouseDown, at: origin, item: area))
        }
    }
}
