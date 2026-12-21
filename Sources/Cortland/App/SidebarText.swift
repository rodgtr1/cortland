import Cocoa

/// `[sidebar] font_size`: the size of the sidebar panels' text. Each place
/// keeps the size it has at 13, its base; the setting multiplies them all, so
/// headings, body and smaller text keep their proportions. Row heights, icons
/// and columns sized for the text go through `size` too.
enum SidebarText {
    private(set) static var fontSize = SidebarConfig.defaultFontSize

    /// Takes the setting from config; open panels follow (`ThemeObserver`).
    static func loadFromConfig(_ config: Config) {
        let new = config.sidebarFontSize
        guard new != fontSize else { return }
        fontSize = new
        NotificationCenter.default.post(name: .sidebarTextSizeDidChange, object: nil)
    }

    /// `base` scaled, to the nearest half point.
    static func size(_ base: CGFloat) -> CGFloat {
        (base * CGFloat(fontSize / SidebarConfig.defaultFontSize) * 2).rounded() / 2
    }

    static func font(_ base: CGFloat, weight: NSFont.Weight = .regular) -> NSFont {
        NSFont.systemFont(ofSize: size(base), weight: weight)
    }

    static func mono(_ base: CGFloat, weight: NSFont.Weight = .regular) -> NSFont {
        NSFont.monospacedSystemFont(ofSize: size(base), weight: weight)
    }

    static func monoDigits(_ base: CGFloat, weight: NSFont.Weight = .regular) -> NSFont {
        NSFont.monospacedDigitSystemFont(ofSize: size(base), weight: weight)
    }

    /// The control size for a control that is `control` with `base` text at
    /// 13. AppKit draws bezels at fixed heights, so larger text takes a
    /// larger control, once its own no longer holds it.
    static func controlSize(_ control: NSControl.ControlSize, text base: CGFloat) -> NSControl.ControlSize {
        let points = size(base)
        if points <= base || (control == .small && points <= 12) { return control }
        if points <= 16 { return .regular }
        if points > 18, #available(macOS 26.0, *) { return .extraLarge }
        return .large
    }
}

extension Notification.Name {
    static let sidebarTextSizeDidChange = Notification.Name("SidebarTextSizeDidChange")
}
