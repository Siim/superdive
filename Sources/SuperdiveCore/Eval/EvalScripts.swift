import Foundation

/// The commands that read the owner's apps for a check, and those that take away what a run made in them. Each gets the run's
/// mark as an argument, never as a part of the script, and none brings an app to the front.
enum EvalScripts {
    /// How long an app may take to look through everything the owner has in it.
    static let patience: Double = 60

    static func read(_ reading: EvalReading, mark: String) -> EvalShellCommand {
        switch reading {
        case .notes:
            script("""
            on run a
                set theMark to item 1 of a
                set out to ""
                tell application "Notes"
                    repeat with n in (every note whose name contains theMark)
                        set out to out & (plaintext of n) & (character id 30)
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
                        set out to out & (completed of r) & (character id 31) & (name of r) & (character id 30)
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
                            set out to out & ((d as «class isot») as string) & (character id 31) & (allday event of e) & (character id 31) & (summary of e) & (character id 30)
                        end repeat
                    end repeat
                end tell
                return out
            end run
            """, [mark])
        case .finderWindows: script(#"tell application "Finder" to return id of every Finder window"#)
        case .textEditWindows:
            script("""
            set out to ""
            tell application "TextEdit"
                repeat with n in (get id of every window)
                    try
                        set d to document of (first window whose id is n)
                        set p to path of d
                        if p is missing value then set p to ""
                        if p is "" and (text of d) is "" then
                            set out to out & n & ":empty,"
                        else
                            set out to out & n & ":document,"
                        end if
                    end try
                end repeat
            end tell
            return out
            """)
        case .safariWindows:
            // With how many tabs each has: a tab more in an old window is the run's.
            script("""
            set out to ""
            tell application "Safari"
                repeat with n in (get id of every window)
                    try
                        set out to out & n & ":" & (count of tabs of (first window whose id is n)) & ","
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

    /// Takes away what the run made in `app` and prints how many things are left that it couldn't tell apart or remove; nil
    /// when nothing of the run's can be in it.
    ///
    /// `alone`: nobody has come back to the Mac, so a window that is new since `before` is the run's. Otherwise only what has
    /// the run's mark or folder in it is.
    static func clear(_ app: EvalApp, mark: String, folder: String, before: String, alone: Bool,
                      ownTexts: [String]) -> EvalShellCommand? {
        // ",12,34,": an id is looked up with its commas, so that 1 is not found in 12.
        let old = "," + before.split { $0 == "," || $0.isWhitespace }.joined(separator: ",") + ","
        switch app {
        case .notes:
            // A deleted note goes to Recently Deleted, where deleting it again removes it for good.
            return script("""
            on run a
                set theMark to item 1 of a
                tell application "Notes"
                    repeat 3 times
                        if (count of (every note whose name contains theMark)) is 0 then exit repeat
                        try
                            delete (every note whose name contains theMark)
                        end try
                        delay 0.3
                    end repeat
                    return count of (every note whose name contains theMark)
                end tell
            end run
            """, [mark])
        case .reminders:
            return script("""
            on run a
                set theMark to item 1 of a
                tell application "Reminders"
                    delete (every reminder whose name contains theMark)
                    return count of (every reminder whose name contains theMark)
                end tell
            end run
            """, [mark])
        case .calendar:
            return script("""
            on run a
                set theMark to item 1 of a
                set leftOver to 0
                tell application "Calendar"
                    repeat with c in (every calendar whose writable is true)
                        if (count of (every event of c whose summary contains theMark)) > 0 then
                            try
                                delete (every event of c whose summary contains theMark)
                            end try
                            set leftOver to leftOver + (count of (every event of c whose summary contains theMark))
                        end if
                    end repeat
                end tell
                return leftOver
            end run
            """, [mark])
        case .textEdit:
            // A document with a file is the run's when the file is in its folder. One without a file: when its window is new and
            // it is empty or says what a task types.
            return script("""
            on run a
                set {theMark, theFolder, oldOnes, isAlone, ownTexts} to {item 1 of a, item 2 of a, item 3 of a, item 4 of a, item 5 of a}
                set leftOver to 0
                with timeout of 10 seconds
                    tell application "TextEdit"
                        repeat with n in (get id of every window)
                            set isNew to oldOnes does not contain ("," & n & ",")
                            set isOurs to false
                            set isDocument to false
                            try
                                set d to document of (first window whose id is n)
                                set p to path of d
                                if p is missing value then set p to ""
                                set t to text of d
                                set isDocument to true
                                if p contains theFolder then
                                    set isOurs to true
                                else if p is "" and isNew and isAlone is "1" then
                                    set isOurs to (t is "" or t contains theMark or ownTexts contains ((character id 30) & t & (character id 30)))
                                end if
                            end try
                            if isOurs then
                                try
                                    close d saving no
                                on error
                                    set leftOver to leftOver + 1
                                end try
                            else if isNew and isDocument then
                                set leftOver to leftOver + 1
                            end if
                        end repeat
                    end tell
                end timeout
                return leftOver
            end run
            """, [mark, folder, old, alone ? "1" : "0", "\u{1E}" + ownTexts.joined(separator: "\u{1E}") + "\u{1E}"])
        case .finder:
            // A window that was there before is never closed, also when it was taken to the run's folder.
            return script("""
            on run a
                set {theFolder, oldOnes, isAlone} to {item 1 of a, item 2 of a, item 3 of a}
                set leftOver to 0
                tell application "Finder"
                    repeat with n in (get id of every Finder window)
                        try
                            set w to (first Finder window whose id is n)
                            set p to ""
                            try
                                set p to POSIX path of (target of w as alias)
                            end try
                            if oldOnes contains ("," & n & ",") then
                                if p contains theFolder then set leftOver to leftOver + 1
                            else if p contains theFolder or isAlone is "1" then
                                close w
                            else
                                set leftOver to leftOver + 1
                            end if
                        end try
                    end repeat
                end tell
                return leftOver
            end run
            """, [folder, old, alone ? "1" : "0"])
        case .safari:
            // In a window that was there before, only a tab that came with the run: with as many tabs as before, a test page is
            // in a tab of the owner's, which stays.
            return script("""
            on run a
                set {theFolder, oldOnes, isAlone} to {item 1 of a, item 2 of a, item 3 of a}
                set leftOver to 0
                tell application "Safari"
                    repeat with n in (get id of every window)
                        try
                            set w to (first window whose id is n)
                            set isNew to oldOnes does not contain ("," & n & ":")
                            repeat with i from (count of tabs of w) to 1 by -1
                                set u to URL of tab i of w
                                if u is missing value then set u to ""
                                if u contains theFolder or (isNew and isAlone is "1") then
                                    if isNew or oldOnes does not contain ("," & n & ":" & (count of tabs of w) & ",") then
                                        close tab i of w
                                    else
                                        set leftOver to leftOver + 1
                                    end if
                                else if isNew then
                                    set leftOver to leftOver + 1
                                end if
                            end repeat
                        end try
                    end repeat
                end tell
                return leftOver
            end run
            """, [folder, old, alone ? "1" : "0"])
        case .calculator, .diskUtility:
            return nil
        }
    }

    /// How many notes of the owner's have the run's mark in their text: typed into the wrong one. Only counted, never touched.
    static func strayNotes(mark: String, seconds: Int) -> EvalShellCommand {
        script("""
        on run a
            set theMark to item 1 of a
            set startedAt to (current date) - ((item 2 of a) as integer)
            set strays to 0
            tell application "Notes"
                repeat with n in (every note whose modification date is greater than startedAt)
                    if (plaintext of n) contains theMark then set strays to strays + 1
                end repeat
            end tell
            return strays
        end run
        """, [mark, String(seconds)])
    }

    private static func script(_ text: String, _ arguments: [String] = []) -> EvalShellCommand {
        EvalShellCommand(executable: "/usr/bin/osascript", arguments: ["-e", text] + arguments, timeoutSeconds: patience)
    }
}
