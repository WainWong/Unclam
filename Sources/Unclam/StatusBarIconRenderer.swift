import AppKit
import Foundation

/// Visual states for Unclam's fixed-width (`20×18pt`) G1-synced monochrome template status bar icon.
/// Follows the unified grammar: **solid fill = display lit**, **dimmed outline = display off / absent**.
enum StatusBarIconState: Equatable {
    /// External display lit, built-in soft-disconnected.
    case externalOnly
    /// Both external and built-in displays lit (paused dual-screen mode).
    case dualDisplay
    /// Only built-in laptop display lit (no external monitor connected).
    case builtInOnly
    /// Transient stabilization, wake handshake, or first-time confirmation.
    case transitioning
}

/// Renders crisp, fixed-width (`20×18pt`) Retina-sharp monochrome template `NSImage` icons
/// synchronized with Unclam's G1 interlocked lower-left laptop + upper-right display geometry.
@MainActor
enum StatusBarIconRenderer {
    static let canvasSize = NSSize(width: 20, height: 18)

    private static var cache: [StatusBarIconState: NSImage] = [:]

    static func image(for state: StatusBarIconState) -> NSImage {
        if let cached = cache[state] {
            return cached
        }
        let img = render(state: state)
        cache[state] = img
        return img
    }

    private static func render(state: StatusBarIconState) -> NSImage {
        let image = NSImage(size: canvasSize, flipped: true) { _ in
            guard let ctx = NSGraphicsContext.current else { return false }

            let externalRect = NSRect(x: 4.8, y: 2.0, width: 13.8, height: 10.2)
            let cutoutRect = NSRect(x: 0.2, y: 6.3, width: 9.9, height: 9.2)
            let laptopRect = NSRect(x: 1.5, y: 7.7, width: 7.2, height: 5.2)

            // 1 & 2. Render upper-right external display inside an isolated transparency layer so
            // the `.clear` G1 interlocking cutout never leaks into the parent menu-bar graphics context.
            let cg = ctx.cgContext
            cg.beginTransparencyLayer(auxiliaryInfo: nil)

            switch state {
            case .externalOnly, .dualDisplay:
                NSColor.black.setFill()
                NSBezierPath(roundedRect: externalRect, xRadius: 2.1, yRadius: 2.1).fill()

            case .builtInOnly:
                NSColor.black.withAlphaComponent(0.36).setStroke()
                let dashed = NSBezierPath(roundedRect: externalRect.insetBy(dx: 0.3, dy: 0.3), xRadius: 2.0, yRadius: 2.0)
                dashed.lineWidth = 1.25
                let pattern: [CGFloat] = [2.2, 1.7]
                dashed.setLineDash(pattern, count: pattern.count, phase: 0)
                dashed.stroke()

            case .transitioning:
                NSColor.black.setStroke()
                let outline = NSBezierPath(roundedRect: externalRect.insetBy(dx: 0.2, dy: 0.2), xRadius: 2.0, yRadius: 2.0)
                outline.lineWidth = 1.55
                outline.stroke()

                NSColor.black.setFill()
                NSBezierPath(ovalIn: NSRect(x: 11.0, y: 5.5, width: 3.2, height: 3.2)).fill()
            }

            // Punch out clean G1 interlocking negative-space notch around the lower-left laptop
            ctx.saveGraphicsState()
            ctx.compositingOperation = .clear
            NSColor.clear.setFill()
            NSBezierPath(roundedRect: cutoutRect, xRadius: 2.0, yRadius: 2.0).fill()
            ctx.restoreGraphicsState()

            cg.endTransparencyLayer()

            // 3. Draw tucked lower-left laptop (solid when lit, dimmed outline when off)
            switch state {
            case .dualDisplay, .builtInOnly:
                NSColor.black.setFill()
                NSBezierPath(roundedRect: laptopRect, xRadius: 1.1, yRadius: 1.1).fill()

                NSColor.black.setStroke()
                let base = NSBezierPath()
                base.move(to: NSPoint(x: 0.8, y: 14.9))
                base.line(to: NSPoint(x: 9.4, y: 14.9))
                base.lineWidth = 1.55
                base.lineCapStyle = .round
                base.stroke()

            case .externalOnly, .transitioning:
                NSColor.black.withAlphaComponent(0.38).setStroke()
                let offLid = NSBezierPath(roundedRect: laptopRect.insetBy(dx: 0.65, dy: 0.65), xRadius: 0.9, yRadius: 0.9)
                offLid.lineWidth = 1.3
                offLid.stroke()

                NSColor.black.withAlphaComponent(0.42).setStroke()
                let offBase = NSBezierPath()
                offBase.move(to: NSPoint(x: 0.8, y: 14.9))
                offBase.line(to: NSPoint(x: 9.4, y: 14.9))
                offBase.lineWidth = 1.5
                offBase.lineCapStyle = .round
                offBase.stroke()
            }

            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "Unclam"
        return image
    }
}
