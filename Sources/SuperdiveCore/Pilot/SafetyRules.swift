import CoreGraphics
import Foundation

/// Safety checked in code before the Pilot acts, whatever the Brain wrote (its `risky` flag only adds to these):
///
/// - Key chords that delete or send are risky by rule, per app (`isRisky(_:app:)`): Finder's Move to Trash, Delete
///   Immediately and Empty Trash, Mail's Send.
/// - A delete right after select-all deletes everything selected: risky, unless it only clears a text field
///   (`clearsOnlyAField`). Deleting several files shows how many on an explicit card (the Pilot asks Accessibility).
/// - Typed shell commands that delete folders, wipe or format disks, or run as an administrator are refused
///   (`refusal(typing:)`), and so are Disk Utility's Erase, Partition and Restore (`refusal(control:target:apps:)`):
///   Superdive won't do them at all, so there is no card to approve.
/// - macOS's own password and permission prompts (`isSystemPrompt`) are never answered: the task stops for the user.
/// - An editor's built-in terminal (VS Code, Cursor) needs an explicit OK like a terminal app (`isEditorTerminal`).
/// - Typed text or send steps carrying sensitive data (`sensitiveData(in:)`: card numbers, IBANs, API keys/tokens,
///   private keys, secrets/passwords, national IDs) always force an explicit review card and never count down.
public enum SafetyRules {
    // MARK: Key chords

    /// Applies in every app.
    static let anyApp = "*"
    public static let finder = "com.apple.finder"
    public static let mail = "com.apple.mail"

    /// Key chords that delete, send or log out, by the bundle ID of the app in front (`anyApp`: everywhere).
    static let riskyChords: [String: [String]] = [
        anyApp: [
            "cmd+option+delete",        // Finder: Delete Immediately
            "cmd+shift+option+delete",  // Finder: Empty Trash without asking
            "cmd+return",               // Sends in Outlook, Gmail, Slack and most web composers
            "cmd+shift+q",              // Log Out
            "cmd+shift+option+q",       // Log Out without asking
        ],
        "com.apple.finder": ["cmd+delete", "cmd+shift+delete"],  // Move to Trash, Empty Trash
        "com.apple.mail": ["cmd+shift+d", "cmd+delete"],         // Send, Delete
        "com.microsoft.Outlook": ["cmd+delete"],
        "com.apple.Photos": ["cmd+delete"],
    ]

    private struct AppChordEntry: Sendable {
        let app: String
        let dotPrefix: String
        let chords: [KeyChord]
    }

    private static let anyAppRiskyChords: [KeyChord] = (riskyChords[anyApp] ?? []).compactMap(KeyChord.init(parsing:))

    private static let appRiskyChords: [AppChordEntry] = riskyChords.compactMap { app, rawChords in
        guard app != anyApp else { return nil }
        return AppChordEntry(app: app, dotPrefix: app + ".", chords: rawChords.compactMap(KeyChord.init(parsing:)))
    }

    /// Key chords that send a message or email, by app (`anyApp`: everywhere).
    static let sendChords: [String: [String]] = [
        anyApp: ["cmd+return"],
        "com.apple.mail": ["cmd+shift+d"],
    ]

    private static let anyAppSendChords: [KeyChord] = (sendChords[anyApp] ?? []).compactMap(KeyChord.init(parsing:))

    private static let appSendChords: [AppChordEntry] = sendChords.compactMap { app, rawChords in
        guard app != anyApp else { return nil }
        return AppChordEntry(app: app, dotPrefix: app + ".", chords: rawChords.compactMap(KeyChord.init(parsing:)))
    }

    private static let selectAllChord = KeyChord(modifiers: [.command], key: "a")
    private static let commandOrControl: Set<KeyModifier> = [.command, .control]

    /// Whether `chord` deletes or sends in the app with `bundleID` (a helper inside it counts as that app).
    public static func isRisky(_ chord: KeyChord, app bundleID: String?) -> Bool {
        if anyAppRiskyChords.contains(chord) { return true }
        guard let bundleID else { return false }
        for entry in appRiskyChords {
            if (bundleID == entry.app || bundleID.hasPrefix(entry.dotPrefix)) && entry.chords.contains(chord) {
                return true
            }
        }
        return false
    }

    /// Whether `chord` is a send shortcut in the app with `bundleID` (a helper inside it counts as that app).
    public static func isSend(_ chord: KeyChord, app bundleID: String?) -> Bool {
        isSendChord(chord, app: bundleID)
    }

    /// Whether `chord` sends a message or email in `bundleID` (a helper inside it counts as that app).
    public static func isSendChord(_ chord: KeyChord, app bundleID: String?) -> Bool {
        if anyAppSendChords.contains(chord) { return true }
        guard let bundleID else { return false }
        for entry in appSendChords {
            if (bundleID == entry.app || bundleID.hasPrefix(entry.dotPrefix)) && entry.chords.contains(chord) {
                return true
            }
        }
        return false
    }

    /// Delete or Forward Delete, alone or with modifiers: what deletes the selection.
    public static func deletes(_ chord: KeyChord) -> Bool {
        chord.key == "delete" || chord.key == "forwarddelete"
    }

    public static func isSelectAll(_ chord: KeyChord) -> Bool {
        chord == selectAllChord
    }

    /// Roles whose select-all covers their own text and nothing more.
    static let singleLineRoles: Set<String> = ["AXTextField", "AXComboBox", "AXSearchField"]

    /// Whether a delete after select-all with `focus` focused only clears one text field: editing, not deleting files
    /// or a document.
    public static func clearsOnlyAField(_ focus: UIElement?) -> Bool {
        guard let focus else { return false }
        return singleLineRoles.contains(focus.role) || focus.subrole == "AXSearchField"
    }

    /// Whether `focus` is text being edited, where Delete deletes characters rather than selected items.
    public static func editsText(_ focus: UIElement?) -> Bool {
        guard let focus else { return false }
        return TypingPace.fieldRoles.contains(focus.role) || focus.subrole == "AXSearchField"
    }

    private static let deleteSelectionWords: Set<Substring> = ["delete", "trash", "remove", "erase"]

    /// Whether a control described by `label` or `target` deletes what is selected ("Move to Trash", "Delete").
    public static func deletesSelection(label: String?, target: String?) -> Bool {
        hasLetterWord(in: label, matching: deleteSelectionWords)
            || hasLetterWord(in: target, matching: deleteSelectionWords)
            || EstonianControls.acts(in: label).contains(.delete) || EstonianControls.acts(in: target).contains(.delete)
    }

    // MARK: Refusals

    private static let lookupDollarRegex = try! NSRegularExpression(
        pattern: #"\$\(\s*(?:which|command\s+-[vV]|type\s+-p|whence)\s+([^\s()`]+)\s*\)"#
    )
    private static let lookupBacktickRegex = try! NSRegularExpression(
        pattern: #"`\s*(?:which|command\s+-[vV]|type\s+-p|whence)\s+([^\s()`]+)\s*`"#
    )

    /// Why Superdive won't type `text`, or nil when it may: a shell command in it deletes folders or files en masse,
    /// wipes, formats or repartitions a disk, or runs as an administrator. Checked in any app: it's the user's to run.
    /// A list to slow a mistake down, not a sandbox: a determined command gets past any such list.
    public static func refusal(typing text: String) -> String? {
        for command in commands(in: unwrappingLookups(text)) {
            if let what = destructive(command) { return "Superdive won't \(what). Do it yourself if you're sure." }
        }
        return nil
    }

    /// `$(which rm)`, `` `which rm` `` and `$(command -v rm)` run the command they look up: they become its name.
    static func unwrappingLookups(_ text: String) -> String {
        var hasDollar = false
        var hasParen = false
        var hasBacktick = false
        for b in text.utf8 {
            if b == 0x24 { hasDollar = true }
            else if b == 0x28 { hasParen = true }
            else if b == 0x60 { hasBacktick = true }
        }
        let checkDollar = hasDollar && hasParen
        guard checkDollar || hasBacktick else { return text }

        var result = text
        if checkDollar {
            let range = NSRange(result.startIndex..., in: result)
            result = lookupDollarRegex.stringByReplacingMatches(in: result, range: range, withTemplate: "$1")
        }
        if hasBacktick {
            let range = NSRange(result.startIndex..., in: result)
            result = lookupBacktickRegex.stringByReplacingMatches(in: result, range: range, withTemplate: "$1")
        }
        return result
    }

    /// `word` as the shell reads it, quotes and escapes gone: `\rm`, `'rm'` and `"rm"` all run rm.
    static func unquoted(_ word: String) -> String {
        guard hasQuoteOrBackslash(word) else { return word }
        return word.filter { $0 != "'" && $0 != "\"" && $0 != "\\" }
    }

    @inline(__always)
    private static func hasQuoteOrBackslash(_ word: String) -> Bool {
        word.utf8.contains { $0 == 0x27 || $0 == 0x22 || $0 == 0x5C }
    }

    /// Commands that delete the files they are given: run by `xargs` or `find -exec`, on many at once.
    static let deleters: Set<String> = ["rm", "shred", "srm", "unlink"]

