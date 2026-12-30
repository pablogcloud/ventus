import XCTest

@testable import VentusApp

/// The tip button promises an amount before it opens a browser. These tests
/// lock the one property that makes that promise honest: whatever tier the
/// slider snaps to is a tier that resolves to a fixed-price checkout for the
/// same number. A missing or duplicated code here would charge the wrong
/// amount — or silently drop the buyer on the generic profile page.
final class KofiLinksTests: XCTestCase {

    func testShopItemCodeKeysMatchTiersExactly() {
        XCTAssertEqual(
            Set(KofiLinks.shopItemCodes.keys), Set(KofiLinks.tiers),
            "every tier needs a code, and no code may exist for a non-tier"
        )
    }

    func testEveryTierHasAFixedPrice() {
        for tier in KofiLinks.tiers {
            XCTAssertTrue(
                KofiLinks.hasFixedPrice(tier),
                "tier $\(tier) would fall back to the profile page"
            )
        }
    }

    func testCodesAreUnique() {
        let codes = KofiLinks.shopItemCodes.values
        XCTAssertEqual(
            Set(codes).count, codes.count,
            "two tiers sharing a code would charge the same amount for both"
        )
    }

    /// The codes as published on Ko-fi. Pinned so that editing one by hand,
    /// or pasting a share link for the wrong tier, fails here rather than at
    /// a stranger's checkout.
    func testTierURLsMatchTheirPublishedShopItems() {
        let expected: [Int: String] = [
            5: "https://ko-fi.com/s/5e21386548",
            10: "https://ko-fi.com/s/045ca2cb46",
            20: "https://ko-fi.com/s/2f976dda9d",
            35: "https://ko-fi.com/s/b742f3cd7c",
        ]
        for (tier, url) in expected {
            XCTAssertEqual(KofiLinks.url(forTier: tier).absoluteString, url)
        }
        XCTAssertEqual(Set(expected.keys), Set(KofiLinks.tiers))
    }

    func testUnknownTierFallsBackToProfile() {
        for amount in [0, 7, 21, 36, -5] {
            XCTAssertEqual(KofiLinks.url(forTier: amount), KofiLinks.profile)
            XCTAssertFalse(KofiLinks.hasFixedPrice(amount))
        }
    }

    func testSnappingPicksTheNearestTier() {
        let cases: [(amount: Double, tier: Int)] = [
            (-100, 5), (0, 5), (5, 5), (6.9, 5),
            (7.5, 5),  // exact tie between 5 and 10 keeps the lower tier
            (8, 10), (10, 10), (14.9, 10),
            (15, 10),  // tie between 10 and 20
            (16, 20), (20, 20),
            (27.5, 20),  // tie between 20 and 35
            (28, 35), (35, 35), (1000, 35),
        ]
        for c in cases {
            let tier = KofiLinks.tiers[KofiLinks.nearestTierIndex(to: c.amount)]
            XCTAssertEqual(tier, c.tier, "amount \(c.amount) snapped to $\(tier)")
        }
    }

    /// The invariant the button actually rests on: sweep every amount the
    /// slider (or a stale `tipAmount` in defaults) could hold, and assert the
    /// snapped tier is always one that opens a fixed-price checkout.
    func testEverySnappedAmountResolvesToAFixedPriceCheckout() throws {
        for step in stride(from: -50.0, through: 200.0, by: 0.5) {
            let index = KofiLinks.nearestTierIndex(to: step)
            guard KofiLinks.tiers.indices.contains(index) else {
                return XCTFail("amount \(step) produced out-of-range index \(index)")
            }
            let tier = KofiLinks.tiers[index]
            for other in KofiLinks.tiers where other != tier {
                XCTAssertLessThanOrEqual(
                    abs(Double(tier) - step), abs(Double(other) - step),
                    "amount \(step) snapped to $\(tier), but $\(other) is nearer"
                )
            }
            let code = try XCTUnwrap(
                KofiLinks.shopItemCodes[tier],
                "amount \(step) snapped to $\(tier), which has no fixed price"
            )
            XCTAssertEqual(
                KofiLinks.url(forTier: tier).absoluteString,
                "https://ko-fi.com/s/\(code)",
                "amount \(step) would show $\(tier) but open the wrong page"
            )
        }
    }
}
