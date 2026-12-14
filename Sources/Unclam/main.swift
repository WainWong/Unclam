import AppKit
import Foundation
import UnclamCore

enum LaunchMode {
    case menuBarApp
    case status
    case restore
    case help
    case unknown(String)

    static func parse(arguments: [String]) -> LaunchMode {
        let userArgs = arguments.dropFirst().filter { arg in
            !arg.hasPrefix("-psn_") && !arg.hasPrefix("-NS") && !arg.hasPrefix("-Apple")
        }
        guard let first = userArgs.first else {
            return .menuBarApp
        }
        switch first {
        case "--status", "status":
            return .status
        case "--restore", "restore":
            return .restore
        case "--help", "-h", "help":
            return .help
        default:
            return .unknown(first)
        }
    }
}

func printUsage() {
    print(
        """
        Unclam — macOS Open-Lid Built-In Display Soft-Disconnect Utility

        Usage:
          Unclam              Launch menu-bar utility (default when double-clicked)
          Unclam --status     Show current display topology, safety guard status, and persisted settings
          Unclam --restore    Emergency restore: immediately re-enable the built-in display and exit
          Unclam --help       Show this help message
        """
    )
}

func printStatus(adapter: SkyLightAdapter, preferences: PreferencesStore) {
    let topology = adapter.captureTopology()
    print("Unclam Topology Status")
    print("----------------------")
    print("Single-External Mode (saved): \(preferences.isSingleExternalModeEnabled ? "ON" : "PAUSED")")
    print("First-Disconnect Confirmed  : \(preferences.hasConfirmedFirstDisconnect ? "YES" : "NO")")
    print("Cached Built-In Display ID  : \(preferences.lastKnownBuiltInDisplayID.map(String.init) ?? "none")")
    print("Effective Built-In ID       : \(topology.effectiveBuiltInID.map(String.init) ?? "unknown")")
    print("Physical Lid (Clamshell)    : \(topology.isClamshellClosed ? "CLOSED" : "OPEN")")
    print("Built-In Online (Lit)       : \(topology.isBuiltInOnline ? "YES" : "NO (soft-disconnected or inactive)")")
    print("Online External Displays    : \(topology.onlineExternalDisplays.count)")
    print("Safe to Disconnect Built-In : \(topology.canSafelyDisconnectBuiltIn ? "YES" : "NO")")
    print("")
    print("Discovered Displays:")
    for d in topology.displays where d.isBuiltIn || !d.isHeadlessPlaceholder {
        let role = d.isBuiltIn ? "Built-In" : (d.isVirtualDevice ? "Virtual (ignored)" : "External")
        let mirrorNote = d.isInMirrorSet ? " [mirror, master=\(d.mirrorsDisplayID)]" : ""
        print(
            String(
                format: "  - id=%u (%@): online=%@ active=%@ asleep=%@ virtual=%@ vendor=0x%x model=0x%x %dx%d%@",
                d.id,
                role,
                d.isOnline ? "yes" : "no",
                d.isActive ? "yes" : "no",
                d.isAsleep ? "yes" : "no",
                d.isVirtualDevice ? "yes" : "no",
                d.vendorID,
                d.modelID,
                d.width,
                d.height,
                mirrorNote
            )
        )
    }
}

@MainActor
func launchMenuBarApp() -> Never {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let delegate = AppDelegate()
    app.delegate = delegate
    app.run()
    exit(0)
}

func run() -> Int32 {
    switch LaunchMode.parse(arguments: CommandLine.arguments) {
    case .menuBarApp:
        MainActor.assumeIsolated {
            launchMenuBarApp()
        }
    case .help:
        printUsage()
        return 0
    case .unknown(let flag):
        fputs("Unknown option: \(flag)\n\n", stderr)
        printUsage()
        return 2
    case .status:
        let preferences = PreferencesStore()
        do {
            let adapter = try SkyLightAdapter(preferences: preferences)
            printStatus(adapter: adapter, preferences: preferences)
            return 0
        } catch {
            fputs("Error initializing SkyLight adapter: \(error.localizedDescription)\n", stderr)
            return 1
        }
    case .restore:
        let preferences = PreferencesStore()
        preferences.isSingleExternalModeEnabled = false
        defer {
            DistributedNotificationCenter.default().postNotificationName(
                PreferencesStore.externalStateDidChangeNotification,
                object: nil,
                userInfo: nil,
                deliverImmediately: true
            )
        }
        do {
            let adapter = try SkyLightAdapter(preferences: preferences)
            let restoredID = try adapter.restoreBuiltIn()
            print("Restored built-in display (id=\(restoredID)) and paused single-external mode.")
            return 0
        } catch {
            fputs("Single-external mode paused. Failed to restore built-in display: \(error.localizedDescription)\n", stderr)
            return 1
        }
    }
}

exit(run())
