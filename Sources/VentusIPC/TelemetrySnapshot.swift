import Foundation
import VentusCore

/// Each edit compares the original curve inside the daemon's serialized update.
/// Unrelated profile, pin and rule changes are deliberately absent from the request.
public struct CurveChange: Codable {
    public let profile: String
    public let fan: Int
    public let expected: FanCurve
    public let replacement: FanCurve

    public init(profile: String, fan: Int, expected: FanCurve, replacement: FanCurve) {
        self.profile = profile
        self.fan = fan
        self.expected = expected
        self.replacement = replacement
    }
}

/// Shared by the daemon, app and CLI. The optional metadata also decodes old snapshots.
public struct TelemetrySnapshot: Codable, Sendable {
    public struct FanInfo: Codable, Sendable {
        public let fanIndex: Int
        public let actualRPM: Double
        public let targetRPM: Double
        public let readingAvailable: Bool?
        public let commanded: Bool?
        public let requestedRPM: Double?
        public var measuredRPM: Double? { readingAvailable == false ? nil : actualRPM }
        public var effectiveRPM: Double? { commanded == false ? nil : targetRPM }

        public init(fanIndex: Int, actualRPM: Double?, targetRPM: Double?, requestedRPM: Double? = nil) {
            self.fanIndex = fanIndex
            // Keep numeric keys for older clients. Modern readers use the availability flags.
            self.actualRPM = actualRPM ?? 0
            self.targetRPM = targetRPM ?? 0
            self.readingAvailable = actualRPM != nil
            self.commanded = targetRPM != nil
            self.requestedRPM = requestedRPM
        }
    }

    public struct SensorInfo: Codable, Sendable {
        public let groupName: String
        public let maxTemp: Double
        public let meanTemp: Double
        public let count: Int

        public init(groupName: String, maxTemp: Double, meanTemp: Double, count: Int) {
            self.groupName = groupName
            self.maxTemp = maxTemp
            self.meanTemp = meanTemp
            self.count = count
        }
    }

    public struct SensorTemp: Codable, Sendable {
        public let group: String
        public let celsius: Double

        public init(group: String, celsius: Double) {
            self.group = group
            self.celsius = celsius
        }
    }

    public struct Explanation: Codable, Sendable {
        public let fan: Int
        public let targetRPM: Double
        public let winner: String

        public init(fan: Int, targetRPM: Double, winner: String) {
            self.fan = fan
            self.targetRPM = targetRPM
            self.winner = winner
        }
    }

    public var mode: String
    public var activeProfile: String
    public var activeRule: String?
    public var timestamp: Date
    public var uptime: TimeInterval
    public var sensors: [SensorInfo]
    public var fans: [FanInfo]
    public var packageWatts: Double?
    public var explanations: [Explanation]
    public let version: String
    public var fanControlAvailable: Bool?
    public var sensorTemps: [SensorTemp]?
    public var sampleTime: Date?
    public var fault: String?
    public var instance: UUID?
    public var sequence: UInt64?
    public var configRevision: UInt64?

    public var isFanControlAvailable: Bool { fanControlAvailable ?? true }

    public init(mode: String, activeProfile: String, activeRule: String?, timestamp: Date,
                uptime: TimeInterval, sensors: [SensorInfo], fans: [FanInfo], packageWatts: Double?,
                explanations: [Explanation], version: String, fanControlAvailable: Bool? = nil,
                sensorTemps: [SensorTemp]? = nil) {
        self.mode = mode
        self.activeProfile = activeProfile
        self.activeRule = activeRule
        self.timestamp = timestamp
        self.uptime = uptime
        self.sensors = sensors
        self.fans = fans
        self.packageWatts = packageWatts
        self.explanations = explanations
        self.version = version
        self.fanControlAvailable = fanControlAvailable
        self.sensorTemps = sensorTemps
    }
}
