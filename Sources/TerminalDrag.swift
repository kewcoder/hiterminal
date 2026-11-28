import AppKit

// Drag within the workspace window. The terminal itself keeps ordinary mouse
// input, including text selection, while its tab or grip owns this gesture.
final class TerminalDragButton: NSButton {
    var moved: ((NSPoint) -> Void)?
    var released: ((NSPoint?) -> Void)?

    override func mouseDown(with event: NSEvent) {
        guard let window, moved != nil else { super.mouseDown(with: event); return }
        let start = event.locationInWindow
        var dragging = false
        highlight(true)
        defer { highlight(false) }
        while let next = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp, .keyDown]) {
            let point = next.locationInWindow
            if next.type == .keyDown {
                if next.keyCode == 53 { released?(nil); return }
                continue
            }
            if next.type == .leftMouseUp {
                if dragging { released?(point) }
                else if bounds.contains(convert(point, from: nil)) { performClick(nil) }
                return
            }
            if !dragging && hypot(point.x - start.x, point.y - start.y) < 4 { continue }
            dragging = true
            moved?(point)
        }
        released?(nil)
    }
}

enum DockEdge: CaseIterable {
    case left, right, top, bottom
    var vertical: Bool { self == .left || self == .right }
    var first: Bool { self == .left || self == .top }
    static func at(_ point: NSPoint, in rect: NSRect, flipped: Bool) -> DockEdge? {
        guard rect.width > 0, rect.height > 0, rect.contains(point) else { return nil }
        let x = (point.x - rect.minX) / rect.width, y = (point.y - rect.minY) / rect.height
        let distances: [(DockEdge, CGFloat)] = [(.left, x), (.right, 1-x),
            (.top, flipped ? y : 1-y), (.bottom, flipped ? 1-y : y)]
        guard let closest = distances.min(by: { $0.1 < $1.1 }), closest.1 <= 0.35 else { return nil }
        return closest.0
    }
    func preview(_ rect: NSRect, flipped: Bool) -> NSRect {
        let side: CGRectEdge
        switch self {
        case .left: side = .minXEdge
        case .right: side = .maxXEdge
        case .top: side = flipped ? .minYEdge : .maxYEdge
        case .bottom: side = flipped ? .maxYEdge : .minYEdge
        }
        return rect.divided(atDistance: (vertical ? rect.width : rect.height) / 2, from: side).slice
    }
}
