import AppKit
import Foundation

/// Non-blocking floating confirmation panel displayed on the external monitor during the very first disconnect.
/// Uses Auto Layout so both `zh-Hans` and `en` copy size cleanly without clipping, and automatically rolls back
/// after `countdownSeconds` (default 15s) if the user cannot see or confirm it.
@MainActor
final class FirstDisconnectAlertController: NSObject, NSWindowDelegate {
    private var panel: NSPanel?
    private var countdownLabel: NSTextField?
    private var progressIndicator: NSProgressIndicator?
    private var timer: Timer?
    private var totalSeconds: TimeInterval = 15
    private var deadline: Date?
    private var completion: (@MainActor (Bool) -> Void)?

    func present(countdownSeconds: Int = 15, completion: @escaping @MainActor (Bool) -> Void) {
        dismissSilently()
        let clampedSeconds = max(3, countdownSeconds)
        self.totalSeconds = TimeInterval(clampedSeconds)
        self.deadline = Date().addingTimeInterval(self.totalSeconds)
        self.completion = completion

        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 440, height: 180),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        panel.title = L10n.confirmTitle
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.level = .statusBar
        panel.isReleasedWhenClosed = false
        panel.delegate = self

        let rootView = NSView()
        rootView.translatesAutoresizingMaskIntoConstraints = false

        // Left app icon
        let iconView = NSImageView()
        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.image = NSApp.applicationIconImage
        iconView.imageScaling = .scaleProportionallyUpOrDown
        NSLayoutConstraint.activate([
            iconView.widthAnchor.constraint(equalToConstant: 64),
            iconView.heightAnchor.constraint(equalToConstant: 64)
        ])

        // Right content column
        let titleField = NSTextField(labelWithString: L10n.confirmHeadline)
        titleField.font = NSFont.boldSystemFont(ofSize: 15)
        titleField.lineBreakMode = .byWordWrapping

        let bodyField = NSTextField(wrappingLabelWithString: L10n.confirmBody)
        bodyField.font = NSFont.systemFont(ofSize: 13)
        bodyField.textColor = .secondaryLabelColor
        bodyField.preferredMaxLayoutWidth = 324

        let progress = NSProgressIndicator()
        progress.translatesAutoresizingMaskIntoConstraints = false
        progress.isIndeterminate = false
        progress.style = .bar
        progress.controlSize = .small
        progress.minValue = 0
        progress.maxValue = self.totalSeconds
        progress.doubleValue = self.totalSeconds
        self.progressIndicator = progress

        let countdown = NSTextField(labelWithString: L10n.confirmCountdown(clampedSeconds))
        countdown.font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        countdown.textColor = .secondaryLabelColor
        self.countdownLabel = countdown

        let countdownStack = NSStackView(views: [progress, countdown])
        countdownStack.orientation = .vertical
        countdownStack.alignment = .leading
        countdownStack.spacing = 4
        progress.widthAnchor.constraint(equalTo: countdownStack.widthAnchor).isActive = true

        let textStack = NSStackView(views: [titleField, bodyField, countdownStack])
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 8
        textStack.setCustomSpacing(12, after: bodyField)
        countdownStack.widthAnchor.constraint(equalTo: textStack.widthAnchor).isActive = true

        let topRow = NSStackView(views: [iconView, textStack])
        topRow.orientation = .horizontal
        topRow.alignment = .top
        topRow.spacing = 16

        // Bottom button row
        let revertButton = NSButton(title: L10n.confirmRevert, target: self, action: #selector(handleRevertClicked))
        revertButton.bezelStyle = .rounded
        revertButton.keyEquivalent = "\u{1b}"

        let keepButton = NSButton(title: L10n.confirmKeep, target: self, action: #selector(handleKeepClicked))
        keepButton.bezelStyle = .rounded
        keepButton.keyEquivalent = "\r"

        let buttonRow = NSStackView(views: [revertButton, keepButton])
        buttonRow.orientation = .horizontal
        buttonRow.alignment = .centerY
        buttonRow.spacing = 10

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let footerRow = NSStackView(views: [spacer, buttonRow])
        footerRow.orientation = .horizontal
        footerRow.alignment = .centerY

        let outerStack = NSStackView(views: [topRow, footerRow])
        outerStack.translatesAutoresizingMaskIntoConstraints = false
        outerStack.orientation = .vertical
        outerStack.alignment = .leading
        outerStack.spacing = 18

        rootView.addSubview(outerStack)
        NSLayoutConstraint.activate([
            outerStack.topAnchor.constraint(equalTo: rootView.topAnchor, constant: 20),
            outerStack.leadingAnchor.constraint(equalTo: rootView.leadingAnchor, constant: 20),
            outerStack.trailingAnchor.constraint(equalTo: rootView.trailingAnchor, constant: -20),
            outerStack.bottomAnchor.constraint(equalTo: rootView.bottomAnchor, constant: -18),
            topRow.widthAnchor.constraint(equalTo: outerStack.widthAnchor),
            footerRow.widthAnchor.constraint(equalTo: outerStack.widthAnchor),
            textStack.widthAnchor.constraint(greaterThanOrEqualToConstant: 320)
        ])

        panel.contentView = rootView
        rootView.layoutSubtreeIfNeeded()
        let fitted = rootView.fittingSize
        panel.setContentSize(fitted)

        if let targetScreen = NSScreen.main ?? NSScreen.screens.first {
            let visible = targetScreen.visibleFrame
            let frame = panel.frame
            let originX = visible.midX - frame.width / 2
            let originY = visible.midY - frame.height / 2
            panel.setFrameOrigin(NSPoint(x: originX, y: originY))
        } else {
            panel.center()
        }

        self.panel = panel
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)

        let countdownTimer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.tick()
            }
        }
        RunLoop.main.add(countdownTimer, forMode: .common)
        self.timer = countdownTimer
    }

    func dismissSilently() {
        timer?.invalidate()
        timer = nil
        deadline = nil
        completion = nil
        if let activePanel = panel {
            activePanel.delegate = nil
            activePanel.close()
        }
        panel = nil
        countdownLabel = nil
        progressIndicator = nil
    }

    private func tick() {
        guard let deadline else { return }
        let remaining = deadline.timeIntervalSinceNow
        if remaining <= 0 {
            finish(confirmed: false)
            return
        }
        progressIndicator?.doubleValue = remaining
        let displaySeconds = max(1, Int(ceil(remaining)))
        countdownLabel?.stringValue = L10n.confirmCountdown(displaySeconds)
    }

    private func finish(confirmed: Bool) {
        let callback = completion
        dismissSilently()
        callback?(confirmed)
    }

    @objc private func handleKeepClicked() {
        finish(confirmed: true)
    }

    @objc private func handleRevertClicked() {
        finish(confirmed: false)
    }

    func windowWillClose(_ notification: Notification) {
        // Closing via titlebar 'X' safely rolls back built-in display.
        if completion != nil {
            finish(confirmed: false)
        }
    }
}
