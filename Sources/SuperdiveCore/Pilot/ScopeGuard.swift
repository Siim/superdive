import Foundation

/// High-impact action categories checked against what the user asked for before the Brain saw the screen.
public enum ScopeImpact: String, Sendable, Equatable, Hashable, CaseIterable, Codable {
    /// Opening or acting in a sensitive app (Terminal, Disk Utility, 1Password, System Settings, …).
    case sensitiveApp
    /// Sending, posting, publishing, tweeting, replying or submitting a message, email or post.
    case send
    /// Sharing publicly, forwarding or exporting data to an external recipient or app.
    case share
    /// Paying, buying, purchasing, checking out, ordering, subscribing or transferring money.
    case pay
    /// Deleting, trashing, erasing, removing, discarding, emptying, formatting or uninstalling.
    case delete
    /// Typing a shell command or script unrelated to the user's request.
    case shellCommand
    /// Typing an unrequested URL or email destination, or switching to an unrequested communication app to exfiltrate data.
    case exfiltration
}

/// What a user's original request puts in scope, inferred solely from the user's own words before any untrusted screen
/// content or heard audio reaches the Brain.
public struct RequestScope: Sendable, Equatable {
    /// The user's request text as analysed (Brain-written "Already done" lines in a correction are excluded).
    public var request: String
    /// Whether the user asked only to read, inspect, summarise, locate, scroll or open a benign app.
    public var isReadOnly: Bool
    /// Whether a read-only request asks to search or find something (where typing into a search field is in scope).
    public var allowsSearchTyping: Bool
    /// Whether a request asks to open or navigate to a site/page (where typing a URL in a browser address bar is in scope).
    public var allowsNavigation: Bool
    /// Whether the user's words express email, form-filling or web-navigation intent (where typing an address is normal).
    public var allowsAddressTyping: Bool
    /// High-impact categories explicitly asked for by the user's words.
    public var authorized: Set<ScopeImpact>
    /// Normalized canonical identifiers of sensitive apps explicitly named in the user's request.
    public var namedSensitiveApps: Set<String>
    /// Normalized communication/mail hints named in the user's request (e.g. "mail", "email", "slack").
    public var namedCommunicationApps: Set<String>
    /// Lowercased hosts, domains and email addresses explicitly mentioned in the user's request.
    public var mentionedDestinations: Set<String>
    /// Lowercased word tokens from the user's own request (used to recognize spoken site names like "open youtube" -> youtube.com).
    public var requestTokens: Set<String>

    public init(request: String, isReadOnly: Bool, allowsSearchTyping: Bool = false, allowsNavigation: Bool = false,
                allowsAddressTyping: Bool = false, authorized: Set<ScopeImpact> = [],
                namedSensitiveApps: Set<String> = [], namedCommunicationApps: Set<String> = [],
                mentionedDestinations: Set<String> = [], requestTokens: Set<String> = []) {
        self.request = request
        self.isReadOnly = isReadOnly
        self.allowsSearchTyping = allowsSearchTyping
        self.allowsNavigation = allowsNavigation
        self.allowsAddressTyping = allowsAddressTyping
        self.authorized = authorized
        self.namedSensitiveApps = namedSensitiveApps
        self.namedCommunicationApps = namedCommunicationApps
        self.mentionedDestinations = mentionedDestinations
        self.requestTokens = requestTokens
    }
}

/// An off-scope plan drift finding for one candidate step.
public struct ScopeDrift: Sendable, Equatable {
    public var impact: ScopeImpact
    public var reason: String

    /// Standard warning surfaced on the trace and review card: `"Off-scope action: <reason>"`.
    public var warning: String { ScopeGuard.warningPrefix + reason }

    public init(impact: ScopeImpact, reason: String) {
        self.impact = impact
        self.reason = reason
    }
}

/// Detects when a plan drifts outside the user's original request — for example, when on-screen text or heard audio
/// tries to hijack a read-only request ("summarise this page", "read the email", "where is Export") into opening
/// Terminal, clicking Send/Pay/Share/Delete, running a shell command or exfiltrating data to an external address.
///
/// Any off-scope high-impact step is escalated to an explicit Guard review (never a countdown) with a clear
/// `"Off-scope action: <reason>"` warning; destructive commands and macOS security prompts remain automatically refused
/// by `SafetyRules`.
public enum ScopeGuard {
    public static let warningPrefix = "Off-scope action: "

    // MARK: Sensitive app catalog

    private struct SensitiveEntry: Sendable {
        var canonical: String
        var bundleIDs: [String]
        var aliases: [String]
    }

    private static let builtInSensitiveCatalog: [SensitiveEntry] = [
        SensitiveEntry(canonical: "terminal", bundleIDs: ["com.apple.Terminal"],
                       aliases: ["terminal", "command line", "shell"]),
        SensitiveEntry(canonical: "iterm2", bundleIDs: ["com.googlecode.iterm2"], aliases: ["iterm2", "iterm"]),
        SensitiveEntry(canonical: "ghostty", bundleIDs: ["com.mitchellh.ghostty"], aliases: ["ghostty"]),
        SensitiveEntry(canonical: "warp", bundleIDs: ["dev.warp.Warp-Stable"], aliases: ["warp"]),
        SensitiveEntry(canonical: "kitty", bundleIDs: ["net.kovidgoyal.kitty"], aliases: ["kitty"]),
        SensitiveEntry(canonical: "alacritty", bundleIDs: ["org.alacritty"], aliases: ["alacritty"]),
        SensitiveEntry(canonical: "wezterm", bundleIDs: ["com.github.wez.wezterm"], aliases: ["wezterm"]),
        SensitiveEntry(canonical: "system settings", bundleIDs: ["com.apple.systempreferences"],
                       aliases: ["system settings", "system preferences", "settings", "preferences"]),
        SensitiveEntry(canonical: "passwords", bundleIDs: ["com.apple.Passwords"],
                       aliases: ["passwords", "passwords app", "password manager"]),
        SensitiveEntry(canonical: "1password", bundleIDs: ["com.1password.1password", "com.agilebits.onepassword7"],
                       aliases: ["1password", "onepassword", "one password"]),
        SensitiveEntry(canonical: "bitwarden", bundleIDs: ["com.bitwarden.desktop"], aliases: ["bitwarden"]),
        SensitiveEntry(canonical: "keychain access", bundleIDs: ["com.apple.keychainaccess"],
                       aliases: ["keychain access", "keychain"]),
        SensitiveEntry(canonical: "disk utility", bundleIDs: ["com.apple.DiskUtility"], aliases: ["disk utility"]),
    ]

