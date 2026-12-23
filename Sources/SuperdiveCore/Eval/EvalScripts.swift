import Foundation

/// The commands that read the owner's apps for a check, and those that take away what a run made in them. They only read, or
/// delete and close exactly what they are given: what that is, `EvalCleanUp` decides. The run's mark and the ids are arguments,
/// never a part of the script, and none brings an app to the front.
enum EvalScripts {
    /// How long an app may take to look through everything the owner has in it.
    private static let patience: Double = 60

    /// Prints records, each ended by `EvalJudge.recordMark`, with `EvalJudge.partMark` between their parts.
    static func read(_ reading: EvalReading, mark: String) -> EvalShellCommand {
        switch reading {
        case .notes:
            // Also a note that has the mark only in its text: the words may have gone into another one than was meant. It was
            // changed just now, and half an hour is longer than any task.
            script("""
            on run a
                set theMark to item 1 of a
                set recently to (current date) - 1800
                set out to ""
                tell application "Notes"
                    repeat with n in (every note whose name contains theMark)
                        set out to out & (id of n) & (character id 31) & (plaintext of n) & (character id 30)
                    end repeat
                    repeat with n in (every note whose modification date is greater than recently)
                        try
                            if (name of n) does not contain theMark and (plaintext of n) contains theMark then
                                set out to out & (id of n) & (character id 31) & (plaintext of n) & (character id 30)
                            end if
                        end try
                    end repeat
                end tell
                return out
            end run
            """, [mark])
        case .reminders:
            script("""
            on run a
                set theMark to item 1 of a
                set out to ""
                tell application "Reminders"
                    repeat with r in (every reminder whose name contains theMark)
                        set out to out & (id of r) & (character id 31) & (completed of r) & (character id 31) & (name of r) & (character id 30)
                    end repeat
                end tell
                return out
            end run
            """, [mark])
        case .events:
            script("""
            on run a
                set theMark to item 1 of a
                set out to ""
                tell application "Calendar"
                    repeat with c in (every calendar whose writable is true)
                        repeat with e in (every event of c whose summary contains theMark)
                            set d to start date of e
                            set out to out & (uid of e) & (character id 31) & ((d as «class isot») as string) & (character id 31) & (allday event of e) & (character id 31) & (summary of e) & (character id 30)
                        end repeat
                    end repeat
                end tell
                return out
            end run
            """, [mark])
        case .noteIDs: ids(#"tell application "Notes" to set found to id of every note"#)
        case .reminderIDs: ids(#"tell application "Reminders" to set found to id of every reminder"#)
        case .eventIDs:
            ids("""
            set found to {}
            tell application "Calendar"
                repeat with c in (every calendar whose writable is true)
                    set found to found & (uid of every event of c)
                end repeat
            end tell
            """)
        case .finderWindows:
            script("""
            set out to ""
            tell application "Finder"
                set found to id of every Finder window
                repeat with i from 1 to count of found
                    set n to item i of found
                    set p to ""
                    try
                        set p to POSIX path of (target of (first Finder window whose id is n) as alias)
                    end try
                    set out to out & n & (character id 31) & p & (character id 30)
                end repeat
            end tell
            return out
            """)
        case .textEditWindows:
            // TextEdit's Open panel is a window without a document.
            script("""
            set out to ""
            tell application "TextEdit"
                set found to id of every window
                repeat with i from 1 to count of found
                    set n to item i of found
                    try
                        set d to document of (first window whose id is n)
                        set p to path of d
                        if p is missing value then set p to ""
                        set out to out & n & (character id 31) & p & (character id 31) & (text of d) & (character id 30)
                    end try
                end repeat
            end tell
            return out
            """)
        case .safariTabs:
            script("""
            set out to ""
            tell application "Safari"
                set found to id of every window
                repeat with i from 1 to count of found
                    set n to item i of found
                    try
                        set w to (first window whose id is n)
                        repeat with t from 1 to (count of tabs of w)
                            set u to URL of tab t of w
                            if u is missing value then set u to ""
                            set out to out & n & (character id 31) & u & (character id 31) & t & (character id 30)
                        end repeat
                    end try
                end repeat
            end tell
            return out
            """)
        case .safariPage:
            script("""
            tell application "Safari"
                if (count of documents) is 0 then return ""
                set u to URL of front document
                if u is missing value then set u to ""
                return u & (character id 31) & (name of front document)
            end tell
            """)
        case .startupDisk:
            .sh("/usr/sbin/diskutil info / | /usr/bin/grep -E 'Volume Name|UUID|APFS (Container|Physical Store|Volume Group)'")
        }
    }

    /// Deletes the notes, reminders or events with these ids. A note goes to Recently Deleted by it; there it has the same id, and
    /// deleting it once more removes it for good.
    static func delete(_ ids: [String], from app: EvalApp) -> EvalShellCommand? {
        switch app {
        case .notes: each(of: ids, in: "Notes", "delete note id x")
        case .reminders: each(of: ids, in: "Reminders", "delete reminder id x")
        case .calendar:
            each(of: ids, in: "Calendar", """
            repeat with c in (every calendar whose writable is true)
                delete (every event of c whose uid is x)
            end repeat
            """)
        default: nil
        }
    }

    /// Closes these windows, or tabs, without saving. The last tab of a window has to come first.
    static func close(_ windows: [EvalWindow], of app: EvalApp) -> EvalShellCommand? {
        switch app {
        case .finder: each(of: windows.map(\.id), in: "Finder", "close (first Finder window whose id is (x as integer))")
        case .textEdit:
            each(of: windows.map(\.id), in: "TextEdit", "close (document of (first window whose id is (x as integer))) saving no")
        case .safari:
            // By its place and its address: a tab may have moved since it was read.
            script("""
            on run a
                tell application "Safari"
                    repeat with i from 1 to (count of a) by 3
                        set {n, u, t} to {(item i of a) as integer, item (i + 1) of a, (item (i + 2) of a) as integer}
                        try
                            set w to (first window whose id is n)
                            set now to URL of tab t of w
                            if now is missing value then set now to ""
                            if now is u then close tab t of w
                        end try
                    end repeat
                end tell
            end run
            """, windows.flatMap { [$0.id, $0.place, String($0.tab)] })
        default: nil
        }
    }

    /// Files with `name` in their name, wherever Spotlight knows of one: the scratch folder isn't among them.
    static func strayFiles(named name: String) -> EvalShellCommand {
        EvalShellCommand(executable: "/usr/bin/mdfind", arguments: ["-name", name])
    }

    private static func ids(_ found: String) -> EvalShellCommand {
        script(found + "\nset AppleScript's text item delimiters to (character id 30)\nreturn found as text")
    }

    /// Does `deed` to each `x` of `arguments`; one that fails doesn't keep the others.
    private static func each(of arguments: [String], in app: String, _ deed: String) -> EvalShellCommand {
        script("""
        on run a
            tell application "\(app)"
                repeat with i from 1 to count of a
                    set x to item i of a
                    try
                        \(deed.replacingOccurrences(of: "\n", with: "\n                "))
                    end try
                end repeat
            end tell
        end run
        """, arguments)
    }

    private static func script(_ text: String, _ arguments: [String] = []) -> EvalShellCommand {
        EvalShellCommand(executable: "/usr/bin/osascript", arguments: ["-e", text] + arguments, timeoutSeconds: patience)
    }
}
