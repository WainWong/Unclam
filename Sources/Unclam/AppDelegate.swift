import AppKit
import Darwin
import Foundation
import UnclamCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var coordinator: DisplayCoordinator?
    private var menuBarController: MenuBarController?
    private var hotKeyManager: GlobalHotKeyManager?
    private let alertController = FirstDisconnectAlertController()
    private let launchAtLogin = LaunchAtLoginManager()
    private var signalSources: [DispatchSourceSignal] = []
    private var externalStateObserver: NSObjectProtocol?
    private var appNapActivity: NSObjectProtocol?
    private var isDuplicateInstance = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        if hasAnotherRunningInstance() {
            isDuplicateInstance = true
            NSApp.terminate(nil)
            return
        }

        installTerminationSignalHandlers()
        appNapActivity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep],
            reason: "Monitor display hotplug and wake events to prevent built-in display lockout"
        )

        let preferences = PreferencesStore()
        let adapter: SkyLightAdapter
        do {
            adapter = try SkyLightAdapter(preferences: preferences)
        } catch {
            presentFatalStartupError(error)
            NSApp.terminate(nil)
            return
        }

        let monitor = MacSystemEventMonitor()
        let alertCtrl = self.alertController
        let coordinator = DisplayCoordinator(
            hardware: adapter,
            preferences: preferences,
            eventMonitor: monitor,
            firstDisconnectConfirmPresenter: { reply in
                alertCtrl.present(countdownSeconds: DisplayCoordinator.firstDisconnectConfirmationSeconds, completion: reply)
            }
        )

        let menuController = MenuBarController(coordinator: coordinator, launchAtLogin: launchAtLogin)
        coordinator.onSnapshotChange = { [weak menuController, weak alertCtrl] snapshot in
            menuController?.applySnapshot(snapshot)
            if snapshot.status != .awaitingConfirmation {
                alertCtrl?.dismissSilently()
            }
        }

        let hotKey = GlobalHotKeyManager { [weak coordinator] in
            coordinator?.triggerEmergencyRestore()
        }
        hotKey.registerDefaultEmergencyHotKey()

        externalStateObserver = DistributedNotificationCenter.default().addObserver(
            forName: PreferencesStore.externalStateDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak coordinator] _ in
            MainActor.assumeIsolated {
                coordinator?.refreshFromExternalStateChange()
            }
        }

        self.coordinator = coordinator
        self.menuBarController = menuController
        self.hotKeyManager = hotKey

        coordinator.start()
    }

    func applicationWillTerminate(_ notification: Notification) {
        guard !isDuplicateInstance else { return }
        if let externalStateObserver {
            DistributedNotificationCenter.default().removeObserver(externalStateObserver)
            self.externalStateObserver = nil
        }
        if let appNapActivity {
            ProcessInfo.processInfo.endActivity(appNapActivity)
            self.appNapActivity = nil
        }
        hotKeyManager?.unregister()
        alertController.dismissSilently()
        coordinator?.handleAppWillTerminate()
    }

    private func hasAnotherRunningInstance() -> Bool {
        guard let bundleID = Bundle.main.bundleIdentifier else { return false }
        let currentPID = ProcessInfo.processInfo.processIdentifier
        return NSRunningApplication
            .runningApplications(withBundleIdentifier: bundleID)
            .contains { $0.processIdentifier != currentPID && !$0.isTerminated }
    }

    private func installTerminationSignalHandlers() {
        for sig in [SIGTERM, SIGINT] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler {
                MainActor.assumeIsolated {
                    NSApp.terminate(nil)
                }
            }
            source.resume()
            signalSources.append(source)
        }
    }

    private func presentFatalStartupError(_ error: Error) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = L10n.alertFatalTitle
        alert.informativeText = error.localizedDescription
        alert.addButton(withTitle: L10n.alertFatalQuit)
        _ = alert.runModal()
    }
}
