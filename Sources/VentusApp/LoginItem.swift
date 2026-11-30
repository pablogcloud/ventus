import Foundation
import ServiceManagement
import os.log

/// Launch-at-login for the menu-bar app, backed by SMAppService (macOS 13+).
/// The registration is persisted by the system — this type only reads and
/// toggles it.
@MainActor
final class LoginItem: ObservableObject {
    @Published private(set) var isEnabled = false
    @Published private(set) var isAvailable = false

    private let log = Logger(subsystem: "com.formm.ventus.app", category: "loginitem")

    init() {
        isAvailable = true
        refresh()
    }

    func refresh() {
        isEnabled = SMAppService.mainApp.status == .enabled
    }

    /// Registers or unregisters the app as a login item. Returns false (and
    /// leaves state unchanged) if the system rejects it.
    @discardableResult
    func setEnabled(_ enabled: Bool) -> Bool {
        do {
            if enabled {
                if SMAppService.mainApp.status != .enabled {
                    try SMAppService.mainApp.register()
                }
            } else {
                if SMAppService.mainApp.status == .enabled {
                    try SMAppService.mainApp.unregister()
                }
            }
            refresh()
            return true
        } catch {
            log.error("login item \(enabled ? "register" : "unregister") failed: \(error.localizedDescription, privacy: .public)")
            refresh()
            return false
        }
    }
}
