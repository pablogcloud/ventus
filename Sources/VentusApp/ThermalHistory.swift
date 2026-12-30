import Foundation

struct ThermalHistory {
    struct Sample: Equatable {
        let time: Date
        let value: Double
        let breakBefore: Bool
    }

    private(set) var groups: [String: [Sample]] = [:]
    private(set) var lastTime: Date?
    private var present = Set<String>()
    private var instance: UUID?
    static let window: TimeInterval = 600

    mutating func record(_ status: TelemetrySnapshot?) {
        guard let status, !status.sensors.isEmpty else {
            present.removeAll()
            return
        }
        let time = status.sampleTime ?? status.timestamp
        if instance != status.instance || lastTime.map({ $0 > time }) == true {
            self = Self()
            instance = status.instance
        }
        guard time != lastTime else { return }
        lastTime = time
        let cutoff = time.addingTimeInterval(-Self.window)
        for name in Array(groups.keys) {
            guard let first = groups[name]?.first, first.time < cutoff else { continue }
            groups[name]?.removeAll { $0.time < cutoff }
            if groups[name]?.isEmpty == true { groups.removeValue(forKey: name) }
        }
        for sensor in status.sensors {
            let name = sensor.groupName
            let previous = groups[name]?.last?.time
            let gap = !present.contains(name) || previous.map { time.timeIntervalSince($0) > 8 } == true
            groups[name, default: []].append(Sample(time: time, value: sensor.maxTemp, breakBefore: gap))
        }
        present = Set(status.sensors.map(\.groupName))
    }
}
