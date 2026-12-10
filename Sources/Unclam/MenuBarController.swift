import AppKit
import Foundation
import UnclamCore

/// Pure `AppKit` menu-bar status item and dropdown menu controller.
@MainActor
final class MenuBarController: NSObject, NSMenuDelegate {
    private let coordinator: DisplayCoordinator
    private let launchAtLogin: LaunchAtLoginManager
    private let statusItem: NSStatusItem
    private let menu = NSMenu()

    private let statusHeaderItem = NSMenuItem(title: L10n.statusChecking, action: nil, keyEquivalent: "")
    private let modeToggleItem = NSMenuItem(title: L10n.menuModeToggle, action: #selector(handleToggleMode), keyEquivalent: "")
    private let emergencyRestoreItem = NSMenuItem(title: L10n.menuRestoreBuiltIn, action: #selector(handleEmergencyRestore), keyEquivalent: "u")
    private let launchAtLoginItem = NSMenuItem(title: L10n.menuLaunchAtLogin, action: #selector(handleToggleLaunchAtLogin), keyEquivalent: "")
    private let aboutItem = NSMenuItem(title: L10n.menuAbout, action: #selector(handleAbout), keyEquivalent: "")
    private let quitItem = NSMenuItem(title: L10n.menuQuit, action: #selector(handleQuit), keyEquivalent: "q")

    init(coordinator: DisplayCoordinator, launchAtLogin: LaunchAtLoginManager) {
        self.coordinator = coordinator
        self.launchAtLogin = launchAtLogin
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()

        setupMenu()
        applySnapshot(coordinator.snapshot)
    }

    func applySnapshot(_ snapshot: CoordinatorSnapshot) {
        let primaryName = primaryExternalDisplayName(for: snapshot.topology)
        updateStatusIcon(for: snapshot, primaryExternalName: primaryName)
        statusHeaderItem.title = statusText(for: snapshot, primaryExternalName: primaryName)
        modeToggleItem.state = snapshot.isModeEnabled ? .on : .off

        // Enable quick restore whenever mode is ON or built-in is currently soft-disconnected.
        let canRestore = snapshot.isModeEnabled || !snapshot.topology.isBuiltInOnline
        emergencyRestoreItem.isEnabled = canRestore
    }

    private func setupMenu() {
        menu.delegate = self
        menu.autoenablesItems = false

        statusHeaderItem.isEnabled = false
        menu.addItem(statusHeaderItem)
        menu.addItem(.separator())

        modeToggleItem.target = self
        modeToggleItem.isEnabled = true
        menu.addItem(modeToggleItem)

        emergencyRestoreItem.target = self
        emergencyRestoreItem.keyEquivalentModifierMask = [.control, .option, .command]
        menu.addItem(emergencyRestoreItem)
        menu.addItem(.separator())

        launchAtLoginItem.target = self
        launchAtLoginItem.isEnabled = true
        menu.addItem(launchAtLoginItem)
        menu.addItem(.separator())

        aboutItem.target = self
        aboutItem.isEnabled = true
        menu.addItem(aboutItem)

        quitItem.target = self
        quitItem.keyEquivalentModifierMask = [.command]
        quitItem.isEnabled = true
        menu.addItem(quitItem)

        statusItem.menu = menu
    }

    private func updateStatusIcon(for snapshot: CoordinatorSnapshot, primaryExternalName: String?) {
        guard let button = statusItem.button else { return }

        let iconState = resolveIconState(for: snapshot)
        button.image = StatusBarIconRenderer.image(for: iconState)
        button.imagePosition = .imageOnly
        button.title = ""
        button.toolTip = tooltipText(for: snapshot, primaryExternalName: primaryExternalName)
    }

    private func resolveIconState(for snapshot: CoordinatorSnapshot) -> StatusBarIconState {
        switch snapshot.status {
        case .activeSingleExternal:
            return .externalOnly
        case .pausedDualScreen(let count):
            if count > 0 {
                return snapshot.topology.isBuiltInOnline ? .dualDisplay : .externalOnly
            }
            return .builtInOnly
        case .standbyNoExternal:
            return .builtInOnly
        case .awaitingConfirmation, .transitioning:
            return .transitioning
        case .error:
            if !snapshot.topology.hasOnlineExternalDisplay {
                return .builtInOnly
            }
            return snapshot.topology.isBuiltInOnline ? .dualDisplay : .transitioning
        }
    }

    private func tooltipText(for snapshot: CoordinatorSnapshot, primaryExternalName: String?) -> String {
        switch snapshot.status {
        case .activeSingleExternal:
            return L10n.tooltipExternalOnly(primaryName: primaryExternalName)
        case .awaitingConfirmation:
            return L10n.tooltipAwaitingConfirm
        case .standbyNoExternal:
            return L10n.tooltipBuiltInOnly
        case .transitioning(let reason):
            return L10n.tooltipTransitioning(reason)
        case .pausedDualScreen(let count):
            return count > 0 ? L10n.tooltipDualDisplay : L10n.tooltipPausedNoExternal
        case .error(let message):
            return L10n.tooltipError(message)
        }
    }

    private func statusText(for snapshot: CoordinatorSnapshot, primaryExternalName: String?) -> String {
        switch snapshot.status {
        case .activeSingleExternal(let count):
            return L10n.statusExternalOnly(primaryName: primaryExternalName, externalCount: count)
        case .awaitingConfirmation:
            return L10n.statusAwaitingConfirm
        case .standbyNoExternal:
            return L10n.statusStandby
        case .transitioning(let reason):
            return L10n.transitionText(reason)
        case .pausedDualScreen(let count):
            return count > 0
                ? L10n.statusDualDisplay(primaryName: primaryExternalName)
                : L10n.statusPausedNoExternal
        case .error(let message):
            return L10n.statusError(message)
        }
    }

    /// Resolves the user-facing name (e.g. `"U2790B"`) for the primary online external display via `NSScreen`.
    private func primaryExternalDisplayName(for topology: DisplayTopology) -> String? {
        let externalIDs = topology.onlineExternalDisplays.map(\.id)
        guard !externalIDs.isEmpty else { return nil }

        var namesByID: [UInt32: String] = [:]
        for screen in NSScreen.screens {
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
                continue
            }
            let name = screen.localizedName.trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty {
                namesByID[number.uint32Value] = name
            }
        }

        for id in externalIDs {
            if let name = namesByID[id] {
                return name
            }
        }
        return nil
    }

    func menuWillOpen(_ menu: NSMenu) {
        coordinator.reconcileOnUserInteraction()
        applySnapshot(coordinator.snapshot)
        launchAtLoginItem.state = launchAtLogin.isEnabled ? .on : .off
    }

    @objc private func handleToggleMode() {
        let next = !coordinator.snapshot.isModeEnabled
        coordinator.setSingleExternalModeEnabled(next)
    }

    @objc private func handleEmergencyRestore() {
        coordinator.triggerEmergencyRestore()
    }

    @objc private func handleToggleLaunchAtLogin() {
        let targetState = !launchAtLogin.isEnabled
        do {
            try launchAtLogin.setEnabled(targetState)
            launchAtLoginItem.state = launchAtLogin.isEnabled ? .on : .off
            if targetState && launchAtLogin.requiresApprovalInSystemSettings {
                showInfoAlert(
                    title: L10n.alertLoginApprovalTitle,
                    message: L10n.alertLoginApprovalMessage,
                    openLoginItemsButton: true
                )
            }
        } catch {
            showInfoAlert(
                title: L10n.alertLoginErrorTitle,
                message: L10n.alertLoginErrorMessage(error.localizedDescription),
                openLoginItemsButton: false
            )
        }
    }

    @objc private func handleAbout() {
        NSApp.activate(ignoringOtherApps: true)
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        paragraph.lineSpacing = 3

        let credits = NSAttributedString(
            string: L10n.aboutCredits,
            attributes: [
                .font: NSFont.systemFont(ofSize: 11.5),
                .foregroundColor: NSColor.secondaryLabelColor,
                .paragraphStyle: paragraph
            ]
        )
        NSApp.orderFrontStandardAboutPanel(options: [
            .credits: credits
        ])
    }

    @objc private func handleQuit() {
        NSApp.terminate(nil)
    }

    private func showInfoAlert(title: String, message: String, openLoginItemsButton: Bool) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = title
        alert.informativeText = message
        if openLoginItemsButton {
            alert.addButton(withTitle: L10n.alertLoginApprovalOpenSettings)
            alert.addButton(withTitle: L10n.alertLoginApprovalLater)
            if alert.runModal() == .alertFirstButtonReturn {
                launchAtLogin.openSystemSettingsLoginItems()
            }
        } else {
            alert.addButton(withTitle: L10n.alertOK)
            _ = alert.runModal()
        }
    }
}