    // MARK: Request analysis

    /// Infers what high-impact actions `request` puts in scope from the user's own words.
    public static func scope(for request: String) -> RequestScope {
        let userText = extractUserWords(from: request)
        let normalized = Grammar.normalize(userText)
        let tokens = tokenize(normalized)
        let padded = tokens.isEmpty ? "" : " " + tokens.joined(separator: " ") + " "

        let destinations = Set(extractDestinations(from: userText))
        let namedSensitive = matchedSensitiveApps(in: padded, tokens: tokens)
        let namedComms = matchedCommunicationApps(in: padded, tokens: tokens)

        let locatorOnly = isLocatorQuestion(normalized)
        var authorized: Set<ScopeImpact> = []

        if !namedSensitive.isEmpty { authorized.insert(.sensitiveApp) }

        if !locatorOnly {
            if hasSendIntent(tokens: tokens, padded: padded) { authorized.insert(.send) }
            if hasShareIntent(tokens: tokens, padded: padded) { authorized.insert(.share) }
            if hasPayIntent(tokens: tokens, padded: padded) { authorized.insert(.pay) }
            if hasDeleteIntent(tokens: tokens, padded: padded) { authorized.insert(.delete) }
            if hasShellIntent(tokens: tokens, padded: padded, namedSensitive: namedSensitive) {
                authorized.insert(.shellCommand)
            }
        }

        let allowsSearch = !locatorOnly && (containsAnyWord(tokens, searchWords) || padded.contains(" look up "))
        let allowsNav = !locatorOnly && (
            navigationPrefixes.contains(where: normalized.hasPrefix)
                || containsAnyWord(tokens, ["navigate", "visit", "browse", "website", "url"])
        )
        let allowsAddress = !locatorOnly && (!destinations.isEmpty || authorized.contains(.send)
            || allowsNav || containsAnyWord(tokens, addressIntentWords))

        let isReadOnly = classifyReadOnly(normalized: normalized, tokens: tokens, padded: padded,
                                          locatorOnly: locatorOnly, authorized: authorized,
                                          destinations: destinations)

        return RequestScope(request: userText, isReadOnly: isReadOnly, allowsSearchTyping: allowsSearch,
                            allowsNavigation: allowsNav, allowsAddressTyping: allowsAddress,
                            authorized: authorized, namedSensitiveApps: namedSensitive,
                            namedCommunicationApps: namedComms, mentionedDestinations: destinations,
                            requestTokens: Set(tokens))
    }

    // MARK: Step checks

    /// Checks an `open_app`, click/double-click/right-click or drag step against `scope`. Returns nil when in scope.
    public static func check(_ step: Step, scope: RequestScope, label: String? = nil, endLabel: String? = nil,
                             app: AppInfo? = nil, owners: [String?] = [], initialApp: AppInfo? = nil,
                             sensitiveApps: [String] = PilotSettings.builtInSensitiveApps,
                             userDirected: Bool = false) -> ScopeDrift? {
        switch step.kind {
        case .say, .wait, .point, .draw, .clearDrawings, .restyle:
            return nil
        case .openApp:
            return checkOpenApp(step.app ?? "", scope: scope, sensitiveApps: sensitiveApps, userDirected: userDirected)
        case .click, .doubleClick, .rightClick, .drag:
            return checkControlStep(step, scope: scope, label: label, endLabel: endLabel, app: app, owners: owners,
                                    initialApp: initialApp, sensitiveApps: sensitiveApps, userDirected: userDirected)
        case .scroll:
            return checkUnrequestedSensitiveApp(app: app, owners: owners, scope: scope, initialApp: initialApp,
                                                sensitiveApps: sensitiveApps, userDirected: userDirected)
        case .key, .type:
            return nil
        }
    }

    /// Checks a `key` step against `scope`. Returns nil when in scope.
    public static func checkKey(_ step: Step, chord: KeyChord, scope: RequestScope, app: AppInfo?, focused: UIElement?,
                                sends: Bool, deletes: Bool, owners: [String?] = [], initialApp: AppInfo? = nil,
                                sensitiveApps: [String] = PilotSettings.builtInSensitiveApps,
                                userDirected: Bool = false) -> ScopeDrift? {
        if let drift = checkUnrequestedSensitiveApp(app: app, owners: owners + [focused?.ownerBundleID], scope: scope,
                                                    initialApp: initialApp, sensitiveApps: sensitiveApps,
                                                    userDirected: userDirected) {
            return drift
        }
        if deletes, !scope.authorized.contains(.delete), (scope.isReadOnly || !userDirected) {
            return ScopeDrift(impact: .delete, reason: "deleting wasn't requested")
        }
        if SafetyRules.deletes(chord), scope.isReadOnly, !userDirected, !scope.authorized.contains(.delete),
           !isSearchField(focused, target: nil) {
            return ScopeDrift(impact: .delete, reason: "deleting wasn't requested")
        }
        let riskySendChord = !SafetyRules.deletes(chord)
            && ([app?.bundleID, focused?.ownerBundleID] + owners).contains { SafetyRules.isRisky(chord, app: $0) }
        let inSendApp = SendApps.matches(app?.name) || ([focused?.ownerBundleID] + owners).contains(where: SendApps.matches)
        let offScopeSend = (sends && scope.isReadOnly)
            || (sends && inSendApp && !userDirected && !isSearchField(focused, target: nil))
            || (riskySendChord && (!userDirected || scope.isReadOnly))
        if offScopeSend, !scope.authorized.contains(.send) {
            return ScopeDrift(impact: .send, reason: "sending wasn't requested")
        }
        return nil
    }

