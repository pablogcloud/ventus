import Combine
import Foundation

/// The panel is retained between openings. Keep one request alive across
/// quick toggles and let the persisted throttle decide when to fetch again.
@MainActor
final class PanelUpdates: ObservableObject {
    @Published private(set) var outcome: UpdateChecker.Outcome?
    private let check: () async -> UpdateChecker.Outcome?
    private var request: Task<Void, Never>?

    init(check: @escaping () async -> UpdateChecker.Outcome? = { await UpdateChecker.check() }) {
        self.check = check
    }

    @discardableResult
    func refresh(enabled: Bool, offline: Bool) -> Task<Void, Never>? {
        guard enabled, !offline else {
            request?.cancel()
            request = nil
            outcome = nil
            return nil
        }
        if let request { return request }
        let task = Task { [weak self, check] in
            let result = await check()
            guard let self, !Task.isCancelled else { return }
            self.request = nil
            // A throttled or failed request does not clear a known update.
            if let result { self.outcome = result }
        }
        request = task
        return task
    }
}

/// Checks whether a newer Ventus has been published.
///
/// This is the **only** network request Ventus makes. It is a plain GET of a
/// static JSON file on iventus.app — no identifiers, no query parameters, no
/// cookies, nothing about the machine leaves it. The server learns only what
/// any web request reveals (an IP address and a user agent), and it learns that
/// only if the user leaves the check enabled.
///
/// It deliberately does **not** install anything. Ventus is an app plus a root
/// LaunchDaemon at /usr/local/libexec/ventusd; replacing that binary requires a
/// privileged install, so updates ship as a signed, notarized .pkg and the user
/// stays in control of when it runs. All this does is notice and point.
enum UpdateChecker {

    /// Where the manifest lives. Static file, served next to the site.
    static let manifestURL = URL(string: "https://iventus.app/version.json")!

    /// The only host an update prompt may send the user to.
    static let downloadHost = "iventus.app"

    /// The manifest is four short strings. Anything larger is either a
    /// misconfigured origin or someone trying to exhaust memory; a timeout does
    /// not protect against a fast, endless response.
    static let maxManifestBytes = 64 * 1024

    /// Opt-out. Absent means enabled, so a fresh install checks; once the user
    /// turns it off the app is fully offline again.
    static let defaultsKey = "updateCheckEnabled"

    struct Manifest: Decodable, Equatable {
        let version: String
        let minimumOS: String?
        let url: String
        let notes: String?
    }

    enum Outcome: Equatable {
        case upToDate
        case updateAvailable(version: String, url: URL, notes: String?)
        /// Manifest advertises a build this Mac cannot run — treat as up to
        /// date rather than nagging the user toward an install that will fail.
        case requiresNewerOS(version: String, minimumOS: String)
    }

    // MARK: - Pure logic (unit-tested; no I/O)

    /// Compares dotted numeric versions without lexicographic surprises:
    /// "1.10.0" is newer than "1.9.0", and "1.2" equals "1.2.0".
    ///
    /// Anything that is not a plain dotted-numeric version is **rejected**, not
    /// coerced. Salvaging digits out of malformed input is what turns a typo
    /// into a false "update available": "1..2" would parse to [1,2] and beat
    /// 1.1.9, "2beta" would parse to 2 and beat 1.9.9, and "1.2.0-beta.1" would
    /// outrank the stable 1.2.0 it precedes. The manifest arrives over the
    /// network, so garbage in it must mean "do nothing".
    static func isNewer(_ candidate: String, than current: String) -> Bool {
        guard let c = parse(candidate), let base = parse(current) else { return false }
        return order(c, base) == .orderedDescending
    }

    /// Returns nil when either side is not a well-formed version.
    static func compare(_ lhs: String, _ rhs: String) -> ComparisonResult? {
        guard let l = parse(lhs), let r = parse(rhs) else { return nil }
        return order(l, r)
    }

    private static func order(_ l: [Int], _ r: [Int]) -> ComparisonResult {
        for i in 0 ..< max(l.count, r.count) {
            let a = i < l.count ? l[i] : 0
            let b = i < r.count ? r[i] : 0
            if a != b { return a < b ? .orderedAscending : .orderedDescending }
        }
        return .orderedSame
    }

