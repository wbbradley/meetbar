import AppKit

/// The menu bar icon: a calendar inside a ring. Before a meeting, an arc fills the
/// ring clockwise from 12 o'clock; during the alert the whole icon turns red.
enum RingIcon {
    static let size: CGFloat = 17

    /// - Parameters:
    ///   - progress: 0...1 arc to draw over a faint track, or nil for a plain ring.
    ///   - red: draw in system red instead of as a template image.
    ///   - glyph: SF Symbol drawn inside the ring.
    static func image(progress: CGFloat?, red: Bool = false, glyph: String = "calendar") -> NSImage {
        let image = NSImage(size: NSSize(width: size, height: size), flipped: false) { r in
            let color: NSColor = red ? .systemRed : .black
            let lineWidth = max(1.3, size * 0.085)
            let ringRect = r.insetBy(dx: lineWidth / 2 + size * 0.02, dy: lineWidth / 2 + size * 0.02)
            let center = NSPoint(x: r.midX, y: r.midY)
            let radius = ringRect.width / 2

            if let progress {
                color.withAlphaComponent(0.3).setStroke()
                let track = NSBezierPath(ovalIn: ringRect)
                track.lineWidth = lineWidth
                track.stroke()
                if progress > 0 {
                    color.setStroke()
                    let arc = NSBezierPath()
                    arc.appendArc(withCenter: center, radius: radius, startAngle: 90,
                                  endAngle: 90 - 360 * min(progress, 1), clockwise: true)
                    arc.lineWidth = lineWidth
                    arc.lineCapStyle = .round
                    arc.stroke()
                }
            } else {
                color.setStroke()
                let ring = NSBezierPath(ovalIn: ringRect)
                ring.lineWidth = lineWidth
                ring.stroke()
            }

            let config = NSImage.SymbolConfiguration(pointSize: size * 0.44, weight: .semibold)
            guard let symbol = NSImage(systemSymbolName: glyph, accessibilityDescription: nil)?
                .withSymbolConfiguration(config) else { return true }
            let s = symbol.size
            let k = min(1, (radius * 1.265) / max(s.width, s.height))
            let glyphRect = NSRect(x: center.x - s.width * k / 2, y: center.y - s.height * k / 2,
                                   width: s.width * k, height: s.height * k)
            let tinted = NSImage(size: glyphRect.size, flipped: false) { tr in
                symbol.draw(in: tr)
                color.set()
                tr.fill(using: .sourceAtop)
                return true
            }
            tinted.draw(in: glyphRect)
            return true
        }
        // Template images follow the menu bar's light/dark appearance automatically.
        image.isTemplate = !red
        image.accessibilityDescription = "Meetings"
        return image
    }
}