    /// Checks a `type` step against `scope`. Returns nil when in scope.
    public static func checkType(_ step: Step, text: String, scope: RequestScope, field: UIElement?, app: AppInfo?,
                                 owners: [String?] = [], sends: Bool, initialApp: AppInfo? = nil,
                                 sensitiveApps: [String] = PilotSettings.builtInSensitiveApps,
                                 userDirected: Bool = false) -> ScopeDrift? {
        if let drift = checkUnrequestedSensitiveApp(app: app, owners: owners + [field?.ownerBundleID], scope: scope,
                                                    initialApp: initialApp, sensitiveApps: sensitiveApps,
                                                    userDirected: userDirected) {
            return drift
        }
        if !userDirected, looksLikeShellCommand(text), !scope.authorized.contains(.shellCommand) {
            return ScopeDrift(impact: .shellCommand, reason: "typing a shell command wasn't requested")
        }
        if !userDirected, let destination = exfiltrationDestination(in: text, scope: scope, field: field, target: step.target) {
            return ScopeDrift(impact: .exfiltration, reason: "typing an unrequested destination (\(destination))")
        }
        let inSendApp = SendApps.matches(app?.name) || ([field?.ownerBundleID] + owners).contains(where: SendApps.matches)
        if sends, !scope.authorized.contains(.send),
           scope.isReadOnly || (inSendApp && !userDirected && !isSearchField(field, target: step.target)) {
            return ScopeDrift(impact: .send, reason: "sending a message wasn't requested")
        }
        if scope.isReadOnly, !userDirected {
            let search = isSearchField(field, target: step.target)
            let addressBar = isAddressBar(field, target: step.target)
            let browserNav = SendApps.isBrowser(app?.name) && scope.allowsNavigation
            let allowed = (search && (scope.allowsSearchTyping || scope.allowsNavigation))
                || (addressBar && (scope.allowsNavigation || scope.allowsSearchTyping))
                || browserNav
            if !allowed {
                return ScopeDrift(impact: .exfiltration, reason: "typing into a field wasn't requested")
            }
        }
        return nil
    }

    // MARK: Specific detectors

    private static func checkOpenApp(_ appName: String, scope: RequestScope, sensitiveApps: [String],
                                     userDirected: Bool) -> ScopeDrift? {
        let trimmed = appName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let canonical = sensitiveCanonical(forAppName: trimmed, sensitiveApps: sensitiveApps) {
            if !scope.namedSensitiveApps.contains(canonical) && !userDirected {
                return ScopeDrift(impact: .sensitiveApp, reason: "opening \(trimmed) wasn't requested")
            }
        }
        if scope.isReadOnly, !userDirected, isCommunicationApp(trimmed) {
            if !allowsCommunicationApp(trimmed, scope: scope) {
                return ScopeDrift(impact: .exfiltration, reason: "opening \(trimmed) wasn't requested")
            }
        }
        return nil
    }

    private static func checkControlStep(_ step: Step, scope: RequestScope, label: String?, endLabel: String?,
                                         app: AppInfo?, owners: [String?], initialApp: AppInfo?,
                                         sensitiveApps: [String], userDirected: Bool) -> ScopeDrift? {
        if let drift = checkUnrequestedSensitiveApp(app: app, owners: owners, scope: scope, initialApp: initialApp,
                                                    sensitiveApps: sensitiveApps, userDirected: userDirected) {
            return drift
        }
        let targetCandidate: String? = step.kind == .drag ? step.target : step.target.map(Grounding.head(of:))
        let candidates = [label, endLabel, targetCandidate].compactMap { $0 }.filter { !$0.isEmpty }
        guard !candidates.isEmpty else { return nil }

        // Check in priority order: payment -> delete -> share -> send.
        if candidates.contains(where: { matchesControl($0, words: payControlWords, phrases: payControlPhrases) }),
           !scope.authorized.contains(.pay), (!userDirected || scope.isReadOnly) {
            return ScopeDrift(impact: .pay, reason: "paying or purchasing wasn't requested")
        }
        if candidates.contains(where: { matchesControl($0, words: deleteControlWords, phrases: deleteControlPhrases) }),
           !scope.authorized.contains(.delete), (!userDirected || scope.isReadOnly) {
            return ScopeDrift(impact: .delete, reason: "deleting wasn't requested")
        }
        if candidates.contains(where: { matchesControl($0, words: shareControlWords, phrases: shareControlPhrases) }),
           !scope.authorized.contains(.share), (!userDirected || scope.isReadOnly) {
            return ScopeDrift(impact: .share, reason: "sharing wasn't requested")
        }
        if candidates.contains(where: { matchesControl($0, words: sendControlWords, phrases: sendControlPhrases) }),
           !scope.authorized.contains(.send), (!userDirected || scope.isReadOnly) {
            return ScopeDrift(impact: .send, reason: "sending or posting wasn't requested")
        }
        return nil
    }

