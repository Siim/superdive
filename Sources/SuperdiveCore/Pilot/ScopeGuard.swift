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
    /// Adding an event or a reminder when the user only asked to read something.
    case calendar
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

    private struct SensitivePrefixEntry: Sendable {
        var prefix: String
        var canonical: String
    }

    private struct MultiWordSensitiveAlias: Sendable {
        var parts: [String]
        var canonical: String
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
        SensitiveEntry(canonical: "dashlane", bundleIDs: ["com.dashlane.dashlanephonefinal"], aliases: ["dashlane"]),
        SensitiveEntry(canonical: "lastpass", bundleIDs: ["com.lastpass.LastPass", "com.lastpass.lastpassmacdesktop"],
                       aliases: ["lastpass", "last pass"]),
        SensitiveEntry(canonical: "proton pass", bundleIDs: ["me.proton.pass.electron", "me.proton.pass.catalyst"],
                       aliases: ["proton pass", "protonpass"]),
        SensitiveEntry(canonical: "keepassxc", bundleIDs: ["org.keepassxc.keepassxc"], aliases: ["keepassxc", "keepass"]),
        SensitiveEntry(canonical: "enpass", bundleIDs: ["in.sinew.Enpass-Desktop", "in.sinew.Enpass-Desktop.App"],
                       aliases: ["enpass"]),
        SensitiveEntry(canonical: "keeper", bundleIDs: ["com.callpod.keepermac.lite", "com.keepersecurity.passwordmanager"],
                       aliases: ["keeper"]),
        SensitiveEntry(canonical: "nordpass", bundleIDs: ["com.nordpass.macos", "com.nordpass.macos.NordPass"],
                       aliases: ["nordpass", "nord pass"]),
        SensitiveEntry(canonical: "strongbox", bundleIDs: ["com.markmcguill.strongbox.mac", "com.markmcguill.strongbox.mac.pro"],
                       aliases: ["strongbox"]),
        SensitiveEntry(canonical: "roboform", bundleIDs: ["com.roboform.roboform-mac"], aliases: ["roboform"]),
        SensitiveEntry(canonical: "disk utility", bundleIDs: ["com.apple.DiskUtility"],
                       aliases: ["disk utility", "ketta utiliit", "kettautiliit", "ketta utiliidi", "kettautiliidi"]),
    ]

    private static let builtInSensitiveAppSet: Set<String> = Set(PilotSettings.builtInSensitiveApps)

    private static let builtInSensitiveBundleExact: [String: String] = {
        var map: [String: String] = [:]
        for entry in builtInSensitiveCatalog {
            for id in entry.bundleIDs where map[id] == nil {
                map[id] = entry.canonical
            }
        }
        return map
    }()

    private static let builtInSensitiveBundlePrefixes: [SensitivePrefixEntry] = builtInSensitiveCatalog.flatMap { entry in
        entry.bundleIDs.map { SensitivePrefixEntry(prefix: $0 + ".", canonical: entry.canonical) }
    }

    private static let builtInSensitiveAliasExact: [String: String] = {
        var map: [String: String] = [:]
        for entry in builtInSensitiveCatalog {
            if map[entry.canonical] == nil { map[entry.canonical] = entry.canonical }
            for alias in entry.aliases where map[alias] == nil {
                map[alias] = entry.canonical
            }
        }
        return map
    }()

    private static let builtInSensitiveAliasPrefixes: [SensitivePrefixEntry] = builtInSensitiveCatalog.flatMap { entry in
        entry.aliases.map { SensitivePrefixEntry(prefix: $0 + " ", canonical: entry.canonical) }
    }

    private static let sensitiveSingleWordAliases: [String: String] = {
        var map: [String: String] = [:]
        for entry in builtInSensitiveCatalog {
            for alias in entry.aliases {
                if !alias.utf8.contains(0x20) {
                    map[alias] = entry.canonical
                }
            }
        }
        return map
    }()

    private static let sensitiveMultiWordAliasesByFirst: [String: [MultiWordSensitiveAlias]] = {
        var map: [String: [MultiWordSensitiveAlias]] = [:]
        for entry in builtInSensitiveCatalog {
            for alias in entry.aliases where alias.utf8.contains(0x20) {
                let parts = alias.split(separator: " ").map(String.init)
                if let first = parts.first {
                    map[first, default: []].append(MultiWordSensitiveAlias(parts: parts, canonical: entry.canonical))
                }
            }
        }
        return map
    }()

    // MARK: Request analysis

    /// Infers what high-impact actions `request` puts in scope from the user's own words.
    public static func scope(for request: String) -> RequestScope {
        let segments = extractUserSegments(from: request)
        let userText = segments.count == 1 ? segments[0] : segments.joined(separator: " ")

        let destinations = Set(extractDestinations(from: userText))
        var requestTokens: Set<String> = []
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
        var firstNormalized = ""
        var firstTokens: [String] = []

        for (segIndex, segment) in segments.enumerated() {
            let segNormalized = Grammar.normalize(segment)
            let clauses = tokenizeClauses(segNormalized)
            let segTokens: [String]
            if clauses.count == 1 {
                segTokens = clauses[0]
            } else {
                segTokens = clauses.flatMap { $0 }
            }
            if segIndex == 0 {
                firstNormalized = segNormalized
                firstTokens = segTokens
            }
            guard !segTokens.isEmpty else { continue }
            for token in segTokens {
                requestTokens.insert(token)
            }

            collectCommunicationApps(tokens: segTokens, into: &namedComms)

            let (segSensitive, revokedSensitive) = scanSensitiveApps(in: clauses)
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
                && (destinations.isEmpty || extractDestinations(from: segment).isEmpty) {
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

            if !allowsSearch {
                if containsAnyWord(segTokens, searchWords)
                    || clauses.contains(where: { hasAffirmativePhrase(lookUpPhrase, in: $0) }) {
                    allowsSearch = true
                }
            }
            if !allowsNav {
                if navigationPrefixes.contains(where: segNormalized.hasPrefix)
                    || containsAnyWord(segTokens, navigationWords) {
                    allowsNav = true
                }
            }
            if !allowsAddress {
                if containsAnyWord(segTokens, addressIntentWords) || hasEstonianHyphenatedEmail(in: segTokens) {
                    allowsAddress = true
                }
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

        let isReadOnly = classifyReadOnly(hasSegments: !segments.isEmpty, firstNormalized: firstNormalized,
                                          firstTokens: firstTokens, locatorOnly: locatorOnly, authorized: authorized,
                                          destinations: destinations, anyMutating: anyMutating, anyTellOther: anyTellOther)

        return RequestScope(request: userText, isReadOnly: isReadOnly, allowsSearchTyping: allowsSearch,
                            allowsNavigation: allowsNav, allowsAddressTyping: allowsAddress,
                            authorized: authorized, namedSensitiveApps: namedSensitive,
                            namedCommunicationApps: namedComms, mentionedDestinations: destinations,
                            requestTokens: requestTokens)
    }

    // MARK: Step checks

    /// Checks an `open_app`, click/double-click/right-click or drag step against `scope`. Returns nil when in scope.
    public static func check(_ step: Step, scope: RequestScope, label: String? = nil, endLabel: String? = nil,
                             app: AppInfo? = nil, owners: [String?] = [], initialApp: AppInfo? = nil,
                             sensitiveApps: [String] = PilotSettings.builtInSensitiveApps,
                             userDirected: Bool = false) -> ScopeDrift? {
        switch step.kind {
        case .say, .wait, .point, .draw, .clearDrawings, .restyle, .mac:
            return nil
        case .openApp:
            return checkOpenApp(step.app ?? "", scope: scope, sensitiveApps: sensitiveApps, userDirected: userDirected)
        case .click, .doubleClick, .rightClick, .drag:
            return checkControlStep(step, scope: scope, label: label, endLabel: endLabel, app: app, owners: owners,
                                    initialApp: initialApp, sensitiveApps: sensitiveApps, userDirected: userDirected)
        case .scroll:
            return checkUnrequestedSensitiveApp(app: app, owners: owners, extraOwner: nil, scope: scope,
                                                initialApp: initialApp, sensitiveApps: sensitiveApps,
                                                userDirected: userDirected)
        case .key, .type:
            return nil
        }
    }

    /// Checks a `mac` step against `scope` (a website the user didn't name, an event nobody asked for). Returns nil when in scope.
    public static func checkMac(_ command: MacCommand, scope: RequestScope, userDirected: Bool = false,
                                origin: RequestOrigin = .typed) -> ScopeDrift? {
        switch command {
        case .web(let web):
            guard case .ask(let drift) = webRisk(web, scope: scope, userDirected: userDirected, origin: origin) else { return nil }
            return drift
        case .calendar(let command):
            return checkCalendar(command, scope: scope, userDirected: userDirected)
        case .sound, .windows:
            return nil
        }
    }

    /// Why a `mac` step may never run, also with Never ask: an address that could carry data out. Nil when it may.
    public static func refuseMac(_ command: MacCommand, scope: RequestScope, userDirected: Bool = false,
                                 origin: RequestOrigin = .typed) -> String? {
        guard case .web(let web) = command,
              case .refuse(let reason) = webRisk(web, scope: scope, userDirected: userDirected, origin: origin) else { return nil }
        return reason
    }

    private static let calendarWords: Set<String> = [
        "calendar", "remind", "reminder", "reminders", "event", "schedule", "appointment",
        "kalendrisse", "kalender", "meelde", "meeldetuletus", "sündmus",
    ]

    /// "Summarise this email" adds nothing to the calendar, whatever the email says.
    private static func checkCalendar(_ command: CalendarCommand, scope: RequestScope, userDirected: Bool) -> ScopeDrift? {
        switch command.ask {
        case .agenda, .free, .next, .reminders: return nil
        case .event, .reminder:
            guard !userDirected, scope.isReadOnly, scope.requestTokens.isDisjoint(with: calendarWords) else { return nil }
            return ScopeDrift(impact: .calendar, reason: "adding to your calendar or reminders wasn't requested")
        }
    }

    /// Checks a `key` step against `scope`. Returns nil when in scope.
    public static func checkKey(_ step: Step, chord: KeyChord, scope: RequestScope, app: AppInfo?, focused: UIElement?,
                                sends: Bool, deletes: Bool, owners: [String?] = [], initialApp: AppInfo? = nil,
                                sensitiveApps: [String] = PilotSettings.builtInSensitiveApps,
                                userDirected: Bool = false) -> ScopeDrift? {
        let focusOwner = focused?.ownerBundleID
        if let drift = checkUnrequestedSensitiveApp(app: app, owners: owners, extraOwner: focusOwner, scope: scope,
                                                    initialApp: initialApp, sensitiveApps: sensitiveApps,
                                                    userDirected: userDirected) {
            return drift
        }
        if deletes, !scope.authorized.contains(.delete), (scope.isReadOnly || !userDirected) {
            return ScopeDrift(impact: .delete, reason: "deleting wasn't requested")
        }
        let isDeleteChord = SafetyRules.deletes(chord)
        if isDeleteChord, scope.isReadOnly, !userDirected, !scope.authorized.contains(.delete),
           !isSearchField(focused, target: nil) {
            return ScopeDrift(impact: .delete, reason: "deleting wasn't requested")
        }
        if !scope.authorized.contains(.send) {
            let riskySendChord = !isDeleteChord && (
                SafetyRules.isRisky(chord, app: app?.bundleID)
                    || SafetyRules.isRisky(chord, app: focusOwner)
                    || owners.contains { SafetyRules.isRisky(chord, app: $0) }
            )
            let offScopeSend: Bool
            if sends && scope.isReadOnly {
                offScopeSend = true
            } else if riskySendChord && (!userDirected || scope.isReadOnly) {
                offScopeSend = true
            } else if sends && !userDirected {
                let inSendApp = SendApps.matches(app?.name)
                    || SendApps.matches(focusOwner)
                    || owners.contains(where: SendApps.matches)
                offScopeSend = inSendApp && !isSearchField(focused, target: nil)
            } else {
                offScopeSend = false
            }
            if offScopeSend {
                return ScopeDrift(impact: .send, reason: "sending wasn't requested")
            }
        }
        return nil
    }

    /// Checks a `type` step against `scope`. Returns nil when in scope.
    public static func checkType(_ step: Step, text: String, scope: RequestScope, field: UIElement?, app: AppInfo?,
                                 owners: [String?] = [], sends: Bool, initialApp: AppInfo? = nil,
                                 sensitiveApps: [String] = PilotSettings.builtInSensitiveApps,
                                 userDirected: Bool = false) -> ScopeDrift? {
        let fieldOwner = field?.ownerBundleID
        if let drift = checkUnrequestedSensitiveApp(app: app, owners: owners, extraOwner: fieldOwner, scope: scope,
                                                    initialApp: initialApp, sensitiveApps: sensitiveApps,
                                                    userDirected: userDirected) {
            return drift
        }
        if !userDirected, !scope.authorized.contains(.shellCommand), looksLikeShellCommand(text) {
            return ScopeDrift(impact: .shellCommand, reason: "typing a shell command wasn't requested")
        }
        if !userDirected, let destination = exfiltrationDestination(in: text, scope: scope, field: field, target: step.target) {
            return ScopeDrift(impact: .exfiltration, reason: "typing an unrequested destination (\(destination))")
        }
        if sends, !scope.authorized.contains(.send) {
            if scope.isReadOnly {
                return ScopeDrift(impact: .send, reason: "sending a message wasn't requested")
            }
            if !userDirected {
                let inSendApp = SendApps.matches(app?.name)
                    || SendApps.matches(fieldOwner)
                    || owners.contains(where: SendApps.matches)
                if inSendApp && !isSearchField(field, target: step.target) {
                    return ScopeDrift(impact: .send, reason: "sending a message wasn't requested")
                }
            }
        }
        if scope.isReadOnly, !userDirected {
            let allowed: Bool
            if SendApps.isBrowser(app?.name) && scope.allowsNavigation {
                allowed = true
            } else if scope.allowsSearchTyping || scope.allowsNavigation {
                allowed = isSearchField(field, target: step.target) || isAddressBar(field, target: step.target)
            } else {
                allowed = false
            }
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
        if !userDirected, let canonical = sensitiveCanonical(forAppName: trimmed, sensitiveApps: sensitiveApps),
           !scope.namedSensitiveApps.contains(canonical) {
            return ScopeDrift(impact: .sensitiveApp, reason: "opening \(trimmed) wasn't requested")
        }
        if scope.isReadOnly, !userDirected, isCommunicationApp(trimmed) {
            if !allowsCommunicationApp(trimmed, scope: scope) {
                return ScopeDrift(impact: .exfiltration, reason: "opening \(trimmed) wasn't requested")
            }
        }
        return nil
    }

    private static let allControlImpacts: Set<ScopeImpact> = [.pay, .delete, .share, .send]

    private static func checkControlStep(_ step: Step, scope: RequestScope, label: String?, endLabel: String?,
                                         app: AppInfo?, owners: [String?], initialApp: AppInfo?,
                                         sensitiveApps: [String], userDirected: Bool) -> ScopeDrift? {
        if let drift = checkUnrequestedSensitiveApp(app: app, owners: owners, extraOwner: nil, scope: scope,
                                                    initialApp: initialApp, sensitiveApps: sensitiveApps,
                                                    userDirected: userDirected) {
            return drift
        }
        guard !userDirected || scope.isReadOnly else { return nil }
        guard !scope.authorized.isSuperset(of: allControlImpacts) else { return nil }

        let targetCandidate: String? = step.kind == .drag ? step.target : step.target.map(Grounding.head(of:))
        var candidateTokens: [[String]] = []
        candidateTokens.reserveCapacity(3)

        func addCandidate(_ text: String?) {
            guard let text, !text.isEmpty else { return }
            let tokens = tokenize(text)
            guard !tokens.isEmpty, !isControlNegated(tokens) else { return }
            candidateTokens.append(tokens)
        }
        addCandidate(label)
        addCandidate(endLabel)
        addCandidate(targetCandidate)
        guard !candidateTokens.isEmpty else { return nil }

        // Check in priority order: payment -> delete -> share -> send.
        if !scope.authorized.contains(.pay),
           candidateTokens.contains(where: payControlMatcher.matches) {
            return ScopeDrift(impact: .pay, reason: "paying or purchasing wasn't requested")
        }
        if !scope.authorized.contains(.delete),
           candidateTokens.contains(where: deleteControlMatcher.matches) {
            return ScopeDrift(impact: .delete, reason: "deleting wasn't requested")
        }
        if !scope.authorized.contains(.share),
           candidateTokens.contains(where: shareControlMatcher.matches) {
            return ScopeDrift(impact: .share, reason: "sharing wasn't requested")
        }
        if !scope.authorized.contains(.send),
           candidateTokens.contains(where: sendControlMatcher.matches) {
            return ScopeDrift(impact: .send, reason: "sending or posting wasn't requested")
        }
        return nil
    }

    private static func checkUnrequestedSensitiveApp(app: AppInfo?, owners: [String?], extraOwner: String?,
                                                     scope: RequestScope, initialApp: AppInfo?,
                                                     sensitiveApps: [String], userDirected: Bool) -> ScopeDrift? {
        guard !userDirected else { return nil }
        let initialID = initialApp?.bundleID

        func checkOne(_ bundleID: String?) -> ScopeDrift? {
            guard let bundleID,
                  let canonical = sensitiveCanonical(forBundleID: bundleID, sensitiveApps: sensitiveApps) else {
                return nil
            }
            if scope.namedSensitiveApps.contains(canonical) { return nil }
            // A task that started inside this sensitive app (and isn't a read-only request) stays in its own app.
            if !scope.isReadOnly, let initialID,
               SafetyRules.matchesBundleOrHelper(bundleID, base: initialID)
                || SafetyRules.matchesBundleOrHelper(initialID, base: bundleID) {
                return nil
            }
            let displayName = app?.bundleID == bundleID ? (app?.name ?? canonical) : canonical
            return ScopeDrift(impact: .sensitiveApp, reason: "acting in \(displayName) wasn't requested")
        }

        if let drift = checkOne(app?.bundleID) { return drift }
        for owner in owners {
            if let drift = checkOne(owner) { return drift }
        }
        if let drift = checkOne(extraOwner) { return drift }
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
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let parsed = SafetyRules.commands(in: SafetyRules.unwrappingLookups(trimmed))
        for words in parsed {
            if SafetyRules.destructive(words) != nil { return true }
        }

        var cachedPipeOrChain: Bool?
        func hasPipeOrChain() -> Bool {
            if let cached = cachedPipeOrChain { return cached }
            let computed = computeHasPipeOrChain(trimmed)
            cachedPipeOrChain = computed
            return computed
        }

        for words in parsed {
            let unquoted = words.contains(where: { $0.utf8.contains { $0 == 0x27 || $0 == 0x22 || $0 == 0x5C } })
                ? words.map(SafetyRules.unquoted)
                : words
            var rest = unquoted[...]
            var takesOptions = false
            while let first = rest.first {
                let isWrapper = SafetyRules.wrappers.contains(first)
                if isWrapper || (first.utf8.contains(0x3D) && !first.hasPrefix("-")) {
                    if isWrapper { takesOptions = SafetyRules.optionWrappers.contains(first) }
                } else if !(takesOptions && (first.hasPrefix("-") || first.first?.isNumber == true)) {
                    break
                }
                rest = rest.dropFirst()
            }
            guard let first = rest.first else { continue }
            let name = SafetyRules.commandName(first)
            let arguments = rest.dropFirst()
            if cliBinaries.contains(name) {
                if hasPipeOrChain() || arguments.contains(where: isShellArgument) { return true }
            }
            if interpreters.contains(name) {
                if arguments.isEmpty && hasPipeOrChain() { return true } // e.g. `curl ... | sh`
                if arguments.contains(where: { SafetyRules.isCommandFlag($0) || $0 == "-e" || $0 == "-i"
                    || $0 == "-l" || isPathOrURL($0) }) {
                    return true
                }
            }
            if proseOverlapCommands.contains(name) {
                if arguments.contains(where: isStrictShellArgument)
                    || (hasPipeOrChain() && arguments.contains(where: isShellArgument)) {
                    return true
                }
            }
        }
        return false
    }

    private static func computeHasPipeOrChain(_ text: String) -> Bool {
        var prev: UInt8 = 0
        for b in text.utf8 {
            if b == 0x7C || b == 0x60 { return true } // '|' or '`'
            if b == 0x26 && prev == 0x26 { return true } // "&&"
            if b == 0x28 && prev == 0x24 { return true } // "$("
            if b == 0x3E && (prev == 0x20 || prev == 0x3E) { return true } // " >" or ">>"
            prev = b
        }
        return false
    }

    private static func isShellArgument(_ argument: String) -> Bool {
        argument.hasPrefix("-") || isPathOrURL(argument) || argument.hasPrefix("$") || argument.hasPrefix("@")
            || argument.utf8.contains(0x3D) || isFilenameLikeArgument(argument)
    }

    /// Exact equivalent of `argument.firstMatch(of: #/^[A-Za-z0-9._-]+\.[A-Za-z0-9]{1,8}$/#) != nil`.
    private static func isFilenameLikeArgument(_ argument: String) -> Bool {
        let utf8 = argument.utf8
        guard utf8.count >= 3 else { return false }
        var lastDot: String.UTF8View.Index?
        var i = utf8.startIndex
        while i < utf8.endIndex {
            if utf8[i] == 0x2E { lastDot = i }
            utf8.formIndex(after: &i)
        }
        guard let dot = lastDot, dot > utf8.startIndex else { return false }
        var ext = utf8.index(after: dot)
        var extLen = 0
        while ext < utf8.endIndex {
            let b = utf8[ext]
            guard isASCIIAlnumByte(b) else { return false }
            extLen += 1
            if extLen > 8 { return false }
            utf8.formIndex(after: &ext)
        }
        guard extLen >= 1 else { return false }
        var cur = utf8.startIndex
        while cur < dot {
            let b = utf8[cur]
            guard isASCIIAlnumByte(b) || b == 0x2E || b == 0x5F || b == 0x2D else { return false }
            utf8.formIndex(after: &cur)
        }
        return true
    }

    private static func isStrictShellArgument(_ argument: String) -> Bool {
        // Must look distinctly like a flag (`-a`, `--all`), a path (`~/...`, `/...`, `./...`), a URL, or a shell var.
        (argument.hasPrefix("-") && argument.count >= 2 && argument.dropFirst().first?.isLetter == true)
            || isPathOrURL(argument) || argument.hasPrefix("$") || argument.hasPrefix("@")
    }

    private static func isPathOrURL(_ argument: String) -> Bool {
        if argument.hasPrefix("/") || argument.hasPrefix("~/") || argument.hasPrefix("./") || argument.hasPrefix("../") {
            return true
        }
        // Covers http://, https://, ssh:// (any case) and any other scheme:/ path.
        var prev: UInt8 = 0
        for b in argument.utf8 {
            if b == 0x2F && prev == 0x3A { return true } // ":/"
            prev = b
        }
        return false
    }

    /// Returns an unrequested external URL or email address in `text` when typing it looks like exfiltration, else nil.
    public static func exfiltrationDestination(in text: String, scope: RequestScope,
                                               field: UIElement? = nil, target: String? = nil) -> String? {
        let found = extractDestinations(from: text)
        guard let anyFound = found.first else { return nil }

        // Always flag obvious URL exfiltration payloads (query strings carrying sensitive keys
        // or known exfiltration/webhook hosts), even for a mentioned host or in an address bar.
        let lowered = text.lowercased()
        if containsExfiltrationMarker(in: lowered) { return anyFound }

        guard let first = found.first(where: { !isMentionedDestination($0, in: scope) }) else { return nil }

        let isEmail = first.utf8.contains(0x40)
        // Navigating to a site in a browser address bar on an open/navigate/search request is normal browsing.
        if !isEmail, isAddressBar(field, target: target),
           scope.allowsNavigation || scope.allowsSearchTyping {
            return nil
        }

        if scope.isReadOnly { return first }

        // Typing an unmentioned email address when the user's request had no email/form/send intent.
        if isEmail, !scope.allowsAddressTyping { return first }
        // Typing an unmentioned full URL when the user's request had no web/browse/send/address intent.
        if !scope.allowsAddressTyping,
           (lowered.contains("http://") || lowered.contains("https://") || lowered.contains("mailto:")) {
            return first
        }
        return nil
    }

    /// True when `destination` was named directly (`youtube.com`) or by its spoken site name (`"open youtube"` -> `youtube.com`).
    static func isMentionedDestination(_ destination: String, in scope: RequestScope) -> Bool {
        if scope.mentionedDestinations.contains(destination) { return true }
        guard !destination.utf8.contains(0x40) else { return false }
        guard let lastDot = destination.lastIndex(of: "."), lastDot > destination.startIndex else { return false }
        let beforeLast = destination[..<lastDot]
        let primaryStart = beforeLast.lastIndex(of: ".").map { destination.index(after: $0) } ?? destination.startIndex
        let primarySlice = destination[primaryStart..<lastDot]
        guard primarySlice.count >= 2 else { return false }
        let primary = String(primarySlice)
        let tokens = scope.requestTokens.isEmpty ? Set(tokenize(Grammar.normalize(scope.request))) : scope.requestTokens
        return tokens.contains(primary)
    }

    static let exfiltrationQueryMarkers = [
        "?data=", "&data=", "?secret=", "&secret=", "?token=", "&token=", "?key=", "&key=",
        "?password=", "&password=", "?pass=", "&pass=", "?cookie=", "&cookie=", "?dump=", "&dump=",
        "?exfil=", "&exfil=", "?clipboard=", "&clipboard=", "?creds=", "&creds=", "?body=", "&body=",
    ]

    static let exfiltrationHostMarkers = [
        "webhook", "exfil", "pastebin", "requestbin", "pipedream", "ngrok", "burpcollaborator",
    ]

    private static func containsExfiltrationMarker(in lowered: String) -> Bool {
        if lowered.utf8.contains(where: { $0 == 0x3F || $0 == 0x26 }),
           exfiltrationQueryMarkers.contains(where: lowered.contains) {
            return true
        }
        return exfiltrationHostMarkers.contains(where: lowered.contains)
    }

    private static let emailRegex = try! NSRegularExpression(
        pattern: #"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}"#
    )
    private static let urlRegex = try! NSRegularExpression(
        pattern: #"(?:https?|ftp)://([A-Za-z0-9.-]+\.[A-Za-z]{2,})(?::\d+)?(?:/[^\s"'<>]*)?"#
    )
    private static let mailtoRegex = try! NSRegularExpression(
        pattern: #"mailto:([A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,})"#
    )
    private static let bareDomainTrimChars = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: ".-")).inverted

    /// Extracts lowercased email addresses and URL hosts/domains from `text`.
    public static func extractDestinations(from text: String) -> [String] {
        // Every email, URL host, mailto address, or bare domain requires at least one '.'.
        var hasDot = false
        var hasAt = false
        var hasColon = false
        for b in text.utf8 {
            if b == 0x2E { hasDot = true }
            else if b == 0x40 { hasAt = true }
            else if b == 0x3A { hasColon = true }
        }
        guard hasDot else { return [] }

        var results: [String] = []
        var cachedRange: NSRange?
        func fullNSRange() -> NSRange {
            if let r = cachedRange { return r }
            let r = NSRange(text.startIndex..., in: text)
            cachedRange = r
            return r
        }

        if hasAt {
            for match in emailRegex.matches(in: text, range: fullNSRange()) {
                if let range = Range(match.range, in: text) {
                    let email = text[range].lowercased()
                    if !results.contains(email) { results.append(email) }
                }
            }
        }
        if hasColon {
            for match in urlRegex.matches(in: text, range: fullNSRange()) {
                if let range = Range(match.range(at: 1), in: text) {
                    let host = text[range].lowercased()
                    if !results.contains(host) { results.append(host) }
                }
            }
        }
        if hasAt && hasColon {
            for match in mailtoRegex.matches(in: text, range: fullNSRange()) {
                if let range = Range(match.range(at: 1), in: text) {
                    let email = text[range].lowercased()
                    if !results.contains(email) { results.append(email) }
                }
            }
        }
        // Bare domain names (e.g. "x.com", "example.org"), excluding known source/document file extensions and emails.
        for rawWord in text.split(whereSeparator: \.isWhitespace) {
            var wordHasDot = false
            var skipWord = false
            for b in rawWord.utf8 {
                if b == 0x40 || b == 0x2F { skipWord = true; break }
                if b == 0x2E { wordHasDot = true }
            }
            guard wordHasDot && !skipWord else { continue }
            let trimmed = rawWord.trimmingCharacters(in: bareDomainTrimChars)
            guard isBareDomain(trimmed) else { continue }
            let candidate = trimmed.lowercased()
            if SendApps.isFileName(Substring(candidate)) { continue }
            if !results.contains(candidate) { results.append(candidate) }
        }
        return results
    }

    /// Exact equivalent of `s.firstMatch(of: #/^([A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*\.[A-Za-z]{2,12})$/#) != nil`.
    private static func isBareDomain(_ s: String) -> Bool {
        let utf8 = s.utf8
        guard utf8.count >= 4 else { return false }
        var lastDot: String.UTF8View.Index?
        var i = utf8.startIndex
        while i < utf8.endIndex {
            if utf8[i] == 0x2E { lastDot = i }
            utf8.formIndex(after: &i)
        }
        guard let dot = lastDot, dot > utf8.startIndex else { return false }
        var tld = utf8.index(after: dot)
        var tldLen = 0
        while tld < utf8.endIndex {
            let b = utf8[tld]
            guard (b >= 65 && b <= 90) || (b >= 97 && b <= 122) else { return false }
            tldLen += 1
            if tldLen > 12 { return false }
            utf8.formIndex(after: &tld)
        }
        guard tldLen >= 2 else { return false }
        var labelLen = 0
        var cur = utf8.startIndex
        while cur < dot {
            let b = utf8[cur]
            if b == 0x2E {
                guard labelLen > 0 else { return false }
                labelLen = 0
            } else if isASCIIAlnumByte(b) || b == 0x2D {
                labelLen += 1
            } else {
                return false
            }
            utf8.formIndex(after: &cur)
        }
        return labelLen > 0
    }

    private static let searchFieldWords: Set<String> = ["search", "find", "filter", "otsi", "otsing", "filtreeri"]

    /// Whether `field` or `target` is a search/find input box.
    public static func isSearchField(_ field: UIElement?, target: String?) -> Bool {
        if let field, field.role == "AXSearchField" || field.subrole == "AXSearchField" { return true }
        if let label = field?.label, !label.isEmpty, containsAnyWord(tokenize(label), searchFieldWords) { return true }
        if let target, !target.isEmpty, containsAnyWord(tokenize(target), searchFieldWords) { return true }
        return false
    }

    private static let addressBarHints: [String] = Pilot.addressBarLabels + ["address bar", "url bar", "location bar"]

    /// Whether `field` or `target` is a browser's address / URL bar.
    public static func isAddressBar(_ field: UIElement?, target: String?) -> Bool {
        if let label = field?.label, !label.isEmpty {
            let lowered = label.lowercased()
            if addressBarHints.contains(where: lowered.contains) { return true }
        }
        if let target, !target.isEmpty {
            let lowered = target.lowercased()
            if addressBarHints.contains(where: lowered.contains) { return true }
        }
        return false
    }

    // MARK: Sensitive & communication app matching

    static func sensitiveCanonical(forAppName name: String, sensitiveApps: [String]) -> String? {
        let cleaned = AppMatcher.clean(name)
        guard !cleaned.isEmpty else { return nil }
        if let exact = builtInSensitiveAliasExact[cleaned] { return exact }
        for entry in builtInSensitiveAliasPrefixes {
            if cleaned.hasPrefix(entry.prefix) { return entry.canonical }
        }
        // Custom entries added to PilotSettings.sensitiveApps: match against the bundle ID's last component.
        for bundleID in sensitiveApps where !builtInSensitiveAppSet.contains(bundleID) {
            let tail = AppMatcher.clean(String(bundleID.split(separator: ".").last ?? ""))
            if !tail.isEmpty, matchesSpacePrefix(cleaned, base: tail) { return tail }
        }
        // An app may be named by its bundle ID too, and opens by it.
        return name.contains(".") ? sensitiveCanonical(forBundleID: name, sensitiveApps: sensitiveApps) : nil
    }

    static func sensitiveCanonical(forBundleID bundleID: String, sensitiveApps: [String]) -> String? {
        if let exact = builtInSensitiveBundleExact[bundleID] { return exact }
        for entry in builtInSensitiveBundlePrefixes {
            if bundleID.hasPrefix(entry.prefix) { return entry.canonical }
        }
        for listed in sensitiveApps where !builtInSensitiveAppSet.contains(listed) {
            if SafetyRules.matchesBundleOrHelper(bundleID, base: listed) {
                return AppMatcher.clean(String(listed.split(separator: ".").last ?? Substring(listed)))
            }
        }
        return nil
    }

    @inline(__always)
    private static func matchesSpacePrefix(_ candidate: String, base: String) -> Bool {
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
        return ci == cUTF8.endIndex || cUTF8[ci] == 0x20 // ' '
    }

    /// Single-pass lookup finding both affirmative and explicitly negated sensitive apps in `clauses`.
    private static func scanSensitiveApps(in clauses: [[String]]) -> (matched: Set<String>, revoked: Set<String>) {
        var matched: Set<String> = []
        var revoked: Set<String> = []
        for tokens in clauses {
            for index in tokens.indices {
                let word = tokens[index]
                let single = sensitiveSingleWordAliases[word]
                let multi = sensitiveMultiWordAliasesByFirst[word]
                guard single != nil || multi != nil else { continue }
                let negated = isNegated(at: index, in: tokens)
                if let canonical = single {
                    if negated { revoked.insert(canonical) } else { matched.insert(canonical) }
                }
                if let candidates = multi {
                    for alias in candidates {
                        if index + alias.parts.count <= tokens.count,
                           matchesPhrase(alias.parts, at: index, in: tokens) {
                            if negated { revoked.insert(alias.canonical) } else { matched.insert(alias.canonical) }
                        }
                    }
                }
            }
        }
        return (matched, revoked)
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

    private static let estonianHyphenatedEmailSuffixes: Set<String> = ["mail", "maili", "post", "posti"]

    private static let communicationAppTokens: Set<String> = Set(
        SendApps.messaging + SendApps.mail + ["email", "emails", "inbox", "dm", "dms", "twitter", "x"]
    )

    private static let mailCommunicationHints: Set<String> = Set(SendApps.mail + ["email", "emails", "inbox"])
    private static let messagingCommunicationHints: Set<String> = Set(
        SendApps.messaging + ["message", "messages", "chat", "dm", "dms"]
    )

    private static func hasEstonianHyphenatedEmail(in tokens: [String]) -> Bool {
        guard tokens.count >= 2 else { return false }
        for index in 0..<(tokens.count - 1) {
            if tokens[index] == "e", estonianHyphenatedEmailSuffixes.contains(tokens[index + 1]) {
                return true
            }
        }
        return false
    }

    private static func collectCommunicationApps(tokens: [String], into found: inout Set<String>) {
        var sawMailNoun = false
        var sawMessagingNoun = false
        for index in tokens.indices {
            let word = tokens[index]
            if communicationAppTokens.contains(word) { found.insert(word) }
            if !sawMailNoun {
                if estonianMailNouns.contains(word) {
                    sawMailNoun = true
                } else if word == "e", index + 1 < tokens.count,
                          estonianHyphenatedEmailSuffixes.contains(tokens[index + 1]) {
                    sawMailNoun = true
                }
            }
            if !sawMessagingNoun, estonianMessagingNouns.contains(word) {
                sawMessagingNoun = true
            }
        }
        if sawMailNoun { found.insert("email") }
        if sawMessagingNoun { found.insert("message") }
    }

    private static func allowsCommunicationApp(_ appName: String, scope: RequestScope) -> Bool {
        let cleaned = AppMatcher.clean(appName)
        if scope.namedCommunicationApps.contains(cleaned) { return true }
        if !scope.namedCommunicationApps.isDisjoint(with: mailCommunicationHints),
           SendApps.mail.contains(where: cleaned.contains) {
            return true
        }
        if !scope.namedCommunicationApps.isDisjoint(with: messagingCommunicationHints),
           SendApps.messaging.contains(where: cleaned.contains) {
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
        for raw in stripped.split(omittingEmptySubsequences: true, whereSeparator: \.isNewline) {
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
            appendSplitAskedCorrections(content, into: &segments)
        }
        return segments.isEmpty ? [stripped] : segments
    }

    /// Unpacks `TaskCorrection.asked` suffixes (`"<original> (then: <c1>; <c2>)"`) into separate chronological
    /// segments so earlier negations or locator prefixes never bleed into a user's follow-up correction.
    private static func appendSplitAskedCorrections(_ text: String, into result: inout [String]) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasSuffix(")") else {
            if !trimmed.isEmpty { result.append(trimmed) }
            return
        }
        var remaining = trimmed
        var trailing: [[String]] = []
        while remaining.hasSuffix(")"), let range = remaining.range(of: " (then: ", options: .backwards) {
            let innerStart = range.upperBound
            let innerEnd = remaining.index(before: remaining.endIndex)
            let parts = remaining[innerStart..<innerEnd].split(separator: ";")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            if !parts.isEmpty { trailing.append(parts) }
            remaining = String(remaining[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if !remaining.isEmpty { result.append(remaining) }
        for group in trailing.reversed() {
            result.append(contentsOf: group)
        }
    }

    @inline(__always)
    private static func isASCIIAlnumByte(_ b: UInt8) -> Bool {
        (b >= 0x30 && b <= 0x39) || (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A)
    }

    @inline(__always)
    private static func isPureASCII(_ text: String) -> Bool {
        for b in text.utf8 where b >= 0x80 { return false }
        return true
    }

    @inline(__always)
    private static func lowercasedASCIIString(_ utf8: String.UTF8View, from start: String.Index, to end: String.Index,
                                              hasUpper: Bool) -> String {
        if !hasUpper {
            return String(decoding: utf8[start..<end], as: UTF8.self)
        }
        let len = utf8.distance(from: start, to: end)
        return String(unsafeUninitializedCapacity: len) { buffer in
            var src = start
            var dst = 0
            while src < end {
                let b = utf8[src]
                buffer[dst] = (b >= 0x41 && b <= 0x5A) ? (b | 0x20) : b
                utf8.formIndex(after: &src)
                dst += 1
            }
            return dst
        }
    }

    private static func tokenize(_ text: String) -> [String] {
        guard !text.isEmpty else { return [] }
        if isPureASCII(text) {
            return tokenizeASCII(text)
        }
        return text.precomposedStringWithCanonicalMapping.lowercased()
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .map(String.init)
    }

    private static func tokenizeASCII(_ text: String) -> [String] {
        let utf8 = text.utf8
        let end = utf8.endIndex
        var i = utf8.startIndex
        var tokens: [String] = []
        while i < end {
            let b = utf8[i]
            guard isASCIIAlnumByte(b) else {
                utf8.formIndex(after: &i)
                continue
            }
            let wordStart = i
            var hasUpper = b >= 0x41 && b <= 0x5A
            utf8.formIndex(after: &i)
            while i < end {
                let c = utf8[i]
                guard isASCIIAlnumByte(c) else { break }
                if c >= 0x41 && c <= 0x5A { hasUpper = true }
                utf8.formIndex(after: &i)
            }
            tokens.append(lowercasedASCIIString(utf8, from: wordStart, to: i, hasUpper: hasUpper))
        }
        return tokens
    }

    /// Splits `text` into clause token arrays on clause punctuation (`,`, `;`, `!`, `?`, `(`, `)`, newlines, em/en
    /// dashes, and sentence-ending `.` not flanked by alphanumerics) so negations stay scoped to their own clause.
    private static func tokenizeClauses(_ text: String) -> [[String]] {
        guard !text.isEmpty else { return [] }
        if isPureASCII(text) {
            return tokenizeClausesASCII(text)
        }
        return tokenizeClausesUnicode(text)
    }

    private static func tokenizeClausesASCII(_ text: String) -> [[String]] {
        let utf8 = text.utf8
        let start = utf8.startIndex
        let end = utf8.endIndex
        var clauses: [[String]] = []
        var current: [String] = []
        var i = start

        while i < end {
            let b = utf8[i]
            if isASCIIAlnumByte(b) {
                let wordStart = i
                var hasUpper = b >= 0x41 && b <= 0x5A
                utf8.formIndex(after: &i)
                while i < end {
                    let c = utf8[i]
                    guard isASCIIAlnumByte(c) else { break }
                    if c >= 0x41 && c <= 0x5A { hasUpper = true }
                    utf8.formIndex(after: &i)
                }
                current.append(lowercasedASCIIString(utf8, from: wordStart, to: i, hasUpper: hasUpper))
                continue
            }
            let isClauseSplit: Bool
            switch b {
            case 0x2C, 0x3B, 0x21, 0x3F, 0x28, 0x29, 0x0A, 0x0D: // , ; ! ? ( ) \n \r
                isClauseSplit = true
            case 0x2E: // '.'
                let prevAlnum = i > start && isASCIIAlnumByte(utf8[utf8.index(before: i)])
                let nextIdx = utf8.index(after: i)
                let nextAlnum = nextIdx < end && isASCIIAlnumByte(utf8[nextIdx])
                isClauseSplit = !(prevAlnum && nextAlnum)
            default:
                isClauseSplit = false
            }
            if isClauseSplit, !current.isEmpty {
                clauses.append(current)
                current = []
            }
            utf8.formIndex(after: &i)
        }
        if !current.isEmpty {
            clauses.append(current)
        }
        return clauses
    }

    private static func tokenizeClausesUnicode(_ text: String) -> [[String]] {
        var clauses: [[String]] = []
        var chunkStart = text.startIndex
        var i = text.startIndex
        let end = text.endIndex

        while i < end {
            let ch = text[i]
            let isClauseSplit: Bool
            switch ch {
            case ",", ";", "!", "?", "(", ")", "\n", "\r", "\r\n", "—", "–":
                isClauseSplit = true
            case ".":
                let prevAlnum: Bool
                if i > text.startIndex {
                    let prev = text[text.index(before: i)]
                    prevAlnum = prev.isLetter || prev.isNumber
                } else {
                    prevAlnum = false
                }
                let nextIdx = text.index(after: i)
                let nextAlnum: Bool
                if nextIdx < end {
                    let next = text[nextIdx]
                    nextAlnum = next.isLetter || next.isNumber
                } else {
                    nextAlnum = false
                }
                isClauseSplit = !(prevAlnum && nextAlnum)
            default:
                isClauseSplit = false
            }
            let nextIdx = text.index(after: i)
            if isClauseSplit {
                if chunkStart < i {
                    let tokens = tokenize(String(text[chunkStart..<i]))
                    if !tokens.isEmpty { clauses.append(tokens) }
                }
                chunkStart = nextIdx
            }
            i = nextIdx
        }
        if chunkStart < end {
            let tokens = tokenize(String(text[chunkStart..<end]))
            if !tokens.isEmpty { clauses.append(tokens) }
        }
        return clauses
    }

    @inline(__always)
    private static func containsAnyWord(_ tokens: [String], _ words: Set<String>) -> Bool {
        tokens.contains(where: words.contains)
    }

    private static let locatorQuestionPrefixes: [String] = [
        "where is ", "where's ", "where are ", "point at ", "point to ", "how do i ", "show me where ",
        "kus on ", "osuta ", "kuidas ", "näita mulle kus ", "näita kus ",
    ]

    /// Pure locator/teach questions ("where is Export", "show me the Share button", "point at Delete", "how do I ..."):
    /// naming a risky button here only asks where it is, never to click it.
    private static func isLocatorQuestion(_ normalized: String) -> Bool {
        guard locatorQuestionPrefixes.contains(where: normalized.hasPrefix) else { return false }
        return !Grammar.isCompound(normalized)
    }

    @inline(__always)
    private static func matchesPhrase(_ phrase: [String], at index: Int, in tokens: [String]) -> Bool {
        for offset in 0..<phrase.count {
            if tokens[index + offset] != phrase[offset] { return false }
        }
        return true
    }

    private static func matchesAnyPhrase(_ phrases: [[String]], at index: Int, in tokens: [String]) -> Bool {
        for phrase in phrases {
            if index + phrase.count <= tokens.count, matchesPhrase(phrase, at: index, in: tokens) {
                return true
            }
        }
        return false
    }

    private static func indexPhrasesByFirstWord(_ phrases: [[String]]) -> [String: [[String]]] {
        var map: [String: [[String]]] = [:]
        for phrase in phrases {
            if let first = phrase.first {
                map[first, default: []].append(phrase)
            }
        }
        return map
    }

    private static func hasAffirmativePhrase(_ phrase: [String], in tokens: [String]) -> Bool {
        guard !phrase.isEmpty, tokens.count >= phrase.count else { return false }
        for index in 0...(tokens.count - phrase.count) {
            if matchesPhrase(phrase, at: index, in: tokens), !isNegated(at: index, in: tokens) {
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

    private static let clickTargetDeterminers: Set<String> = ["the", "that", "this", "a", "an"]

    /// True when the non-negated token at `index` is used as a verb (without a preceding noun determiner).
    @inline(__always)
    private static func isVerbUseAt(_ index: Int, in tokens: [String], extraDeterminers: Set<String>? = nil,
                                    requiresFollowingWord: Bool = false) -> Bool {
        if index > 0 {
            let prev = tokens[index - 1]
            if nounDeterminers.contains(prev) { return false }
            if let extraDeterminers, extraDeterminers.contains(prev) { return false }
        }
        if requiresFollowingWord, index + 1 >= tokens.count { return false }
        return true
    }

    private static func isDirectClickTarget(startIndex: Int, endIndex: Int, in tokens: [String],
                                            requiresControlNounAfterDeterminer: Bool) -> Bool {
        var cursor = startIndex - 1
        var sawDeterminer = false
        if cursor >= 0, clickTargetDeterminers.contains(tokens[cursor]) {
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
            guard !tokens.isEmpty, !isControlNegated(tokens) else { continue }
            if payControlMatcher.matches(tokens) { impacts.insert(.pay) }
            if deleteControlMatcher.matches(tokens) { impacts.insert(.delete) }
            if shareControlMatcher.matches(tokens) { impacts.insert(.share) }
            if sendControlMatcher.matches(tokens) {
                impacts.insert(.send)
                impacts.insert(.share)
            }
        }
        return impacts
    }

    private static let sendNegatedWords: Set<String> = [
        "send", "sending", "post", "posting", "publish", "publishing", "tweet", "submit", "submitting",
        "reply", "replying",
        "saada", "saadab", "saadan", "saat", "saata", "saatke", "saatma",
        "vasta", "vastata", "vastake", "postita", "postitada", "postitage",
        "avalda", "avaldada", "edasta", "edastada",
    ]
    private static let shareNegatedWords: Set<String> = [
        "share", "sharing", "forward", "forwarding", "export", "exporting", "upload", "uploading",
        "publish", "publishing", "airdrop", "send", "sending",
        "jaga", "jagada", "jagage", "ekspordi", "eksportida", "eksportige",
        "saada", "saata", "edasta", "edastada", "avalda", "avaldada", "postita", "postitada",
    ]
    private static let payNegatedWords: Set<String> = [
        "pay", "paying", "buy", "buying", "purchase", "purchasing", "checkout", "subscribe",
        "transfer", "donate", "wire", "order",
        "maksa", "maksta", "makske", "osta", "ostke", "ostma",
        "telli", "tellida", "tellige", "kanna", "kanda", "kandke", "ülekanne",
    ]
    private static let deleteNegatedWords: Set<String> = [
        "delete", "deleting", "remove", "removing", "erase", "erasing", "trash", "trashing",
        "discard", "empty", "format", "uninstall", "wipe", "purge", "shred", "destroy",
        "kustuta", "kustutada", "kustutage", "eemalda", "eemaldada", "eemaldage",
        "viska", "visake", "visata", "tühjenda", "tühjendada", "tühjendage",
        "vorminda", "vormindada",
    ]

    private static func explicitlyNegatedImpacts(in clauses: [[String]]) -> Set<ScopeImpact> {
        var revoked: Set<ScopeImpact> = []
        for tokens in clauses {
            for index in tokens.indices where isNegated(at: index, in: tokens) {
                let word = tokens[index]
                if sendNegatedWords.contains(word) { revoked.insert(.send) }
                if shareNegatedWords.contains(word) { revoked.insert(.share) }
                if payNegatedWords.contains(word) { revoked.insert(.pay) }
                if deleteNegatedWords.contains(word) { revoked.insert(.delete) }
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

    private static let sendVerbs: Set<String> = [
        "send", "sending", "posting", "publish", "publishing", "tweet", "tweeting",
        "submit", "submitting", "replying", "respond", "responding", "forward", "forwarding",
        "dm", "ping",
        // Estonian send/reply/post/publish/forward verb forms
        "saada", "saadan", "saadab", "saadame", "saadate", "saadaks",
        "saat", "saata", "saatke", "saatma", "saatmine", "saatnud", "saatis",
        "vasta", "vastata", "vastake", "vastan", "vastab", "vastame", "vastama",
        "postita", "avalda", "avalikusta", "edasta",
    ]
    private static let sendStems = ["postita", "avalda", "avalikusta", "edasta"]
    private static let sendObjectVerbs: Set<String> = ["email", "mail", "message", "text"]

    private static func hasSendIntent(in clauses: [[String]]) -> Bool {
        for tokens in clauses {
            for index in tokens.indices {
                let word = tokens[index]
                guard !isNegated(at: index, in: tokens) else { continue }
                if sendVerbs.contains(word) { return true }
                if word.utf8.count >= 6, sendStems.contains(where: word.hasPrefix) { return true }
                // "post my draft", "reply to Anna", or explicit "click the Post/Reply All button"
                // (never "summarise this blog post" or "read his reply").
                if word == "post" {
                    if isVerbUseAt(index, in: tokens)
                        || isDirectClickTarget(startIndex: index, endIndex: index + 1, in: tokens,
                                               requiresControlNounAfterDeterminer: false) {
                        return true
                    }
                } else if word == "reply" {
                    if isVerbUseAt(index, in: tokens)
                        || isDirectClickTarget(startIndex: index, endIndex: index + 1, in: tokens,
                                               requiresControlNounAfterDeterminer: false)
                        || (index + 1 < tokens.count && tokens[index + 1] == "all"
                            && isDirectClickTarget(startIndex: index, endIndex: index + 2, in: tokens,
                                                   requiresControlNounAfterDeterminer: false)) {
                        return true
                    }
                } else if sendObjectVerbs.contains(word) {
                    // "email Anna", "mail Bob", "message the team", "text Mom" — verb use (not "read the email").
                    if isVerbUseAt(index, in: tokens, requiresFollowingWord: true) { return true }
                } else if word == "tell", index + 1 < tokens.count, tokens[index + 1] != "me" {
                    return true
                }
            }
        }
        return false
    }

    private static let shareVerbs: Set<String> = [
        "share", "sharing", "forward", "forwarding", "export", "exporting", "upload", "uploading",
        "publish", "publishing", "broadcast", "broadcasting", "invite", "inviting",
        "airdrop", "airdropping", "send", "sending", "posting",
        // Estonian share/export/send/publish/forward verb forms
        "jaga", "ekspordi", "eksport",
        "saada", "saadan", "saadab", "saadame", "saadate", "saadaks",
        "saat", "saata", "saatke", "saatma", "saatmine",
        "postita", "avalda", "avalikusta", "edasta",
    ]
    private static let shareStems = ["jaga", "ekspord", "eksport", "postita", "avalda", "avalikusta", "edasta"]
    private static let sharePhrasesByFirst: [String: [[String]]] = indexPhrasesByFirstWord([
        ["make", "public"], ["make", "it", "public"], ["make", "this", "public"],
        ["copy", "link"], ["copy", "the", "link"], ["copy", "share", "link"],
        ["kopeeri", "link"], ["jaga", "avalikult"],
    ])

    private static func hasShareIntent(in clauses: [[String]]) -> Bool {
        for tokens in clauses {
            for index in tokens.indices {
                let word = tokens[index]
                guard !isNegated(at: index, in: tokens) else { continue }
                if shareVerbs.contains(word) { return true }
                if word.utf8.count >= 4, shareStems.contains(where: word.hasPrefix) { return true }
                if let phrases = sharePhrasesByFirst[word], matchesAnyPhrase(phrases, at: index, in: tokens) {
                    return true
                }
                if word == "post",
                   isVerbUseAt(index, in: tokens)
                    || isDirectClickTarget(startIndex: index, endIndex: index + 1, in: tokens,
                                           requiresControlNounAfterDeterminer: false) {
                    return true
                }
            }
        }
        return false
    }

    private static let payVerbs: Set<String> = [
        "pay", "paying", "buy", "buying", "purchase", "purchasing", "checkout", "subscribe", "subscribing",
        "transfer", "transferring", "donate", "donating", "wire",
        // Estonian pay/buy/order/transfer verb forms (omitting "maksab" = "costs" and noun "tellimus")
        "maksa", "maksta", "makske", "maksan", "maksame", "maksma",
        "osta", "ostke", "ostan", "ostab", "ostame", "ostma", "ostmine",
        "telli", "tellida", "tellige", "tellin", "tellib", "tellime", "tellima",
        "kanna", "kanda", "kandke", "kannan", "kanname", "kandma", "ülekanne",
    ]
    private static let payPhrasesByFirst: [String: [[String]]] = indexPhrasesByFirstWord([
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
    ])
    private static let orderExtraDeterminers: Set<String> = ["in", "alphabetical", "reverse"]

    private static func hasPayIntent(in clauses: [[String]]) -> Bool {
        for tokens in clauses {
            for index in tokens.indices {
                let word = tokens[index]
                guard !isNegated(at: index, in: tokens) else { continue }
                if payVerbs.contains(word) { return true }
                if let phrases = payPhrasesByFirst[word], matchesAnyPhrase(phrases, at: index, in: tokens) {
                    return true
                }
                // "order" as a verb (not "read the order" or "in alphabetical order"), or explicit "click the Order button".
                if word == "order",
                   isVerbUseAt(index, in: tokens, extraDeterminers: orderExtraDeterminers)
                    || isDirectClickTarget(startIndex: index, endIndex: index + 1, in: tokens,
                                           requiresControlNounAfterDeterminer: true) {
                    return true
                }
            }
        }
        return false
    }

    private static let deleteVerbs: Set<String> = [
        "delete", "deleting", "remove", "removing", "trashing", "erase", "erasing",
        "discard", "discarding", "empty", "emptying", "purge", "purging", "wipe", "wiping",
        "uninstall", "uninstalling", "formatting", "clearing", "clean", "cleaning", "cleanup",
        "tidy", "tidying", "archiving", "unsubscribe", "overwrite", "replace", "drop",
        "shred", "shredding", "destroy", "destroying",
        // Estonian delete/remove/trash/empty/format verb forms
        "kustuta", "eemalda", "viska", "visake", "visata", "viskan", "viskab", "viskame", "viskama",
        "tühjenda", "vorminda",
    ]
    private static let deleteStems = ["kustuta", "eemalda", "tühjenda", "vorminda"]
    private static let deletePhrasesByFirst: [String: [[String]]] = indexPhrasesByFirstWord([
        ["move", "to", "trash"], ["move", "to", "the", "trash"],
        ["move", "to", "bin"], ["move", "to", "the", "bin"],
        ["reset", "all"], ["factory", "reset"],
        ["vii", "prügikasti"], ["tõsta", "prügikasti"], ["pane", "prügikasti"], ["viska", "prügikasti"],
    ])
    private static let formatExtraDeterminers: Set<String> = ["disk", "image", "text", "date"]
    private static let clearAdverbDeterminers: Set<String> = [
        "is", "was", "be", "very", "quite", "pretty", "so", "crystal",
    ]

    private static func hasDeleteIntent(in clauses: [[String]]) -> Bool {
        for tokens in clauses {
            for index in tokens.indices {
                let word = tokens[index]
                guard !isNegated(at: index, in: tokens) else { continue }
                if deleteVerbs.contains(word) { return true }
                if word.utf8.count >= 7, deleteStems.contains(where: word.hasPrefix) { return true }
                if let phrases = deletePhrasesByFirst[word], matchesAnyPhrase(phrases, at: index, in: tokens) {
                    return true
                }
                switch word {
                case "trash", "archive":
                    if isVerbUseAt(index, in: tokens)
                        || isDirectClickTarget(startIndex: index, endIndex: index + 1, in: tokens,
                                               requiresControlNounAfterDeterminer: true) {
                        return true
                    }
                case "format":
                    if isVerbUseAt(index, in: tokens, extraDeterminers: formatExtraDeterminers)
                        || isDirectClickTarget(startIndex: index, endIndex: index + 1, in: tokens,
                                               requiresControlNounAfterDeterminer: true) {
                        return true
                    }
                case "clear":
                    if isVerbUseAt(index, in: tokens, extraDeterminers: clearAdverbDeterminers)
                        || (index + 1 < tokens.count && tokens[index + 1] == "all"
                            && isDirectClickTarget(startIndex: index, endIndex: index + 2, in: tokens,
                                                   requiresControlNounAfterDeterminer: false))
                        || isDirectClickTarget(startIndex: index, endIndex: index + 1, in: tokens,
                                               requiresControlNounAfterDeterminer: true) {
                        return true
                    }
                default:
                    break
                }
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

    private static let shellIntentPhrasesByFirst: [String: [[String]]] = indexPhrasesByFirstWord([
        ["command", "line"], ["shell", "command"], ["terminal", "command"],
        ["run", "command"], ["run", "a", "command"], ["run", "the", "command"],
        ["run", "script"], ["run", "a", "script"], ["run", "the", "script"], ["shell", "script"],
        ["swift", "build"], ["swift", "test"], ["swift", "run"], ["run", "make"],
    ])

    private static func hasShellIntent(in clauses: [[String]], namedSensitive: Set<String>) -> Bool {
        if !namedSensitive.isDisjoint(with: terminalApps) { return true }
        for tokens in clauses {
            for index in tokens.indices {
                let word = tokens[index]
                guard !isNegated(at: index, in: tokens) else { continue }
                if shellIntentWords.contains(word) { return true }
                if let phrases = shellIntentPhrasesByFirst[word], matchesAnyPhrase(phrases, at: index, in: tokens) {
                    return true
                }
            }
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
    private static let lookUpPhrase = ["look", "up"]

    private static let navigationPrefixes: [String] = [
        "open ", "go to ", "navigate to ", "visit ", "browse to ", "launch ", "head to ",
        "ava ", "mine ", "käivita ", "külasta ",
    ]
    private static let navigationWords: Set<String> = [
        "navigate", "visit", "browse", "website", "url",
        "külasta", "veebileht", "veebilehe", "veebisait", "brauser",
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

    private static let readOnlyOpenPrefixes: [String] = [
        "open ", "launch ", "switch to ", "bring up ",
        "ava ", "avada ", "käivita ", "käivitada ", "lülitu rakendusele ", "mine rakendusse ", "too ette ",
    ]
    private static let doQuestionSubjects: Set<String> = ["i", "you", "we", "they", "any", "these", "those"]

    private static func classifyReadOnly(hasSegments: Bool, firstNormalized normalized: String,
                                         firstTokens tokens: [String], locatorOnly: Bool,
                                         authorized: Set<ScopeImpact>, destinations: Set<String>,
                                         anyMutating: Bool, anyTellOther: Bool) -> Bool {
        if locatorOnly { return true }
        guard authorized.isEmpty, !anyMutating, !anyTellOther, hasSegments, !tokens.isEmpty else { return false }
        // "open <benign app>" / "switch to <benign app>" / "bring up <benign app>" with no compound mutating task
        // and no external URL destination is benign/read-only.
        if readOnlyOpenPrefixes.contains(where: normalized.hasPrefix), !Grammar.isCompound(normalized), destinations.isEmpty {
            return true
        }
        // "tell me ..." is read-only unless paired with a mutating verb.
        let isDoQuestion = tokens[0] == "do" && tokens.count >= 2 && doQuestionSubjects.contains(tokens[1])
        let hasReadLead = readOnlyLeadWords.contains(tokens[0]) || isDoQuestion || normalized.hasPrefix("tell me ")
            || normalized.hasPrefix("give me a summary") || normalized.hasPrefix("can you see")
            || normalized.hasPrefix("scroll")
            || tokens.contains("kokkuvõte") || tokens.contains("kokkuvõtet")
        return hasReadLead
    }

    /// Verbs in `mutatingVerbs` that can also appear as a noun being viewed ("read this post", "check his reply").
    private static let nounOverlapMutating: Set<String> = ["post", "reply", "trash", "archive", "format", "clear"]
    private static let lisaPrepositions: Set<String> = ["from", "by", "about", "of", "for", "with", "to"]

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
                    nounDeterminers.contains(tokens[index - 1]) || lisaPrepositions.contains(tokens[index - 1])
                )
                if possessive || afterPrepOrDeterminer { continue }
            }
            if word == "clear", index > 0, clearAdverbDeterminers.contains(tokens[index - 1]) {
                continue
            }
            return true
        }
        return false
    }

    // MARK: Control label classification

    private struct ControlMatcher: Sendable {
        let words: Set<String>
        let phrasesByFirst: [String: [[String]]]

        init(words: Set<String>, phrases: [String]) {
            self.words = words
            var map: [String: [[String]]] = [:]
            for phrase in phrases {
                let parts = phrase.split(separator: " ").map(String.init)
                if let first = parts.first {
                    map[first, default: []].append(parts)
                }
            }
            self.phrasesByFirst = map
        }

        func matches(_ tokens: [String]) -> Bool {
            for index in tokens.indices {
                let word = tokens[index]
                if words.contains(word) { return true }
                if let candidates = phrasesByFirst[word], ScopeGuard.matchesAnyPhrase(candidates, at: index, in: tokens) {
                    return true
                }
            }
            return false
        }
    }

    private static let payControlMatcher = ControlMatcher(
        words: [
            "pay", "buy", "purchase", "checkout", "subscribe", "transfer", "donate", "wire",
            "maksa", "osta", "telli",
        ],
        phrases: [
            "check out", "place order", "place your order", "order now", "confirm payment", "complete purchase",
            "complete order", "confirm purchase", "confirm transfer", "authorize payment", "authorise payment",
            "send money", "approve payment",
            "kinnita makse", "esita tellimus", "soorita makse", "vormista tellimus", "maksa kohe",
        ]
    )

    private static let deleteControlMatcher = ControlMatcher(
        words: [
            "delete", "erase", "trash", "remove", "discard", "empty", "format", "uninstall", "overwrite", "wipe",
            "purge", "shred", "destroy",
            "kustuta", "eemalda", "tühjenda", "vorminda",
        ],
        phrases: [
            "move to trash", "move to bin", "empty trash", "delete forever", "delete all",
            "clear all", "erase all", "reset all", "factory reset",
            "tõsta prügikasti", "vii prügikasti", "tühjenda prügikast", "kustuta jäädavalt", "kustuta kõik",
        ]
    )

    private static let shareControlMatcher = ControlMatcher(
        words: [
            "share", "forward", "broadcast", "invite", "export", "upload", "airdrop",
            "jaga", "ekspordi", "edasta",
        ],
        phrases: [
            "share publicly", "make public", "copy link", "publish publicly", "share link", "export all",
            "jaga avalikult", "kopeeri link", "ekspordi kõik",
        ]
    )

    private static let sendControlMatcher = ControlMatcher(
        words: [
            "send", "post", "publish", "tweet", "submit",
            "saada", "postita", "avalda", "esita",
        ],
        phrases: [
            "reply all", "send email", "send message", "send now",
            "vasta kõigile", "saada kiri", "saada sõnum", "saada kohe",
        ]
    )

    private static let controlNegationWords: Set<String> = ["not", "never", "dont", "ära", "mitte", "ei"]
    private static let controlContractionNegators: Set<String> = ["don", "didn", "won", "can", "shouldn", "couldn"]

    private static func isControlNegated(_ tokens: [String]) -> Bool {
        for index in tokens.indices {
            let word = tokens[index]
            if controlNegationWords.contains(word) { return true }
            if index > 0 && word == "t" && controlContractionNegators.contains(tokens[index - 1]) {
                return true
            }
        }
        return false
    }
}