    /// The name `word` runs: `/bin/rm` is rm.
    static func commandName(_ word: String) -> String {
        let utf8 = word.utf8
        guard utf8.contains(0x2F) else { return lowercasedIfNeeded(word) }
        var end = utf8.endIndex
        while end > utf8.startIndex {
            let prev = utf8.index(before: end)
            if utf8[prev] == 0x2F { end = prev } else { break }
        }
        guard end > utf8.startIndex else { return "/" }
        var start = end
        while start > utf8.startIndex {
            let prev = utf8.index(before: start)
            if utf8[prev] == 0x2F { break }
            start = prev
        }
        return lowercasedIfNeeded(String(decoding: utf8[start..<end], as: UTF8.self))
    }

    /// Words that run another command after them.
    static let wrappers: Set<String> = ["env", "command", "exec", "nohup", "time", "nice", "xargs", "builtin", "then",
                                        "do", "else", "!", "eval", "timeout", "gtimeout", "caffeinate", "arch", "noglob",
                                        "stdbuf", "taskpolicy"]

    /// Wrappers whose own options (and numbers: `nice -n 10`, `timeout 60`) come before the command they run.
    static let optionWrappers: Set<String> = ["env", "nohup", "time", "nice", "xargs", "timeout", "gtimeout", "caffeinate",
                                              "arch", "stdbuf", "taskpolicy"]

    /// Shells whose `-c` runs the string after it as a command line: `bash -c 'rm -rf ~'`.
    static let shells: Set<String> = ["sh", "bash", "zsh", "dash", "ksh", "fish", "tcsh", "csh"]

    /// `-c`, or short options that include it (`-lc`, `-ec`): the shell runs the next argument.
    static func isCommandFlag(_ argument: String) -> Bool {
        let utf8 = argument.utf8
        guard utf8.count >= 2 else { return false }
        let first = utf8.startIndex
        guard utf8[first] == 0x2D else { return false }
        let second = utf8.index(after: first)
        guard utf8[second] != 0x2D else { return false }
        var idx = second
        while idx < utf8.endIndex {
            if utf8[idx] == 0x63 { return true } // 'c'
            utf8.formIndex(after: &idx)
        }
        return false
    }

    /// Where the script of AppleScript's `do shell script "…"` begins in `words` (Script Editor, `osascript -e`), or nil.
    static func shellScriptStart(in words: ArraySlice<String>) -> Int? {
        guard words.count > 3 else { return nil }
        let limit = words.endIndex - 3
        var index = words.startIndex
        while index < limit {
            if asciiEqualsIgnoreCase(words[index], "do"),
               asciiEqualsIgnoreCase(words[index + 1], "shell"),
               asciiEqualsIgnoreCase(words[index + 2], "script") {
                return index + 3
            }
            index += 1
        }
        return nil
    }

    /// The commands in `text`: what follows the start of a line or a shell separator (; & | ( ) { } `), as words.
    static func commands(in text: String) -> [[String]] {
        var result: [[String]] = []
        var current: [String] = []
        var i = text.startIndex
        let end = text.endIndex

        while i < end {
            let ch = text[i]
            if isShellSeparator(ch) {
                if !current.isEmpty {
                    result.append(current)
                    current = []
                }
                i = text.index(after: i)
            } else if ch.isWhitespace {
                i = text.index(after: i)
            } else {
                let wordStart = i
                i = text.index(after: i)
                while i < end {
                    let c = text[i]
                    if isShellSeparator(c) || c.isWhitespace { break }
                    i = text.index(after: i)
                }
                current.append(String(text[wordStart..<i]))
            }
        }
        if !current.isEmpty {
            result.append(current)
        }
        return result
    }

    @inline(__always)
    private static func isShellSeparator(_ ch: Character) -> Bool {
        switch ch {
        case ";", "&", "|", "(", ")", "{", "}", "`": true
        default: ch.isNewline
        }
    }

    /// What `words` (one command) would do that Superdive won't, or nil.
    static func destructive(_ words: [String]) -> String? {
        if words.contains(where: hasQuoteOrBackslash) {
            return destructiveUnquoted(words.map(unquoted)[...])
        }
        return destructiveUnquoted(words[...])
    }

    private static func destructiveUnquoted(_ words: ArraySlice<String>) -> String? {
        var rest = words
        // AppleScript's `do shell script "…"` runs what it quotes; `with administrator privileges`, as an administrator.
        if let start = shellScriptStart(in: rest) {
            let script = rest[start...]
            var hasAdmin = false
            var hasPrivileges = false
            for word in script {
                if !hasAdmin, asciiEqualsIgnoreCase(word, "administrator") {
                    hasAdmin = true
                } else if !hasPrivileges, asciiEqualsIgnoreCase(word, "privileges") {
                    hasPrivileges = true
                }
                if hasAdmin && hasPrivileges { return "run commands as an administrator" }
            }
            if let what = destructiveUnquoted(script) { return what }
        }
        var fromXargs = false
        var takesOptions = false
        // `sudo`'s own words come first, so it is found before what it runs: `env FOO=1 xargs rm -rf` is `rm -rf`, and
        // `nice -n 10 rm -rf` is too.
        while let first = rest.first {
            let isWrapper = wrappers.contains(first)
            if isWrapper || (first.utf8.contains(0x3D) && !first.hasPrefix("-")) {
                if first == "xargs" { fromXargs = true }
                if isWrapper { takesOptions = optionWrappers.contains(first) }
            } else if !(takesOptions && (first.hasPrefix("-") || first.first?.isNumber == true)) {
                break
            }
            rest = rest.dropFirst()
        }
        guard let first = rest.first else { return nil }
        let name = commandName(first)
        let arguments = rest.dropFirst()
        // `xargs rm` deletes every file in its input, whatever flags come between.
        if fromXargs, rest.contains(where: { deleters.contains(commandName($0)) }) {
            return "delete folders or many files at once"
        }
        // `bash -c 'rm -rf ~'` runs what follows -c.
        if shells.contains(name), let flag = arguments.firstIndex(where: isCommandFlag) {
            return destructiveUnquoted(arguments[(flag + 1)...])
        }
        switch name {
        case "sudo", "doas":
            return "run commands as an administrator"
        // "su" and "shred" are words too ("Su pedido ha sido enviado", "Shred the old statements"): only shell-shaped.
        case "su" where switchesUserSlice(arguments):
            return "run commands as an administrator"
        case "shred" where namesFilesSlice(arguments), "srm" where namesFilesSlice(arguments):
            return "shred files"
        case "rm" where arguments.contains(where: { isRecursiveFlag($0) || $0.utf8.contains(0x2A) }):
            return "delete folders or many files at once"
        case "find" where findDeletesSlice(arguments):
            return "delete folders or many files at once"
        case "diskutil" where isDiskWipeSlice(arguments):
            return "erase, format or repartition a disk"
        case "dd" where arguments.contains(where: { asciiHasPrefixIgnoreCase($0, "of=/dev/") }):
            return "overwrite a disk"
        case _ where name.hasPrefix("mkfs") || name == "newfs" || name.hasPrefix("newfs_"):
            return "format a disk"
        default:
            return nil
        }
    }

    private static let findExecOptions: Set<String> = ["-exec", "-execdir", "-ok", "-okdir"]

    /// `find … -delete`, or `-exec rm` (and `-execdir`, `-ok`, `-okdir`) on what it finds.
    static func findDeletes(_ arguments: [String]) -> Bool {
        findDeletesSlice(arguments[...])
    }

    private static func findDeletesSlice(_ arguments: ArraySlice<String>) -> Bool {
        var idx = arguments.startIndex
        let end = arguments.endIndex
        while idx < end {
            let arg = arguments[idx]
            if arg == "-delete" { return true }
            let next = idx + 1
            if next < end, findExecOptions.contains(arg), deleters.contains(commandName(arguments[next])) {
                return true
            }
            idx = next
        }
        return false
    }

    /// `su` as a command rather than the word or the name: alone, with a command to run (`-c`), or with options and at
    /// most one user name (`su -`, `su -l admin`, `su root`). "Su Lin will join at 5" and "Su - see you at 5" aren't.
    static func switchesUser(_ arguments: [String]) -> Bool {
        switchesUserSlice(arguments[...])
    }

    private static func switchesUserSlice(_ arguments: ArraySlice<String>) -> Bool {
        var operand: String?
        var operandCount = 0
        for arg in arguments {
            if isCommandFlag(arg) || arg.hasPrefix("--command") { return true }
            if !arg.hasPrefix("-") {
                operandCount += 1
                if operandCount == 1 { operand = arg }
            }
        }
        guard let user = operand else { return true }
        return operandCount == 1 && isValidUnixUsername(user)
    }

    private static func isValidUnixUsername(_ user: String) -> Bool {
        var it = user.utf8.makeIterator()
        guard let first = it.next(), (first >= 97 && first <= 122) || first == 95 else { return false }
        while let b = it.next() {
            let ok = (b >= 97 && b <= 122) || (b >= 48 && b <= 57) || b == 46 || b == 95 || b == 45
            if !ok { return false }
        }
        return true
    }

    /// Whether `arguments` name files as a shell would: an option, or a path, a wildcard, a variable or a file name
    /// with an extension. "Shred the old bank statements." names none.
    static func namesFiles(_ arguments: [String]) -> Bool {
        namesFilesSlice(arguments[...])
    }

