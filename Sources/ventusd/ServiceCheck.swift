import Foundation
import VentusCore
import VentusIPC

/// A registered launchd job may be waiting to restart, or still running the
/// previous binary. Require a fresh reply from the actual process we just saw.
enum ServiceCheck {
    static func accepts(_ data: Data, expectedPID: pid_t, peerPID: pid_t, now: Date = Date()) -> Bool {
        guard expectedPID > 0, expectedPID == peerPID,
              let status = try? JSONDecoder().decode(TelemetrySnapshot.self, from: data),
              status.version == VentusVersion.current, status.instance != nil,
              ["observe", "monitor", "armed"].contains(status.mode),
              let time = status.sampleTime, (0...8).contains(now.timeIntervalSince(time)),
              !status.sensors.isEmpty, status.fault == nil else { return false }
        return true
    }

    static func run(pid: pid_t, connection: NSXPCConnection) -> Bool {
        connection.remoteObjectInterface = NSXPCInterface(with: VentusXPCProtocol.self)
        connection.resume()
        defer { connection.invalidate() }
        let completion = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var healthy = false
        guard let proxy = connection.remoteObjectProxyWithErrorHandler({ _ in completion.signal() })
            as? VentusXPCProtocol else { return false }
        proxy.getStatus { data in
            let match = accepts(data, expectedPID: pid, peerPID: connection.processIdentifier)
            lock.withLock { healthy = match }
            completion.signal()
        }
        guard completion.wait(timeout: .now() + 1) == .success else { return false }
        return lock.withLock { healthy }
    }
}
