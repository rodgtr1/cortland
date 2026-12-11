import XCTest
@testable import Cortland

/// Wording and gating rules for the close confirmation: which closes prompt at
/// all, and what the alert says when busy agents, unsaved editor buffers, or
/// both are on the line.
@MainActor
final class CloseConfirmationTests: XCTestCase {

    // MARK: - Quit / window close

    func testQuitDoesNotConfirmWhenNothingWouldBeLost() {
        XCTAssertNil(CloseConfirmation.quit(busyPaneCount: 0, modifiedFileNames: []))
    }

    func testQuitWithBusyAgentsKeepsItsExistingWording() {
        let one = CloseConfirmation.quit(busyPaneCount: 1, modifiedFileNames: [])
        XCTAssertEqual(one?.messageText, "An agent is still working")
        XCTAssertEqual(one?.informativeText,
                       "Quitting Cortland will end this session and any running commands. Quit anyway?")
        XCTAssertEqual(one?.proceedButtonTitle, "Quit Anyway")
        XCTAssertEqual(one?.offersSave, false)

        let many = CloseConfirmation.quit(busyPaneCount: 3, modifiedFileNames: [])
        XCTAssertEqual(many?.messageText, "3 agents are still working")
        XCTAssertEqual(many?.informativeText,
                       "Quitting Cortland will end these sessions and any running commands. Quit anyway?")
    }

    func testQuitWithUnsavedEditorNamesTheFileAndOffersSave() {
        let confirmation = CloseConfirmation.quit(busyPaneCount: 0, modifiedFileNames: ["notes.md"])
        XCTAssertEqual(confirmation?.messageText, "notes.md has unsaved changes")
        XCTAssertEqual(confirmation?.informativeText, "Unsaved edits to notes.md will be lost. Quit anyway?")
        XCTAssertEqual(confirmation?.offersSave, true)
    }

    func testQuitWithBothCoversAgentsAndFilesInOneAlert() {
        let confirmation = CloseConfirmation.quit(busyPaneCount: 2, modifiedFileNames: ["a.swift", "b.swift"])
        XCTAssertEqual(confirmation?.messageText, "2 agents are still working")
        XCTAssertEqual(confirmation?.informativeText,
                       "Unsaved edits to a.swift and b.swift will be lost. "
                       + "Quitting Cortland will end these sessions and any running commands. Quit anyway?")
        XCTAssertEqual(confirmation?.offersSave, true)
    }

    func testQuitElidesLongFileLists() {
        let confirmation = CloseConfirmation.quit(
            busyPaneCount: 0,
            modifiedFileNames: ["a.txt", "b.txt", "c.txt", "d.txt"]
        )
        XCTAssertEqual(confirmation?.messageText, "4 files have unsaved changes")
        XCTAssertEqual(confirmation?.informativeText,
                       "Unsaved edits to a.txt, b.txt, and 2 more will be lost. Quit anyway?")
    }

    func testQuitSaysWhatRunsOn() {
        func text(busy: Int, kept: Int, files: [String] = []) -> String? {
            CloseConfirmation.quit(busyPaneCount: busy, modifiedFileNames: files,
                                   runningOn: .init(busyPaneCount: kept, inAppPaneCount: 0))?.informativeText
        }
        XCTAssertNil(text(busy: 0, kept: 0), "no prompt where there was none")
        XCTAssertEqual(text(busy: 1, kept: 1), "The agent will keep running in the background. Quit anyway?")
        XCTAssertEqual(text(busy: 2, kept: 2), "The agents will keep running in the background. Quit anyway?")
        XCTAssertEqual(text(busy: 1, kept: 0), "Quitting Cortland will end this session. Quit anyway?")
        XCTAssertEqual(text(busy: 2, kept: 0), "Quitting Cortland will end these sessions. Quit anyway?")
        XCTAssertEqual(text(busy: 2, kept: 1),
                       "1 will keep running in the background. Quitting Cortland will end the other one. Quit anyway?")
        XCTAssertEqual(text(busy: 5, kept: 2),
                       "2 will keep running in the background. Quitting Cortland will end the other 3. Quit anyway?")
        XCTAssertEqual(text(busy: 1, kept: 1, files: ["a.txt"]),
                       "Unsaved edits to a.txt will be lost. The agent will keep running in the background. Quit anyway?")
        XCTAssertEqual(text(busy: 0, kept: 0, files: ["a.txt"]), "Unsaved edits to a.txt will be lost. Quit anyway?")
    }