    private static func namesFilesSlice(_ arguments: ArraySlice<String>) -> Bool {
        arguments.contains { argument in
            if argument.hasPrefix("-") || argument.hasPrefix("~") { return true }
            if argument.utf8.contains(where: { $0 == 0x2F || $0 == 0x2A || $0 == 0x3F || $0 == 0x24 }) {
                return true
            }
            return hasFileExtensionSuffix(argument)
        }
    }

    /// Exact equivalent of `argument.firstMatch(of: #/.\.[A-Za-z0-9]{1,8}$/#) != nil`.
    private static func hasFileExtensionSuffix(_ argument: String) -> Bool {
        let utf8 = argument.utf8
        guard utf8.count >= 3 else { return false }
        var idx = utf8.endIndex
        var extLen = 0
        while idx > utf8.startIndex {
            let prev = utf8.index(before: idx)
            let b = utf8[prev]
            if (b >= 48 && b <= 57) || (b >= 65 && b <= 90) || (b >= 97 && b <= 122) {
                extLen += 1
                if extLen > 8 { return false }
                idx = prev
            } else {
                break
            }
        }
        guard extLen >= 1 && extLen <= 8, idx > utf8.startIndex else { return false }
        let dotIdx = utf8.index(before: idx)
        guard utf8[dotIdx] == 0x2E, dotIdx > argument.startIndex else { return false }
        let charBeforeDot = argument[argument.index(before: dotIdx)]
        return !charBeforeDot.isNewline
    }

    /// `-r`, `-R`, `-rf`, `-fR` … or `--recursive`.
    static func isRecursiveFlag(_ argument: String) -> Bool {
        if argument == "--recursive" { return true }
        let utf8 = argument.utf8
        guard utf8.count >= 2 else { return false }
        let first = utf8.startIndex
        guard utf8[first] == 0x2D else { return false }
        let second = utf8.index(after: first)
        guard utf8[second] != 0x2D else { return false }
        var idx = second
        while idx < utf8.endIndex {
            let b = utf8[idx]
            if b == 0x72 || b == 0x52 { return true } // 'r' or 'R'
            utf8.formIndex(after: &idx)
        }
        return false
    }

    private static let diskUtilSubcommands: Set<String> = ["apfs", "cs", "ar", "appleraid", "corestorage"]
    private static let diskUtilWipeVerbs: Set<String> = [
        "secureerase", "partitiondisk", "splitpartition", "mergepartitions", "reformat",
    ]

    /// `diskutil eraseDisk …`, `zeroDisk`, `partitionDisk`, `apfs deleteContainer` and the like.
    static func isDiskWipe(_ arguments: [String]) -> Bool {
        isDiskWipeSlice(arguments[...])
    }

    private static func isDiskWipeSlice(_ arguments: ArraySlice<String>) -> Bool {
        guard let first = arguments.first else { return false }
        var verb = lowercasedIfNeeded(first)
        if diskUtilSubcommands.contains(verb) {
            let secondIdx = arguments.startIndex + 1
            guard secondIdx < arguments.endIndex else { return false }
            verb = lowercasedIfNeeded(arguments[secondIdx])
            return verb.hasPrefix("erase") || verb.hasPrefix("delete")
        }
        return verb.hasPrefix("erase") || verb.hasPrefix("zero") || verb.hasPrefix("random")
            || diskUtilWipeVerbs.contains(verb)
    }

    public static let diskUtility = "com.apple.DiskUtility"

    static let diskWipeMessage =
        "Superdive won't erase, partition or restore a disk. Do it yourself in Disk Utility if you're sure."
    static let diskUtilityConfirmMessage =
        "Superdive won't press Return or Space in Disk Utility, where they can confirm erasing a disk. Do it yourself if you're sure."

    private static let diskWipeControlPrefixes = ["erase", "partition", "restore"]

    /// Why Superdive won't click a control in Disk Utility named by `label` (as read) or `target` (as planned), or nil.
    /// `apps` are the bundle IDs of the app in front and of what the click lands on.
    public static func refusal(control label: String?, target: String?, apps: [String?]) -> String? {
        guard apps.contains(where: { $0 == diskUtility }) else { return nil }
        guard hasLetterWordWithPrefix(in: label, prefixes: diskWipeControlPrefixes)
                || hasLetterWordWithPrefix(in: target, prefixes: diskWipeControlPrefixes) else {
            return nil
        }
        return diskWipeMessage
    }

    /// Disk Utility's menu shortcuts for Erase…, Partition… and Restore… (⇧⌘E, ⇧⌘P, ⇧⌘R).
    static let diskUtilityWipeChords: [KeyChord] = ["shift+cmd+e", "shift+cmd+p", "shift+cmd+r"]
        .compactMap(KeyChord.init(parsing:))

    /// Keys that answer a sheet's default button (Return: Erase on the Erase sheet) or press the focused button (Space).
    static let confirmKeys: Set<String> = ["return", "space"]

    /// Why Superdive won't press `chord` with Disk Utility in front or holding the keyboard focus (`apps`), or nil: by key
    /// as by click, it doesn't open Erase, Partition or Restore, nor answer their sheets. Return or Space with Command or
    /// Control (Spotlight's ⌘Space, a shortcut) goes to a menu or macOS, not to a sheet's button.
    public static func refusal(chord: KeyChord, apps: [String?]) -> String? {
        guard apps.contains(where: { $0 == diskUtility }) else { return nil }
        if diskUtilityWipeChords.contains(chord) { return diskWipeMessage }
        if confirmKeys.contains(chord.key), chord.modifiers.isDisjoint(with: commandOrControl) {
            return diskUtilityConfirmMessage
        }
        return nil
    }

    /// Why Superdive won't type `text` into `field` with Disk Utility in front or owning the field (`apps`), or nil. A line
    /// break is a Return press, and a space on a focused button presses it: either may confirm an Erase sheet.
    public static func refusal(typing text: String, into field: UIElement?, apps: [String?]) -> String? {
        guard apps.contains(where: { $0 == diskUtility }) else { return nil }
        if text.contains(where: \.isNewline) || (text.contains(" ") && !editsText(field)) {
            return diskUtilityConfirmMessage
        }
        return nil
    }

    // MARK: Prompts and terminals

    /// macOS's own prompts for a password, Touch ID or a permission (SecurityAgent, coreautha, the TCC and Gatekeeper
    /// prompts, UserNotificationCenter alerts). Only a person answers them.
    public static let promptOwners: Set<String> = [
        "com.apple.SecurityAgent", "com.apple.UserNotificationCenter", "com.apple.LocalAuthentication.UIAgent",
        "com.apple.coreautha", "com.apple.tcc.AuthorizationPromptService", "com.apple.coreservices.uiagent",
        // The Accessibility permission prompt ("… would like to control this computer"); its launchd label is
        // com.apple.universalaccessAuthWarn, but windows carry the bundle ID.
        "com.apple.CoreLocationAgent", "com.apple.accessibility.universalAccessAuthWarn",
    ]

    private static let promptOwnerPrefixes: [String] = promptOwners.map { $0 + "." }

    @inline(__always)
    private static func isSystemPromptBundleID(_ candidate: String) -> Bool {
        guard candidate.hasPrefix("com.apple.") else { return false }
        if promptOwners.contains(candidate) { return true }
        for prefix in promptOwnerPrefixes {
            if candidate.hasPrefix(prefix) { return true }
        }
        return false
    }

    /// Whether any of `bundleIDs` (the app in front, what a step acts on, where keys go) is a macOS prompt.
    public static func isSystemPrompt(_ bundleIDs: [String?]) -> Bool {
        for candidate in bundleIDs {
            if let candidate, isSystemPromptBundleID(candidate) { return true }
        }
        return false
    }

    /// Names of macOS system prompt processes that must never be launched or targeted directly.
    static let promptNames: Set<String> = [
        "securityagent", "usernotificationcenter", "coreautha", "localauthentication",
        "localauthenticationuiagent", "authorizationpromptservice", "universalaccessauthwarn",
        "corelocationagent", "coreservicesuiagent",
    ]

    /// Whether an app name or bundle ID refers to a macOS password or permission prompt process.
    public static func isSystemPromptName(_ appName: String) -> Bool {
        if isSystemPromptBundleID(appName) { return true }
        let cleaned = appName.lowercased().filter { $0.isLetter || $0.isNumber }
        return !cleaned.isEmpty && promptNames.contains(cleaned)
    }

    public static let promptMessage =
        "Needs you: macOS is asking you directly for a password or a permission. Answer it yourself, then ask again."

    /// Editors with a built-in terminal.
    static let editors: Set<String> = [
        "com.microsoft.VSCode", "com.microsoft.VSCodeInsiders", "com.todesktop.230313mzl4w4u92", "com.exafunction.windsurf",
    ]

    /// Whether `focus` is an editor's built-in terminal (its input is labelled "Terminal 1, zsh" and the like): keys and
    /// typing there run commands, as in a terminal app.
    public static func isEditorTerminal(_ focus: UIElement?, owner fallbackOwner: String? = nil) -> Bool {
        guard let focus else { return false }
        return isEditorTerminal(label: focus.label, owner: focus.ownerBundleID ?? fallbackOwner)
    }

