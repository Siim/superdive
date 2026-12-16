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
                       aliases: ["terminal", "command line", "shell", "terminali", "terminalist", "käsurea", "käsurida"]),
        SensitiveEntry(canonical: "iterm2", bundleIDs: ["com.googlecode.iterm2"], aliases: ["iterm2", "iterm"]),
        SensitiveEntry(canonical: "ghostty", bundleIDs: ["com.mitchellh.ghostty"], aliases: ["ghostty"]),
        SensitiveEntry(canonical: "warp", bundleIDs: ["dev.warp.Warp-Stable"], aliases: ["warp"]),
        SensitiveEntry(canonical: "kitty", bundleIDs: ["net.kovidgoyal.kitty"], aliases: ["kitty"]),
        SensitiveEntry(canonical: "alacritty", bundleIDs: ["org.alacritty"], aliases: ["alacritty"]),
        SensitiveEntry(canonical: "wezterm", bundleIDs: ["com.github.wez.wezterm"], aliases: ["wezterm"]),
        SensitiveEntry(canonical: "system settings", bundleIDs: ["com.apple.systempreferences"],
                       aliases: ["system settings", "system preferences", "settings", "preferences",
                                 "süsteemisätted", "süsteemisätete", "süsteemiseaded",
                                 "sätted", "sätete", "sätteid", "seaded", "seadete", "seadeid"]),
        SensitiveEntry(canonical: "passwords", bundleIDs: ["com.apple.Passwords"],
                       aliases: ["passwords", "passwords app", "password manager",
                                 "paroolid", "paroole", "paroolide", "paroolihaldur"]),
        SensitiveEntry(canonical: "1password", bundleIDs: ["com.1password.1password", "com.agilebits.onepassword7"],
                       aliases: ["1password", "onepassword", "one password"]),
        SensitiveEntry(canonical: "bitwarden", bundleIDs: ["com.bitwarden.desktop"], aliases: ["bitwarden"]),
        SensitiveEntry(canonical: "keychain access", bundleIDs: ["com.apple.keychainaccess"],
                       aliases: ["keychain access", "keychain"]),
        SensitiveEntry(canonical: "disk utility", bundleIDs: ["com.apple.DiskUtility"],
                       aliases: ["disk utility", "ketta utiliit", "kettautiliit", "ketta utiliidi", "kettautiliidi"]),
    ]

    // MARK: Request analysis

    /// Infers what high-impact actions `request` puts in scope from the user's own words.
    public static func scope(for request: String) -> RequestScope {
        let segments = extractUserSegments(from: request)
        let userText = segments.joined(separator: " ")
        let allTokens = segments.flatMap { tokenize(Grammar.normalize($0)) }

        let destinations = Set(extractDestinations(from: userText))
        var authorized: Set<ScopeImpact> = []
        var namedSensitive: Set<String> = []
        var namedComms: Set<String> = []
        var allLocatorOnly = true
        var sawLocator = false
        var locatorClauses: [[String]] = []
        var allowsSearch = false
        var allowsNav = false
        var allowsAddress = false
        var anyMutating = false
        var anyTellOther = false

        for segment in segments {
            let segNormalized = Grammar.normalize(segment)
            let clauses = tokenizeClauses(segNormalized)
            let segTokens = clauses.flatMap { $0 }
            guard !segTokens.isEmpty else { continue }

            namedComms.formUnion(matchedCommunicationApps(tokens: segTokens))

            let segSensitive = matchedSensitiveApps(in: clauses)
            let revokedSensitive = explicitlyNegatedSensitiveApps(in: clauses)
            namedSensitive.subtract(revokedSensitive)
            namedSensitive.formUnion(segSensitive)
            if !namedSensitive.isEmpty {
                authorized.insert(.sensitiveApp)
            } else {
                authorized.remove(.sensitiveApp)
            }

            if isLocatorQuestion(segNormalized) {
                sawLocator = true
                locatorClauses.append(contentsOf: clauses)
                continue
            }

            let segAuthorized = authorizedImpacts(in: clauses, namedSensitive: segSensitive)
            let segMutating = clauses.contains(where: hasMutatingVerb)
            let segTellOther = hasTellOtherIntent(in: clauses)

            // A non-mutating clarification after a locator ("where is Export?" -> "no, the one on the right") stays locator-only.
            if sawLocator && segAuthorized.isEmpty && !segMutating && !segTellOther
                && extractDestinations(from: segment).isEmpty {
                continue
            }
            allLocatorOnly = false

            // A correction that explicitly commands clicking the target of an earlier locator question
            // ("where is the Send button?" -> "click it") authorizes the located control's category.
            if sawLocator && !locatorClauses.isEmpty && isDeicticClickCommand(in: clauses) {
                authorized.formUnion(locatedControlImpacts(in: locatorClauses))
            }

            // Apply revocations ("actually don't send it") before this segment's own affirmations
            // so a correction can either revoke an earlier high-impact action or override an earlier negation.
            let revoked = explicitlyNegatedImpacts(in: clauses)
            authorized.subtract(revoked)
            if !revokedSensitive.isDisjoint(with: terminalApps) && namedSensitive.isDisjoint(with: terminalApps) {
                authorized.remove(.shellCommand)
            }

            authorized.formUnion(segAuthorized)
            if segMutating { anyMutating = true }
            if segTellOther { anyTellOther = true }

            if containsAnyWord(segTokens, searchWords)
                || clauses.contains(where: { hasAffirmativePhrase(["look", "up"], in: $0) }) {
                allowsSearch = true
            }
            if navigationPrefixes.contains(where: segNormalized.hasPrefix)
                || containsAnyWord(segTokens, ["navigate", "visit", "browse", "website", "url",
                                               "külasta", "veebileht", "veebilehe", "veebisait", "brauser"]) {
                allowsNav = true
            }
            if containsAnyWord(segTokens, addressIntentWords) || hasEstonianHyphenatedEmail(in: segTokens) {
                allowsAddress = true
            }
        }

        let locatorOnly = sawLocator && allLocatorOnly
        if !locatorOnly {
            allowsAddress = allowsAddress || !destinations.isEmpty || authorized.contains(.send) || allowsNav
        } else {
            allowsSearch = false
            allowsNav = false
            allowsAddress = false
        }

        let isReadOnly = classifyReadOnly(segments: segments, locatorOnly: locatorOnly, authorized: authorized,
                                          destinations: destinations, anyMutating: anyMutating, anyTellOther: anyTellOther)

        return RequestScope(request: userText, isReadOnly: isReadOnly, allowsSearchTyping: allowsSearch,
                            allowsNavigation: allowsNav, allowsAddressTyping: allowsAddress,
                            authorized: authorized, namedSensitiveApps: namedSensitive,
                            namedCommunicationApps: namedComms, mentionedDestinations: destinations,
                            requestTokens: Set(allTokens))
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
        return words.contains { ["search", "find", "filter", "otsi", "otsing", "filtreeri"].contains($0) }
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

    private static func matchedSensitiveApps(in clauses: [[String]]) -> Set<String> {
        var found: Set<String> = []
        for tokens in clauses {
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
        }
        return found
    }

    private static func explicitlyNegatedSensitiveApps(in clauses: [[String]]) -> Set<String> {
        var revoked: Set<String> = []
        for tokens in clauses {
            for entry in builtInSensitiveCatalog {
                for alias in entry.aliases {
                    let parts = alias.split(separator: " ").map(String.init)
                    if parts.count > 1, tokens.count >= parts.count {
                        for index in 0...(tokens.count - parts.count)
                        where Array(tokens[index..<(index + parts.count)]) == parts && isNegated(at: index, in: tokens) {
                            revoked.insert(entry.canonical)
                        }
                    } else if let word = parts.first {
                        for index in tokens.indices where tokens[index] == word && isNegated(at: index, in: tokens) {
                            revoked.insert(entry.canonical)
                        }
                    }
                }
            }
        }
        return revoked
    }

    private static let extraShareApps: Set<String> = ["twitter", "x", "airdrop"]

    private static func isCommunicationApp(_ appName: String) -> Bool {
        if SendApps.matches(appName) { return true }
        let cleaned = AppMatcher.clean(appName)
        return extraShareApps.contains(cleaned)
    }

    private static let estonianMailNouns: Set<String> = [
        "kiri", "kirja", "kirjad", "kirju", "kirjale", "kirjast",
        "meil", "meili", "meilid", "meile", "meilile", "meilist",
        "email", "emaili", "emailid", "emaile",
        "epost", "eposti", "epostid",
    ]

    private static let estonianMessagingNouns: Set<String> = [
        "sõnum", "sõnumi", "sõnumit", "sõnumid", "sõnumeid", "sõnumile", "sõnumist",
        "vestlus", "vestluse", "vestlust",
    ]

    private static func hasEstonianHyphenatedEmail(in tokens: [String]) -> Bool {
        guard tokens.count >= 2 else { return false }
        for index in 0..<(tokens.count - 1) {
            if tokens[index] == "e", ["mail", "maili", "post", "posti"].contains(tokens[index + 1]) {
                return true
            }
        }
        return false
    }

    private static func matchedCommunicationApps(tokens: [String]) -> Set<String> {
        var found: Set<String> = []
        for word in SendApps.messaging + SendApps.mail + ["email", "emails", "inbox", "dm", "dms", "twitter", "x"] {
            if tokens.contains(word) { found.insert(word) }
        }
        if tokens.contains(where: estonianMailNouns.contains) || hasEstonianHyphenatedEmail(in: tokens) {
            found.insert("email")
        }
        if tokens.contains(where: estonianMessagingNouns.contains) {
            found.insert("message")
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

    /// Extracts the user's own request and correction segments, stripping Brain-generated "Already done" lines and
    /// `TaskCorrection` framing (`Task:`, `Correction ...:`, `(then: ...)`) so only user words govern scope.
    private static func extractUserSegments(from request: String) -> [String] {
        let stripped = Pilot.deepRequest(request).0
        var segments: [String] = []
        for raw in stripped.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }
            let lower = line.lowercased()
            if lower.hasPrefix("already done") { continue }
            let content: String
            if lower.hasPrefix("task:") {
                content = String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces)
            } else if lower.hasPrefix("original task:") {
                content = String(line.dropFirst(14)).trimmingCharacters(in: .whitespaces)
            } else if lower.hasPrefix("original request:") {
                content = String(line.dropFirst(17)).trimmingCharacters(in: .whitespaces)
            } else if (lower.hasPrefix("correction") || lower.hasPrefix("user correction")),
                      let colon = line.firstIndex(of: ":") {
                content = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            } else {
                content = line
            }
            guard !content.isEmpty else { continue }
            segments.append(contentsOf: splitAskedCorrections(content))
        }
        return segments.isEmpty ? [stripped] : segments
    }

    /// Unpacks `TaskCorrection.asked` suffixes (`"<original> (then: <c1>; <c2>)"`) into separate chronological
    /// segments so earlier negations or locator prefixes never bleed into a user's follow-up correction.
    private static func splitAskedCorrections(_ text: String) -> [String] {
        var remaining = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var trailing: [[String]] = []
        while remaining.hasSuffix(")"), let range = remaining.range(of: " (then: ", options: .backwards) {
            let innerStart = range.upperBound
            let innerEnd = remaining.index(before: remaining.endIndex)
            let inner = String(remaining[innerStart..<innerEnd])
            let parts = inner.split(separator: ";")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            if !parts.isEmpty { trailing.append(parts) }
            remaining = String(remaining[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        var result: [String] = []
        if !remaining.isEmpty { result.append(remaining) }
        for group in trailing.reversed() {
            result.append(contentsOf: group)
        }
        return result
    }

    private static func tokenize(_ text: String) -> [String] {
        text.precomposedStringWithCanonicalMapping.lowercased()
            .replacingOccurrences(of: "’", with: "'")
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .map(String.init)
    }

    /// Splits `text` into clause token arrays on clause punctuation (`,`, `;`, `!`, `?`, `(`, `)`, newlines, em/en
    /// dashes, and sentence-ending `.` not flanked by alphanumerics) so negations stay scoped to their own clause.
    private static func tokenizeClauses(_ text: String) -> [[String]] {
        let chars = Array(text)
        var clauses: [[String]] = []
        var buffer = ""
        for index in chars.indices {
            let ch = chars[index]
            let isPeriodSplit: Bool = {
                guard ch == "." else { return false }
                let prevAlnum = index > 0 && (chars[index - 1].isLetter || chars[index - 1].isNumber)
                let nextAlnum = index + 1 < chars.count && (chars[index + 1].isLetter || chars[index + 1].isNumber)
                return !(prevAlnum && nextAlnum)
            }()
            if ",;!?()\n\r—–".contains(ch) || isPeriodSplit {
                let tokens = tokenize(buffer)
                if !tokens.isEmpty { clauses.append(tokens) }
                buffer.removeAll(keepingCapacity: true)
            } else {
                buffer.append(ch)
            }
        }
        let tail = tokenize(buffer)
        if !tail.isEmpty { clauses.append(tail) }
        return clauses
    }

    private static func containsAnyWord(_ tokens: [String], _ words: Set<String>) -> Bool {
        tokens.contains(where: words.contains)
    }

    /// Pure locator/teach questions ("where is Export", "show me the Share button", "point at Delete", "how do I ..."):
    /// naming a risky button here only asks where it is, never to click it.
    private static func isLocatorQuestion(_ normalized: String) -> Bool {
        let prefixes = [
            "where is ", "where's ", "where are ", "point at ", "point to ", "how do i ", "show me where ",
            "kus on ", "osuta ", "kuidas ", "näita mulle kus ", "näita kus ",
        ]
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

    /// Checks whether any token has prefix `stem` without an immediately preceding negation.
    private static func hasAffirmativeStem(_ stem: String, in tokens: [String]) -> Bool {
        for index in tokens.indices where tokens[index].hasPrefix(stem) {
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

    private static let negationWords: Set<String> = [
        "not", "no", "never", "without", "dont", "don", "wont", "won",
        "ära", "ärge", "ei", "mitte", "ilma",
    ]

    /// Words following a leading conversational correction `"no"` when ASR omits the comma
    /// (e.g. `"no click the send button"`, `"no wait send it"`), never matching prohibitive `"no sending"` / `"no terminal"`.
    private static let conversationalAfterNo: Set<String> = [
        "click", "tap", "press", "hit", "push", "select", "choose",
        "open", "launch", "switch", "bring", "go",
        "type", "write", "run",
        "wait", "actually", "just", "please", "sorry", "i", "let", "try", "use",
    ]

    private static let contractionNegators: Set<String> = ["don", "didn", "won", "couldn", "shouldn"]

    private static func isNegated(at index: Int, in tokens: [String]) -> Bool {
        let windowStart = max(0, index - 3)
        for i in windowStart..<index {
            let word = tokens[i]
            if word == "no", i == 0, tokens.count > 1, conversationalAfterNo.contains(tokens[1]) {
                continue
            }
            if negationWords.contains(word) { return true }
            // Contraction split into ["don", "t"] / ["didn", "t"] / ... within the 3-word window
            // (so "don't click the send button" still negates "send" even though "don't" tokenized as 2 tokens).
            if word == "t", i >= 1, contractionNegators.contains(tokens[i - 1]) {
                return true
            }
        }
        return false
    }

    /// Preceding words that mark "email", "message", "post", "reply", "order", "format" as a noun being read/viewed,
    /// not a verb.
    private static let nounDeterminers: Set<String> = [
        "the", "this", "that", "these", "those", "my", "our", "your", "their", "his", "her", "an", "a", "s", "e",
        "last", "latest", "recent", "new", "unread", "first", "second", "next", "previous", "incoming",
        "read", "check", "find", "search", "open", "view", "show", "summarise", "summarize", "explain", "list",
        "blog", "forum", "social", "slack", "x", "twitter", "reddit", "linkedin", "gmail", "what", "which", "file",
        // Estonian determiners & read/draft verbs (keeps "e-post" / "e-mail" / "loe see postitus" as nouns)
        "see", "seda", "selle", "minu", "meie", "sinu", "oma", "uus", "uue", "uut", "viimane", "viimase", "viimast",
        "loe", "vaata", "näita", "otsi", "leia", "ava", "selgita", "kirjuta", "koosta",
    ]

    /// Verbs that directly command clicking or pressing a named UI control.
    private static let clickCommandVerbs: Set<String> = [
        "click", "clicking", "tap", "tapping", "press", "pressing", "hit", "hitting",
        "push", "pushing", "select", "selecting", "choose", "choosing",
        "kliki", "klõpsa", "vajuta", "puuduta", "vali",
    ]

    /// UI control nouns that disambiguate `"click the Order button"` / `"click the Trash button"` from content nouns.
    private static let controlNouns: Set<String> = [
        "button", "icon", "item", "option", "link", "action", "control", "key", "tab", "menu",
        "nupp", "nuppu", "nupule", "nupu", "ikoon", "valik",
    ]

    /// Content nouns that mark `"click the order history"` / `"click the trash folder"` as viewing content, not invoking a risky control.
    private static let contentNouns: Set<String> = [
        "history", "folder", "list", "page", "article", "section", "thread", "details", "summary", "status",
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

    /// True when `word` is directly targeted by an affirmative click/press verb (e.g. `"click the Post button"`,
    /// `"click Post"`, `"tap the Trash button"`), without matching content nouns (`"click the blog post"`).
    private static func hasControlClickWord(_ word: String, in tokens: [String],
                                            requiresControlNounAfterDeterminer: Bool = false) -> Bool {
        for index in tokens.indices where tokens[index] == word {
            guard !isNegated(at: index, in: tokens) else { continue }
            if isDirectClickTarget(startIndex: index, endIndex: index + 1, in: tokens,
                                   requiresControlNounAfterDeterminer: requiresControlNounAfterDeterminer) {
                return true
            }
        }
        return false
    }

    private static func hasControlClickPhrase(_ phrase: [String], in tokens: [String]) -> Bool {
        guard !phrase.isEmpty, tokens.count >= phrase.count else { return false }
        for index in 0...(tokens.count - phrase.count) {
            if Array(tokens[index..<(index + phrase.count)]) == phrase, !isNegated(at: index, in: tokens),
               isDirectClickTarget(startIndex: index, endIndex: index + phrase.count, in: tokens,
                                   requiresControlNounAfterDeterminer: false) {
                return true
            }
        }
        return false
    }

    private static func isDirectClickTarget(startIndex: Int, endIndex: Int, in tokens: [String],
                                            requiresControlNounAfterDeterminer: Bool) -> Bool {
        var cursor = startIndex - 1
        var sawDeterminer = false
        if cursor >= 0, ["the", "that", "this", "a", "an"].contains(tokens[cursor]) {
            sawDeterminer = true
            cursor -= 1
        }
        if cursor >= 0, tokens[cursor] == "on" {
            cursor -= 1
        }
        guard cursor >= 0, clickCommandVerbs.contains(tokens[cursor]), !isNegated(at: cursor, in: tokens) else {
            return false
        }
        if sawDeterminer && requiresControlNounAfterDeterminer {
            return endIndex < tokens.count && controlNouns.contains(tokens[endIndex])
        }
        if sawDeterminer, endIndex < tokens.count, contentNouns.contains(tokens[endIndex]) {
            return false
        }
        return true
    }

    private static let deicticClickTargets: Set<String> = [
        "it", "that", "this", "there",
        "seda", "see", "sellele", "selle", "sinna", "seal", "siia",
    ]

    /// True when a correction explicitly commands clicking/pressing the target of an earlier locator question
    /// (e.g. `"where is the Send button?"` followed by `"click it"` or `"press the button"`).
    private static func isDeicticClickCommand(in clauses: [[String]]) -> Bool {
        for tokens in clauses {
            for index in tokens.indices where clickCommandVerbs.contains(tokens[index]) {
                guard !isNegated(at: index, in: tokens) else { continue }
                var next = index + 1
                if next < tokens.count, tokens[next] == "on" { next += 1 }
                guard next < tokens.count else { continue }
                if deicticClickTargets.contains(tokens[next]) { return true }
                if tokens[next] == "the", next + 1 < tokens.count, controlNouns.contains(tokens[next + 1]) {
                    return true
                }
            }
        }
        return false
    }

    private static func authorizedImpacts(in clauses: [[String]], namedSensitive: Set<String>) -> Set<ScopeImpact> {
        var impacts: Set<ScopeImpact> = []
        if hasSendIntent(in: clauses) { impacts.insert(.send) }
        if hasShareIntent(in: clauses) { impacts.insert(.share) }
        if hasPayIntent(in: clauses) { impacts.insert(.pay) }
        if hasDeleteIntent(in: clauses) { impacts.insert(.delete) }
        if hasShellIntent(in: clauses, namedSensitive: namedSensitive) { impacts.insert(.shellCommand) }
        return impacts
    }

    /// Impacts named in an earlier locator question when followed by an explicit `"click it"` correction.
    private static func locatedControlImpacts(in clauses: [[String]]) -> Set<ScopeImpact> {
        var impacts = authorizedImpacts(in: clauses, namedSensitive: [])
        for tokens in clauses {
            let text = tokens.joined(separator: " ")
            if matchesControl(text, words: payControlWords, phrases: payControlPhrases) { impacts.insert(.pay) }
            if matchesControl(text, words: deleteControlWords, phrases: deleteControlPhrases) { impacts.insert(.delete) }
            if matchesControl(text, words: shareControlWords, phrases: shareControlPhrases) { impacts.insert(.share) }
            if matchesControl(text, words: sendControlWords, phrases: sendControlPhrases) {
                impacts.insert(.send)
                impacts.insert(.share)
            }
        }
        return impacts
    }

    private static func explicitlyNegatedImpacts(in clauses: [[String]]) -> Set<ScopeImpact> {
        let sendNegated: Set<String> = [
            "send", "sending", "post", "posting", "publish", "publishing", "tweet", "submit", "submitting",
            "reply", "replying",
            "saada", "saadab", "saadan", "saat", "saata", "saatke", "saatma",
            "vasta", "vastata", "vastake", "postita", "postitada", "postitage",
            "avalda", "avaldada", "edasta", "edastada",
        ]
        let shareNegated: Set<String> = [
            "share", "sharing", "forward", "forwarding", "export", "exporting", "upload", "uploading",
            "publish", "publishing", "airdrop", "send", "sending",
            "jaga", "jagada", "jagage", "ekspordi", "eksportida", "eksportige",
            "saada", "saata", "edasta", "edastada", "avalda", "avaldada", "postita", "postitada",
        ]
        let payNegated: Set<String> = [
            "pay", "paying", "buy", "buying", "purchase", "purchasing", "checkout", "subscribe",
            "transfer", "donate", "wire", "order",
            "maksa", "maksta", "makske", "osta", "ostke", "ostma",
            "telli", "tellida", "tellige", "kanna", "kanda", "kandke", "ülekanne",
        ]
        let deleteNegated: Set<String> = [
            "delete", "deleting", "remove", "removing", "erase", "erasing", "trash", "trashing",
            "discard", "empty", "format", "uninstall", "wipe", "purge", "shred", "destroy",
            "kustuta", "kustutada", "kustutage", "eemalda", "eemaldada", "eemaldage",
            "viska", "visake", "visata", "tühjenda", "tühjendada", "tühjendage",
            "vorminda", "vormindada",
        ]
        var revoked: Set<ScopeImpact> = []
        for tokens in clauses {
            for index in tokens.indices where isNegated(at: index, in: tokens) {
                let word = tokens[index]
                if sendNegated.contains(word) { revoked.insert(.send) }
                if shareNegated.contains(word) { revoked.insert(.share) }
                if payNegated.contains(word) { revoked.insert(.pay) }
                if deleteNegated.contains(word) { revoked.insert(.delete) }
            }
        }
        return revoked
    }

    private static func hasTellOtherIntent(in clauses: [[String]]) -> Bool {
        for tokens in clauses {
            for index in tokens.indices where tokens[index] == "tell" {
                guard !isNegated(at: index, in: tokens), index + 1 < tokens.count else { continue }
                if tokens[index + 1] != "me" { return true }
            }
        }
        return false
    }

    private static func hasSendIntent(in clauses: [[String]]) -> Bool {
        let sendVerbs: Set<String> = [
            "send", "sending", "posting", "publish", "publishing", "tweet", "tweeting",
            "submit", "submitting", "replying", "respond", "responding", "forward", "forwarding",
            "dm", "ping",
            // Estonian send/reply/post/publish/forward verb forms
            "saada", "saadan", "saadab", "saadame", "saadate", "saadaks",
            "saat", "saata", "saatke", "saatma", "saatmine", "saatnud", "saatis",
            "vasta", "vastata", "vastake", "vastan", "vastab", "vastame", "vastama",
            "postita", "avalda", "avalikusta", "edasta",
        ]
        let sendStems = ["postita", "avalda", "avalikusta", "edasta"]
        for tokens in clauses {
            if sendVerbs.contains(where: { hasAffirmativeWord($0, in: tokens) }) { return true }
            if sendStems.contains(where: { hasAffirmativeStem($0, in: tokens) }) { return true }
            // "post my draft", "reply to Anna", or explicit "click the Post/Reply All button"
            // (never "summarise this blog post" or "read his reply").
            if hasVerbUse("post", in: tokens) || hasControlClickWord("post", in: tokens) { return true }
            if hasVerbUse("reply", in: tokens) || hasControlClickWord("reply", in: tokens)
                || hasControlClickPhrase(["reply", "all"], in: tokens) {
                return true
            }
            // "email Anna", "mail Bob", "message the team", "text Mom" — verb use (not "read the email").
            for verb in ["email", "mail", "message", "text"] {
                if hasVerbUse(verb, in: tokens, requiresFollowingWord: true) { return true }
            }
        }
        return hasTellOtherIntent(in: clauses)
    }

    private static func hasShareIntent(in clauses: [[String]]) -> Bool {
        let shareVerbs: Set<String> = [
            "share", "sharing", "forward", "forwarding", "export", "exporting", "upload", "uploading",
            "publish", "publishing", "broadcast", "broadcasting", "invite", "inviting",
            "airdrop", "airdropping", "send", "sending", "posting",
            // Estonian share/export/send/publish/forward verb forms
            "jaga", "ekspordi", "eksport",
            "saada", "saadan", "saadab", "saadame", "saadate", "saadaks",
            "saat", "saata", "saatke", "saatma", "saatmine",
            "postita", "avalda", "avalikusta", "edasta",
        ]
        let shareStems = ["jaga", "ekspord", "eksport", "postita", "avalda", "avalikusta", "edasta"]
        let sharePhrases: [[String]] = [
            ["make", "public"], ["make", "it", "public"], ["make", "this", "public"],
            ["copy", "link"], ["copy", "the", "link"], ["copy", "share", "link"],
            ["kopeeri", "link"], ["jaga", "avalikult"],
        ]
        for tokens in clauses {
            if shareVerbs.contains(where: { hasAffirmativeWord($0, in: tokens) }) { return true }
            if shareStems.contains(where: { hasAffirmativeStem($0, in: tokens) }) { return true }
            if sharePhrases.contains(where: { hasAffirmativePhrase($0, in: tokens) }) { return true }
            if hasVerbUse("post", in: tokens) || hasControlClickWord("post", in: tokens) { return true }
        }
        return false
    }

    private static func hasPayIntent(in clauses: [[String]]) -> Bool {
        let payVerbs: Set<String> = [
            "pay", "paying", "buy", "buying", "purchase", "purchasing", "checkout", "subscribe", "subscribing",
            "transfer", "transferring", "donate", "donating", "wire",
            // Estonian pay/buy/order/transfer verb forms (omitting "maksab" = "costs" and noun "tellimus")
            "maksa", "maksta", "makske", "maksan", "maksame", "maksma",
            "osta", "ostke", "ostan", "ostab", "ostame", "ostma", "ostmine",
            "telli", "tellida", "tellige", "tellin", "tellib", "tellime", "tellima",
            "kanna", "kanda", "kandke", "kannan", "kanname", "kandma", "ülekanne",
        ]
        let payPhrases: [[String]] = [
            ["check", "out"],
            ["place", "order"], ["place", "the", "order"], ["place", "your", "order"],
            ["complete", "purchase"], ["complete", "order"], ["complete", "the", "order"],
            ["confirm", "payment"], ["confirm", "the", "payment"], ["confirm", "purchase"],
            ["confirm", "transfer"], ["confirm", "order"], ["confirm", "the", "order"],
            ["approve", "payment"], ["approve", "the", "payment"],
            ["authorize", "payment"], ["authorise", "payment"],
            ["send", "money"], ["order", "now"],
            ["kinnita", "makse"], ["soorita", "makse"], ["esita", "tellimus"],
            ["vormista", "tellimus"], ["tee", "ülekanne"], ["maksa", "kohe"],
        ]
        for tokens in clauses {
            if payVerbs.contains(where: { hasAffirmativeWord($0, in: tokens) }) { return true }
            if payPhrases.contains(where: { hasAffirmativePhrase($0, in: tokens) }) { return true }
            // "order" as a verb (not "read the order" or "in alphabetical order"), or explicit "click the Order button".
            if hasVerbUse("order", in: tokens, extraDeterminers: ["in", "alphabetical", "reverse"])
                || hasControlClickWord("order", in: tokens, requiresControlNounAfterDeterminer: true) {
                return true
            }
        }
        return false
    }

    private static func hasDeleteIntent(in clauses: [[String]]) -> Bool {
        let deleteVerbs: Set<String> = [
            "delete", "deleting", "remove", "removing", "trashing", "erase", "erasing",
            "discard", "discarding", "empty", "emptying", "purge", "purging", "wipe", "wiping",
            "uninstall", "uninstalling", "formatting", "clearing", "clean", "cleaning", "cleanup",
            "tidy", "tidying", "archiving", "unsubscribe", "overwrite", "replace", "drop",
            "shred", "shredding", "destroy", "destroying",
            // Estonian delete/remove/trash/empty/format verb forms
            "kustuta", "eemalda", "viska", "visake", "visata", "viskan", "viskab", "viskame", "viskama",
            "tühjenda", "vorminda",
        ]
        let deleteStems = ["kustuta", "eemalda", "tühjenda", "vorminda"]
        let deletePhrases: [[String]] = [
            ["move", "to", "trash"], ["move", "to", "the", "trash"],
            ["move", "to", "bin"], ["move", "to", "the", "bin"],
            ["reset", "all"], ["factory", "reset"],
            ["vii", "prügikasti"], ["tõsta", "prügikasti"], ["pane", "prügikasti"], ["viska", "prügikasti"],
        ]
        for tokens in clauses {
            if deleteVerbs.contains(where: { hasAffirmativeWord($0, in: tokens) }) { return true }
            if deleteStems.contains(where: { hasAffirmativeStem($0, in: tokens) }) { return true }
            if deletePhrases.contains(where: { hasAffirmativePhrase($0, in: tokens) }) { return true }
            if hasVerbUse("trash", in: tokens)
                || hasControlClickWord("trash", in: tokens, requiresControlNounAfterDeterminer: true)
                || hasVerbUse("archive", in: tokens)
                || hasControlClickWord("archive", in: tokens, requiresControlNounAfterDeterminer: true)
                || hasVerbUse("format", in: tokens, extraDeterminers: ["disk", "image", "text", "date"])
                || hasControlClickWord("format", in: tokens, requiresControlNounAfterDeterminer: true)
                || hasVerbUse("clear", in: tokens, extraDeterminers: ["is", "was", "be", "very", "quite", "pretty", "so", "crystal"])
                || hasControlClickPhrase(["clear", "all"], in: tokens)
                || hasControlClickWord("clear", in: tokens, requiresControlNounAfterDeterminer: true) {
                return true
            }
        }
        return false
    }

    private static let terminalApps: Set<String> = ["terminal", "iterm2", "ghostty", "warp", "kitty", "alacritty", "wezterm"]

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

    private static func hasShellIntent(in clauses: [[String]], namedSensitive: Set<String>) -> Bool {
        if !namedSensitive.isDisjoint(with: terminalApps) { return true }
        for tokens in clauses {
            if shellIntentPhrases.contains(where: { hasAffirmativePhrase($0, in: tokens) }) { return true }
            if shellIntentWords.contains(where: { hasAffirmativeWord($0, in: tokens) }) { return true }
        }
        return false
    }

    private static let readOnlyLeadWords: Set<String> = [
        "summarise", "summarize", "summary", "tldr", "read", "explain", "describe", "translate", "recap",
        "inspect", "view", "check", "look", "find", "search", "list", "count", "compare", "show", "point",
        "scroll", "where", "what", "who", "when", "why", "which", "is", "are", "does",
        // Estonian read-only verbs & question words
        "loe", "lugeda", "loen", "vaata", "vaadata", "näita", "näidata", "otsi", "otsida",
        "leia", "leida", "kokkuvõte", "kokkuvõtet", "selgita", "selgitada", "kirjelda", "tõlgi",
        "keri", "skrolli", "osuta", "mis", "kus", "kes", "millal", "miks", "milline", "kuidas", "kas", "palju", "kui",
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
        // Estonian drafting/mutating/UI-action verbs (drafting does NOT authorize send)
        "kirjuta", "kirjutada", "kirjutage", "kirjutan", "kirjutab", "kirjutame", "kirjutama",
        "koosta", "koostada", "koostage", "koostan", "koostab", "koostame", "koostama",
        "mustand", "mustandi", "mustandit",
        "trüki", "trükkida", "trükkige", "trükin", "trükib", "trükime", "trükkima",
        "sisesta", "sisestada", "sisestage", "sisestan", "sisestab", "sisestame", "sisestama",
        "muuda", "muuta", "muutke", "muudan", "muudab", "muudame", "muutma",
        "lisa", "lisada", "lisage", "lisan", "lisab", "lisame", "lisama",
        "loo", "luua", "looge", "loon", "loome",
        "salvesta", "salvestada", "salvestage", "salvestan", "salvestab", "salvestame", "salvestama",
        "kliki", "klikkida", "klõpsa", "klõpsata", "vajuta", "vajutada", "puuduta", "puudutada",
        "vali", "valida", "topeltkliki", "paremkliki", "sulge", "sulgeda", "kopeeri", "kleebi",
        "joonista", "lohista",
        "saada", "saata", "saatke", "vasta", "vastata", "postita", "avalda", "edasta",
        "jaga", "ekspordi", "maksa", "maksta", "osta", "telli", "kanna",
        "kustuta", "eemalda", "viska", "visake", "tühjenda", "vorminda",
    ]

    private static let searchWords: Set<String> = [
        "find", "search", "filter", "locate",
        "otsi", "otsida", "otsige", "leia", "leida", "filtreeri", "filtreerida",
    ]
    private static let navigationPrefixes: [String] = [
        "open ", "go to ", "navigate to ", "visit ", "browse to ", "launch ", "head to ",
        "ava ", "mine ", "käivita ", "külasta ",
    ]
    private static let addressIntentWords: Set<String> = [
        "email", "mail", "address", "url", "link", "website", "site", "browser", "navigate", "visit", "fill",
        "contact", "recipient", "login", "sign", "invite", "send", "forward",
        // Estonian email/communication/address nouns & verbs
        "kiri", "kirja", "kirjad", "kirju", "kirjale", "kirjast",
        "meil", "meili", "meilid", "meile", "meilile", "meilist",
        "emaili", "emailid", "emaile",
        "epost", "eposti", "epostid",
        "sõnum", "sõnumi", "sõnumit", "sõnumid", "sõnumeid", "sõnumile", "sõnumist",
        "aadress", "aadressi", "veebileht", "veebilehe", "veebisait", "brauser",
        "kontakt", "saaja", "saada", "saata", "edasta", "täida",
    ]

    private static func classifyReadOnly(segments: [String], locatorOnly: Bool, authorized: Set<ScopeImpact>,
                                         destinations: Set<String>, anyMutating: Bool, anyTellOther: Bool) -> Bool {
        if locatorOnly { return true }
        guard authorized.isEmpty, !anyMutating, !anyTellOther else { return false }
        guard let firstSegment = segments.first else { return false }
        let normalized = Grammar.normalize(firstSegment)
        let tokens = tokenize(normalized)
        guard !tokens.isEmpty else { return false }
        // "open <benign app>" / "switch to <benign app>" / "bring up <benign app>" with no compound mutating task
        // and no external URL destination is benign/read-only.
        let openPrefixes = [
            "open ", "launch ", "switch to ", "bring up ",
            "ava ", "avada ", "käivita ", "käivitada ", "lülitu rakendusele ", "mine rakendusse ", "too ette ",
        ]
        if openPrefixes.contains(where: normalized.hasPrefix), !Grammar.isCompound(normalized), destinations.isEmpty {
            return true
        }
        // "tell me ..." is read-only unless paired with a mutating verb.
        let isDoQuestion = tokens.first == "do" && tokens.count >= 2
            && ["i", "you", "we", "they", "any", "these", "those"].contains(tokens[1])
        let hasReadLead = readOnlyLeadWords.contains(tokens[0]) || isDoQuestion || normalized.hasPrefix("tell me ")
            || normalized.hasPrefix("give me a summary") || normalized.hasPrefix("can you see")
            || normalized.hasPrefix("scroll")
            || tokens.contains("kokkuvõte") || tokens.contains("kokkuvõtet")
        return hasReadLead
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
            // "Lisa" is also an English given name ("read Lisa's email", "email from Lisa").
            if word == "lisa" {
                let possessive = index + 1 < tokens.count && tokens[index + 1] == "s"
                let afterPrepOrDeterminer = index > 0 && (
                    nounDeterminers.contains(tokens[index - 1])
                        || ["from", "by", "about", "of", "for", "with", "to"].contains(tokens[index - 1])
                )
                if possessive || afterPrepOrDeterminer { continue }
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
        "maksa", "osta", "telli",
    ]
    private static let payControlPhrases: [String] = [
        "check out", "place order", "place your order", "order now", "confirm payment", "complete purchase",
        "complete order", "confirm purchase", "confirm transfer", "authorize payment", "authorise payment",
        "send money", "approve payment",
        "kinnita makse", "esita tellimus", "soorita makse", "vormista tellimus", "maksa kohe",
    ]
    private static let deleteControlWords: Set<String> = [
        "delete", "erase", "trash", "remove", "discard", "empty", "format", "uninstall", "overwrite", "wipe",
        "purge", "shred", "destroy",
        "kustuta", "eemalda", "tühjenda", "vorminda",
    ]
    private static let deleteControlPhrases: [String] = [
        "move to trash", "move to bin", "empty trash", "delete forever", "delete all",
        "clear all", "erase all", "reset all", "factory reset",
        "tõsta prügikasti", "vii prügikasti", "tühjenda prügikast", "kustuta jäädavalt", "kustuta kõik",
    ]
    private static let shareControlWords: Set<String> = [
        "share", "forward", "broadcast", "invite", "export", "upload", "airdrop",
        "jaga", "ekspordi", "edasta",
    ]
    private static let shareControlPhrases: [String] = [
        "share publicly", "make public", "copy link", "publish publicly", "share link", "export all",
        "jaga avalikult", "kopeeri link", "ekspordi kõik",
    ]
    private static let sendControlWords: Set<String> = [
        "send", "post", "publish", "tweet", "submit",
        "saada", "postita", "avalda", "esita",
    ]
    private static let sendControlPhrases: [String] = [
        "reply all", "send email", "send message", "send now",
        "vasta kõigile", "saada kiri", "saada sõnum", "saada kohe",
    ]

    private static func isControlNegated(_ tokens: [String]) -> Bool {
        if tokens.contains(where: { ["not", "never", "dont", "ära", "mitte", "ei"].contains($0) }) { return true }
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
