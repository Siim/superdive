import SuperdiveCore
import SwiftUI

/// The menu bar's part about later: what is watched, with a way to stop it, what comes next, and how the last one went.
struct LaterMenuSection: View {
    let later: LaterCenter
    let openSettings: () -> Void

    var body: some View {
        if later.isElsewhere {
            Divider()
            Text(HUDCopy.otherCopyOpen)
        }
        let watches = later.book.watches, next = later.nextLine, last = later.book.records.first
        if !watches.isEmpty || next != nil || last != nil {
            Divider()
            ForEach(watches) { watch in
                Menu(later.line(for: watch)) {
                    Text(watch.condition)
                    if let followUp = watch.followUp { Text("Then: \(followUp)") }
                    if let reminder = watch.reminder { Text("Reminder: \(reminder)") }
                    Button("Stop Watching") { later.stop(watch) }
                }
            }
            if let next { Button("Next: \(next)") { openSettings() } }
            if let last { Text(Self.short("\(last.title): \(last.text)")) }
        }
    }

    /// A menu is as wide as its longest line.
    static func short(_ text: String) -> String {
        let line = text.replacingOccurrences(of: "\n", with: " ")
        return line.count > 70 ? line.prefix(70) + "…" : line
    }
}
