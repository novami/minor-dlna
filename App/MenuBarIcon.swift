import AppKit

/// The menu bar icon with a dot, for an update that has waited for long.
enum MenuBarIcon {
	static let withDot: NSImage = {
		let icon = NSImage(systemSymbolName: "play.tv", accessibilityDescription: nil)?
			.withSymbolConfiguration(.init(pointSize: 15, weight: .regular)) ?? NSImage()
		let dot: CGFloat = 6, gap: CGFloat = 1.5
		let size = NSSize(width: icon.size.width + dot / 2, height: icon.size.height + dot / 2)
		let image = NSImage(size: size, flipped: false) { _ in
			icon.draw(in: NSRect(origin: .zero, size: icon.size))
			let place = NSRect(x: size.width - dot, y: size.height - dot, width: dot, height: dot)
			NSGraphicsContext.current?.compositingOperation = .clear
			NSBezierPath(ovalIn: place.insetBy(dx: -gap, dy: -gap)).fill()
			NSGraphicsContext.current?.compositingOperation = .sourceOver
			NSColor.black.setFill()
			NSBezierPath(ovalIn: place).fill()
			return true
		}
		image.isTemplate = true // follows the color of the menu bar
		return image
	}()
}