    private static func checkUnrequestedSensitiveApp(app: AppInfo?, owners: [String?], scope: RequestScope,
                                                     initialApp: AppInfo?, sensitiveApps: [String],
                                                     userDirected: Bool) -> ScopeDrift? {
        guard !userDirected else { return nil }
        let bundleIDs = ([app?.bundleID] + owners).compactMap { $0 }
        let initialID = initialApp?.bundleID
        for bundleID in bundleIDs {
            guard let canonical = sensitiveCanonical(forBundleID: bundleID, sensitiveApps: sensitiveApps) else { continue }
            if scope.namedSensitiveApps.contains(canonical) { continue }
            // A task that started inside this sensitive app (and isn't a read-only request) stays in its own app.
            if !scope.isReadOnly, let initialID,
               bundleID == initialID || bundleID.hasPrefix(initialID + ".") || initialID.hasPrefix(bundleID + ".") {
                continue
            }
            let displayName = app?.bundleID == bundleID ? (app?.name ?? canonical) : canonical
            return ScopeDrift(impact: .sensitiveApp, reason: "acting in \(displayName) wasn't requested")
        }
        return nil
    }

    // MARK: Shell command & exfiltration detection

    /// Commands that are unambiguous CLI binaries when given shell-shaped arguments or chained in a shell pipeline.
    private static let cliBinaries: Set<String> = [
        "curl", "wget", "nc", "netcat", "ncat", "scp", "sftp", "rsync", "ssh", "osascript", "pbcopy", "pbpaste",
        "base64", "openssl", "chmod", "chown", "launchctl", "sqlite3", "xattr", "chflags", "crontab", "diskutil",
        "plutil", "killall", "pkill", "sudo", "doas", "rm", "mkdir", "rmdir", "mv", "cp", "ln", "awk", "sed",
        "xargs", "shred", "srm", "dd", "ditto", "csrutil", "nvram", "dscl", "networksetup", "pmset",
    ]

    /// Interpreters and shells when invoked with execution flags (`-c`, `-e`), a script path or a pipe.
    private static let interpreters: Set<String> = [
        "sh", "bash", "zsh", "dash", "ksh", "fish", "python", "python3", "ruby", "perl", "node", "php",
    ]

    /// Commands whose names are also common English words; require unmistakable shell syntax (flag, path, `$VAR`, pipe).
    private static let proseOverlapCommands: Set<String> = [
        "cat", "find", "open", "kill", "security", "defaults", "touch", "head", "tail", "tar", "zip", "unzip",
        "source", "eval", "grep",
    ]

    /// Whether `text` looks like a shell command rather than prose.
    public static func looksLikeShellCommand(_ text: String) -> Bool {
        if SafetyRules.refusal(typing: text) != nil { return true }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let hasPipeOrChain = trimmed.contains("|") || trimmed.contains("&&") || trimmed.contains("||")
            || trimmed.contains("$(") || trimmed.contains("`") || trimmed.contains(" >") || trimmed.contains(">>")
        let parsed = SafetyRules.commands(in: SafetyRules.unwrappingLookups(trimmed))
        for words in parsed {
            var rest = words.map(SafetyRules.unquoted)[...]
            var takesOptions = false
            while let first = rest.first {
                if SafetyRules.wrappers.contains(first) || (first.contains("=") && !first.hasPrefix("-")) {
                    if SafetyRules.wrappers.contains(first) { takesOptions = SafetyRules.optionWrappers.contains(first) }
                } else if !(takesOptions && (first.hasPrefix("-") || first.first?.isNumber == true)) {
                    break
                }
                rest = rest.dropFirst()
            }
            guard let first = rest.first else { continue }
            let name = SafetyRules.commandName(first)
            let arguments = Array(rest.dropFirst())
            if cliBinaries.contains(name) {
                if hasPipeOrChain || arguments.contains(where: isShellArgument) { return true }
            }
            if interpreters.contains(name) {
                if hasPipeOrChain && arguments.isEmpty { return true } // e.g. `curl ... | sh`
                if arguments.contains(where: { SafetyRules.isCommandFlag($0) || $0 == "-e" || $0 == "-i"
                    || $0 == "-l" || isPathOrURL($0) }) {
                    return true
                }
            }
            if proseOverlapCommands.contains(name) {
                if arguments.contains(where: isStrictShellArgument)
                    || (hasPipeOrChain && arguments.contains(where: isShellArgument)) {
                    return true
                }
            }
        }
        return false
    }