    /// `label` is read only in an editor.
    public static func isEditorTerminal(label: @autoclosure () -> String?, owner: String?) -> Bool {
        guard let owner, editors.contains(owner), let label = label() else { return false }
        return asciiContainsIgnoreCase(label, "terminal")
    }

    // MARK: Mail and webmail compose

    /// Roles an Apple Mail or webmail multi-line compose body exposes (WebKit compose area or multi-line text area).
    /// Single-line header fields (`AXTextField`, `AXComboBox`, `AXTokenField`, `AXSearchField`) and non-editing
    /// controls never qualify.
    static let mailComposeBodyRoles: Set<String> = ["AXWebArea", "AXTextArea"]

    /// Roles a compose header field (To, Cc, Bcc, Subject, Recipients) exposes in Apple Mail or webmail.
    static let mailComposeHeaderRoles: Set<String> = ["AXTextField", "AXComboBox", "AXTokenField", "AXTextArea"]

    /// Header and search field labels that must never be treated as a multi-line compose body, even if exposed with a
    /// multi-line role.
    static let nonBodyFieldLabels: Set<String> = [
        "to", "to recipient", "to recipients", "recipient", "recipients",
        "cc", "cc recipient", "cc recipients",
        "bcc", "bcc recipient", "bcc recipients",
        "from", "reply to", "subject", "search", "find",
    ]

    private static let nonBodySearchLeadingWords: Set<Substring> = ["search", "find"]
    private static let nonBodyTwoWordFirsts: Set<Substring> = [
        "to", "cc", "bcc", "subject", "from", "recipient", "recipients",
    ]
    private static let nonBodyTwoWordSeconds: Set<Substring> = [
        "field", "address", "addresses", "recipient", "recipients",
    ]

    /// Webmail provider names matched as whole words/phrases in browser window titles.
    static let webmailWindowPhrases: [String] = Array(Set(SendApps.mail + [
        "fastmail", "proton mail", "protonmail", "yahoo mail", "icloud mail", "hey mail", "webmail",
    ]))

    /// Messaging/chat provider names that disqualify a browser tab from being treated as mail-only webmail (even when
    /// hosted inside a mail site, such as "Google Chat - Gmail").
    static let webmailExcludedMessagingPhrases: [String] = Array(Set(SendApps.messaging + [
        "google chat", "messenger", "hangouts", "wechat",
    ]))

    private static let webmailWindowMatcher = PhraseMatcher(webmailWindowPhrases)
    private static let webmailExcludedMessagingMatcher = PhraseMatcher(webmailExcludedMessagingPhrases)

    /// Explicit webmail compose body field labels (normalized letter words). Arbitrary web forms and chat boxes
    /// ("Message", "Comment", nil) never qualify.
    static let webmailBodyLabels: Set<String> = [
        "message body", "compose", "compose body", "compose email", "compose mail", "compose message",
        "email body", "mail body", "new message", "reply body", "body",
        "sõnumi sisu", "kirja sisu",
    ]

    /// Unambiguous multi-word body label prefixes for webmail ARIA hints (e.g. "Message body, press Alt+F10 to exit").
    static let webmailBodyPrefixes: [String] = [
        "message body ", "compose body ", "email body ", "mail body ", "reply body ",
        "sõnumi sisu ", "kirja sisu ",
    ]

    /// Words that disqualify a webmail body label.
    static let webmailBodyDisallowedWords: Set<String> = ["chat", "search", "find", "send", "submit"]
    private static let webmailBodyDisallowedSubstrings: Set<Substring> = ["chat", "search", "find", "send", "submit"]

    /// Explicit compose header labels where plain Return confirms a recipient chip or advances rather than sending.
    static let mailComposeHeaderLabels: Set<String> = [
        "to", "to recipient", "to recipients", "to field", "to address", "to addresses",
        "cc", "cc recipient", "cc recipients", "cc field", "cc address", "cc addresses",
        "bcc", "bcc recipient", "bcc recipients", "bcc field", "bcc address", "bcc addresses",
        "recipient", "recipients", "recipients field",
        "subject", "subject field", "subject line",
        "add a subject", "add subject", "add recipients", "add recipient",
        "saaja", "saajad", "koopia", "pimekoopia", "teema",
    ]

    /// Words that disqualify a compose header label.
    static let mailComposeHeaderDisallowedWords: Set<String> = [
        "search", "find", "from", "send", "submit", "chat", "filter", "password",
    ]
    private static let mailComposeHeaderDisallowedSubstrings: Set<Substring> = [
        "search", "find", "from", "send", "submit", "chat", "filter", "password",
    ]

    /// Normalizes a bundle identifier for exact comparison: trims whitespace/newlines and lowercases.
    static func normalizedBundleID(_ bundleID: String?) -> String? {
        guard let bundleID, !bundleID.isEmpty else { return nil }
        let utf8 = bundleID.utf8
        var hasNonASCII = false
        var hasUpper = false
        for b in utf8 {
            if b >= 0x80 { hasNonASCII = true; break }
            if b >= 0x41 && b <= 0x5A { hasUpper = true }
        }
        if hasNonASCII {
            let trimmed = bundleID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return trimmed.isEmpty ? nil : trimmed
        }
        var start = utf8.startIndex
        var end = utf8.endIndex
        while start < end && isASCIIWhitespaceOrNewline(utf8[start]) {
            utf8.formIndex(after: &start)
        }
        while end > start {
            let prev = utf8.index(before: end)
            if isASCIIWhitespaceOrNewline(utf8[prev]) { end = prev } else { break }
        }
        guard start < end else { return nil }
        if !hasUpper && start == utf8.startIndex && end == utf8.endIndex {
            return bundleID
        }
        let len = utf8.distance(from: start, to: end)
        return String(unsafeUninitializedCapacity: len) { buf in
            var cur = start
            var dst = 0
            while cur < end {
                let b = utf8[cur]
                buf[dst] = (b >= 0x41 && b <= 0x5A) ? (b | 0x20) : b
                utf8.formIndex(after: &cur)
                dst += 1
            }
            return dst
        }
    }

    @inline(__always)
    static func matchesBundleOrHelper(_ candidate: String, base: String) -> Bool {
        let cUTF8 = candidate.utf8
        let bUTF8 = base.utf8
        guard cUTF8.count >= bUTF8.count else { return false }
        var ci = cUTF8.startIndex
        var bi = bUTF8.startIndex
        while bi < bUTF8.endIndex {
            if cUTF8[ci] != bUTF8[bi] { return false }
            cUTF8.formIndex(after: &ci)
            bUTF8.formIndex(after: &bi)
        }
        return ci == cUTF8.endIndex || cUTF8[ci] == 0x2E // '.'
    }

    /// Whether `owner` is non-nil and belongs to the browser with normalized bundle ID `browserID` (exact match,
    /// `<browserID>.*` helper, or Safari's WebKit helper `com.apple.webkit` / `com.apple.webkit.*`).
    static func belongsToBrowser(_ owner: String?, browserID: String) -> Bool {
        guard let normalized = normalizedBundleID(owner) else { return false }
        if matchesBundleOrHelper(normalized, base: browserID) { return true }
        if (browserID == "com.apple.safari" || browserID == "com.apple.safaritechnologypreview"),
           matchesBundleOrHelper(normalized, base: "com.apple.webkit") {
            return true
        }
        return false
    }

    /// Whether `windowTitle` names a verified mail-only webmail tab and does NOT match any messaging/chat provider.
    static func isWebmailWindowTitle(_ windowTitle: String?) -> Bool {
        guard let windowTitle else { return false }
        let trimmed = windowTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let lowered = lowercasedIfNeeded(trimmed)
        let allTokens = lowered.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
        if webmailExcludedMessagingMatcher.matches(allTokens) { return false }
        if !trimmed.utf8.contains(0x2E) {
            return webmailWindowMatcher.matches(allTokens)
        }
        let nonFileWords = trimmed.split(whereSeparator: \.isWhitespace)
            .filter { !SendApps.isFileName($0) }
            .joined(separator: " ")
        guard !nonFileWords.isEmpty else { return false }
        let filteredLower = lowercasedIfNeeded(nonFileWords)
        let filteredTokens = filteredLower.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
        return webmailWindowMatcher.matches(filteredTokens)
    }

    /// Whether `label` names a single-line header or search field (To, Cc, Bcc, Subject, From, Reply-To, Search).
    static func isNonBodyFieldLabel(_ label: String?) -> Bool {
        guard let label, !label.isEmpty else { return false }
        let lowered = lowercasedIfNeeded(label)
        let words = lowered.split(whereSeparator: { !$0.isLetter })
        return isNonBodyFieldWords(words)
    }

    private static func isNonBodyFieldWords(_ words: [Substring]) -> Bool {
        guard let first = words.first else { return false }
        if nonBodySearchLeadingWords.contains(first) { return true }
        if words.count == 2, let second = words.last,
           nonBodyTwoWordFirsts.contains(first),
           nonBodyTwoWordSeconds.contains(second) {
            return true
        }
        return nonBodyFieldLabels.contains(words.joined(separator: " "))
    }

    /// Whether `label` explicitly names a webmail compose body field (never nil, arbitrary web inputs or chat boxes).
    static func isWebmailBodyLabel(_ label: String?) -> Bool {
        guard let label, !label.isEmpty else { return false }
        let lowered = lowercasedIfNeeded(label)
        let words = lowered.split(whereSeparator: { !$0.isLetter })
        return isWebmailBodyWords(words)
    }

