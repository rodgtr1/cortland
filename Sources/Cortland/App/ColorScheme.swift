import Cocoa

// MARK: - App Theme (chrome roles)
//
// These are the higher-level chrome roles used across the sidebar, panels and
// preferences. They read from the active theme's palette, so switching themes
// repaints everything that pulls colors through AppTheme.
enum AppTheme {
    private static var p: ResolvedPalette { Theme.shared.palette }

    // Window backgrounds
    static var windowBackground: NSColor { p.base }
    static var sidebarBackground: NSColor { p.mantle }
    static var headerBackground: NSColor { p.crust }
    /// A panel slightly raised from the window.
    static var raisedBackground: NSColor { p.surface0 }

    // Text colors
    static var primaryText: NSColor { p.text }
    static var secondaryText: NSColor { p.subtext0 }
    static var mutedText: NSColor { p.overlay0 }
    static var dimText: NSColor { p.overlay2 }

    // UI elements
    static var accent: NSColor { p.blue }
    /// Text on a filled accent: black or white, whichever contrasts more
    /// (WCAG relative luminance). Never white on a light accent.
    static var accentForeground: NSColor { readableText(on: accent) }
    static var success: NSColor { p.green }
    static var warning: NSColor { p.yellow }
    static var error: NSColor { p.red }
    static var peach: NSColor { p.peach }
    static var cursor: NSColor { p.rosewater }

    // Interactive elements
    static var buttonBackground: NSColor { p.surface0 }
    static var buttonBackgroundHover: NSColor { p.surface1 }
    static var selection: NSColor { p.surface1 }

    // Borders and dividers
    static var border: NSColor { p.surface2 }
    static var divider: NSColor { p.surface1 }
    /// A line on `raisedBackground` that would be `border` on the window: a step up.
    static var raisedBorder: NSColor { p.overlay0 }

    /// Black or white, whichever has the higher WCAG contrast ratio on `background`.
    static func readableText(on background: NSColor) -> NSColor {
        guard let c = background.usingColorSpace(.sRGB) else { return .black }
        func linear(_ v: CGFloat) -> CGFloat { v <= 0.03928 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
        let l = 0.2126 * linear(c.redComponent) + 0.7152 * linear(c.greenComponent) + 0.0722 * linear(c.blueComponent)
        // Contrast with white is 1.05 / (l + 0.05); with black, (l + 0.05) / 0.05.
        return 1.05 / (l + 0.05) >= (l + 0.05) / 0.05 ? .white : .black
    }

    /// Uniform Mac-native `.rounded` `NSButton` styling across Queue, Checks,
    /// Changes, and Agents panels.
    @MainActor
    static func styleButton(
        _ button: NSButton,
        primary: Bool = false,
        danger: Bool = false,
        fontSize: CGFloat = 12,
        controlSize: NSControl.ControlSize = .small
    ) {
        button.bezelStyle = .rounded
        button.controlSize = controlSize
        button.refusesFirstResponder = true
        let weight: NSFont.Weight = primary ? .medium : .regular
        button.font = NSFont.systemFont(ofSize: fontSize, weight: weight)
        if primary {
            let fill = danger ? error : accent
            button.bezelColor = fill
            button.attributedTitle = NSAttributedString(string: button.title, attributes: [
                .font: NSFont.systemFont(ofSize: fontSize, weight: .medium),
                .foregroundColor: readableText(on: fill),
            ])
        } else if danger {
            button.bezelColor = nil
            button.attributedTitle = NSAttributedString(string: button.title, attributes: [
                .font: NSFont.systemFont(ofSize: fontSize, weight: .regular),
                .foregroundColor: error,
            ])
        } else {
            button.bezelColor = nil
        }
    }
}