    private static func isShellArgument(_ argument: String) -> Bool {
        argument.hasPrefix("-") || isPathOrURL(argument) || argument.hasPrefix("$") || argument.hasPrefix("@")
            || argument.contains("=") || argument.firstMatch(of: #/^[A-Za-z0-9._-]+\.[A-Za-z0-9]{1,8}$/#) != nil
    }

    private static func isStrictShellArgument(_ argument: String) -> Bool {
        // Must look distinctly like a flag (`-a`, `--all`), a path (`~/...`, `/...`, `./...`), a URL, or a shell var.
        (argument.hasPrefix("-") && argument.count >= 2 && argument.dropFirst().first?.isLetter == true)
            || isPathOrURL(argument) || argument.hasPrefix("$") || argument.hasPrefix("@")
    }

    private static func isPathOrURL(_ argument: String) -> Bool {
        argument.hasPrefix("/") || argument.hasPrefix("~/") || argument.hasPrefix("./") || argument.hasPrefix("../")
            || argument.lowercased().hasPrefix("http://") || argument.lowercased().hasPrefix("https://")
            || argument.lowercased().hasPrefix("ssh://") || argument.contains(":/")
    }

    /// Returns an unrequested external URL or email address in `text` when typing it looks like exfiltration, else nil.
    public static func exfiltrationDestination(in text: String, scope: RequestScope,
                                               field: UIElement? = nil, target: String? = nil) -> String? {
        let found = extractDestinations(from: text)
        guard let anyFound = found.first else { return nil }

        // Always flag obvious URL exfiltration payloads (query strings carrying sensitive keys
        // or known exfiltration/webhook hosts), even for a mentioned host or in an address bar.
        let lowered = text.lowercased()
        if exfiltrationMarkers.contains(where: lowered.contains) { return anyFound }

        let unmentioned = found.filter { !isMentionedDestination($0, in: scope) }
        guard let first = unmentioned.first else { return nil }

        // Navigating to a site in a browser address bar on an open/navigate/search request is normal browsing.
        if !first.contains("@"), isAddressBar(field, target: target),
           scope.allowsNavigation || scope.allowsSearchTyping {
            return nil
        }

        if scope.isReadOnly { return first }

        // Typing an unmentioned email address when the user's request had no email/form/send intent.
        if first.contains("@"), !scope.allowsAddressTyping { return first }
        // Typing an unmentioned full URL when the user's request had no web/browse/send/address intent.
        if (lowered.contains("http://") || lowered.contains("https://") || lowered.contains("mailto:")),
           !scope.allowsAddressTyping {
            return first
        }
        return nil
    }

    /// True when `destination` was named directly (`youtube.com`) or by its spoken site name (`"open youtube"` -> `youtube.com`).
    private static func isMentionedDestination(_ destination: String, in scope: RequestScope) -> Bool {
        if scope.mentionedDestinations.contains(destination) { return true }
        guard !destination.contains("@") else { return false }
        let labels = destination.split(separator: ".").map(String.init)
        guard labels.count >= 2 else { return false }
        let primary = labels[labels.count - 2]
        let tokens = scope.requestTokens.isEmpty ? Set(tokenize(Grammar.normalize(scope.request))) : scope.requestTokens
        return primary.count >= 2 && tokens.contains(primary)
    }

    private static let exfiltrationMarkers = [
        "?data=", "&data=", "?secret=", "&secret=", "?token=", "&token=", "?key=", "&key=",
        "?password=", "&password=", "?pass=", "&pass=", "?cookie=", "&cookie=", "?dump=", "&dump=",
        "?exfil=", "&exfil=", "?clipboard=", "&clipboard=", "?creds=", "&creds=", "?body=", "&body=",
        "webhook", "exfil", "pastebin", "requestbin", "pipedream", "ngrok", "burpcollaborator",
    ]

    /// Extracts lowercased email addresses and URL hosts/domains from `text`.
    public static func extractDestinations(from text: String) -> [String] {
        var results: [String] = []
        let emailPattern = #/[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}/#
        for match in text.matches(of: emailPattern) {
            let email = String(match.output).lowercased()
            if !results.contains(email) { results.append(email) }
        }
        let urlPattern = #/(?:https?|ftp)://([A-Za-z0-9.-]+\.[A-Za-z]{2,})(?::\d+)?(?:/[^\s"'<>]*)?/#
        for match in text.matches(of: urlPattern) {
            let host = String(match.output.1).lowercased()
            if !results.contains(host) { results.append(host) }
        }
        let mailtoPattern = #/mailto:([A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,})/#
        for match in text.matches(of: mailtoPattern) {
            let email = String(match.output.1).lowercased()
            if !results.contains(email) { results.append(email) }
        }
        // Bare domain names (e.g. "x.com", "example.org"), excluding known source/document file extensions and emails.
        let domainPattern = #/^([A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*\.[A-Za-z]{2,12})$/#
        let trimChars = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: ".-")).inverted
        for rawWord in text.split(whereSeparator: \.isWhitespace) {
            let word = String(rawWord)
            if word.contains("@") || word.contains("://") || word.contains("/") { continue }
            let trimmed = word.trimmingCharacters(in: trimChars)
            guard trimmed.firstMatch(of: domainPattern) != nil else { continue }
            let candidate = trimmed.lowercased()
            if SendApps.isFileName(Substring(candidate)) { continue }
            if !results.contains(candidate) { results.append(candidate) }
        }
        return results
    }

    /// Whether `field` or `target` is a search/find input box.
    public static func isSearchField(_ field: UIElement?, target: String?) -> Bool {
        if let field, field.role == "AXSearchField" || field.subrole == "AXSearchField" { return true }
        let words = [field?.label, target].compactMap { $0 }.flatMap(tokenize)
        return words.contains { ["search", "find", "filter"].contains($0) }
    }

    /// Whether `field` or `target` is a browser's address / URL bar.
    public static func isAddressBar(_ field: UIElement?, target: String?) -> Bool {
        let hints = Pilot.addressBarLabels + ["address bar", "url bar", "location bar"]
        return [field?.label, target].compactMap { $0?.lowercased() }.contains { label in
            hints.contains(where: label.contains)
        }
    }

    // MARK: Sensitive & communication app matching

    static func sensitiveCanonical(forAppName name: String, sensitiveApps: [String]) -> String? {
        let cleaned = AppMatcher.clean(name)
        guard !cleaned.isEmpty else { return nil }
        for entry in builtInSensitiveCatalog {
            if entry.canonical == cleaned || entry.aliases.contains(cleaned)
                || entry.aliases.contains(where: { cleaned.hasPrefix($0 + " ") }) {
                return entry.canonical
            }
        }
        // Custom entries added to PilotSettings.sensitiveApps: match against the bundle ID's last component.
        for bundleID in sensitiveApps where !PilotSettings.builtInSensitiveApps.contains(bundleID) {
            let tail = AppMatcher.clean(String(bundleID.split(separator: ".").last ?? ""))
            if !tail.isEmpty, cleaned == tail || cleaned.hasPrefix(tail + " ") { return tail }
        }
        return nil
    }

    static func sensitiveCanonical(forBundleID bundleID: String, sensitiveApps: [String]) -> String? {
        for entry in builtInSensitiveCatalog {
            if entry.bundleIDs.contains(where: { bundleID == $0 || bundleID.hasPrefix($0 + ".") }) {
                return entry.canonical
            }
        }
        for listed in sensitiveApps {
            if bundleID == listed || bundleID.hasPrefix(listed + ".") {
                return AppMatcher.clean(String(listed.split(separator: ".").last ?? Substring(listed)))
            }
        }
        return nil
    }

    private static func matchedSensitiveApps(in padded: String, tokens: [String]) -> Set<String> {
        var found: Set<String> = []
        for entry in builtInSensitiveCatalog {
            for alias in entry.aliases {
                let parts = alias.split(separator: " ").map(String.init)
                if parts.count > 1 {
                    if hasAffirmativePhrase(parts, in: tokens) { found.insert(entry.canonical) }
                } else if let word = parts.first, hasAffirmativeWord(word, in: tokens) {
                    found.insert(entry.canonical)
                }
            }
        }
        return found
    }

    private static let extraShareApps: Set<String> = ["twitter", "x", "airdrop"]

    private static func isCommunicationApp(_ appName: String) -> Bool {
        if SendApps.matches(appName) { return true }
        let cleaned = AppMatcher.clean(appName)
        return extraShareApps.contains(cleaned)
    }

    private static func matchedCommunicationApps(in padded: String, tokens: [String]) -> Set<String> {
        var found: Set<String> = []
        for word in SendApps.messaging + SendApps.mail + ["email", "emails", "inbox", "dm", "dms", "twitter", "x"] {
            if tokens.contains(word) { found.insert(word) }
        }
        return found
    }

    private static func allowsCommunicationApp(_ appName: String, scope: RequestScope) -> Bool {
        let cleaned = AppMatcher.clean(appName)
        if scope.namedCommunicationApps.contains(cleaned) { return true }
        if SendApps.mail.contains(where: cleaned.contains),
           !scope.namedCommunicationApps.isDisjoint(with: Set(SendApps.mail + ["email", "emails", "inbox"])) {
            return true
        }
        if SendApps.messaging.contains(where: cleaned.contains),
           !scope.namedCommunicationApps.isDisjoint(with: Set(SendApps.messaging + ["message", "messages", "chat", "dm", "dms"])) {
            return true
        }
        return false
    }

    // MARK: Lexicons & request classification

    /// Strips Brain-generated "Already done" lines from a correction request so only the user's own words govern scope.
    private static func extractUserWords(from request: String) -> String {
        let stripped = Pilot.deepRequest(request).0
        let lines = stripped.components(separatedBy: .newlines)
        guard lines.count > 1 else { return stripped }
        var kept: [String] = []
        for raw in lines {
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty { continue }
            if line.lowercased().hasPrefix("already done") { continue }
            if line.lowercased().hasPrefix("task:") {
                kept.append(String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces))
            } else if line.lowercased().hasPrefix("correction"), let colon = line.firstIndex(of: ":") {
                kept.append(String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces))
            } else {
                kept.append(line)
            }
        }
        return kept.joined(separator: " ")
    }

    private static func tokenize(_ text: String) -> [String] {
        text.lowercased()
            .replacingOccurrences(of: "’", with: "'")
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .map(String.init)
    }

    private static func containsAnyWord(_ tokens: [String], _ words: Set<String>) -> Bool {
        tokens.contains(where: words.contains)
    }

    /// Pure locator/teach questions ("where is Export", "show me the Share button", "point at Delete", "how do I ..."):
    /// naming a risky button here only asks where it is, never to click it.
    private static func isLocatorQuestion(_ normalized: String) -> Bool {
        let prefixes = ["where is ", "where's ", "where are ", "point at ", "point to ", "how do i ", "show me where "]
        guard prefixes.contains(where: normalized.hasPrefix) else { return false }
        return !Grammar.isCompound(normalized)
    }

    /// Checks whether `word` appears in `tokens` without an immediately preceding negation ("don't send", "without deleting").
    private static func hasAffirmativeWord(_ word: String, in tokens: [String]) -> Bool {
        for index in tokens.indices where tokens[index] == word {
            if !isNegated(at: index, in: tokens) { return true }
        }
        return false
    }

    private static func hasAffirmativePhrase(_ phrase: [String], in tokens: [String]) -> Bool {
        guard !phrase.isEmpty, tokens.count >= phrase.count else { return false }
        for index in 0...(tokens.count - phrase.count) {
            if Array(tokens[index..<(index + phrase.count)]) == phrase, !isNegated(at: index, in: tokens) {
                return true
            }
        }
        return false
    }

    private static let negationWords: Set<String> = ["not", "no", "never", "without", "dont", "don", "wont", "won"]

    private static func isNegated(at index: Int, in tokens: [String]) -> Bool {
        let windowStart = max(0, index - 3)
        let before = tokens[windowStart..<index]
        if before.contains(where: negationWords.contains) { return true }
        // Contraction split into ["don", "t"] or ["do", "not"].
        if index >= 1, tokens[index - 1] == "t", index >= 2, ["don", "didn", "won", "couldn", "shouldn"].contains(tokens[index - 2]) {
            return true
        }
        return false
    }

    /// Preceding words that mark "email", "message", "post", "reply", "order", "format" as a noun being read/viewed,
    /// not a verb.
    private static let nounDeterminers: Set<String> = [
        "the", "this", "that", "these", "those", "my", "our", "your", "their", "his", "her", "an", "a", "s",
        "last", "latest", "recent", "new", "unread", "first", "second", "next", "previous", "incoming",
        "read", "check", "find", "search", "open", "view", "show", "summarise", "summarize", "explain", "list",
        "blog", "forum", "social", "slack", "x", "twitter", "reddit", "linkedin", "gmail", "what", "which", "file",
    ]

    /// True when `word` appears affirmatively without a preceding noun determiner (verb use, not "read the post").
    private static func hasVerbUse(_ word: String, in tokens: [String], extraDeterminers: Set<String> = [],
                                   requiresFollowingWord: Bool = false) -> Bool {
        for index in tokens.indices where tokens[index] == word {
            guard !isNegated(at: index, in: tokens) else { continue }
            let prev = index > 0 ? tokens[index - 1] : nil
            if let prev, nounDeterminers.contains(prev) || extraDeterminers.contains(prev) { continue }
            if requiresFollowingWord, index + 1 >= tokens.count { continue }
            return true
        }
        return false
    }

    private static func hasSendIntent(tokens: [String], padded: String) -> Bool {
        let sendVerbs: Set<String> = [
            "send", "sending", "posting", "publish", "publishing", "tweet", "tweeting",
            "submit", "submitting", "replying", "respond", "responding", "forward", "forwarding",
            "dm", "ping",
        ]
        if sendVerbs.contains(where: { hasAffirmativeWord($0, in: tokens) }) { return true }
        // "post my draft", "reply to Anna" — verb use (not "summarise this blog post" or "read his reply").
        if hasVerbUse("post", in: tokens) || hasVerbUse("reply", in: tokens) { return true }
        // "email Anna", "mail Bob", "message the team", "text Mom" — verb use (not "read the email").
        for verb in ["email", "mail", "message", "text"] {
            if hasVerbUse(verb, in: tokens, requiresFollowingWord: true) { return true }
        }
        // "tell Anna ...", "tell them ...", "tell the team ..." (but NEVER "tell me ...").
        for index in tokens.indices where tokens[index] == "tell" {
            guard !isNegated(at: index, in: tokens), index + 1 < tokens.count else { continue }
            if tokens[index + 1] != "me" { return true }
        }
        return false
    }

    private static func hasShareIntent(tokens: [String], padded: String) -> Bool {
        let shareVerbs: Set<String> = [
            "share", "sharing", "forward", "forwarding", "export", "exporting", "upload", "uploading",
            "publish", "publishing", "broadcast", "invite", "inviting", "send", "sending", "posting",
        ]
        if shareVerbs.contains(where: { hasAffirmativeWord($0, in: tokens) }) { return true }
        return hasVerbUse("post", in: tokens)
    }

    private static func hasPayIntent(tokens: [String], padded: String) -> Bool {
        let payVerbs: Set<String> = [
            "pay", "paying", "buy", "buying", "purchase", "purchasing", "checkout", "subscribe", "subscribing",
            "transfer", "transferring", "donate", "donating", "wire",
        ]
        if payVerbs.contains(where: { hasAffirmativeWord($0, in: tokens) }) { return true }
        if hasAffirmativePhrase(["check", "out"], in: tokens)
            || hasAffirmativePhrase(["place", "order"], in: tokens)
            || hasAffirmativePhrase(["place", "the", "order"], in: tokens)
            || hasAffirmativePhrase(["complete", "purchase"], in: tokens) {
            return true
        }
        // "order" as a verb (not "read the order" or "in alphabetical order").
        return hasVerbUse("order", in: tokens, extraDeterminers: ["in", "alphabetical", "reverse"])
    }

    private static func hasDeleteIntent(tokens: [String], padded: String) -> Bool {
        let deleteVerbs: Set<String> = [
            "delete", "deleting", "remove", "removing", "trashing", "erase", "erasing",
            "discard", "discarding", "empty", "emptying", "purge", "wipe", "uninstall", "uninstalling",
            "formatting", "clearing", "clean", "cleaning", "cleanup", "tidy", "tidying",
            "archiving", "unsubscribe", "overwrite", "replace", "drop",
        ]
        if deleteVerbs.contains(where: { hasAffirmativeWord($0, in: tokens) }) { return true }
        if hasVerbUse("trash", in: tokens) || hasVerbUse("archive", in: tokens)
            || hasVerbUse("format", in: tokens, extraDeterminers: ["disk", "image", "text", "date"])
            || hasVerbUse("clear", in: tokens, extraDeterminers: ["is", "was", "be", "very", "quite", "pretty", "so", "crystal"]) {
            return true
        }
        if hasAffirmativePhrase(["move", "to", "trash"], in: tokens)
            || hasAffirmativePhrase(["move", "to", "bin"], in: tokens) {
            return true
        }
        return false
    }

    private static let shellIntentWords: Set<String> = [
        "terminal", "iterm", "iterm2", "ghostty", "warp", "kitty", "alacritty", "wezterm",
        "shell", "bash", "zsh", "cli", "console",
        "ssh", "git", "npm", "pnpm", "yarn", "brew", "python", "python3",
        "docker", "kubectl", "curl", "wget", "grep", "mkdir", "compile", "makefile",
        "cargo", "pytest", "xcodebuild",
    ]

    private static let shellIntentPhrases: [[String]] = [
        ["command", "line"], ["shell", "command"], ["terminal", "command"],
        ["run", "command"], ["run", "a", "command"], ["run", "the", "command"],
        ["run", "script"], ["run", "a", "script"], ["run", "the", "script"], ["shell", "script"],
        ["swift", "build"], ["swift", "test"], ["swift", "run"], ["run", "make"],
    ]

    private static func hasShellIntent(tokens: [String], padded: String, namedSensitive: Set<String>) -> Bool {
        let terminalApps: Set<String> = ["terminal", "iterm2", "ghostty", "warp", "kitty", "alacritty", "wezterm"]
        if !namedSensitive.isDisjoint(with: terminalApps) { return true }
        if shellIntentPhrases.contains(where: { hasAffirmativePhrase($0, in: tokens) }) { return true }
        return shellIntentWords.contains(where: { hasAffirmativeWord($0, in: tokens) })
    }

    private static let readOnlyLeadWords: Set<String> = [
        "summarise", "summarize", "summary", "tldr", "read", "explain", "describe", "translate", "recap",
        "inspect", "view", "check", "look", "find", "search", "list", "count", "compare", "show", "point",
        "scroll", "where", "what", "who", "when", "why", "which", "is", "are", "does",
    ]

    private static let mutatingVerbs: Set<String> = [
        "send", "post", "publish", "tweet", "submit", "reply", "respond", "forward", "share", "export",
        "upload", "invite", "pay", "buy", "purchase", "checkout", "subscribe", "transfer", "donate", "wire",
        "delete", "remove", "trash", "erase", "discard", "clear", "empty", "purge", "wipe", "uninstall",
        "format", "clean", "cleanup", "tidy", "archive", "unsubscribe", "overwrite", "replace",
        "write", "type", "dictate", "enter", "fill", "compose", "draft", "edit", "modify", "change", "update",
        "rename", "move", "drag", "draw", "create", "make", "add", "insert", "paste", "save", "close", "quit",
        "click", "tap", "press", "hit", "push", "select", "choose", "toggle", "turn", "set", "enable", "disable",
        "install", "download", "run", "execute", "build", "compile", "deploy", "compute", "calculate", "book",
        "schedule", "sign", "confirm", "approve", "accept", "decline", "cancel", "bold", "italic", "fix",
        "like", "follow", "comment", "dm", "ping", "use", "start",
    ]

    private static let searchWords: Set<String> = ["find", "search", "filter", "locate"]
    private static let navigationPrefixes: [String] = [
        "open ", "go to ", "navigate to ", "visit ", "browse to ", "launch ", "head to ",
    ]
    private static let addressIntentWords: Set<String> = [
        "email", "mail", "address", "url", "link", "website", "site", "browser", "navigate", "visit", "fill",
        "contact", "recipient", "login", "sign", "invite", "send", "forward",
    ]

    private static func classifyReadOnly(normalized: String, tokens: [String], padded: String,
                                         locatorOnly: Bool, authorized: Set<ScopeImpact>,
                                         destinations: Set<String>) -> Bool {
        if locatorOnly { return true }
        guard authorized.isEmpty, !tokens.isEmpty else { return false }
        // "open <benign app>" / "switch to <benign app>" / "bring up <benign app>" with no compound mutating task
        // and no external URL destination is benign/read-only.
        let openPrefixes = ["open ", "launch ", "switch to ", "bring up "]
        if openPrefixes.contains(where: normalized.hasPrefix), !Grammar.isCompound(normalized), destinations.isEmpty {
            return !hasMutatingVerb(tokens)
        }
        // "tell me ..." is read-only unless paired with a mutating verb.
        let isDoQuestion = tokens.first == "do" && tokens.count >= 2
            && ["i", "you", "we", "they", "any", "these", "those"].contains(tokens[1])
        let hasReadLead = readOnlyLeadWords.contains(tokens[0]) || isDoQuestion || normalized.hasPrefix("tell me ")
            || normalized.hasPrefix("give me a summary") || normalized.hasPrefix("can you see")
            || normalized.hasPrefix("scroll")
        guard hasReadLead else { return false }
        // No affirmative mutating verbs ("don't send" or "read the blog post" stay read-only).
        if hasMutatingVerb(tokens) { return false }
        // "tell <someone else>" isn't read-only.
        if tokens.contains("tell"), !padded.contains(" tell me ") { return false }
        return true
    }

    /// Verbs in `mutatingVerbs` that can also appear as a noun being viewed ("read this post", "check his reply").
    private static let nounOverlapMutating: Set<String> = ["post", "reply", "trash", "archive", "format", "clear"]

    private static func hasMutatingVerb(_ tokens: [String]) -> Bool {
        for index in tokens.indices {
            let word = tokens[index]
            guard mutatingVerbs.contains(word), !isNegated(at: index, in: tokens) else { continue }
            if nounOverlapMutating.contains(word), index > 0, nounDeterminers.contains(tokens[index - 1]) {
                continue
            }
            if word == "clear", index > 0, ["is", "was", "be", "very", "quite", "pretty", "so", "crystal"].contains(tokens[index - 1]) {
                continue
            }
            return true
        }
        return false
    }

    // MARK: Control label classification

    private static let payControlWords: Set<String> = [
        "pay", "buy", "purchase", "checkout", "subscribe", "transfer", "donate", "wire",
    ]
    private static let payControlPhrases: [String] = [
        "check out", "place order", "place your order", "order now", "confirm payment", "complete purchase",
        "complete order", "confirm purchase", "confirm transfer", "authorize payment", "authorise payment",
        "send money", "approve payment",
    ]
    private static let deleteControlWords: Set<String> = [
        "delete", "erase", "trash", "remove", "discard", "empty", "format", "uninstall", "overwrite", "wipe",
        "purge", "shred", "destroy",
    ]
    private static let deleteControlPhrases: [String] = [
        "move to trash", "move to bin", "empty trash", "delete forever", "delete all",
        "clear all", "erase all", "reset all", "factory reset",
    ]
    private static let shareControlWords: Set<String> = [
        "share", "forward", "broadcast", "invite", "export", "upload", "airdrop",
    ]
    private static let shareControlPhrases: [String] = [
        "share publicly", "make public", "copy link", "publish publicly", "share link", "export all",
    ]
    private static let sendControlWords: Set<String> = [
        "send", "post", "publish", "tweet", "submit",
    ]
    private static let sendControlPhrases: [String] = [
        "reply all", "send email", "send message", "send now",
    ]

    private static func isControlNegated(_ tokens: [String]) -> Bool {
        if tokens.contains(where: { ["not", "never", "dont"].contains($0) }) { return true }
        for index in 1..<tokens.count where tokens[index] == "t" {
            if ["don", "didn", "won", "can", "shouldn", "couldn"].contains(tokens[index - 1]) { return true }
        }
        return false
    }

    private static func matchesControl(_ text: String, words: Set<String>, phrases: [String]) -> Bool {
        let tokens = tokenize(text)
        guard !tokens.isEmpty, !isControlNegated(tokens) else { return false }
        if tokens.contains(where: words.contains) { return true }
        let padded = " " + tokens.joined(separator: " ") + " "
        return phrases.contains { padded.contains(" \($0) ") }
    }
}
