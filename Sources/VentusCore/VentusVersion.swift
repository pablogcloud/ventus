import Foundation

/// The version every Ventus binary reports.
///
/// This exists because the number used to be typed by hand in several places
/// and drifted: the app bundle claimed 1.0 for months while the package said
/// 1.1.3, and ventusd reported 1.0.0 in `ventusctl status` after 1.1.4 was
/// installed. A version string that lies is worse than no version string —
/// it sends whoever is diagnosing a bug report looking at the wrong code.
///
/// `scripts/release.sh` checks this value against the version it is packaging
/// and refuses to build if they disagree, so the two cannot drift again.
public enum VentusVersion {
    public static let current = "1.1.6"
}