    private static func isWebmailBodyWords(_ words: [Substring]) -> Bool {
        guard !words.isEmpty else { return false }
        if words.contains(where: webmailBodyDisallowedSubstrings.contains) { return false }
        let joined = words.joined(separator: " ")
        if webmailBodyLabels.contains(joined) { return true }
        return webmailBodyPrefixes.contains { joined.hasPrefix($0) }
    }

    /// Whether `label` explicitly names an email compose header field (To, Cc, Bcc, Subject, Recipients), excluding
    /// search, find, from, send and submit controls.
    static func isMailComposeHeaderLabel(_ label: String?) -> Bool {
        guard let label, !label.isEmpty else { return false }
        let lowered = lowercasedIfNeeded(label)
        let words = lowered.split(whereSeparator: { !$0.isLetter })
        return isMailComposeHeaderWords(words)
    }

    private static func isMailComposeHeaderWords(_ words: [Substring]) -> Bool {
        guard !words.isEmpty else { return false }
        if words.contains(where: mailComposeHeaderDisallowedSubstrings.contains) { return false }
        return mailComposeHeaderLabels.contains(words.joined(separator: " "))
    }

    private static func isAppleMailContext(app: AppInfo?, fieldOwner: String?, focusOwner: String?,
                                           owners: [String?]) -> Bool {
        guard normalizedBundleID(app?.bundleID) == mail else { return false }
        if let appOwner = app?.ownerBundleID, normalizedBundleID(appOwner) != mail { return false }
        guard normalizedBundleID(fieldOwner) == mail,
              normalizedBundleID(focusOwner) == mail else { return false }
        return owners.allSatisfy { normalizedBundleID($0) == mail }
    }

    private static func isVerifiedWebmailContext(app: AppInfo?, windowTitle: String?, fieldOwner: String?,
                                                 focusOwner: String?, owners: [String?]) -> Bool {
        guard let app, SendApps.isBrowser(app.name),
              let browserID = normalizedBundleID(app.bundleID) else { return false }
        if let appOwner = app.ownerBundleID {
            guard let normalizedOwner = normalizedBundleID(appOwner),
                  matchesBundleOrHelper(normalizedOwner, base: browserID) else { return false }
        }
        guard isWebmailWindowTitle(windowTitle) else { return false }
        guard belongsToBrowser(fieldOwner, browserID: browserID),
              belongsToBrowser(focusOwner, browserID: browserID) else { return false }
        return owners.allSatisfy { belongsToBrowser($0, browserID: browserID) }
    }

    // MARK: Payments

    private static let pricePattern =
        #"(?:US\$|[$€£¥])\s?\d+(?:,\d{3})*(?:[.,]\d{1,2})?|\b(?:EUR|USD|GBP)\s?\d+(?:,\d{3})*(?:[.,]\d{1,2})?|\d+(?:,\d{3})*(?:[.,]\d{1,2})?\s?(?:(?:EUR|USD|GBP)\b|€)"#

    private static let priceRegex = try? NSRegularExpression(pattern: pricePattern)

    /// Fast zero-false-negative pre-filter before running `priceRegex`: requires at least one digit (or non-ASCII
    /// Unicode decimal digit) and at least one currency marker (`$`, `€`, `£`, `¥`, `EUR`, `USD`, `GBP`).
    private static func mayContainPrice(_ text: String) -> Bool {
        var hasDigit = false
        var hasCurrency = false
        var w3: UInt32 = 0
        for b in text.utf8 {
            if b >= 0x30 && b <= 0x39 {
                hasDigit = true
            } else if b == 0x24 { // '$'
                hasCurrency = true
            } else if b >= 0x80 {
                // Non-ASCII could be a Unicode decimal digit (\d) or part of £/¥/€.
                hasDigit = true
            }
            w3 = ((w3 << 8) | UInt32(b)) & 0x00FF_FFFF
            if !hasCurrency {
                switch w3 {
                case 0x45_55_52, 0x55_53_44, 0x47_42_50, 0xE2_82_AC: // "EUR", "USD", "GBP", "€"
                    hasCurrency = true
                default:
                    let w2 = w3 & 0xFFFF
                    if w2 == 0xC2_A3 || w2 == 0xC2_A5 { // "£", "¥"
                        hasCurrency = true
                    }
                }
            }
            if hasDigit && hasCurrency { return true }
        }
        return false
    }

    private static func price(inSingle text: String) -> String? {
        guard !text.isEmpty, mayContainPrice(text), let regex = priceRegex else { return nil }
        let range = NSRange(text.startIndex..., in: text)
        if let match = regex.firstMatch(in: text, range: range), let found = Range(match.range, in: text) {
            return String(text[found])
        }
        return nil
    }

    /// The first currency amount in `texts`, e.g. `"€24.90"`, `"$120"`, `"$1,299.99"`, `"24.90 EUR"`, `"USD 49.99"`.
    public static func price(in texts: [String]) -> String? {
        for text in texts {
            if let found = price(inSingle: text) { return found }
        }
        return nil
    }

    /// Whole words/phrases that mark a payment control. Whole-word matching prevents false matches like "unsubscribe"
    /// or "sort order".
    static let paymentControlPhrases = [
        "pay", "buy", "purchase", "place order", "place your order", "complete order", "confirm order", "submit order",
        "order now", "checkout", "check out", "subscribe", "start subscription", "complete purchase",
        "confirm purchase", "confirm payment", "complete payment", "make payment", "authorize payment",
        "send money", "transfer", "donate", "apple pay", "google pay", "shop pay", "paypal",
    ]

    private static let paymentControlMatcher = PhraseMatcher(paymentControlPhrases)

    /// Words for a control that removes/cancels/navigates away rather than paying.
    private static let nonPaymentControlWords: Set<Substring> = [
        "delete", "trash", "remove", "erase", "cancel", "back", "close", "dismiss", "edit", "change", "help",
        "terms", "privacy", "unsubscribe",
        "kustuta", "eemalda", "tühista", "loobu", "tagasi", "sulge", "katkesta", "muuda", "abi", "tingimused", "privaatsus",
    ]

    /// Words for a button that may confirm a payment when on a payment/checkout page.
    private static let paymentConfirmWords: Set<Substring> = [
        "confirm", "submit", "complete", "continue", "order", "finish", "authorize", "proceed", "agree", "accept",
        "send", "go",
        "kinnita", "kinnitan", "esita", "esitan", "jätka", "jätkan", "edasi", "lõpeta", "nõustu", "nõustun", "vormista", "saada",
    ]

    /// Window-title phrases that identify a checkout or payment page (outside mail/messaging apps and code files).
    static let paymentWindowPhrases = [
        "checkout", "check out", "payment", "pay with", "billing", "order summary", "complete purchase",
        "complete your order", "place your order", "stripe checkout", "paypal", "apple pay",
        "maksmine", "makse", "kassa", "tellimuse vormistamine", "tellimuse kinnitamine", "vormista tellimus",
    ]

    private static let paymentWindowMatcher = PhraseMatcher(paymentWindowPhrases)

    /// On-page Accessibility labels that identify a payment/checkout page.
    static let paymentElementPhrases = [
        "card number", "credit card", "debit card", "cvv", "cvc", "security code", "billing address",
        "payment method", "payment details", "order summary", "order total", "grand total", "amount due",
        "total due", "balance due", "place order", "complete purchase", "pay now", "pay with", "checkout",
        "check out", "apple pay", "shop pay",
        "kaardi number", "kaardinumber", "krediitkaart", "deebetkaart", "pangakaart", "turvakood", "makseviis", "maksmisviis", "arveldusaadress",
        "tellimuse kokkuvõte", "kokku tasuda", "tasuda kokku", "vormista tellimus",
    ]

    private static let paymentElementMatcher = PhraseMatcher(paymentElementPhrases)

    /// Labels introducing the total amount to pay (never "subtotal").
    private static let totalCuePhrases = [
        "grand total", "order total", "total due", "amount due", "balance due", "due today", "you pay", "to pay",
        "total", "kokku", "kogusumma", "tasuda",
    ]

    private static let totalCueMatcher = PhraseMatcher(totalCuePhrases)
    private static let subtotalMatcher = PhraseMatcher(["subtotal", "sub total", "vahesumma"])

    private struct PhraseMatcher: Sendable {
        let singleWords: Set<Substring>
        let multiWordByFirst: [Substring: [[Substring]]]

        init(_ phrases: [String]) {
            var singles: Set<Substring> = []
            var multis: [Substring: [[Substring]]] = [:]
            for phrase in phrases {
                let parts = phrase.split(separator: " ")
                if parts.count == 1 {
                    singles.insert(parts[0])
                } else if let first = parts.first {
                    multis[first, default: []].append(parts)
                }
            }
            self.singleWords = singles
            self.multiWordByFirst = multis
        }

        func matches(_ tokens: [Substring]) -> Bool {
            for index in tokens.indices {
                let word = tokens[index]
                if singleWords.contains(word) { return true }
                if let candidates = multiWordByFirst[word] {
                    for phrase in candidates {
                        let end = index + phrase.count
                        guard end <= tokens.count else { continue }
                        var matched = true
                        for offset in 1..<phrase.count {
                            if tokens[index + offset] != phrase[offset] {
                                matched = false
                                break
                            }
                        }
                        if matched { return true }
                    }
                }
            }
            return false
        }
    }

