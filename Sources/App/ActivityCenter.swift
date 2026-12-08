import AppKit
import SwiftUI

/// Sound and movement seen on each camera, kept for a minute after the last detection,
/// the cameras whose stream was lost and those with a stream open. Feeds the badges on
/// the video, the Dock icon and the menu bar icon.
@MainActor
final class ActivityCenter: ObservableObject {
    enum Kind: CaseIterable {
        case sound, motion

        var color: NSColor {
            switch self {
            case .sound: return .systemOrange
            case .motion: return .systemBlue
            }
        }

        var label: String {
            switch self {
            case .sound: return "Son détecté"
            case .motion: return "Mouvement détecté"
            }
        }

        var systemImage: String {
            switch self {
            case .sound: return "waveform"
            case .motion: return "figure.walk.motion"
            }
        }
    }

    static let holdDuration: TimeInterval = 60

    /// Last detection per camera and kind, for the ones still active.
    @Published private(set) var last: [String: [Kind: Date]] = [:]
    /// Cameras whose open stream dropped and is reconnecting.
    @Published private(set) var disconnected: Set<String> = []

    /// Colour of the badge dot for a lost stream, shown before the activity dots.
    static let disconnectedColor = NSColor.systemRed

    /// Cameras with a stream open (connecting, live or reconnecting), whatever keeps it:
    /// a window, PiP or the panel's live tiles. Only the menu bar icon shows it.
    @Published private(set) var streaming: Set<String> = []

    /// Colour of the camera lens on the menu bar icon while any stream is open.
    static let streamingColor = NSColor(srgbRed: 1, green: 0x62 / 255, blue: 0xD7 / 255, alpha: 1)

    func setStreaming(_ isStreaming: Bool, camera: String) {
        guard streaming.contains(camera) != isStreaming else { return }
        if isStreaming { streaming.insert(camera) } else { streaming.remove(camera) }
    }

    func setDisconnected(_ isDisconnected: Bool, camera: String) {
        guard disconnected.contains(camera) != isDisconnected else { return }
        if isDisconnected { disconnected.insert(camera) } else { disconnected.remove(camera) }
    }

    /// Dots for the Dock and menu bar icons: red for a lost stream, then one per activity kind.
    nonisolated static func badgeColors(last: [String: [Kind: Date]], disconnected: Set<String>) -> [NSColor] {
        (disconnected.isEmpty ? [] : [disconnectedColor]) + kinds(in: last).map(\.color)
    }

    var badgeColors: [NSColor] { Self.badgeColors(last: last, disconnected: disconnected) }

    /// Colour of the menu bar icon's lens: pink while any stream is open.
    var menuBarLensColor: NSColor? { streaming.isEmpty ? nil : Self.streamingColor }
    private var expiry: Timer?

    func report(_ kind: Kind, camera: String) {
        last[camera, default: [:]][kind] = Date()
        scheduleExpiry()
    }

    func clearAll() {
        last = [:]
        disconnected = []
        scheduleExpiry()
    }

    func lastSeen(_ kind: Kind, camera: String) -> Date? { last[camera]?[kind] }

    func activeKinds(camera: String) -> [Kind] { Kind.allCases.filter { last[camera]?[$0] != nil } }

    /// Kinds active on any camera, in a stable order.
    var activeKinds: [Kind] { Self.kinds(in: last) }

    nonisolated static func kinds(in last: [String: [Kind: Date]]) -> [Kind] {
        Kind.allCases.filter { kind in last.values.contains { $0[kind] != nil } }
    }

