import XCTest

@testable import VentusApp

/// The update check is the only thing in Ventus that talks to the network, and
/// the only thing that can tell a paying user "there is something newer".
/// Getting the comparison wrong in either direction is bad: too eager and every
/// user is nagged forever, too lax and a security fix never lands.
final class UpdateCheckerTests: XCTestCase {

    // MARK: - Version comparison

    func testNewerVersionsAreDetected() {
        XCTAssertTrue(UpdateChecker.isNewer("1.1.3", than: "1.1.2"))
        XCTAssertTrue(UpdateChecker.isNewer("1.2.0", than: "1.1.9"))
        XCTAssertTrue(UpdateChecker.isNewer("2.0.0", than: "1.99.99"))
    }

    func testSameOrOlderVersionsAreNotNewer() {
        XCTAssertFalse(UpdateChecker.isNewer("1.1.2", than: "1.1.2"))
        XCTAssertFalse(UpdateChecker.isNewer("1.1.1", than: "1.1.2"))
        XCTAssertFalse(UpdateChecker.isNewer("0.9.9", than: "1.0.0"))
    }

    /// The bug a naive string compare would ship: "1.10.0" < "1.9.0".
    func testDoubleDigitComponentsCompareNumerically() {
        XCTAssertTrue(UpdateChecker.isNewer("1.10.0", than: "1.9.0"))
        XCTAssertFalse(UpdateChecker.isNewer("1.9.0", than: "1.10.0"))
        XCTAssertTrue(UpdateChecker.isNewer("1.0.11", than: "1.0.9"))
    }

    func testMissingComponentsAreTreatedAsZero() {
        XCTAssertEqual(UpdateChecker.compare("1.2", "1.2.0"), ComparisonResult.orderedSame)
        XCTAssertTrue(UpdateChecker.isNewer("1.2.1", than: "1.2"))
        XCTAssertFalse(UpdateChecker.isNewer("1.2", than: "1.2.1"))
    }

    /// A malformed manifest must never read as "newer" — degrading to a
    /// spurious update prompt is worse than doing nothing.
    func testGarbageVersionsDoNotPromptAnUpdate() {
        XCTAssertFalse(UpdateChecker.isNewer("", than: "1.1.2"))
        XCTAssertFalse(UpdateChecker.isNewer("banana", than: "1.1.2"))
        XCTAssertFalse(UpdateChecker.isNewer("x.y.z", than: "1.1.2"))
    }

    /// The dangerous class: malformed strings that a lenient parser would
    /// salvage digits from and rank ABOVE the installed version. Each of these
    /// produced a false "update available" before the parser was made strict.
    func testMalformedVersionsDoNotOutrankTheInstalledBuild() {
        // "1..2" salvaged to [1, 2], which beats [1, 1, 9].
        XCTAssertFalse(UpdateChecker.isNewer("1..2", than: "1.1.9"))
        // "2garbage" salvaged to [2], which beats [1, 9, 9].
        XCTAssertFalse(UpdateChecker.isNewer("2garbage", than: "1.9.9"))
        // A prerelease precedes its stable release; it must never outrank it.
        XCTAssertFalse(UpdateChecker.isNewer("1.2.0-beta.1", than: "1.2.0"))
        XCTAssertFalse(UpdateChecker.isNewer("1.2.0-rc1", than: "1.1.9"))
        // Trailing dot, leading dot, whitespace, unicode digits.
        XCTAssertFalse(UpdateChecker.isNewer("2.", than: "1.0.0"))
        XCTAssertFalse(UpdateChecker.isNewer(".2", than: "1.0.0"))
        XCTAssertFalse(UpdateChecker.isNewer(" 2.0.0", than: "1.0.0"))
        XCTAssertFalse(UpdateChecker.isNewer("٩.٩.٩", than: "1.0.0"))
        // Absurdly long and Int-overflowing components.
        XCTAssertFalse(UpdateChecker.isNewer("99999999999999999999.0.0", than: "1.0.0"))
        XCTAssertFalse(UpdateChecker.isNewer("1.2.3.4.5", than: "1.0.0"))
    }

    func testParserAcceptsOnlyWellFormedVersions() {
        XCTAssertEqual(UpdateChecker.parse("1.1.2"), [1, 1, 2])
        XCTAssertEqual(UpdateChecker.parse("1"), [1])
        XCTAssertEqual(UpdateChecker.parse("1.2.3.4"), [1, 2, 3, 4])
        for bad in ["", ".", "1..2", "1.", "v1.0", "1.0-beta", "1.2.3.4.5", "١.٢"] {
            XCTAssertNil(UpdateChecker.parse(bad), "\(bad) must not parse")
        }
    }

    /// An unparseable minimumOS means the manifest cannot say what it needs,
    /// so the update is declined rather than guessed at.
    func testUnparseableMinimumOSDeclinesTheUpdate() {
        let out = UpdateChecker.evaluate(
            manifest: manifest("2.0.0", minimumOS: "sequoia"),
            currentVersion: "1.1.2", currentOS: "14.5"
        )
        XCTAssertEqual(out, .upToDate)
    }

