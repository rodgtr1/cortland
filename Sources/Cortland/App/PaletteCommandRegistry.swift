import Cocoa

/// The window-chrome operations the command palette and keyboard router drive.
/// MainWindowController stays the source of truth for these behaviors (they
/// touch its tab/pane/terminal state); `PaletteCommandRegistry` owns only the
/// command table and the palette panel, calling back through this seam — the
/// same host-protocol split as `TabHost`/`TabController`.
@MainActor
protocol PaletteCommandHost: AnyObject {
    /// Parent window the palette centers itself over.
    var paletteHostWindow: NSWindow? { get }

    // Tabs
    func createNewTabFromCommand()
    func selectTab(index: Int)
    func cycleTabs(forward: Bool)
    func closeActiveTab()
    func focusAgentAttentionTab()
    func focusAgentInbox()

    // Panes
    func splitActivePane(direction: SplitDirection)
    func focusAdjacentPane(forward: Bool)
    func closeCurrentPane()
    /// What the active tab's menu opens, as it does.
    func openSandboxed(_ open: SandboxedOpen)

    // Active terminal
    func jumpToPrompt(previous: Bool)
    func findInActiveTerminal()

    // Sidebar / panels
    func togglePanel(_ panel: SidebarPanel)
    func showPanel(_ panel: SidebarPanel)
    func toggleSidebar()
    func toggleHiddenFiles()
    /// Rebuilds the file tree from disk, keeping expanded folders.
    func refreshFileTree()

    // Files / misc
    func saveCurrentFile()
    /// Whether `saveCurrentFile` would find an editor pane.
    var canSaveFile: Bool { get }
    /// Flips the focused editor pane between Markdown reader and editor.
    func toggleMarkdownReadMode()
    /// Runs the project's formatter over the focused editor pane's buffer.
    func formatCurrentDocument()
    /// Whether the focused editor pane is in edit mode, so Send Selection
    /// to Agent applies.
    var canSendEditorSelection: Bool { get }
    /// Asks for an instruction and sends the focused editor's selected lines
    /// to the agent working in its repository.
    func sendEditorSelectionToAgent()
    func showQuickOpen()
    func showSessions()
    func showPreferences()
    /// Opens first-run setup again (OnboardingWindowController).
    func showOnboarding()
    func openConfigFile()
    /// Hands the active tab's agent off to a fresh session of the same CLI.
    func continueActiveTabInFreshSession()
    /// Asks first, then ends every session in cortlandd.
    func stopAllSessions()
    /// Hosts a remote window can be opened on, without this window's own.
    var remoteHosts: [String] { get }
    func connectToRemoteHost(_ name: String)
    /// Asks for a name for the active tab's focused terminal pane.
    func renameActivePane()

    // Extras
    /// Whether the optional arcade module is enabled in config ([arcade]
    /// enabled = true). Off by default; gates both the ⌃` chord and the
    /// palette entry.
    var isArcadeEnabled: Bool { get }
    /// `[queue] enabled`: the Queue panel's palette entry shows only while on.
    var isQueueEnabled: Bool { get }

    // Skills
    /// Skill roots to scan for palette-tagged skills, in precedence order
    /// (user dir first, workspace dir last — later wins on a name collision).
    var paletteSkillRoots: [URL] { get }
    /// Types `text` into the focused terminal pane; when `submit`, follows
    /// with Enter so argument-less skills fire in one palette action.
    func sendToActiveTerminal(text: String, submit: Bool)
}

/// Owns the ⇧⌘P command palette and the `KeyboardCommand` dispatch table —
/// the routed action list and the switch that turns a command into a window
/// operation. Extracted from MainWindowController, which keeps the behaviors
/// behind `PaletteCommandHost`.
@MainActor
final class PaletteCommandRegistry {
    private weak var host: PaletteCommandHost?
    /// Retained so ⇧⌘P reuses one panel instead of stacking duplicates.
    private var commandPalette: CommandPalettePanel?
    /// Retained so ⌃` toggles one panel whose in-memory game state survives
    /// hide/show; recreating it per toggle would restart the game.
    private var arcadePanel: ArcadePanel?