    /// Strict: 1–4 dot-separated groups of ASCII digits, nothing else. Rejects
    /// empty components, prerelease suffixes, unicode digits, and values too
    /// large for Int.
    static func parse(_ v: String) -> [Int]? {
        let parts = v.split(separator: ".", omittingEmptySubsequences: false)
        guard (1 ... 4).contains(parts.count) else { return nil }
        var out: [Int] = []
        out.reserveCapacity(parts.count)
        for part in parts {
            guard !part.isEmpty,
                  part.allSatisfy({ $0.isASCII && $0.isNumber }),
                  let n = Int(part)
            else { return nil }
            out.append(n)
        }
        return out
    }

    /// The whole decision, given a manifest and the running environment.
    static func evaluate(
        manifest: Manifest,
        currentVersion: String,
        currentOS: String
    ) -> Outcome {
        guard isNewer(manifest.version, than: currentVersion) else { return .upToDate }

        if let minimum = manifest.minimumOS {
            // A malformed minimum means the manifest cannot be trusted to say
            // what it needs, so decline rather than guess.
            guard let ordering = compare(currentOS, minimum) else { return .upToDate }
            if ordering == .orderedAscending {
                return .requiresNewerOS(version: manifest.version, minimumOS: minimum)
            }
        }

        // The manifest is fetched over the network, and this URL is handed
        // straight to the user's browser. https alone is not enough — any
        // attacker-controlled host can serve https. Pin it to our own domain so
        // a tampered or hijacked manifest cannot turn the update prompt into a
        // one-click route to somebody else's download.
        guard let url = URL(string: manifest.url),
              url.scheme == "https",
              let host = url.host?.lowercased(),
              host == downloadHost || host == "www.\(downloadHost)"
        else { return .upToDate }

        return .updateAvailable(version: manifest.version, url: url, notes: manifest.notes)
    }

    // MARK: - Network

    static func isEnabled(in defaults: UserDefaults) -> Bool {
        defaults.object(forKey: defaultsKey) as? Bool ?? true
    }

    /// How long to wait between checks. The panel can be opened dozens of times
    /// a day; a fan controller has no business making dozens of requests for a
    /// file that changes a few times a year.
    static let minimumInterval: TimeInterval = 6 * 3600

    static let lastCheckKey = "updateLastCheckedAt"

    /// Pure so the throttle is testable without a clock or defaults.
    ///
    /// The obvious alternative — "only check while we have no result yet" —
    /// looks like a once-per-session guard but is really once-per-view-instance,
    /// and the panel view is retained and reused. The first `.upToDate` would
    /// then suppress every later check until the app restarted, so an update
    /// published this afternoon would never be seen.
    static func isDue(lastCheck: Date?, now: Date, interval: TimeInterval = minimumInterval) -> Bool {
        guard let lastCheck else { return true }
        let elapsed = now.timeIntervalSince(lastCheck)
        // A clock moved backwards (timezone fix, NTP correction) yields a
        // negative interval; treat that as due rather than waiting it out.
        return elapsed < 0 || elapsed >= interval
    }

    static var currentVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.0"
    }

    static var currentOSVersion: String {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
    }

    /// Fetches and evaluates. Any failure — offline, DNS, timeout, malformed
    /// JSON — resolves to `nil` and is never surfaced: a fan controller has no
    /// business interrupting anyone because a web request failed.
    static func check(session: URLSession = .shared, now: Date = Date(), defaults: UserDefaults = .standard) async -> Outcome? {
        guard isEnabled(in: defaults), !Task.isCancelled else { return nil }

        let last = defaults.object(forKey: lastCheckKey) as? Date
        guard isDue(lastCheck: last, now: now) else { return nil }
        defaults.set(now, forKey: lastCheckKey)

        var request = URLRequest(url: manifestURL)
        request.httpShouldHandleCookies = false
        request.timeoutInterval = 10
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.httpMethod = "GET"

        do {
            // Streamed with a hard byte cap rather than data(for:), which would
            // happily buffer however much the server decides to send.
            let (stream, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else { return nil }
            if http.expectedContentLength > Int64(maxManifestBytes) { return nil }

            var data = Data()
            data.reserveCapacity(1024)
            for try await byte in stream {
                data.append(byte)
                if data.count > maxManifestBytes { return nil }
            }

            let manifest = try JSONDecoder().decode(Manifest.self, from: data)
            return evaluate(
                manifest: manifest,
                currentVersion: currentVersion,
                currentOS: currentOSVersion
            )
        } catch {
            return nil
        }
    }
}