    /// Drops detections older than the hold duration, then waits for the next one to expire.
    private func scheduleExpiry() {
        expiry?.invalidate()
        let cutoff = Date().addingTimeInterval(-Self.holdDuration)
        var pruned = last
        for (camera, kinds) in pruned {
            let kept = kinds.filter { $0.value > cutoff }
            pruned[camera] = kept.isEmpty ? nil : kept
        }
        if pruned != last { last = pruned }
        guard let oldest = pruned.values.flatMap(\.values).min() else { return }
        let fireAt = oldest.addingTimeInterval(Self.holdDuration + 0.05)
        expiry = Timer.scheduledTimer(withTimeInterval: max(fireAt.timeIntervalSinceNow, 0.05), repeats: false) { [weak self] _ in
            Task { @MainActor in self?.scheduleExpiry() }
        }
    }
}

// MARK: - Icons with badges

enum ActivityBadge {
    /// Draws one dot per colour, stacked vertically from the top right of `rect`.
    static func drawDots(_ colors: [NSColor], in rect: NSRect, diameter: CGFloat, ring: NSColor?) {
        let gap = diameter * 0.25
        var y = rect.maxY - diameter
        for color in colors {
            let dot = NSRect(x: rect.maxX - diameter, y: y, width: diameter, height: diameter)
            if let ring {
                ring.setFill()
                NSBezierPath(ovalIn: dot.insetBy(dx: -diameter * 0.12, dy: -diameter * 0.12)).fill()
            }
            color.setFill()
            NSBezierPath(ovalIn: dot).fill()
            y -= diameter + gap
        }
    }

    /// The lens of `menubar.svg`, as fractions of the icon: centre (128, 124) and radius 15
    /// in a 96 × 232 view box whose origin is (80, 12), y pointing down.
    private static func lensRect(in icon: NSRect) -> NSRect {
        let cx = icon.minX + (128 - 80) / 96 * icon.width
        let cy = icon.maxY - (124 - 12) / 232 * icon.height
        let r = 15 / 96 * icon.width
        return NSRect(x: cx - r, y: cy - r, width: 2 * r, height: 2 * r)
    }

    /// The menu bar icon, with its lens in `lensColor` if given, plus coloured dots for a lost
    /// stream or a detection. Colours need a non-template image, so the icon itself is drawn
    /// in the menu bar's text colour.
    static func menuBarImage(_ colors: [NSColor], lensColor: NSColor? = nil) -> NSImage {
        guard let base = NSImage(named: "MenuBarIcon") else { return NSImage() }
        guard !colors.isEmpty || lensColor != nil else { return base }
        let dot: CGFloat = 6
        let gap = dot * 0.25
        let extra = colors.isEmpty ? 0 : dot + 1.5
        let stack = CGFloat(colors.count) * dot + CGFloat(max(colors.count - 1, 0)) * gap
        let size = NSSize(width: base.size.width + extra, height: base.size.height)
        let image = NSImage(size: size, flipped: false) { rect in
            let iconRect = NSRect(origin: .zero, size: base.size)
            base.draw(in: iconRect)
            NSColor.labelColor.set()
            iconRect.fill(using: .sourceAtop)
            if let lensColor {
                lensColor.setFill()
                NSBezierPath(ovalIn: lensRect(in: iconRect)).fill()
            }
            // Centred vertically next to the icon.
            drawDots(colors, in: NSRect(x: base.size.width, y: (rect.height - stack) / 2, width: extra, height: stack),
                     diameter: dot, ring: nil)
            return true
        }
        image.isTemplate = false
        return image
    }

    /// Updates the Dock icon: the app icon, with dots at the top right for a lost stream or a detection.
    static func updateDock(_ colors: [NSColor]) {
        let tile = NSApp.dockTile
        if colors.isEmpty {
            tile.contentView = nil
        } else {
            let icon = NSApp.applicationIconImage ?? NSImage()
            let image = NSImage(size: NSSize(width: 128, height: 128), flipped: false) { rect in
                icon.draw(in: rect)
                drawDots(colors, in: rect.insetBy(dx: 8, dy: 8), diameter: 34, ring: .white)
                return true
            }
            let view = NSImageView(image: image)
            view.imageScaling = .scaleProportionallyUpOrDown
            tile.contentView = view
        }
        tile.display()
    }
}
