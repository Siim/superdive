import Foundation
import SuperdiveCore
import Synchronization
import Testing
@testable import SuperdiveMac

/// Which of loginwindow's windows is macOS's question, by its buttons. The real one is never opened here.
@Suite struct SessionDialogReadTests {
    @Test(arguments: [
        (["Restart", "Cancel"], SessionEnd.restart), (["Cancel", "Shut Down"], .shutDown), (["Log Out", "Cancel"], .logOut),
        // The lock screen and the login window, an app that holds the restart up, another language, and nothing.
        (["Restart", "Shut Down", "Sleep", "Cancel"], nil), (["Restart"], nil), (["Cancel"], nil), (["Cancel", "Force Quit"], nil), (["Neustart", "Abbrechen"], nil), ([], nil),
    ] as [([String], SessionEnd?)])
    func theQuestionIsKnownByItsButtons(titles: [String], end: SessionEnd?) {
        #expect(MacSessionDialog.Titles().end(in: Set(titles)) == end)
    }

    /// loginwindow speaks the user's language. Its own list of words says what the buttons are called there.
    @Test func inTheUsersLanguageToo() async {
        let titles = MacSessionDialog.Titles([
            "de": ["RESTART_BUTTON": "Neu starten", "SHUTDOWN_BUTTON": "Ausschalten", "LOGOUT_BUTTON": "Abmelden", "CANCEL_BUTTON": "Abbrechen", "OTHER": 3], "LocProvenance": "x",
        ])
        #expect(titles.end(in: ["Neu starten", "Abbrechen"]) == .restart)
        #expect(titles.end(in: ["Abmelden", "Abbrechen"]) == .logOut)
        #expect(titles.end(in: ["Neu starten", "Ausschalten", "Abbrechen"]) == nil)
        #expect(titles.end(in: ["Shut Down", "Cancel"]) == .shutDown, "English always")
        let pressed = Mutex<[String]>([])
        @Sendable func button(_ title: String) -> @Sendable () -> Bool { { pressed.withLock { $0.append(title) }; return true } }
        let dialog = MacSessionDialog(buttons: { ["Ausschalten": button("Ausschalten"), "Abbrechen": button("Abbrechen")] }, titles: titles)
        #expect(await dialog.asks() == .shutDown)
        #expect(await dialog.answer(true))
        #expect(await dialog.answer(false))
        #expect(pressed.withLock { $0 } == ["Ausschalten", "Abbrechen"])
    }

    @Test func pressesTheButtonForTheAnswerAndNoOther() async {
        let pressed = Mutex<[String]>([])
        let open = Mutex(["Restart", "Cancel", ""])
        let dialog = MacSessionDialog(buttons: {
            Dictionary(uniqueKeysWithValues: open.withLock { $0 }.map { title in
                let press: @Sendable () -> Bool = { pressed.withLock { $0.append(title) }; return true }
                return (title, press)
            })
        })
        #expect(await dialog.asks() == .restart)
        #expect(await dialog.answer(true))
        #expect(await dialog.answer(false))
        #expect(pressed.withLock { $0 } == ["Restart", "Cancel"])
        open.withLock { $0 = ["Restart", "Shut Down", "Cancel"] }
        #expect(await dialog.asks() == nil)
        #expect(await !dialog.answer(true))
        #expect(await !dialog.answer(false))
        #expect(pressed.withLock { $0.count } == 2)
    }
}