    /// Whether `label` or `target` describes a payment control (Pay, Buy, Place order, Checkout, or a button whose
    /// label carries a currency price and isn't a delete/cancel control).
    public static func isPaymentControl(label: String?, target: String?) -> Bool {
        let hasLabel = label.map { !$0.isEmpty } ?? false
        let hasTarget = target.map { !$0.isEmpty } ?? false
        guard hasLabel || hasTarget else { return false }

        let loweredLabel = hasLabel ? lowercasedIfNeeded(label!) : nil
        let loweredTarget = hasTarget ? lowercasedIfNeeded(target!) : nil

        var alnumTokens: [Substring] = []
        if let l = loweredLabel {
            alnumTokens.append(contentsOf: l.split(whereSeparator: { !$0.isLetter && !$0.isNumber }))
        }
        if let t = loweredTarget {
            alnumTokens.append(contentsOf: t.split(whereSeparator: { !$0.isLetter && !$0.isNumber }))
        }
        if paymentControlMatcher.matches(alnumTokens) { return true }
        if [label, target].contains(where: { EstonianControls.acts(in: $0).contains(where: \.pays) }) { return true }

        let hasPrice = (hasLabel && price(inSingle: label!) != nil)
            || (hasTarget && price(inSingle: target!) != nil)
        if hasPrice {
            if let l = loweredLabel, hasLoweredLetterWord(in: l, matching: nonPaymentControlWords) { return false }
            if let t = loweredTarget, hasLoweredLetterWord(in: t, matching: nonPaymentControlWords) { return false }
            return true
        }
        return false
    }

    /// Pure local non-commerce utility bundle IDs that cannot host web/in-app payment checkout pages.
    /// Explicit payment controls (`isPaymentControl`) and checkout window titles still catch any payment button.
    private static let nonPaymentPageBundleIDs: Set<String> = [
        "com.apple.notes",
        "com.apple.finder",
        "com.apple.calculator",
        "com.apple.textedit",
        "com.apple.preview",
        "com.apple.terminal",
        "com.apple.dt.xcode",
        "com.apple.ical",
        "com.apple.reminders",
        "com.apple.addressbook",
        "com.apple.clock",
        "com.apple.music",
        "com.apple.photos",
        "com.apple.dictionary",
        "com.apple.activitymonitor",
        "com.apple.console",
        "com.apple.stickies",
        "com.apple.fontbook",
        "com.apple.scripteditor2",
        "com.apple.grapher",
        "com.apple.digitalcolormeter",
        "com.apple.quicktimeplayerx",
        "com.apple.voicememos",
        "com.apple.chess",
        "com.apple.freeform",
        "com.apple.iwork.pages",
        "com.apple.iwork.numbers",
        "com.apple.iwork.keynote",
        "com.googlecode.iterm2",
        "com.mitchellh.ghostty",
        "net.kovidgoyal.kitty",
        "org.alacritty",
        "com.github.wez.wezterm",
    ]

    /// Fallback display names (used only when `app.bundleID == nil`) for pure local non-commerce utilities.
    private static let nonPaymentPageNames: Set<String> = [
        "notes", "finder", "calculator", "textedit", "preview", "terminal", "xcode",
        "calendar", "reminders", "contacts", "clock", "music", "photos", "dictionary",
        "activity monitor", "console",
    ]

    /// Whether `app` could reasonably host a payment or checkout page (browsers, Electron/WebView hosts, App Store,
    /// System Settings, unknown apps, or payment/commerce apps). Returns `false` only for pure local non-commerce
    /// utilities (Notes, Finder, Calculator, TextEdit, Preview, Terminal, Xcode, Calendar, Reminders, Contacts, Clock,
    /// Music, Photos, Dictionary, Activity Monitor, Console) so Return/Space/Continue there avoids an 80 ms AX walk.
    public static func canHostPaymentPage(app: AppInfo) -> Bool {
        if SendApps.isBrowser(app.name) { return true }
        if let bundleID = normalizedBundleID(app.bundleID) {
            if nonPaymentPageBundleIDs.contains(bundleID) { return false }
            for base in nonPaymentPageBundleIDs where matchesBundleOrHelper(bundleID, base: base) {
                return false
            }
            return true
        }
        let cleanName = app.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !cleanName.isEmpty else { return true }
        return !nonPaymentPageNames.contains(cleanName)
    }

    /// Whether the current window and visible elements look like a payment or checkout page.
    /// Mail and messaging apps are excluded so an email titled "Payment" isn't mistaken for a checkout page;
    /// an explicit payment button inside them is still caught by `isPaymentControl`.
    public static func isPaymentPage(window: String?, elements: [UIElement] = [], app: String? = nil) -> Bool {
        if SendApps.matches(app) { return false }
        if let window, !window.isEmpty {
            let candidateWindow: String
            if window.utf8.contains(0x2E) {
                candidateWindow = window.split(whereSeparator: \.isWhitespace)
                    .filter { !SendApps.isFileName($0) }
                    .joined(separator: " ")
            } else {
                candidateWindow = window
            }
            if !candidateWindow.isEmpty {
                let lowered = lowercasedIfNeeded(candidateWindow)
                let tokens = lowered.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
                if paymentWindowMatcher.matches(tokens) { return true }
            }
        }
        var sawTotalCue = false
        var sawPrice = false
        for element in elements where !element.isSecure {
            guard let label = element.label, !label.isEmpty else { continue }
            let lowered = lowercasedIfNeeded(label)
            let tokens = lowered.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            if paymentElementMatcher.matches(tokens) { return true }
            if !sawTotalCue, isTotalCue(tokens: tokens) { sawTotalCue = true }
            if !sawPrice, price(inSingle: label) != nil { sawPrice = true }
            if sawTotalCue && sawPrice { return true }
        }
        return false
    }

    /// Whether `step` (with grounded `label`) on a payment page could confirm or submit the payment (as opposed to
    /// typing into a field, scrolling, or clicking Remove/Cancel/Back).
    public static func mayConfirmPayment(step: Step, label: String?, flagged: Bool = false) -> Bool {
        mayConfirmPaymentCore(step: step, label: label, flagged: flagged, checkPaymentControl: true)
    }

    private static func mayConfirmPaymentCore(step: Step, label: String?, flagged: Bool,
                                              checkPaymentControl: Bool) -> Bool {
        if checkPaymentControl, isPaymentControl(label: label, target: step.target) { return true }
        switch step.kind {
        case .key:
            guard let chord = step.keys.flatMap(KeyChord.init(parsing:)) else { return false }
            return confirmKeys.contains(chord.key) && chord.modifiers.isDisjoint(with: commandOrControl)
        case .type:
            return step.text?.contains(where: \.isNewline) == true
        case .click, .doubleClick, .rightClick:
            let loweredLabel = label.flatMap { $0.isEmpty ? nil : lowercasedIfNeeded($0) }
            let loweredTarget = step.target.flatMap { $0.isEmpty ? nil : lowercasedIfNeeded($0) }
            if let l = loweredLabel, hasLoweredLetterWord(in: l, matching: nonPaymentControlWords) { return false }
            if let t = loweredTarget, hasLoweredLetterWord(in: t, matching: nonPaymentControlWords) { return false }
            if step.risky || flagged { return true }
            if let l = loweredLabel, hasLoweredLetterWord(in: l, matching: paymentConfirmWords) { return true }
            if let t = loweredTarget, hasLoweredLetterWord(in: t, matching: paymentConfirmWords) { return true }
            return false
        default:
            return false
        }
    }

    /// Whether `step` is a payment action (either a payment control directly, or a confirming action on a payment page).
    /// Payment actions are always risky and always require an explicit OK (never a countdown).
    public static func isPayment(step: Step, label: String?, window: String?, elements: [UIElement] = [],
                                 app: String? = nil, flagged: Bool = false) -> Bool {
        let isControlStep: Bool
        switch step.kind {
        case .click, .doubleClick, .rightClick, .drag: isControlStep = true
        default: isControlStep = false
        }
        if isControlStep, isPaymentControl(label: label, target: step.target) {
            return true
        }
        guard isPaymentPage(window: window, elements: elements, app: app) else { return false }
        return mayConfirmPaymentCore(step: step, label: label, flagged: flagged, checkPaymentControl: !isControlStep)
    }

    /// Whether `label` introduces a payment total ("Total", "Order total", "Amount due") and NOT a subtotal.
    static func isTotalCue(_ label: String) -> Bool {
        let lowered = lowercasedIfNeeded(label)
        let tokens = lowered.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
        return isTotalCue(tokens: tokens)
    }

    private static func isTotalCue(tokens: [Substring]) -> Bool {
        if subtotalMatcher.matches(tokens) { return false }
        return totalCueMatcher.matches(tokens)
    }

