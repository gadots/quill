import Foundation
import ServiceManagement

/// "Open at Login" for Quill.app (#28).
///
/// Only when quill runs from the app bundle: `SMAppService.mainApp` registers
/// the bundle itself as a login item, the way any Mac app does, and it shows
/// in System Settings → General → Login Items. The bare binary installed by
/// `scripts/install` has no bundle to register, so it keeps using
/// `quill install --launch-at-login` (a LaunchAgent) instead. Use one or the
/// other: both would start two quills at login.
@MainActor
enum LoginItem {
    static var isAvailable: Bool {
        Bundle.main.bundleURL.pathExtension == "app"
    }

    static var isEnabled: Bool {
        SMAppService.mainApp.status == .enabled
    }

    /// Turns the login item on or off. If macOS wants the user to approve
    /// it, opens the Login Items pane so they can.
    static func set(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            FileHandle.standardError.write(Data(
                "open at login: couldn't \(enabled ? "register" : "unregister"): \(error)\n".utf8
            ))
        }
        if SMAppService.mainApp.status == .requiresApproval {
            SMAppService.openSystemSettingsLoginItems()
        }
    }
}