    /// https is not enough: anyone can serve https. A tampered manifest must
    /// not be able to point the user's browser at another host.
    func testDownloadURLIsPinnedToOurDomain() {
        let hostile = [
            "https://evil.example.com/ventus.pkg",
            "https://iventus.app.evil.com/x",
            "https://evil.com/?next=https://iventus.app/",
            "https://IVENTUS.APP.attacker.net/",
        ]
        for bad in hostile {
            let out = UpdateChecker.evaluate(
                manifest: manifest("9.9.9", url: bad), currentVersion: "1.1.2", currentOS: "14.5"
            )
            XCTAssertEqual(out, .upToDate, "\(bad) must not produce an update prompt")
        }
    }

    func testOurOwnHostIsAccepted() {
        for good in ["https://iventus.app/", "https://www.iventus.app/download", "https://IVentus.App/"] {
            let out = UpdateChecker.evaluate(
                manifest: manifest("9.9.9", url: good), currentVersion: "1.1.2", currentOS: "14.5"
            )
            guard case .updateAvailable = out else {
                return XCTFail("\(good) should be accepted, got \(out)")
            }
        }
    }

    // MARK: - Throttle

    /// The defect this replaced: gating on "we have no result yet" reads like
    /// once-per-session but is once-per-view-instance, and the panel view is
    /// reused — so the first `.upToDate` suppressed every later check until the
    /// app restarted. An update published afterwards would never surface.
    func testFirstEverCheckIsDue() {
        XCTAssertTrue(UpdateChecker.isDue(lastCheck: nil, now: Date()))
    }

    func testCheckIsDueOnlyAfterTheInterval() {
        let now = Date()
        let interval: TimeInterval = 6 * 3600
        XCTAssertFalse(UpdateChecker.isDue(
            lastCheck: now.addingTimeInterval(-60), now: now, interval: interval))
        XCTAssertFalse(UpdateChecker.isDue(
            lastCheck: now.addingTimeInterval(-interval + 1), now: now, interval: interval))
        XCTAssertTrue(UpdateChecker.isDue(
            lastCheck: now.addingTimeInterval(-interval), now: now, interval: interval))
        XCTAssertTrue(UpdateChecker.isDue(
            lastCheck: now.addingTimeInterval(-48 * 3600), now: now, interval: interval))
    }

    /// A clock correction that moves time backwards must not strand the app in
    /// a window where it never checks again.
    func testClockMovingBackwardsDoesNotStallChecks() {
        let now = Date()
        XCTAssertTrue(UpdateChecker.isDue(
            lastCheck: now.addingTimeInterval(3600), now: now))
    }

    // MARK: - Decision

    private func manifest(
        _ version: String,
        minimumOS: String? = "14.0",
        url: String = "https://iventus.app/"
    ) -> UpdateChecker.Manifest {
        .init(version: version, minimumOS: minimumOS, url: url, notes: "notes")
    }

    func testUpToDateWhenManifestMatches() {
        let out = UpdateChecker.evaluate(
            manifest: manifest("1.1.2"), currentVersion: "1.1.2", currentOS: "14.5"
        )
        XCTAssertEqual(out, .upToDate)
    }

    func testUpdateOfferedWhenNewer() {
        let out = UpdateChecker.evaluate(
            manifest: manifest("1.2.0"), currentVersion: "1.1.2", currentOS: "14.5"
        )
        guard case let .updateAvailable(version, url, _) = out else {
            return XCTFail("expected an update, got \(out)")
        }
        XCTAssertEqual(version, "1.2.0")
        XCTAssertEqual(url.absoluteString, "https://iventus.app/")
    }

    /// Pointing a user at a build their Mac cannot run is worse than silence.
    func testNewerBuildRequiringNewerOSIsNotOffered() {
        let out = UpdateChecker.evaluate(
            manifest: manifest("2.0.0", minimumOS: "15.0"),
            currentVersion: "1.1.2", currentOS: "14.5"
        )
        XCTAssertEqual(out, .requiresNewerOS(version: "2.0.0", minimumOS: "15.0"))
    }

    func testEqualOSMeetsTheMinimum() {
        let out = UpdateChecker.evaluate(
            manifest: manifest("2.0.0", minimumOS: "14.0"),
            currentVersion: "1.1.2", currentOS: "14.0"
        )
        guard case .updateAvailable = out else {
            return XCTFail("14.0 satisfies a 14.0 minimum, got \(out)")
        }
    }

    /// A manifest is fetched over the network; it must not be able to hand an
    /// arbitrary scheme to the user's browser.
    func testNonHTTPSDownloadURLIsRejected() {
        for bad in ["http://iventus.app/", "file:///etc/passwd", "javascript:alert(1)", "not a url"] {
            let out = UpdateChecker.evaluate(
                manifest: manifest("9.9.9", url: bad), currentVersion: "1.1.2", currentOS: "14.5"
            )
            XCTAssertEqual(out, .upToDate, "\(bad) should not produce an update prompt")
        }
    }

    func testAbsentMinimumOSIsTreatedAsNoConstraint() {
        let out = UpdateChecker.evaluate(
            manifest: manifest("1.2.0", minimumOS: nil),
            currentVersion: "1.1.2", currentOS: "14.0"
        )
        guard case .updateAvailable = out else {
            return XCTFail("no minimum means no constraint, got \(out)")
        }
    }
}
