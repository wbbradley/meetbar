import AppKit

/// A menu row with a checkmark, colour dot and title. Clicking toggles it and
/// closes the menu; Option-clicking toggles it and keeps the menu open, so several
/// rows can be changed in one go. (Standard menu items always close the menu;
/// view-based items don't, which is what makes the Option behaviour possible.)
final class CheckMenuItemView: NSView {
    private let title: String
    private let color: NSColor
    private var isOn: Bool
    private let onToggle: (Bool) -> Void

    private static let height: CGFloat = 22
    private static let checkX: CGFloat = 12
    private static let dotX: CGFloat = 28
    private static let titleX: CGFloat = 42

    static func item(title: String, color: NSColor, isOn: Bool, onToggle: @escaping (Bool) -> Void) -> NSMenuItem {
        let item = NSMenuItem()
        item.view = CheckMenuItemView(title: title, color: color, isOn: isOn, onToggle: onToggle)
        return item
    }

    private init(title: String, color: NSColor, isOn: Bool, onToggle: @escaping (Bool) -> Void) {
        self.title = title
        self.color = color
        self.isOn = isOn
        self.onToggle = onToggle
        let textWidth = (title as NSString).size(withAttributes: [.font: NSFont.menuFont(ofSize: 0)]).width
        super.init(frame: NSRect(x: 0, y: 0, width: max(180, ceil(textWidth) + Self.titleX + 24), height: Self.height))
        autoresizingMask = [.width]
        toolTip = "Search this calendar for meetings. ⌥-click to keep the menu open."
        setAccessibilityElement(true)
        setAccessibilityRole(.checkBox)
        setAccessibilityLabel(title)
        setAccessibilityValue(isOn)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func draw(_ dirtyRect: NSRect) {
        let highlighted = enclosingMenuItem?.isHighlighted ?? false
        if highlighted {
            NSColor.selectedContentBackgroundColor.setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 5, dy: 0), xRadius: 5, yRadius: 5).fill()
        }
        let textColor: NSColor = highlighted ? .selectedMenuItemTextColor : .labelColor

        if isOn, let check = NSImage(systemSymbolName: "checkmark", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 11, weight: .semibold)) {
            let size = check.size
            let rect = NSRect(x: Self.checkX, y: (bounds.height - size.height) / 2, width: size.width, height: size.height)
            let tinted = NSImage(size: size, flipped: false) { r in
                check.draw(in: r)
                textColor.set()
                r.fill(using: .sourceAtop)
                return true
            }
            tinted.draw(in: rect)
        }

        color.setFill()
        NSBezierPath(ovalIn: NSRect(x: Self.dotX, y: bounds.midY - 4, width: 8, height: 8)).fill()

        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.menuFont(ofSize: 0), .foregroundColor: textColor]
        let textSize = (title as NSString).size(withAttributes: attrs)
        (title as NSString).draw(at: NSPoint(x: Self.titleX, y: (bounds.height - textSize.height) / 2), withAttributes: attrs)
    }

    override func mouseUp(with event: NSEvent) {
        isOn.toggle()
        setAccessibilityValue(isOn)
        needsDisplay = true
        onToggle(isOn)
        if !event.modifierFlags.contains(.option), var menu = enclosingMenuItem?.menu {
            while let parent = menu.supermenu { menu = parent }
            menu.cancelTracking()
        }
    }
}
