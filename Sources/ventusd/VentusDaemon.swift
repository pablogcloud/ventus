import Foundation
import VentusCore

@main
enum VentusDaemon {
    static func main() {
        // No fans are forced before runDaemon(), so immediate _exit during init is safe.
        signal(SIGTERM) { _ in _exit(0) }
        signal(SIGINT) { _ in _exit(0) }

        let arguments = CommandLine.arguments
        if arguments.dropFirst().first == "--version" {
            print(VentusVersion.current)
            return
        }
        if arguments.dropFirst().first == "--check-service" {
            guard arguments.count == 3, let pid = pid_t(arguments[2]), pid > 0 else { exit(2) }
            let connection = NSXPCConnection(machServiceName: "com.formm.ventus.daemon", options: .privileged)
            exit(ServiceCheck.run(pid: pid, connection: connection) ? 0 : 1)
        }
        guard arguments.count == 1 || (arguments.count == 2 && ["--dry-run", "--restore-auto"].contains(arguments[1])) else {
            fputs("Usage: ventusd [--dry-run | --restore-auto | --version | --check-service PID]\n", stderr)
            exit(2)
        }
        let dryRun = arguments.contains("--dry-run")
        let restoreAutoFlag = arguments.contains("--restore-auto")

        if restoreAutoFlag {
            logMessage("[Main] Restore-auto oneshot mode")
            guard let smc = SMCClient(logger: logMessage) else {
                logMessage("[Main] FAILED: cannot open SMC connection — fans may still be forced")
                exit(1)
            }
            let owner = HardwareOwner(hardware: smc, logger: logMessage)
            let result = owner.submit(.restore, deadline: 3)
            logMessage("[Main] Restore-auto result: \(result)")
            if result == .ok || (result == .noHardware && owner.isVerifiedFanless) {
                exit(0)
            }
            exit(1)
        }

        logMessage("[Main] Starting with dryRun: \(dryRun)")

        do {
            let controller = try DaemonController(dryRun: dryRun)
            logMessage("[Main] Calling controller.run()")
            controller.run()
            logMessage("[Main] controller.run() returned")
        } catch {
            logMessage("[Fatal] Failed to initialize: \(error)")
            exit(1)
        }
    }
}
