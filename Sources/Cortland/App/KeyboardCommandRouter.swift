import Cocoa

enum KeyboardCommand: Equatable {
    case cycleTabs(forward: Bool)
    case showPanel(SidebarPanel)
    case closeCurrentPane
    case splitPane(SplitDirection)
    case newTab
    case toggleHiddenFiles
    case closeTab
    case saveFile
    case toggleSidebar
    case quickOpen
    case preferences
    case focusPane(forward: Bool)
    case selectTab(Int)
    case jumpToPrompt(previous: Bool)
    case commandPalette
    case findInTerminal
    case zoomIn
    case zoomOut
    case zoomReset
    case pasteIntoTerminal
    case focusAgentAttention
    /// Shows the Agents panel and puts the keys in its inbox.
    case focusAgentInbox
    case toggleArcade
    case showSessions
    case toggleMarkdownReadMode
    case formatDocument
    case sendSelectionToAgent
    /// Accepts or rejects the edit waiting longest for review.
    case resolveOldestEdit(accept: Bool)
}

extension KeyboardCommand {
    /// Human-readable shortcut for the command palette. Single source of truth so
    /// the palette's labels can't drift from the bindings in `command(for:…)`
    /// below. nil for commands the palette doesn't list (or that have no shortcut).
    var displayShortcut: String? {
        switch self {
        case .newTab: return "⌘T"
        case .closeTab: return "⌘W"
        case .closeCurrentPane: return "⇧⌘W"
        case .splitPane(.horizontal): return "⌘D"
        case .splitPane(.vertical): return "⇧⌘D"
        case .findInTerminal: return "⌘F"
        case .jumpToPrompt(let previous): return previous ? "⌘↑" : "⌘↓"
        case .quickOpen: return "⌘P"
        case .commandPalette: return "⇧⌘P"
        case .showPanel(.files): return "⇧⌘E"
        case .showPanel(.changes): return "⇧⌘G"
        case .showPanel(.search): return "⇧⌘F"
        case .showPanel(.agents): return "⇧⌘A"
        case .showPanel(.queue): return "⌃⇧Q"
        case .toggleSidebar: return "⌘B"
        case .toggleHiddenFiles: return "⇧⌘."
        case .zoomIn: return "⌘="
        case .zoomOut: return "⌘-"
        case .zoomReset: return "⌘0"
        case .preferences: return "⌘,"
        case .saveFile: return "⌘S"
        case .cycleTabs(let forward): return forward ? "⌃Tab" : "⌃⇧Tab"
        case .focusPane(let forward): return forward ? "⌘]" : "⌘["
        case .pasteIntoTerminal: return "⌘V"
        case .focusAgentAttention: return "⇧⌘J"
        case .focusAgentInbox: return "⌃⇧A"
        case .toggleArcade: return "⌃`"
        case .showSessions: return "⌃⇧S"
        case .toggleMarkdownReadMode: return "⇧⌘M"
        case .formatDocument: return "⇧⌥F"
        case .sendSelectionToAgent: return "⌘L"
        case .resolveOldestEdit(let accept): return accept ? "⇧⌘↩" : "⇧⌘⌫"
        default: return nil
        }
    }
}

struct KeyboardCommandRouter {
    /// kVK_ANSI_1…9 → tab index 0…8.
    private static let digitKeyCodeToTabIndex: [UInt16: Int] = [
        18: 0, 19: 1, 20: 2, 21: 3, 23: 4, 22: 5, 26: 6, 28: 7, 25: 8
    ]

    func command(for event: NSEvent, tabCount: Int) -> KeyboardCommand? {
        // Keep only the four modifier keys we bind against, dropping device bits
        // (caps lock, fn, and the numericPad/function flags that arrow keys set).
        // Then match the set *exactly* so an extra modifier doesn't fall through
        // to a looser binding — e.g. ⌃⌘F (macOS fullscreen) must not be treated
        // as ⌘F, and ⌥⌘T must not be treated as ⌘T.
        let modifiers = event.modifierFlags.intersection([.command, .shift, .control, .option])
        let keyCode = event.keyCode

        if keyCode == 48 && (modifiers == .control || modifiers == [.control, .shift]) {
            return .cycleTabs(forward: !modifiers.contains(.shift))
        }

        // ⌃` (Quake-terminal heritage). Routed unconditionally; the window
        // controller drops it when [arcade] is disabled so the chord falls
        // through to the terminal instead of being swallowed.
        if keyCode == 50 && modifiers == .control {
            return .toggleArcade
        }

        // ⌃⇧S opens Session Recall. Control+Shift is otherwise unused (only
        // ⌃⇧Tab is bound, and keyCode 48 returned above), so no collision.
        if keyCode == 1 && modifiers == [.control, .shift] {
            return .showSessions
        }

        // ⌃⇧A puts the keys in the Agents inbox, as on Linux. ⇧⌘A stays the
        // panel's show/hide toggle.
        if keyCode == 0 && modifiers == [.control, .shift] {
            return .focusAgentInbox
        }

        // ⌃⇧Q toggles the Queue panel, as on Linux (Ctrl+Shift+Q). The window
        // controller lets it through to the pane while [queue] is off.
        if keyCode == 12 && modifiers == [.control, .shift] {
            return .showPanel(.queue)
        }

        // ⇧⌥F formats the document, as in VS Code. The window controller only
        // takes it while the file editor has focus, so a terminal still gets
        // the keystroke.
        if keyCode == 3 && modifiers == [.shift, .option] {
            return .formatDocument
        }

        if modifiers == [.command, .shift] {
            switch keyCode {
            case 14: return .showPanel(.files)
            case 5: return .showPanel(.changes)
            case 3: return .showPanel(.search)
            case 0: return .showPanel(.agents)
            case 13: return .closeCurrentPane
            case 2: return .splitPane(.vertical)
            case 17: return .newTab
            case 47: return .toggleHiddenFiles
            case 35: return .commandPalette
            case 24: return .zoomIn // Cmd+Shift+= is Cmd+"+"
            case 38: return .focusAgentAttention // Cmd+Shift+J
            case 46: return .toggleMarkdownReadMode // Cmd+Shift+M
            case 36, 76: return .resolveOldestEdit(accept: true) // Cmd+Shift+Return, as Linux's Ctrl+Shift+Enter
            case 51: return .resolveOldestEdit(accept: false) // Cmd+Shift+Delete, as Linux's Ctrl+Shift+Backspace
            default: break
            }
        }

        if modifiers == .command {
            switch keyCode {
            case 17: return .newTab
            case 13: return .closeTab
            case 1: return .saveFile
            case 11: return .toggleSidebar
            case 35: return .quickOpen
            case 43: return .preferences
            case 2: return .splitPane(.horizontal)
            case 33: return .focusPane(forward: false)
            case 30: return .focusPane(forward: true)
            case 126: return .jumpToPrompt(previous: true)
            case 125: return .jumpToPrompt(previous: false)
            case 3: return .findInTerminal
            case 24: return .zoomIn   // Cmd+=
            case 27: return .zoomOut  // Cmd+-
            case 29: return .zoomReset // Cmd+0
            case 9: return .pasteIntoTerminal // Cmd+V (image-aware paste)
            case 37: return .sendSelectionToAgent // Cmd+L, file editor only
            default:
                // ANSI digit keycodes are not contiguous (5=23, 6=22, 7=26,
                // 8=28, 9=25), so map Cmd+1…9 explicitly.
                if let tabIndex = Self.digitKeyCodeToTabIndex[keyCode] {
                    return tabIndex < tabCount ? .selectTab(tabIndex) : nil
                }
            }
        }

        return nil
    }
}