    func testQuittingOffersToKeepOrEndSessions() {
        func ask(sessions: Int, busy: Int = 0, inApp: Int = 0, headless: Int = 0, confirm: Bool = true,
                 working: Int? = nil, needsYou: Int = 0, idle: Int = 0) -> CloseConfirmation? {
            .quitKeepingOrEnding(runningOn: .init(busyPaneCount: busy, inAppPaneCount: inApp, sessionCount: sessions,
                                                  headlessCount: headless, workingCount: working ?? busy,
                                                  needsYouCount: needsYou, idleCount: idle),
                                 confirmSessionClose: confirm)
        }
        XCTAssertNil(CloseConfirmation.quitKeepingOrEnding(runningOn: nil, confirmSessionClose: true))
        XCTAssertNil(ask(sessions: 0))
        XCTAssertNil(ask(sessions: 2, confirm: false))
        XCTAssertNotNil(ask(sessions: 2, busy: 1, confirm: false))

        let one = ask(sessions: 1)
        XCTAssertEqual(one?.messageText, "1 session is still running")
        // Plural for one too: ending ends every session in cortlandd.
        XCTAssertEqual(one?.proceedButtonTitle, "Quit and Keep Sessions")
        XCTAssertEqual(one?.endButtonTitle, "Quit and End Sessions")
        XCTAssertEqual(one?.informativeText, "It can keep running in the background until you open Cortland again.")
        let many = ask(sessions: 3, busy: 2, inApp: 1)
        XCTAssertEqual(many?.messageText, "3 sessions are still running")
        XCTAssertEqual(many?.proceedButtonTitle, "Quit and Keep Sessions")
        XCTAssertEqual(many?.endButtonTitle, "Quit and End Sessions")
        XCTAssertEqual(many?.informativeText, "2 agents are working. They can keep running in the background "
            + "until you open Cortland again. Terminals that run in the app end either way.")

        // Headless workers are sessions too.
        let lone = ask(sessions: 1, headless: 1)
        XCTAssertEqual(lone?.messageText, "1 session is still running")
        XCTAssertEqual(lone?.endButtonTitle, "Quit and End Sessions")
        XCTAssertEqual(lone?.informativeText, "It runs in the background, with no pane. "
            + "It can keep running in the background until you open Cortland again.")
        XCTAssertEqual(ask(sessions: 2, headless: 2)?.informativeText, "They run in the background, with no pane. "
            + "They can keep running in the background until you open Cortland again.")
        XCTAssertEqual(ask(sessions: 3, busy: 1, headless: 1)?.informativeText, "1 agent is working. "
            + "1 runs in the background, with no pane. They can keep running in the background until you open Cortland again.")
        XCTAssertEqual(ask(sessions: 4, headless: 2)?.informativeText, "2 run in the background, with no pane. "
            + "They can keep running in the background until you open Cortland again.")

        // Which agents are working, idle, or need you (Linux b7b3c77, 6955795).
        XCTAssertEqual(ask(sessions: 4, busy: 3, working: 2, needsYou: 1, idle: 1)?.informativeText,
                       "1 agent needs you, 2 are working, and 1 is idle. "
                       + "They can keep running in the background until you open Cortland again.")
        XCTAssertEqual(ask(sessions: 2, working: 0, idle: 2)?.informativeText,
                       "2 agents are idle. They can keep running in the background until you open Cortland again.")
    }

    func testAgentStatesSentence() {
        func text(_ w: Int, _ n: Int, _ i: Int) -> String {
            CloseConfirmation.agentStatesSentence(working: w, needsYou: n, idle: i)
        }
        XCTAssertEqual(text(0, 0, 0), "")
        XCTAssertEqual(text(1, 0, 0), "1 agent is working.")
        XCTAssertEqual(text(0, 0, 3), "3 agents are idle.")
        XCTAssertEqual(text(2, 0, 1), "2 agents are working, and 1 is idle.")
        XCTAssertEqual(text(0, 1, 0), "1 agent needs you.")
        XCTAssertEqual(text(1, 2, 0), "2 agents need you, and 1 is working.")
    }

