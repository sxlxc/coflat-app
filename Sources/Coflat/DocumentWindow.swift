import AppKit

@MainActor
class DocumentWindow: NSWindow {
    weak var toolbarDragRegion: NSView?

    func shouldDragToolbar(with event: NSEvent) -> Bool {
        guard event.type == .leftMouseDown, event.clickCount == 1, isMovable,
              let region = toolbarDragRegion, let frame = contentView?.superview else { return false }
        let band = region.convert(region.bounds, to: nil)
        // The sidebar shares the same toolbar band as the editor.
        guard event.locationInWindow.y >= band.minY, event.locationInWindow.y <= band.maxY else { return false }
        // Native document tabs are a titlebar accessory whose background also
        // reports itself movable. Let the accessory handle its own gestures.
        for accessory in titlebarAccessoryViewControllers {
            let view = accessory.view
            if !view.isHiddenOrHasHiddenAncestor && view.convert(view.bounds, to: nil).contains(event.locationInWindow) {
                return false
            }
        }
        let point = frame.convert(event.locationInWindow, from: nil)
        guard var hit = frame.hitTest(point) else { return false }
        // Preserve native controls and tabs, including nested views inside them.
        while true {
            if !hit.mouseDownCanMoveWindow { return false }
            guard let parent = hit.superview else { break }
            hit = parent
        }
        return true
    }

    override func sendEvent(_ event: NSEvent) {
        // Intercept before AppKit's toolbar title container consumes mouseDown.
        // Its draggable flag alone does not initiate a drag on this OS version.
        if shouldDragToolbar(with: event) {
            makeKeyAndOrderFront(nil)
            performDrag(with: event)
            return
        }
        super.sendEvent(event)
    }
}
