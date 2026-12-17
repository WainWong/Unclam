import Foundation
import UnclamCore

/// Lightweight typed localization helper backed by `Bundle.main` `.lproj/Localizable.strings`.
/// Falls back cleanly to readable strings if executed outside an `.app` bundle (e.g. `swift run`).
enum L10n {
    private static func tr(_ key: String, fallback: String) -> String {
        Bundle.main.localizedString(forKey: key, value: fallback, table: "Localizable")
    }

    private static func fmt(_ key: String, fallback: String, _ args: CVarArg...) -> String {
        let format = tr(key, fallback: fallback)
        return String(format: format, locale: Locale.current, arguments: args)
    }

    // MARK: - Status Header

    static var statusChecking: String {
        tr("status.checking", fallback: "Checking displays…")
    }

    static func statusExternalOnly(primaryName: String?, externalCount: Int) -> String {
        if let name = primaryName, !name.isEmpty {
            if externalCount > 1 {
                let extra = externalCount - 1
                // zh-Hans uses total count ("等 %d 台"), en uses "+%d" — resolve cleanly by inspecting format.
                let format = tr("status.external_only.named_multi", fallback: "External Only · %@ +%d")
                let number = format.contains("等") ? externalCount : extra
                return String(format: format, locale: Locale.current, name, number)
            }
            return fmt("status.external_only.named", fallback: "External Only · %@", name)
        }
        if externalCount <= 1 {
            return tr("status.external_only.count_one", fallback: "External Only · 1 Display")
        }
        return fmt("status.external_only.count", fallback: "External Only · %d Displays", externalCount)
    }

    static func statusDualDisplay(primaryName: String?) -> String {
        if let name = primaryName, !name.isEmpty {
            return fmt("status.dual_display.named", fallback: "Dual Display · %@ + Built-in", name)
        }
        return tr("status.dual_display.generic", fallback: "Dual Display · Built-in On")
    }

    static var statusPausedNoExternal: String {
        tr("status.paused.no_external", fallback: "Paused · No External Display")
    }

    static var statusStandby: String {
        tr("status.standby", fallback: "Built-in Only · Auto on Connect")
    }

    static var statusAwaitingConfirm: String {
        tr("status.awaiting_confirm", fallback: "Awaiting Confirmation · Reverts in 15s")
    }

    static func transitionText(_ reason: TransitionReason) -> String {
        switch reason {
        case .waitingForBuiltInWake:
            return tr("status.transition.internal", fallback: "Waiting for built-in display to wake…")
        case .waitingForUnlock:
            return tr("status.transition.unlock", fallback: "Waiting for screen unlock…")
        case .waitingForExternalWake:
            return tr("status.transition.wake", fallback: "Waiting for external display to wake…")
        case .waitingForExternalSignal:
            return tr("status.transition.signal", fallback: "Waiting for external display signal…")
        case .stabilizingBeforeDisconnect:
            return tr("status.transition.stabilize", fallback: "External display connected, switching…")
        }
    }

    static func statusError(_ detail: String) -> String {
        fmt("status.error", fallback: "Error · %@", detail)
    }

    // MARK: - Tooltips

    static func tooltipExternalOnly(primaryName: String?) -> String {
        if let name = primaryName, !name.isEmpty {
            return fmt("tooltip.external_only.named", fallback: "Unclam — External Only (%@)", name)
        }
        return tr("tooltip.external_only.generic", fallback: "Unclam — External Only")
    }

    static var tooltipDualDisplay: String {
        tr("tooltip.dual_display", fallback: "Unclam — Dual Display")
    }

    static var tooltipBuiltInOnly: String {
        tr("tooltip.builtin_only", fallback: "Unclam — Built-in Only (auto-switches on connect)")
    }

    static var tooltipPausedNoExternal: String {
        tr("tooltip.paused_no_external", fallback: "Unclam — Paused (no external display)")
    }

    static var tooltipAwaitingConfirm: String {
        tr("tooltip.awaiting_confirm", fallback: "Unclam — Awaiting first-time confirmation")
    }

    static func tooltipTransitioning(_ reason: TransitionReason) -> String {
        fmt("tooltip.transitioning", fallback: "Unclam — %@", transitionText(reason))
    }

    static func tooltipError(_ detail: String) -> String {
        fmt("tooltip.error", fallback: "Unclam Error — %@", detail)
    }

    // MARK: - Menu Items & About

    static var menuModeToggle: String { tr("menu.mode_toggle", fallback: "Single External Mode") }
    static var menuRestoreBuiltIn: String { tr("menu.restore_builtin", fallback: "Restore Built-in Display") }
    static var menuLaunchAtLogin: String { tr("menu.launch_at_login", fallback: "Launch at Login") }
    static var menuAbout: String { tr("menu.about", fallback: "About Unclam") }
    static var menuQuit: String { tr("menu.quit", fallback: "Quit Unclam") }
    static var aboutCredits: String {
        tr("about.credits", fallback: "Open-lid single external display utility with True Tone preserved.\n\n⌃⌥⌘U: Restore built-in display anytime\nQuitting automatically restores the built-in display.")
    }

    // MARK: - First-Disconnect Confirmation

    static var confirmTitle: String { tr("confirm.title", fallback: "Unclam") }
    static var confirmHeadline: String { tr("confirm.headline", fallback: "Built-in Display Disconnected") }
    static var confirmBody: String {
        tr("confirm.body", fallback: "If your external display looks right, click Keep to save this setting. You won't be asked again. Press ⌃⌥⌘U anytime to restore.")
    }
    static func confirmCountdown(_ seconds: Int) -> String {
        fmt("confirm.countdown", fallback: "Reverting to dual display in %ds", seconds)
    }
    static var confirmKeep: String { tr("confirm.keep", fallback: "Keep") }
    static var confirmRevert: String { tr("confirm.revert", fallback: "Revert") }

    // MARK: - Alerts

    static var alertLoginApprovalTitle: String { tr("alert.login_approval.title", fallback: "Approve Login Item in System Settings") }
    static var alertLoginApprovalMessage: String {
        tr("alert.login_approval.message", fallback: "macOS requires enabling Unclam under System Settings → General → Login Items.")
    }
    static var alertLoginApprovalOpenSettings: String { tr("alert.login_approval.open_settings", fallback: "Open Login Items") }
    static var alertLoginApprovalLater: String { tr("alert.login_approval.later", fallback: "Later") }

    static var alertLoginErrorTitle: String { tr("alert.login_error.title", fallback: "Unable to Update Launch at Login") }
    static func alertLoginErrorMessage(_ detail: String) -> String {
        fmt("alert.login_error.message", fallback: "Move Unclam.app into the Applications folder (/Applications) before enabling Launch at Login.\n\nDetails: %@", detail)
    }
    static var alertOK: String { tr("alert.ok", fallback: "OK") }

    static var alertFatalTitle: String { tr("alert.fatal.title", fallback: "Unclam Could Not Initialize Display Services") }
    static var alertFatalQuit: String { tr("alert.fatal.quit", fallback: "Quit") }
}
