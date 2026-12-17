import AppKit

extension Session {
    var menuRate: String {
        guard connected, let stats = raw.message(6) else { return "—" }
        let down = byteRate(Double(stats.int(5)), compact: true)
        let up = byteRate(Double(stats.int(4)), compact: true)
        return "↓ \(down)  ↑ \(up)"
    }
}

enum TrayIcon {
    static func image(connected: Bool) -> NSImage {
        let logo = NSImage(named: "TrayLogo")
        let image = NSImage(size: NSSize(width: 22, height: 20), flipped: false) { _ in
            logo?.draw(in: NSRect(x: 0, y: 1.5, width: 16, height: 17))
            let dot = NSBezierPath(ovalIn: NSRect(x: 17, y: 3, width: 4.5, height: 4.5))
            NSColor.black.set()
            if connected { dot.fill() } else { dot.stroke() }
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "Usque Native"
        return image
    }
}