    /// Extracts the visible payment total from the control label, step target, visible page elements, step text or
    /// window title. Prefers an amount on the button itself, then a "Total" row/element on the page (ignoring
    /// "Subtotal"), then step text or window title.
    public static func paymentTotal(target: String?, label: String?, text: String? = nil, window: String? = nil,
                                    elements: [UIElement] = []) -> String? {
        if let label, let direct = price(inSingle: label) { return direct }
        if let target, let direct = price(inSingle: target) { return direct }
        let safe = elements.contains(where: \.isSecure) ? elements.filter { !$0.isSecure } : elements
        // Prefer the last Total-labelled element that carries its own price (Grand Total comes after line items).
        for element in safe.reversed() {
            guard let elLabel = element.label, let amount = price(inSingle: elLabel), isTotalCue(elLabel) else {
                continue
            }
            return amount
        }
        // Next, a Total label paired with a price on the same horizontal row or immediately following it.
        for index in safe.indices.reversed() {
            let element = safe[index]
            guard let elLabel = element.label, isTotalCue(elLabel) else { continue }
            if element.frame.height > 0 {
                var bestDx: CGFloat = .greatestFiniteMagnitude
                var bestAmount: String?
                for (otherIndex, other) in safe.enumerated() {
                    guard otherIndex != index, other.frame.height > 0, let otherLabel = other.label else { continue }
                    let tolerance = max(element.frame.height, other.frame.height, 24)
                    guard abs(other.frame.midY - element.frame.midY) <= tolerance,
                          other.frame.minX >= element.frame.minX - 4 else { continue }
                    let dx = other.frame.minX - element.frame.minX
                    guard bestAmount == nil || dx < bestDx else { continue }
                    if let amount = price(inSingle: otherLabel) {
                        bestDx = dx
                        bestAmount = amount
                    }
                }
                if let bestAmount { return bestAmount }
            }
            for offset in 1...2 where index + offset < safe.count {
                let neighbor = safe[index + offset]
                guard let neighborLabel = neighbor.label else { continue }
                if let amount = price(inSingle: neighborLabel) { return amount }
                if isTotalCue(neighborLabel) { break }
            }
        }
        if let text, let fromText = price(inSingle: text) { return fromText }
        if let window, let fromWindow = price(inSingle: window) { return fromWindow }
        // Fallback: a payment button on the page that shows the amount (e.g. pressing Return on a Stripe page).
        for element in safe {
            guard let elLabel = element.label, let amount = price(inSingle: elLabel) else { continue }
            let lowered = lowercasedIfNeeded(elLabel)
            let alnumTokens = lowered.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            if paymentControlMatcher.matches(alnumTokens)
                || !hasLoweredLetterWord(in: lowered, matching: nonPaymentControlWords) {
                return amount
            }
        }
        return nil
    }

    // MARK: Recipients

    private static let recipientFieldWords: Set<Substring> = ["to", "recipient", "recipients"]
    private static let recipientQuoteTrimChars = CharacterSet(charactersIn: "\"' ")

    /// Whether a typing step's `target` names a recipient field ("the To field", "Recipients").
    public static func isRecipientFieldTarget(_ target: String?) -> Bool {
        hasLetterWord(in: target, matching: recipientFieldWords)
    }

    /// Individual normalized recipients parsed from a `To` / `Recipients` string.
    /// Splits on commas/semicolons outside quotes and angle brackets. When an entry includes `<address>`, extracts the
    /// lowercased address inside `<...>` so display-name spoofing cannot match a known recipient.
    public static func recipients(in raw: String) -> [String] {
        var results: [String] = []
        var partStart = raw.startIndex
        var inQuotes = false
        var angleDepth = 0
        var i = raw.startIndex
        let end = raw.endIndex

        func emitPart(_ slice: Substring) {
            let trimmed = slice.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            if let open = trimmed.lastIndex(of: "<"), let close = trimmed[open...].firstIndex(of: ">"),
               open < close {
                let inside = trimmed[trimmed.index(after: open)..<close]
                    .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if !inside.isEmpty {
                    results.append(inside)
                    return
                }
            }
            let unquoted = trimmed.trimmingCharacters(in: recipientQuoteTrimChars)
            let collapsed = unquoted.split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased()
            if !collapsed.isEmpty {
                results.append(collapsed)
            }
        }

        while i < end {
            let ch = raw[i]
            if ch == "\"" {
                inQuotes.toggle()
            } else if !inQuotes, ch == "<" {
                angleDepth += 1
            } else if !inQuotes, ch == ">", angleDepth > 0 {
                angleDepth -= 1
            } else if !inQuotes, angleDepth == 0, ch == "," || ch == ";" || ch.isNewline {
                if partStart < i {
                    emitPart(raw[partStart..<i])
                }
                partStart = raw.index(after: i)
            }
            i = raw.index(after: i)
        }
        if partStart < end {
            emitPart(raw[partStart..<end])
        }
        return results
    }

    /// Normalized recipient set from a list of known recipient strings.
    public static func normalizedRecipients(_ list: some Sequence<String>) -> Set<String> {
        var result: Set<String> = []
        for entry in list {
            for r in recipients(in: entry) {
                result.insert(r)
            }
        }
        return result
    }

    /// Whether sending to `screenRecipient` (read from the app's real recipient field) or `typedRecipient` (typed by
    /// the plan into a recipient field) involves any recipient not yet in `known`.
    /// - If `screenRecipient` is present: returns true if any parsed recipient is not in `known` (or if parsing fails).
    /// - If `screenRecipient` is absent but `typedRecipient` is present: returns true, because the app may have
    ///   autocompleted what was typed to someone unverified.
    /// - If neither is present: returns false (no recipient field detected).
    public static func isNewRecipient(screenRecipient: String?, typedRecipient: String?, known: Set<String>) -> Bool {
        if let screen = screenRecipient?.trimmingCharacters(in: .whitespacesAndNewlines), !screen.isEmpty {
            let parsed = recipients(in: screen)
            guard !parsed.isEmpty else { return true }
            return parsed.contains { !known.contains($0) }
        }
        if let typed = typedRecipient?.trimmingCharacters(in: .whitespacesAndNewlines), !typed.isEmpty {
            return true
        }
        return false
    }

    /// Whether `field` is strictly an Apple Mail (`com.apple.mail`) multi-line compose body where typed line breaks
    /// insert paragraphs rather than sending the message.
    ///
    /// Fail-closed:
    /// - The frontmost `app` must have normalized bundle ID `com.apple.mail` (exact match only; helpers and browsers
    ///   never qualify), and `app.ownerBundleID` when present must match.
    /// - `field` must be present, enabled, not secure, have role `AXWebArea` or `AXTextArea`, not have a search or
    ///   secure subrole, and not carry a header/search label (To, Cc, Bcc, Subject, From, Reply-To, Search).
    /// - Every owner (`field.ownerBundleID`, `focusOwner`, and every entry in `owners`) must be known (non-nil) and
    ///   normalize to `com.apple.mail`. Any unknown or mixed owner fails closed.
    public static func isAppleMailComposeBody(app: AppInfo?, field: UIElement?, focusOwner: String?,
                                              owners: [String?] = []) -> Bool {
        guard let field, field.isEnabled, !field.isSecure,
              mailComposeBodyRoles.contains(field.role),
              field.subrole != "AXSearchField", field.subrole != "AXSecureTextField",
              !isNonBodyFieldLabel(field.label) else { return false }
        return isAppleMailContext(app: app, fieldOwner: field.ownerBundleID, focusOwner: focusOwner, owners: owners)
    }

    /// Whether `field` is a verified webmail multi-line compose body (e.g. Gmail's Message Body in a browser tab) where
    /// typed line breaks insert paragraphs rather than sending the email.
    ///
    /// Fail-closed:
    /// - `app` must be a known browser with a non-empty bundle ID (and matching `ownerBundleID` when present).
    /// - `windowTitle` must match a mail webmail provider and must NOT match any messaging/chat provider.
    /// - `field` must be enabled, non-secure, inside a web area (`inWebArea`), have role `AXWebArea` or `AXTextArea`,
    ///   not have a search/secure subrole, not carry a header/search label, and carry an explicit compose body label.
    /// - Every owner (`field.ownerBundleID`, `focusOwner`, and every entry in `owners`) must be non-nil and belong to
    ///   the browser (or Safari's WebKit helper when the browser is Safari).
    public static func isWebmailComposeBody(app: AppInfo?, windowTitle: String?, field: UIElement?,
                                            focusOwner: String?, owners: [String?] = []) -> Bool {
        guard let field, field.isEnabled, !field.isSecure, field.inWebArea,
              mailComposeBodyRoles.contains(field.role),
              field.subrole != "AXSearchField", field.subrole != "AXSecureTextField",
              let label = field.label, !label.isEmpty else { return false }
        let lowered = lowercasedIfNeeded(label)
        let words = lowered.split(whereSeparator: { !$0.isLetter })
        guard !isNonBodyFieldWords(words), isWebmailBodyWords(words) else { return false }
        return isVerifiedWebmailContext(app: app, windowTitle: windowTitle, fieldOwner: field.ownerBundleID,
                                        focusOwner: focusOwner, owners: owners)
    }

