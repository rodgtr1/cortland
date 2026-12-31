import AppKit

// The tests run in a logged-in session, on CI too, where a window they show
// flashes on the person's screen.

extension NSWindow {
    /// In front and working as any other, but it can't be seen.
    func orderFrontUnseen() {
        animationBehavior = .none
        alphaValue = 0
        orderFront(nil)
    }
}

extension NSPopover {
    /// What it holds, at the size it asks for: a popover of a window that was
    /// never shown isn't shown either, so AppKit doesn't size it.
    var unseenContent: NSView? {
        guard let contentViewController else { return nil }
        contentViewController.view.setFrameSize(contentViewController.preferredContentSize)
        contentViewController.view.layoutSubtreeIfNeeded()
        return contentViewController.view
    }
}
