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

    /// Key chords that delete or send, by the bundle ID of the app in front (`anyApp`: everywhere).
    static let riskyChords: [String: [String]] = [
        anyApp: [
            "cmd+option+delete",        // Finder: Delete Immediately
            "cmd+shift+option+delete",  // Finder: Empty Trash without asking
            "cmd+return",               // Sends in Outlook, Gmail, Slack and most web composers
        ],
        "com.apple.finder": ["cmd+delete", "cmd+shift+delete"],  // Move to Trash, Empty Trash
        "com.apple.mail": ["cmd+shift+d", "cmd+delete"],         // Send, Delete
        "com.microsoft.Outlook": ["cmd+delete"],
        "com.apple.Photos": ["cmd+delete"],
    ]

    private static let parsedChords: [String: [KeyChord]] = riskyChords.mapValues { $0.compactMap(KeyChord.init(parsing:)) }

    /// Key chords that send a message or email, by app (`anyApp`: everywhere).
    static let sendChords: [String: [String]] = [
        anyApp: ["cmd+return"],
        "com.apple.mail": ["cmd+shift+d"],
    ]

    private static let parsedSendChords: [String: [KeyChord]] = sendChords.mapValues { $0.compactMap(KeyChord.init(parsing:)) }

    /// Whether `chord` deletes or sends in the app with `bundleID` (a helper inside it counts as that app).
    public static func isRisky(_ chord: KeyChord, app bundleID: String?) -> Bool {
        if parsedChords[anyApp]?.contains(chord) == true { return true }
        guard let bundleID else { return false }
        return parsedChords.contains { app, chords in
            app != anyApp && (bundleID == app || bundleID.hasPrefix(app + ".")) && chords.contains(chord)
        }
    }

    /// Whether `chord` is a send shortcut in the app with `bundleID` (a helper inside it counts as that app).
    public static func isSend(_ chord: KeyChord, app bundleID: String?) -> Bool {
        isSendChord(chord, app: bundleID)
    }

    /// Whether `chord` sends a message or email in `bundleID` (a helper inside it counts as that app).
    public static func isSendChord(_ chord: KeyChord, app bundleID: String?) -> Bool {
        if parsedSendChords[anyApp]?.contains(chord) == true { return true }
        guard let bundleID else { return false }
        return parsedSendChords.contains { app, chords in
            app != anyApp && (bundleID == app || bundleID.hasPrefix(app + ".")) && chords.contains(chord)
        }
    }

    /// Delete or Forward Delete, alone or with modifiers: what deletes the selection.
    public static func deletes(_ chord: KeyChord) -> Bool {
        chord.key == "delete" || chord.key == "forwarddelete"
    }

    public static func isSelectAll(_ chord: KeyChord) -> Bool {
        chord == KeyChord(modifiers: [.command], key: "a")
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

    /// Whether a control described by `label` or `target` deletes what is selected ("Move to Trash", "Delete").
    public static func deletesSelection(label: String?, target: String?) -> Bool {
        let words = [label, target].compactMap { $0?.lowercased() }.joined(separator: " ")
            .split(whereSeparator: { !$0.isLetter }).map(String.init)
        return words.contains { ["delete", "trash", "remove", "erase"].contains($0) }
    }

    // MARK: Refusals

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
        text.replacing(#/\$\(\s*(?:which|command\s+-[vV]|type\s+-p|whence)\s+([^\s()`]+)\s*\)/#) { String($0.output.1) }
            .replacing(#/`\s*(?:which|command\s+-[vV]|type\s+-p|whence)\s+([^\s()`]+)\s*`/#) { String($0.output.1) }
    }

    /// `word` as the shell reads it, quotes and escapes gone: `\rm`, `'rm'` and `"rm"` all run rm.
    static func unquoted(_ word: String) -> String {
        word.filter { !"'\"\\".contains($0) }
    }

    /// Commands that delete the files they are given: run by `xargs` or `find -exec`, on many at once.
    static let deleters: Set<String> = ["rm", "shred", "srm", "unlink"]

    /// The name `word` runs: `/bin/rm` is rm.
    static func commandName(_ word: String) -> String {
        (word as NSString).lastPathComponent.lowercased()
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
        argument.hasPrefix("-") && !argument.hasPrefix("--") && argument.dropFirst().contains("c")
    }

    /// Where the script of AppleScript's `do shell script "…"` begins in `words` (Script Editor, `osascript -e`), or nil.
    static func shellScriptStart(in words: ArraySlice<String>) -> Int? {
        let lowered = words.map { $0.lowercased() }
        guard lowered.count > 3 else { return nil }
        for index in 0..<(lowered.count - 3) where lowered[index..<(index + 3)] == ["do", "shell", "script"] {
            return words.startIndex + index + 3
        }
        return nil
    }

    /// The commands in `text`: what follows the start of a line or a shell separator (; & | ( ) { } `), as words.
    static func commands(in text: String) -> [[String]] {
        var lines = ""
        for character in text {
            lines.append(character.isNewline || ";&|(){}`".contains(character) ? "\n" : character)
        }
        return lines.split(whereSeparator: \.isNewline)
            .map { $0.split(whereSeparator: \.isWhitespace).map(String.init) }
            .filter { !$0.isEmpty }
    }

    /// What `words` (one command) would do that Superdive won't, or nil.
    static func destructive(_ words: [String]) -> String? {
        var rest = words.map(unquoted)[...]
        // AppleScript's `do shell script "…"` runs what it quotes; `with administrator privileges`, as an administrator.
        if let start = shellScriptStart(in: rest) {
            let script = Array(rest[start...])
            let lowered = Set(script.map { $0.lowercased() })
            if lowered.contains("administrator"), lowered.contains("privileges") { return "run commands as an administrator" }
            if let what = destructive(script) { return what }
        }
        var fromXargs = false
        var takesOptions = false
        // `sudo`'s own words come first, so it is found before what it runs: `env FOO=1 xargs rm -rf` is `rm -rf`, and
        // `nice -n 10 rm -rf` is too.
        while let first = rest.first {
            if wrappers.contains(first) || (first.contains("=") && !first.hasPrefix("-")) {
                if first == "xargs" { fromXargs = true }
                if wrappers.contains(first) { takesOptions = optionWrappers.contains(first) }
            } else if !(takesOptions && (first.hasPrefix("-") || first.first?.isNumber == true)) {
                break
            }
            rest = rest.dropFirst()
        }
        guard let first = rest.first else { return nil }
        let name = commandName(first)
        let arguments = Array(rest.dropFirst())
        // `xargs rm` deletes every file in its input, whatever flags come between.
        if fromXargs, rest.contains(where: { deleters.contains(commandName($0)) }) {
            return "delete folders or many files at once"
        }
        // `bash -c 'rm -rf ~'` runs what follows -c.
        if shells.contains(name), let flag = arguments.firstIndex(where: isCommandFlag) {
            return destructive(Array(arguments[(flag + 1)...]))
        }
        switch name {
        case "sudo", "doas":
            return "run commands as an administrator"
        // "su" and "shred" are words too ("Su pedido ha sido enviado", "Shred the old statements"): only shell-shaped.
        case "su" where switchesUser(arguments):
            return "run commands as an administrator"
        case "shred" where namesFiles(arguments), "srm" where namesFiles(arguments):
            return "shred files"
        case "rm" where arguments.contains(where: isRecursiveFlag) || arguments.contains(where: { $0.contains("*") }):
            return "delete folders or many files at once"
        case "find" where findDeletes(arguments):
            return "delete folders or many files at once"
        case "diskutil" where isDiskWipe(arguments):
            return "erase, format or repartition a disk"
        case "dd" where arguments.contains { $0.lowercased().hasPrefix("of=/dev/") }:
            return "overwrite a disk"
        case _ where name.hasPrefix("mkfs") || name == "newfs" || name.hasPrefix("newfs_"):
            return "format a disk"
        default:
            return nil
        }
    }

    /// `find … -delete`, or `-exec rm` (and `-execdir`, `-ok`, `-okdir`) on what it finds.
    static func findDeletes(_ arguments: [String]) -> Bool {
        if arguments.contains("-delete") { return true }
        return zip(arguments, arguments.dropFirst()).contains { option, command in
            ["-exec", "-execdir", "-ok", "-okdir"].contains(option) && deleters.contains(commandName(command))
        }
    }

    /// `su` as a command rather than the word or the name: alone, with a command to run (`-c`), or with options and at
    /// most one user name (`su -`, `su -l admin`, `su root`). "Su Lin will join at 5" and "Su - see you at 5" aren't.
    static func switchesUser(_ arguments: [String]) -> Bool {
        if arguments.contains(where: { isCommandFlag($0) || $0.hasPrefix("--command") }) { return true }
        let operands = arguments.filter { !$0.hasPrefix("-") }
        guard let user = operands.first else { return true }
        return operands.count == 1 && user.wholeMatch(of: #/[a-z_][a-z0-9._-]*/#) != nil
    }

    /// Whether `arguments` name files as a shell would: an option, or a path, a wildcard, a variable or a file name
    /// with an extension. "Shred the old bank statements." names none.
    static func namesFiles(_ arguments: [String]) -> Bool {
        arguments.contains { argument in
            argument.hasPrefix("-") || argument.hasPrefix("~") || argument.contains(where: { "/*?$".contains($0) })
                || argument.firstMatch(of: #/.\.[A-Za-z0-9]{1,8}$/#) != nil
        }
    }

    /// `-r`, `-R`, `-rf`, `-fR` … or `--recursive`.
    static func isRecursiveFlag(_ argument: String) -> Bool {
        if argument == "--recursive" { return true }
        guard argument.hasPrefix("-"), !argument.hasPrefix("--") else { return false }
        return argument.dropFirst().contains { $0 == "r" || $0 == "R" }
    }

    /// `diskutil eraseDisk …`, `zeroDisk`, `partitionDisk`, `apfs deleteContainer` and the like.
    static func isDiskWipe(_ arguments: [String]) -> Bool {
        guard var verb = arguments.first?.lowercased() else { return false }
        if ["apfs", "cs", "ar", "appleraid", "corestorage"].contains(verb) {
            guard arguments.count > 1 else { return false }
            verb = arguments[1].lowercased()
            return verb.hasPrefix("erase") || verb.hasPrefix("delete")
        }
        return verb.hasPrefix("erase") || verb.hasPrefix("zero") || verb.hasPrefix("random")
            || ["secureerase", "partitiondisk", "splitpartition", "mergepartitions", "reformat"].contains(verb)
    }

    public static let diskUtility = "com.apple.DiskUtility"

    static let diskWipeMessage =
        "Superdive won't erase, partition or restore a disk. Do it yourself in Disk Utility if you're sure."
    static let diskUtilityConfirmMessage =
        "Superdive won't press Return or Space in Disk Utility, where they can confirm erasing a disk. Do it yourself if you're sure."

    /// Why Superdive won't click a control in Disk Utility named by `label` (as read) or `target` (as planned), or nil.
    /// `apps` are the bundle IDs of the app in front and of what the click lands on.
    public static func refusal(control label: String?, target: String?, apps: [String?]) -> String? {
        guard apps.contains(where: { $0 == diskUtility }) else { return nil }
        let words = [label, target].compactMap { $0?.lowercased() }.joined(separator: " ")
            .split(whereSeparator: { !$0.isLetter }).map(String.init)
        guard words.contains(where: { word in ["erase", "partition", "restore"].contains { word.hasPrefix($0) } }) else {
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
        if confirmKeys.contains(chord.key), chord.modifiers.isDisjoint(with: [.command, .control]) {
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

    /// Whether any of `bundleIDs` (the app in front, what a step acts on, where keys go) is a macOS prompt.
    public static func isSystemPrompt(_ bundleIDs: [String?]) -> Bool {
        bundleIDs.contains { candidate in
            guard let candidate else { return false }
            return promptOwners.contains { candidate == $0 || candidate.hasPrefix($0 + ".") }
        }
    }

    /// Names of macOS system prompt processes that must never be launched or targeted directly.
    static let promptNames: Set<String> = [
        "securityagent", "usernotificationcenter", "coreautha", "localauthentication",
        "localauthenticationuiagent", "authorizationpromptservice", "universalaccessauthwarn",
        "corelocationagent", "coreservicesuiagent",
    ]

    /// Whether an app name or bundle ID refers to a macOS password or permission prompt process.
    public static func isSystemPromptName(_ appName: String) -> Bool {
        if isSystemPrompt([appName]) { return true }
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
        guard let focus, let owner = focus.ownerBundleID ?? fallbackOwner, editors.contains(owner) else { return false }
        return focus.label?.lowercased().contains("terminal") ?? false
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

    /// Webmail provider names matched as whole words/phrases in browser window titles.
    static let webmailWindowPhrases: [String] = Array(Set(SendApps.mail + [
        "fastmail", "proton mail", "protonmail", "yahoo mail", "icloud mail", "hey mail", "webmail",
    ]))

    /// Messaging/chat provider names that disqualify a browser tab from being treated as mail-only webmail (even when
    /// hosted inside a mail site, such as "Google Chat - Gmail").
    static let webmailExcludedMessagingPhrases: [String] = Array(Set(SendApps.messaging + [
        "google chat", "messenger", "hangouts", "wechat",
    ]))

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

    /// Normalizes a bundle identifier for exact comparison: trims whitespace/newlines and lowercases.
    static func normalizedBundleID(_ bundleID: String?) -> String? {
        guard let trimmed = bundleID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !trimmed.isEmpty else { return nil }
        return trimmed
    }

    /// Whether `owner` is non-nil and belongs to the browser with normalized bundle ID `browserID` (exact match,
    /// `<browserID>.*` helper, or Safari's WebKit helper `com.apple.webkit` / `com.apple.webkit.*`).
    static func belongsToBrowser(_ owner: String?, browserID: String) -> Bool {
        guard let normalized = normalizedBundleID(owner) else { return false }
        if normalized == browserID || normalized.hasPrefix(browserID + ".") { return true }
        if (browserID == "com.apple.safari" || browserID == "com.apple.safaritechnologypreview"),
           normalized == "com.apple.webkit" || normalized.hasPrefix("com.apple.webkit.") {
            return true
        }
        return false
    }

    /// Whether `windowTitle` names a verified mail-only webmail tab and does NOT match any messaging/chat provider.
    static func isWebmailWindowTitle(_ windowTitle: String?) -> Bool {
        guard let windowTitle else { return false }
        let trimmed = windowTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if phrase(trimmed, containsAny: webmailExcludedMessagingPhrases) { return false }
        let nonFileWords = trimmed.split(whereSeparator: \.isWhitespace)
            .filter { !SendApps.isFileName($0) }
            .joined(separator: " ")
        guard !nonFileWords.isEmpty else { return false }
        return phrase(nonFileWords, containsAny: webmailWindowPhrases)
    }

    /// Whether `label` names a single-line header or search field (To, Cc, Bcc, Subject, From, Reply-To, Search).
    static func isNonBodyFieldLabel(_ label: String?) -> Bool {
        guard let label else { return false }
        let words = label.lowercased().split(whereSeparator: { !$0.isLetter }).map(String.init)
        guard !words.isEmpty else { return false }
        if nonBodyFieldLabels.contains(words.joined(separator: " ")) { return true }
        if let first = words.first, ["search", "find"].contains(first) { return true }
        if words.count == 2, let first = words.first, let second = words.last,
           ["to", "cc", "bcc", "subject", "from", "recipient", "recipients"].contains(first),
           ["field", "address", "addresses", "recipient", "recipients"].contains(second) {
            return true
        }
        return false
    }

    /// Whether `label` explicitly names a webmail compose body field (never nil, arbitrary web inputs or chat boxes).
    static func isWebmailBodyLabel(_ label: String?) -> Bool {
        guard let label else { return false }
        let words = label.lowercased().split(whereSeparator: { !$0.isLetter }).map(String.init)
        guard !words.isEmpty else { return false }
        if words.contains(where: webmailBodyDisallowedWords.contains) { return false }
        let joined = words.joined(separator: " ")
        if webmailBodyLabels.contains(joined) { return true }
        return webmailBodyPrefixes.contains { joined.hasPrefix($0) }
    }

    /// Whether `label` explicitly names an email compose header field (To, Cc, Bcc, Subject, Recipients), excluding
    /// search, find, from, send and submit controls.
    static func isMailComposeHeaderLabel(_ label: String?) -> Bool {
        guard let label else { return false }
        let words = label.lowercased().split(whereSeparator: { !$0.isLetter }).map(String.init)
        guard !words.isEmpty else { return false }
        if words.contains(where: mailComposeHeaderDisallowedWords.contains) { return false }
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
                  normalizedOwner == browserID || normalizedOwner.hasPrefix(browserID + ".") else { return false }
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

    /// The first currency amount in `texts`, e.g. `"€24.90"`, `"$120"`, `"$1,299.99"`, `"24.90 EUR"`, `"USD 49.99"`.
    public static func price(in texts: [String]) -> String? {
        guard let regex = priceRegex else { return nil }
        for text in texts {
            let range = NSRange(text.startIndex..., in: text)
            if let match = regex.firstMatch(in: text, range: range), let found = Range(match.range, in: text) {
                return String(text[found])
            }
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

    /// Words for a control that removes/cancels/navigates away rather than paying.
    private static let nonPaymentControlWords: Set<String> = [
        "delete", "trash", "remove", "erase", "cancel", "back", "close", "dismiss", "edit", "change", "help",
        "terms", "privacy", "unsubscribe",
    ]

    /// Words for a button that may confirm a payment when on a payment/checkout page.
    private static let paymentConfirmWords: Set<String> = [
        "confirm", "submit", "complete", "continue", "order", "finish", "authorize", "proceed", "agree", "accept",
        "send", "go",
    ]

    /// Window-title phrases that identify a checkout or payment page (outside mail/messaging apps and code files).
    static let paymentWindowPhrases = [
        "checkout", "check out", "payment", "pay with", "billing", "order summary", "complete purchase",
        "complete your order", "place your order", "stripe checkout", "paypal", "apple pay",
    ]

    /// On-page Accessibility labels that identify a payment/checkout page.
    static let paymentElementPhrases = [
        "card number", "credit card", "debit card", "cvv", "cvc", "security code", "billing address",
        "payment method", "payment details", "order summary", "order total", "grand total", "amount due",
        "total due", "balance due", "place order", "complete purchase", "pay now", "pay with", "checkout",
        "check out", "apple pay", "shop pay",
    ]

    /// Labels introducing the total amount to pay (never "subtotal").
    private static let totalCuePhrases = [
        "grand total", "order total", "total due", "amount due", "balance due", "due today", "you pay", "to pay",
        "total",
    ]

    private static func normalizedPhrase(_ text: String) -> String {
        let words = text.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
        return " " + words.joined(separator: " ") + " "
    }

    private static func phrase(_ text: String, containsAny candidates: [String]) -> Bool {
        let padded = normalizedPhrase(text)
        return candidates.contains { padded.contains(" \($0) ") }
    }

    /// Whether `label` or `target` describes a payment control (Pay, Buy, Place order, Checkout, or a button whose
    /// label carries a currency price and isn't a delete/cancel control).
    public static func isPaymentControl(label: String?, target: String?) -> Bool {
        let combined = [label, target].compactMap { $0 }.joined(separator: " ")
        guard !combined.isEmpty else { return false }
        if phrase(combined, containsAny: paymentControlPhrases) { return true }
        if price(in: [label, target].compactMap { $0 }) != nil {
            let words = combined.lowercased().split(whereSeparator: { !$0.isLetter }).map(String.init)
            if !words.contains(where: nonPaymentControlWords.contains) { return true }
        }
        return false
    }

    /// Whether the current window and visible elements look like a payment or checkout page.
    /// Mail and messaging apps are excluded so an email titled "Payment" isn't mistaken for a checkout page;
    /// an explicit payment button inside them is still caught by `isPaymentControl`.
    public static func isPaymentPage(window: String?, elements: [UIElement] = [], app: String? = nil) -> Bool {
        if SendApps.matches(app) { return false }
        if let window, !window.isEmpty {
            let nonFileWords = window.split(whereSeparator: \.isWhitespace).filter { !SendApps.isFileName($0) }
                .joined(separator: " ")
            if phrase(nonFileWords, containsAny: paymentWindowPhrases) { return true }
        }
        var sawTotalCue = false
        var sawPrice = false
        for element in elements where !element.isSecure {
            guard let label = element.label, !label.isEmpty else { continue }
            if phrase(label, containsAny: paymentElementPhrases) { return true }
            if isTotalCue(label) { sawTotalCue = true }
            if !sawPrice, price(in: [label]) != nil { sawPrice = true }
            if sawTotalCue && sawPrice { return true }
        }
        return false
    }

    /// Whether `step` (with grounded `label`) on a payment page could confirm or submit the payment (as opposed to
    /// typing into a field, scrolling, or clicking Remove/Cancel/Back).
    public static func mayConfirmPayment(step: Step, label: String?, flagged: Bool = false) -> Bool {
        if isPaymentControl(label: label, target: step.target) { return true }
        switch step.kind {
        case .key:
            guard let chord = step.keys.flatMap(KeyChord.init(parsing:)) else { return false }
            return confirmKeys.contains(chord.key) && chord.modifiers.isDisjoint(with: [.command, .control])
        case .type:
            return step.text?.contains(where: \.isNewline) == true
        case .click, .doubleClick, .rightClick:
            let combined = [label, step.target].compactMap { $0 }.joined(separator: " ")
            let words = combined.lowercased().split(whereSeparator: { !$0.isLetter }).map(String.init)
            if words.contains(where: nonPaymentControlWords.contains) { return false }
            return step.risky || flagged || words.contains(where: paymentConfirmWords.contains)
        default:
            return false
        }
    }

    /// Whether `step` is a payment action (either a payment control directly, or a confirming action on a payment page).
    /// Payment actions are always risky and always require an explicit OK (never a countdown).
    public static func isPayment(step: Step, label: String?, window: String?, elements: [UIElement] = [],
                                 app: String? = nil, flagged: Bool = false) -> Bool {
        if [.click, .doubleClick, .rightClick, .drag].contains(step.kind),
           isPaymentControl(label: label, target: step.target) {
            return true
        }
        guard isPaymentPage(window: window, elements: elements, app: app) else { return false }
        return mayConfirmPayment(step: step, label: label, flagged: flagged)
    }

    /// Whether `label` introduces a payment total ("Total", "Order total", "Amount due") and NOT a subtotal.
    static func isTotalCue(_ label: String) -> Bool {
        let padded = normalizedPhrase(label)
        if padded.contains(" subtotal ") || padded.contains(" sub total ") { return false }
        return totalCuePhrases.contains { padded.contains(" \($0) ") }
    }

    /// Extracts the visible payment total from the control label, step target, visible page elements, step text or
    /// window title. Prefers an amount on the button itself, then a "Total" row/element on the page (ignoring
    /// "Subtotal"), then step text or window title.
    public static func paymentTotal(target: String?, label: String?, text: String? = nil, window: String? = nil,
                                    elements: [UIElement] = []) -> String? {
        if let direct = price(in: [label, target].compactMap { $0 }) { return direct }
        let safe = elements.filter { !$0.isSecure }
        // Prefer the last Total-labelled element that carries its own price (Grand Total comes after line items).
        for element in safe.reversed() {
            guard let elLabel = element.label, isTotalCue(elLabel),
                  let amount = price(in: [elLabel]) else { continue }
            return amount
        }
        // Next, a Total label paired with a price on the same horizontal row or immediately following it.
        for index in safe.indices.reversed() {
            let element = safe[index]
            guard let elLabel = element.label, isTotalCue(elLabel) else { continue }
            if element.frame.height > 0 {
                let rowMatches = safe.enumerated().compactMap { otherIndex, other -> (dx: CGFloat, amount: String)? in
                    guard otherIndex != index, other.frame.height > 0, let otherLabel = other.label,
                          let amount = price(in: [otherLabel]) else { return nil }
                    let tolerance = max(element.frame.height, other.frame.height, 24)
                    guard abs(other.frame.midY - element.frame.midY) <= tolerance,
                          other.frame.minX >= element.frame.minX - 4 else { return nil }
                    return (other.frame.minX - element.frame.minX, amount)
                }
                if let nearest = rowMatches.min(by: { $0.dx < $1.dx }) { return nearest.amount }
            }
            for offset in 1...2 where index + offset < safe.count {
                let neighbor = safe[index + offset]
                guard let neighborLabel = neighbor.label else { continue }
                if let amount = price(in: [neighborLabel]) { return amount }
                if isTotalCue(neighborLabel) { break }
            }
        }
        if let fromContext = price(in: [text, window].compactMap { $0 }) { return fromContext }
        // Fallback: a payment button on the page that shows the amount (e.g. pressing Return on a Stripe page).
        for element in safe {
            guard let elLabel = element.label, isPaymentControl(label: elLabel, target: nil),
                  let amount = price(in: [elLabel]) else { continue }
            return amount
        }
        return nil
    }

    // MARK: Recipients

    private static let recipientFieldWords: Set<String> = ["to", "recipient", "recipients"]

    /// Whether a typing step's `target` names a recipient field ("the To field", "Recipients").
    public static func isRecipientFieldTarget(_ target: String?) -> Bool {
        guard let target = target?.lowercased(), !target.isEmpty else { return false }
        return target.split(whereSeparator: { !$0.isLetter }).contains { recipientFieldWords.contains(String($0)) }
    }

    /// Individual normalized recipients parsed from a `To` / `Recipients` string.
    /// Splits on commas/semicolons outside quotes and angle brackets. When an entry includes `<address>`, extracts the
    /// lowercased address inside `<...>` so display-name spoofing cannot match a known recipient.
    public static func recipients(in raw: String) -> [String] {
        var parts: [String] = []
        var current = ""
        var inQuotes = false
        var angleDepth = 0
        for ch in raw {
            if ch == "\"" {
                inQuotes.toggle()
                current.append(ch)
            } else if !inQuotes, ch == "<" {
                angleDepth += 1
                current.append(ch)
            } else if !inQuotes, ch == ">", angleDepth > 0 {
                angleDepth -= 1
                current.append(ch)
            } else if !inQuotes, angleDepth == 0, ch == "," || ch == ";" || ch.isNewline {
                parts.append(current)
                current = ""
            } else {
                current.append(ch)
            }
        }
        if !current.isEmpty { parts.append(current) }
        return parts.compactMap { part -> String? in
            let trimmed = part.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            if let open = trimmed.lastIndex(of: "<"), let close = trimmed[open...].firstIndex(of: ">"),
               open < close {
                let inside = trimmed[trimmed.index(after: open)..<close]
                    .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if !inside.isEmpty { return inside }
            }
            let unquoted = trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "\"' "))
            let collapsed = unquoted.split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased()
            return collapsed.isEmpty ? nil : collapsed
        }
    }

    /// Normalized recipient set from a list of known recipient strings.
    public static func normalizedRecipients(_ list: some Sequence<String>) -> Set<String> {
        Set(list.flatMap(recipients(in:)))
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
              !isNonBodyFieldLabel(field.label),
              isWebmailBodyLabel(field.label) else { return false }
        return isVerifiedWebmailContext(app: app, windowTitle: windowTitle, fieldOwner: field.ownerBundleID,
                                        focusOwner: focusOwner, owners: owners)
    }

    /// Whether `field` is either an Apple Mail or a verified webmail multi-line compose body.
    public static func isMailComposeBody(app: AppInfo?, windowTitle: String?, field: UIElement?,
                                         focusOwner: String?, owners: [String?] = []) -> Bool {
        isAppleMailComposeBody(app: app, field: field, focusOwner: focusOwner, owners: owners)
            || isWebmailComposeBody(app: app, windowTitle: windowTitle, field: field, focusOwner: focusOwner,
                                    owners: owners)
    }

    /// Whether a plain `Return` press (with NO modifiers — never `cmd+return`, `cmd+shift+d`, `shift+return`, etc.) in
    /// `field` only confirms a compose header chip (To, Cc, Bcc, Subject, Recipients) or inserts a newline in a compose
    /// body rather than sending the email.
    ///
    /// Fail-closed: only Apple Mail (`com.apple.mail`) and verified mail-only webmail browser tabs qualify; chat apps,
    /// non-mail browser tabs, unknown/mixed owners, buttons, search bars and non-header/non-body fields return `false`.
    public static func isMailComposeReturnField(app: AppInfo?, windowTitle: String?, field: UIElement?,
                                                focusOwner: String?, owners: [String?] = []) -> Bool {
        if isMailComposeBody(app: app, windowTitle: windowTitle, field: field, focusOwner: focusOwner, owners: owners) {
            return true
        }
        guard let field, field.isEnabled, !field.isSecure,
              mailComposeHeaderRoles.contains(field.role),
              field.subrole != "AXSearchField", field.subrole != "AXSecureTextField",
              isMailComposeHeaderLabel(field.label) else { return false }
        if isAppleMailContext(app: app, fieldOwner: field.ownerBundleID, focusOwner: focusOwner, owners: owners) {
            return true
        }
        guard field.inWebArea else { return false }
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
        if let label, RiskWords.names(label, anyOf: sendControlWords) {
            if !Grounding.negated(Grounding.words(label)) { return true }
        }
        if let target {
            let head = Grounding.head(of: target)
            if RiskWords.names(head, anyOf: sendControlWords) && !Grounding.negated(Grounding.words(head)) {
                return true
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
        return list.contains { bundleID == $0 || bundleID.hasPrefix($0 + ".") }
    }
}
