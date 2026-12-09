import Foundation
import ServiceManagement

/// Manages macOS native Launch at Login registration via `SMAppService.mainApp`.
@MainActor
final class LaunchAtLoginManager {
    var status: SMAppService.Status {
        SMAppService.mainApp.status
    }

    var isEnabled: Bool {
        status == .enabled
    }

    var requiresApprovalInSystemSettings: Bool {
        status == .requiresApproval
    }

    func setEnabled(_ enabled: Bool) throws {
        if enabled {
            try SMAppService.mainApp.register()
        } else {
            try SMAppService.mainApp.unregister()
        }
    }

    func openSystemSettingsLoginItems() {
        SMAppService.openSystemSettingsLoginItems()
    }
}
