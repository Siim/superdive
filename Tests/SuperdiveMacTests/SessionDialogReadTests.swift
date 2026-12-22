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
        #expect(MacSessionDialog.end(in: Set(titles)) == end)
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