    init(host: PaletteCommandHost) {
        self.host = host
    }

    func showCommandPalette() {
        guard let host, let window = host.paletteHostWindow else { return }

        if commandPalette == nil {
            commandPalette = CommandPalettePanel()
        }

        commandPalette?.show(relativeTo: window, actions: paletteActions())
    }

    /// The command-palette entries. Most route their action straight through
    /// `perform`, and all take their shortcut label from
    /// `KeyboardCommand.displayShortcut`, so the palette can't drift from the
    /// keyboard bindings the way the old hand-maintained ("⌘T") strings did.
    /// Panel-show entries keep a bespoke action because the keyboard command
    /// *toggles* the panel whereas the palette should always *show* it.
    func paletteActions() -> [PaletteAction] {
        // (title, SF Symbol, command driving both the action and the shortcut label)
        let remote = RemoteWindow.current != nil
        let all: [(String, String, KeyboardCommand)] = [
            ("New Tab", "plus.rectangle", .newTab),
            ("Close Tab", "xmark.rectangle", .closeTab),
            ("Split Pane Horizontally", "rectangle.split.2x1", .splitPane(.horizontal)),
            ("Split Pane Vertically", "rectangle.split.1x2", .splitPane(.vertical)),
            ("Close Pane", "xmark.rectangle", .closeCurrentPane),
            ("Find in Terminal", "magnifyingglass", .findInTerminal),
            ("Jump to Previous Prompt", "arrow.up.to.line", .jumpToPrompt(previous: true)),
            ("Jump to Next Prompt", "arrow.down.to.line", .jumpToPrompt(previous: false)),
            ("Quick Open File", "doc.text.magnifyingglass", .quickOpen),
            ("Recall Session", "clock.arrow.circlepath", .showSessions),
            ("Go to Agent Needing You", "bell", .focusAgentAttention),
            ("Toggle Sidebar", "sidebar.left", .toggleSidebar),
            ("Toggle Hidden Files", "eye.slash", .toggleHiddenFiles),
            ("Zoom In", "plus.magnifyingglass", .zoomIn),
            ("Zoom Out", "minus.magnifyingglass", .zoomOut),
            ("Reset Zoom", "1.magnifyingglass", .zoomReset),
            ("Preferences", "gearshape", .preferences)
        ]

        // What needs the host's files isn't there in a remote window.
        let routed = remote
            ? all.filter { ![.quickOpen, .showSessions, .toggleHiddenFiles].contains($0.2) } : all

        var actions = routed.map { title, symbol, command in
            PaletteAction(title: title, subtitle: command.displayShortcut, symbolName: symbol) { [weak self] in
                self?.perform(command)
            }
        }

        // Sandboxed ones, whether or not `[sandbox] enabled` is on. The offline
        // kind is in the tab menu only.
        if !remote, let split = routed.firstIndex(where: { $0.2 == .splitPane(.vertical) }) {
            let sandboxed: [(String, String, SandboxedOpen)] = [
                ("New Sandboxed Pane", "rectangle.split.2x1", .split),
                ("New Sandboxed Tab", "plus.rectangle", .tab)
            ]
            actions.insert(contentsOf: sandboxed.map { title, symbol, open in
                PaletteAction(title: title, subtitle: nil, symbolName: symbol) { [weak self] in
                    self?.host?.openSandboxed(open)
                }
            }, at: split + 1)
        }

        // Panel-show entries: always show (not toggle), so keep explicit actions.
        // A remote window has only the Agents panel.
        let agents = ("Show Agents Panel", "sparkles", SidebarPanel.agents)
        let panels: [(String, String, SidebarPanel)] = remote ? [agents] : [
            ("Show Files Panel", "folder", .files),
            ("Show Changes Panel", "arrow.branch", .changes),
            ("Show Search Panel", "magnifyingglass.circle", .search),
            agents
        ]
        actions.append(contentsOf: panels.map { title, symbol, panel in
            PaletteAction(title: title, subtitle: KeyboardCommand.showPanel(panel).displayShortcut, symbolName: symbol) { [weak self] in
                self?.host?.showPanel(panel)
            }
        })

        if !remote {
            actions.append(
                PaletteAction(title: "Refresh File Tree", subtitle: "Re-read the files panel from disk", symbolName: "arrow.clockwise") { [weak self] in
                    self?.host?.refreshFileTree()
                }
            )

            actions.append(
                PaletteAction(title: "Show First-Run Setup", subtitle: "Connect agents and find your way in", symbolName: "sparkles.rectangle.stack") { [weak self] in
                    self?.host?.showOnboarding()
                }
            )

            actions.append(
                PaletteAction(title: "Edit Config File", subtitle: "config.toml", symbolName: "doc.badge.gearshape") { [weak self] in
                    self?.host?.openConfigFile()
                }
            )

            actions.append(
                PaletteAction(title: "Continue in Fresh Session", subtitle: "Hand off to a new agent session", symbolName: "arrow.uturn.forward.circle") { [weak self] in
                    self?.host?.continueActiveTabInFreshSession()
                }
            )
        }

        actions.append(
            PaletteAction(title: "Rename Pane", subtitle: "Name the focused pane for cortland-ctl and agents", symbolName: "character.cursor.ibeam") { [weak self] in
                self?.host?.renameActivePane()
            }
        )

        if !remote {
            if host?.canSaveFile == true {
                actions.append(
                    PaletteAction(title: "Save File", subtitle: KeyboardCommand.saveFile.displayShortcut, symbolName: "square.and.arrow.down") { [weak self] in
                        self?.perform(.saveFile)
                    }
                )
            }

            actions.append(
                PaletteAction(title: "Format Document", subtitle: KeyboardCommand.formatDocument.displayShortcut, symbolName: "text.alignleft") { [weak self] in
                    self?.host?.formatCurrentDocument()
                }
            )

            if host?.canSendEditorSelection == true {
                actions.append(
                    PaletteAction(title: "Send Selection to Agent", subtitle: KeyboardCommand.sendSelectionToAgent.displayShortcut, symbolName: "paperplane") { [weak self] in
                        self?.host?.sendEditorSelectionToAgent()
                    }
                )
            }

            actions.append(
                PaletteAction(title: "Toggle Markdown Read Mode", subtitle: KeyboardCommand.toggleMarkdownReadMode.displayShortcut, symbolName: "doc.richtext") { [weak self] in
                    self?.host?.toggleMarkdownReadMode()
                }
            )
        }

        if DaemonPty.link != nil {
            actions.append(
                PaletteAction(title: "End All Sessions", subtitle: "End every agent and command " + (RemoteWindow.current.map { "on \($0.name)" } ?? "in cortlandd"), symbolName: "stop.circle") { [weak self] in
                    self?.host?.stopAllSessions()
                }
            )
        }

        if let remote = RemoteWindow.current, remote.canRemove {
            actions.append(
                PaletteAction(title: "Remove cortlandd from \(remote.name)…", subtitle: "Stop it and delete it there", symbolName: "trash") { [weak remote] in
                    remote?.askToRemove()
                }
            )
        }

        // A window on another machine, each in a process of its own.
        actions.append(contentsOf: (host?.remoteHosts ?? []).map { name in
            PaletteAction(title: "Connect to Remote Host: \(name)", subtitle: "Open a window on \(name)", symbolName: "network") { [weak self] in
                self?.host?.connectToRemoteHost(name)
            }
        })

        // The work queue, while it's on.
        if host?.isQueueEnabled == true, !remote {
            actions.append(
                PaletteAction(title: "Queue: Show Panel", subtitle: KeyboardCommand.showPanel(.queue).displayShortcut,
                              symbolName: "checklist") { [weak self] in
                    self?.host?.showPanel(.queue)
                }
            )
        }

        // Optional extras only appear while enabled in config.
        if host?.isArcadeEnabled == true {
            actions.append(
                PaletteAction(title: "Toggle Arcade", subtitle: KeyboardCommand.toggleArcade.displayShortcut, symbolName: "gamecontroller") { [weak self] in
                    self?.toggleArcade()
                }
            )
        }

        // Agent skills tagged `cortland-palette: true` in their SKILL.md.
        // The palette only types the slash command into the focused pane;
        // the skill itself runs in the agent CLI. Skills that take arguments
        // get a trailing space and the cursor stays in the pane; ones tagged
        // submit fire immediately.
        let skills = PaletteSkillScanner.scan(roots: host?.paletteSkillRoots ?? [])
        actions.append(contentsOf: skills.map { skill in
            PaletteAction(title: "Skill: \(skill.title)", subtitle: "/\(skill.name)", symbolName: "sparkles") { [weak self] in
                self?.host?.sendToActiveTerminal(
                    text: skill.submit ? "/\(skill.name)" : "/\(skill.name) ",
                    submit: skill.submit
                )
            }
        })
        return actions
    }

