import AppKit

@MainActor
class DocumentWindow: NSWindow {
    weak var toolbarDragRegion: NSView?

    func shouldDragToolbar(with event: NSEvent) -> Bool {
        guard event.type == .leftMouseDown, event.clickCount == 1, isMovable,
              let region = toolbarDragRegion, let frame = contentView?.superview else { return false }
        let band = region.convert(region.bounds, to: nil)
        // Leave a conservative strip around the frame to AppKit's resize
        // handling, including the top corners. Full-size content extends into
        // this strip, so testing the toolbar band alone also captures resizing.
        if styleMask.contains(.resizable), !styleMask.contains(.fullScreen) {
            let interior = NSRect(origin: .zero, size: self.frame.size).insetBy(dx: 8, dy: 8)
            guard interior.contains(event.locationInWindow) else { return false }
        }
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
            if hit is NSSegmentedControl || !hit.mouseDownCanMoveWindow { return false }
            guard let parent = hit.superview else { break }
            hit = parent
        }
        return true
    }

    override func sendEvent(_ event: NSEvent) {
        let dragToolbar = shouldDragToolbar(with: event)
        // AppKit must process the original click to activate the app and its
        // window. Raising the window and requesting activation ourselves skips
        // that event handling and can leave an inactive window in front.
        super.sendEvent(event)
        // The native toolbar title container consumes mouseDown without
        // starting a drag on this OS version; supply only the missing drag.
        if dragToolbar {
            // This is a user click, so activation must take precedence over
            // the current foreground app. activate() alone is cooperative and
            // can leave us inactive. Command-drag must not take focus.
            if !event.modifierFlags.contains(.command) {
                if !NSApp.isActive { NSApp.activate(ignoringOtherApps: true) }
                makeKeyAndOrderFront(nil)
            }
            performDrag(with: event)
        }
    }
}