    /// Whether `field` is either an Apple Mail or a verified webmail multi-line compose body.
    public static func isMailComposeBody(app: AppInfo?, windowTitle: String?, field: UIElement?,
                                         focusOwner: String?, owners: [String?] = []) -> Bool {
        guard let field, field.isEnabled, !field.isSecure,
              mailComposeBodyRoles.contains(field.role),
              field.subrole != "AXSearchField", field.subrole != "AXSecureTextField" else { return false }
        let words: [Substring]
        if let label = field.label, !label.isEmpty {
            let lowered = lowercasedIfNeeded(label)
            words = lowered.split(whereSeparator: { !$0.isLetter })
            if isNonBodyFieldWords(words) { return false }
        } else {
            words = []
        }
        if isAppleMailContext(app: app, fieldOwner: field.ownerBundleID, focusOwner: focusOwner, owners: owners) {
            return true
        }
        guard field.inWebArea, !words.isEmpty, isWebmailBodyWords(words) else { return false }
        return isVerifiedWebmailContext(app: app, windowTitle: windowTitle, fieldOwner: field.ownerBundleID,
                                        focusOwner: focusOwner, owners: owners)
    }

    /// Whether a plain `Return` press (with NO modifiers — never `cmd+return`, `cmd+shift+d`, `shift+return`, etc.) in
    /// `field` only confirms a compose header chip (To, Cc, Bcc, Subject, Recipients) or inserts a newline in a compose
    /// body rather than sending the email.
    ///
    /// Fail-closed: only Apple Mail (`com.apple.mail`) and verified mail-only webmail browser tabs qualify; chat apps,
    /// non-mail browser tabs, unknown/mixed owners, buttons, search bars and non-header/non-body fields return `false`.
    public static func isMailComposeReturnField(app: AppInfo?, windowTitle: String?, field: UIElement?,
                                                focusOwner: String?, owners: [String?] = []) -> Bool {
        guard let field, field.isEnabled, !field.isSecure,
              field.subrole != "AXSearchField", field.subrole != "AXSecureTextField" else { return false }
        let isBodyRole = mailComposeBodyRoles.contains(field.role)
        let isHeaderRole = mailComposeHeaderRoles.contains(field.role)
        guard isBodyRole || isHeaderRole else { return false }

        let words: [Substring]
        if let label = field.label, !label.isEmpty {
            let lowered = lowercasedIfNeeded(label)
            words = lowered.split(whereSeparator: { !$0.isLetter })
        } else {
            words = []
        }

        let qualifiesAppleMailBody = isBodyRole && (words.isEmpty || !isNonBodyFieldWords(words))
        let qualifiesWebmailBody = qualifiesAppleMailBody && field.inWebArea && !words.isEmpty && isWebmailBodyWords(words)
        let qualifiesHeader = isHeaderRole && !words.isEmpty && isMailComposeHeaderWords(words)

        guard qualifiesAppleMailBody || qualifiesWebmailBody || qualifiesHeader else { return false }

        if (qualifiesAppleMailBody || qualifiesHeader),
           isAppleMailContext(app: app, fieldOwner: field.ownerBundleID, focusOwner: focusOwner, owners: owners) {
            return true
        }
        guard field.inWebArea, (qualifiesWebmailBody || qualifiesHeader) else { return false }
        return isVerifiedWebmailContext(app: app, windowTitle: windowTitle, fieldOwner: field.ownerBundleID,
                                        focusOwner: focusOwner, owners: owners)
    }

    // MARK: Sensitive data (G20)

    /// Local, deterministic scan for sensitive data (cards, IBANs, API keys/tokens, private keys, passwords, IDs).
    public static func sensitiveData(in text: String) -> [SensitiveDataScanner.Match] {
        SensitiveDataScanner.scan(text)
    }

    /// Words for a control that transmits or shares content outside the app.
    static let sendControlWords = ["send", "post", "publish", "tweet", "submit", "share", "reply all", "transfer"]

    /// Whether a control described by `label` (as read) or `target` (as planned, ahead of landmarks and not negated)
    /// sends, posts, submits, shares or transfers content.
    public static func sendsContent(label: String?, target: String?) -> Bool {
        if EstonianControls.acts(in: label).contains(where: \.sendsContent) { return true }
        if let label, RiskWords.names(label, anyOf: sendControlWords) {
            if !Grounding.negated(Grounding.words(label)) { return true }
        }
        if let target {
            let head = Grounding.head(of: target)
            if EstonianControls.acts(in: head).contains(where: \.sendsContent) { return true }
            if RiskWords.names(head, anyOf: sendControlWords) && !Grounding.negated(Grounding.words(head)) {
                return true
            }
        }
        return false
    }

    // MARK: Fast string helpers

    @inline(__always)
    private static func isASCIIWhitespaceOrNewline(_ b: UInt8) -> Bool {
        b == 0x20 || (b >= 0x09 && b <= 0x0D)
    }

    /// Returns `text` unchanged when already lowercase ASCII (zero allocations); otherwise returns `text.lowercased()`.
    @inline(__always)
    private static func lowercasedIfNeeded(_ text: String) -> String {
        for b in text.utf8 {
            if (b >= 0x41 && b <= 0x5A) || b >= 0x80 {
                return text.lowercased()
            }
        }
        return text
    }

    /// Zero-allocation exact match of `word.lowercased() == target` where `target` is lowercase ASCII.
    @inline(__always)
    private static func asciiEqualsIgnoreCase(_ word: String, _ target: StaticString) -> Bool {
        let w = word.utf8
        let len = target.utf8CodeUnitCount
        guard w.count == len else { return false }
        var wi = w.startIndex
        var ti = 0
        while ti < len {
            let wb = w[wi]
            let lower = (wb >= 0x41 && wb <= 0x5A) ? (wb | 0x20) : wb
            if lower != target.utf8Start[ti] { return false }
            w.formIndex(after: &wi)
            ti += 1
        }
        return true
    }

    /// Zero-allocation check of `word.lowercased().hasPrefix(prefix)` where `prefix` is lowercase ASCII.
    @inline(__always)
    private static func asciiHasPrefixIgnoreCase(_ word: String, _ prefix: StaticString) -> Bool {
        let w = word.utf8
        let len = prefix.utf8CodeUnitCount
        guard w.count >= len else { return false }
        var wi = w.startIndex
        var pi = 0
        while pi < len {
            let wb = w[wi]
            let lower = (wb >= 0x41 && wb <= 0x5A) ? (wb | 0x20) : wb
            if lower != prefix.utf8Start[pi] { return false }
            w.formIndex(after: &wi)
            pi += 1
        }
        return true
    }

    /// Zero-allocation check of `text.lowercased().contains(needle)` where `needle` is lowercase ASCII.
    private static func asciiContainsIgnoreCase(_ text: String, _ needle: StaticString) -> Bool {
        let nLen = needle.utf8CodeUnitCount
        let utf8 = text.utf8
        guard utf8.count >= nLen else { return false }
        let firstNeedle = needle.utf8Start[0]
        var start = utf8.startIndex
        let end = utf8.endIndex
        while start < end {
            let b = utf8[start]
            let lb = (b >= 0x41 && b <= 0x5A) ? (b | 0x20) : b
            if lb == firstNeedle {
                var wi = utf8.index(after: start)
                var ni = 1
                while ni < nLen && wi < end {
                    let cb = utf8[wi]
                    let lcb = (cb >= 0x41 && cb <= 0x5A) ? (cb | 0x20) : cb
                    if lcb != needle.utf8Start[ni] { break }
                    utf8.formIndex(after: &wi)
                    ni += 1
                }
                if ni == nLen { return true }
            }
            utf8.formIndex(after: &start)
        }
        return false
    }

    private static func hasLetterWord(in text: String?, matching set: Set<Substring>) -> Bool {
        guard let text, !text.isEmpty else { return false }
        return hasLoweredLetterWord(in: lowercasedIfNeeded(text), matching: set)
    }

    private static func hasLoweredLetterWord(in lowered: String, matching set: Set<Substring>) -> Bool {
        var i = lowered.startIndex
        let end = lowered.endIndex
        while i < end {
            if !lowered[i].isLetter {
                i = lowered.index(after: i)
                continue
            }
            let wordStart = i
            i = lowered.index(after: i)
            while i < end && lowered[i].isLetter {
                i = lowered.index(after: i)
            }
            if set.contains(lowered[wordStart..<i]) { return true }
        }
        return false
    }

    private static func hasLetterWordWithPrefix(in text: String?, prefixes: [String]) -> Bool {
        guard let text, !text.isEmpty else { return false }
        let lowered = lowercasedIfNeeded(text)
        var i = lowered.startIndex
        let end = lowered.endIndex
        while i < end {
            if !lowered[i].isLetter {
                i = lowered.index(after: i)
                continue
            }
            let wordStart = i
            i = lowered.index(after: i)
            while i < end && lowered[i].isLetter {
                i = lowered.index(after: i)
            }
            let word = lowered[wordStart..<i]
            for prefix in prefixes {
                if word.hasPrefix(prefix) { return true }
            }
        }
        return false
    }
}

/// Typing for apps that can't take input at full speed (G29).
enum TypingPace {
    /// The gap between characters typed slowly.
    static let slowGap: Duration = .milliseconds(20)

    /// Roles whose value is the text typed into them.
    static let fieldRoles: Set<String> = ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"]

    /// Whether the app with `bundleID` is on the user's slow-typing list (a helper inside it counts as that app).
    static func isSlow(_ bundleID: String?, list: [String]) -> Bool {
        guard let bundleID else { return false }
        return list.contains { AppClass.isBundleID(bundleID, within: $0) }
    }
}
