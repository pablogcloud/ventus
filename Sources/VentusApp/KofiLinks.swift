import Foundation

/// Where the tip button sends people, and why it is shaped this way.
///
/// Ko-fi has no URL parameter that presets a tip amount. This is not an
/// assumption — `https://ko-fi.com/pablogv?amount=20` was loaded against the
/// live site and the query string is stripped on navigation. The one documented
/// way a Ko-fi link can carry a price is a **Shop item**, reachable at
/// `ko-fi.com/s/<code>`, which has a fixed amount set when the item is created.
///
/// So each slider stop maps to one shop item. Until a code is filled in below
/// the button falls back to the profile page and the copy stops promising an
/// amount it cannot actually set — a button reading "Tip $20" that opens a page
/// defaulting to something else is worse than no number at all.
///
/// The four items exist, priced $5 / $10 / $20 / $35, each a fixed-price digital
/// item that redirects the buyer to the repo. A code is the part after
/// `ko-fi.com/s/` in an item's share link; re-create an item and its code
/// changes, so `shopItemCodes` is the one place to update.
enum KofiLinks {
    static let profile = URL(string: "https://ko-fi.com/pablogv")!

    /// The tip tiers, which are also the cup's four keyframes.
    static let tiers = [5, 10, 20, 35]

    /// Index of the tier an arbitrary amount snaps to. The slider position, the
    /// number on the button and the checkout URL are all derived from this one
    /// value, so they cannot drift apart — see `TipJarView`.
    static func nearestTierIndex(to amount: Double) -> Int {
        let nearest = tiers.enumerated().min {
            abs(Double($0.element) - amount) < abs(Double($1.element) - amount)
        }
        return nearest?.offset ?? 1
    }

    /// Tier amount → Ko-fi Shop item code.
    static let shopItemCodes: [Int: String] = [
        5: "5e21386548",
        10: "045ca2cb46",
        20: "2f976dda9d",
        35: "b742f3cd7c",
    ]

    /// True when this tier resolves to a fixed-price checkout rather than the
    /// generic profile page.
    static func hasFixedPrice(_ tier: Int) -> Bool {
        shopItemCodes[tier] != nil
    }

    static func url(forTier tier: Int) -> URL {
        guard let code = shopItemCodes[tier],
              let url = URL(string: "https://ko-fi.com/s/\(code)")
        else { return profile }
        return url
    }
}