    func toggleArcade() {
        guard let host, host.isArcadeEnabled else { return }
        if arcadePanel == nil {
            arcadePanel = ArcadePanel()
        }
        arcadePanel?.toggle(relativeTo: host.paletteHostWindow)
    }

    func perform(_ command: KeyboardCommand) {
        guard let host else { return }
        switch command {
        case .cycleTabs(let forward):
            host.cycleTabs(forward: forward)
        case .showPanel(let panel):
            host.togglePanel(panel)
        case .closeCurrentPane:
            host.closeCurrentPane()
        case .splitPane(let direction):
            host.splitActivePane(direction: direction)
        case .newTab:
            host.createNewTabFromCommand()
        case .jumpToPrompt(let previous):
            host.jumpToPrompt(previous: previous)
        case .commandPalette:
            showCommandPalette()
        case .findInTerminal:
            host.findInActiveTerminal()
        case .toggleHiddenFiles:
            host.toggleHiddenFiles()
        case .closeTab:
            host.closeActiveTab()
        case .saveFile:
            host.saveCurrentFile()
        case .toggleSidebar:
            host.toggleSidebar()
        case .quickOpen:
            host.showQuickOpen()
        case .showSessions:
            host.showSessions()
        case .preferences:
            host.showPreferences()
        case .focusPane(let forward):
            host.focusAdjacentPane(forward: forward)
        case .selectTab(let index):
            host.selectTab(index: index)
        case .zoomIn:
            FontZoom.shared.zoomIn()
        case .zoomOut:
            FontZoom.shared.zoomOut()
        case .zoomReset:
            FontZoom.shared.reset()
        case .pasteIntoTerminal:
            break // handled in handleKeyDown
        case .focusAgentAttention:
            host.focusAgentAttentionTab()
        case .focusAgentInbox:
            host.focusAgentInbox()
        case .toggleArcade:
            toggleArcade()
        case .toggleMarkdownReadMode:
            host.toggleMarkdownReadMode()
        case .formatDocument:
            host.formatCurrentDocument()
        case .sendSelectionToAgent:
            host.sendEditorSelectionToAgent()
        case .resolveOldestEdit(let accept):
            ApprovalQueue.shared.resolveOldest(accepted: accept)
        }
    }
}

extension PaletteCommandHost {
    func showOnboarding() {}
    var remoteHosts: [String] { [] }
    func connectToRemoteHost(_ name: String) {}
}