    func testClosingTheWindowSaysWhatRunsOn() {
        func text(busy: Int, kept: Int, inApp: Int) -> String {
            CloseConfirmation.closeWindow(busyPaneCount: busy, modifiedFileNames: [],
                                          runningOn: .init(busyPaneCount: kept, inAppPaneCount: inApp)).informativeText
        }
        XCTAssertEqual(text(busy: 0, kept: 0, inApp: 0), "Running commands will keep running in the background.")
        XCTAssertEqual(text(busy: 0, kept: 0, inApp: 1),
                       "Running commands will keep running in the background, except in terminals that run in the app.")
        XCTAssertEqual(text(busy: 1, kept: 1, inApp: 1), "The agent will keep running in the background.")
    }

    func testStopAllSessionsSaysHowMany() {
        XCTAssertEqual(CloseConfirmation.stopAllSessions(count: 1).messageText, "End 1 session?")
        XCTAssertEqual(CloseConfirmation.stopAllSessions(count: 4).messageText, "End all 4 sessions?")
    }

    // MARK: - Pane / tab close

    /// The mouse X path: `confirm_close` off, nothing unsaved — stays silent,
    /// as it has since sessions were exempted from mouse-close prompts.
    func testMouseCloseOfCleanPanesDoesNotConfirm() {
        XCTAssertNil(CloseConfirmation.close(
            target: "pane",
            terminalPaneCount: 1,
            busyPaneCount: 1,
            modifiedFileNames: [],
            confirmSessionClose: false
        ))
    }

    /// …but an unsaved buffer prompts on that same path, since nothing else
    /// stands between the click and losing the edits.
    func testMouseCloseWithUnsavedEditorConfirms() {
        let confirmation = CloseConfirmation.close(
            target: "tab",
            terminalPaneCount: 1,
            busyPaneCount: 0,
            modifiedFileNames: ["draft.md"],
            confirmSessionClose: false
        )
        XCTAssertEqual(confirmation?.messageText, "Close this tab?")
        XCTAssertEqual(confirmation?.informativeText, "Unsaved edits to draft.md will be lost.")
        XCTAssertEqual(confirmation?.proceedButtonTitle, "Close")
        XCTAssertEqual(confirmation?.offersSave, true)
    }

    func testKeyboardCloseKeepsItsExistingWording() {
        let busy = CloseConfirmation.close(
            target: "pane",
            terminalPaneCount: 1,
            busyPaneCount: 1,
            modifiedFileNames: [],
            confirmSessionClose: true
        )
        XCTAssertEqual(busy?.messageText, "Close this pane?")
        XCTAssertEqual(busy?.informativeText,
                       "An agent is still working here. Closing will end its session and any running commands.")
        XCTAssertEqual(busy?.offersSave, false)

        let idle = CloseConfirmation.close(
            target: "tab",
            terminalPaneCount: 2,
            busyPaneCount: 0,
            modifiedFileNames: [],
            confirmSessionClose: true
        )
        XCTAssertEqual(idle?.informativeText,
                       "Closing will end its 2 terminal sessions and any running commands.")
    }

    func testKeyboardCloseCombinesUnsavedEditsWithTheSessionWarning() {
        let confirmation = CloseConfirmation.close(
            target: "tab",
            terminalPaneCount: 1,
            busyPaneCount: 1,
            modifiedFileNames: ["main.swift"],
            confirmSessionClose: true
        )
        XCTAssertEqual(confirmation?.informativeText,
                       "Unsaved edits to main.swift will be lost. An agent is still working here. "
                       + "Closing will end its session and any running commands.")
        XCTAssertEqual(confirmation?.offersSave, true)
    }

    /// A saved editor pane holds no session and no unsaved work, so ⇧⌘W on it
    /// has nothing to warn about even with `confirm_close` on.
    func testKeyboardCloseOfASavedEditorPaneDoesNotConfirm() {
        XCTAssertNil(CloseConfirmation.close(
            target: "pane",
            terminalPaneCount: 0,
            busyPaneCount: 0,
            modifiedFileNames: [],
            confirmSessionClose: true
        ))
    }
}
