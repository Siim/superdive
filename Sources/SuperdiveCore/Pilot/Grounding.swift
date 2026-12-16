import CoreGraphics
import Foundation

/// Maths that turns a coarse Jev box into a point to act on.
public enum Grounding {
    /// The box in global points, via the frame's linear pixel → display mapping.
    public static func rect(of box: JevBox, in frame: Frame) -> CGRect {
        let display = frame.displayFrame
        let left = clamp(box.left), right = clamp(box.right), top = clamp(box.top), bottom = clamp(box.bottom)
        return CGRect(x: display.minX + min(left, right) * display.width,
                      y: display.minY + min(top, bottom) * display.height,
                      width: abs(right - left) * display.width,
                      height: abs(bottom - top) * display.height)
    }

    /// An [x, y] fraction of the frame's screenshot (a step's `path` point, or `at`) in global points, on the display: 1
    /// is its last point, never its far edge, which is the first of a display beyond it.
    public static func point(fraction: [Double], in frame: Frame) -> CGPoint? {
        guard fraction.count == 2 else { return nil }
        let display = frame.displayFrame
        return CGPoint(x: min(display.minX + clamp(fraction[0]) * display.width, display.maxX - 1),
                       y: min(display.minY + clamp(fraction[1]) * display.height, display.maxY - 1))
    }

    /// A step's `at` in global points: a point becomes a `pointSide` square around it, and a box
    /// [left, top, right, bottom] maps like `rect(of:in:)`.
    /// Nil for anything but 2 or 4 values.
    public static func rect(fractions: [Double], in frame: Frame, pointSide: Double = 24) -> CGRect? {
        guard fractions.count == 4 else {
            guard let center = point(fraction: fractions, in: frame) else { return nil }
            return CGRect(x: center.x - pointSide / 2, y: center.y - pointSide / 2, width: pointSide, height: pointSide)
        }
        return rect(of: JevBox(top: fractions[1], bottom: fractions[3], left: fractions[0], right: fractions[2]), in: frame)
    }

    /// An Accessibility element is the target when it contains the box centre and isn't much bigger than the box.
    /// Floors keep coarse boxes (Jev edges come in 0.01 steps) from rejecting ordinary buttons and wide text fields;
    /// panels and windows stay far above them.
    public static func accepts(_ element: UIElement, for box: CGRect, display: CGRect = .zero) -> Bool {
        guard element.frame.width > 0, element.frame.height > 0, element.frame.contains(box.center) else { return false }
        let limit = max(4 * box.width * box.height, 48 * 48, 0.015 * display.width * display.height)
        return element.frame.width * element.frame.height <= limit
    }

    /// Small boxes get a sharper second look when no element confirms them.
    public static func needsRefine(_ box: JevBox, below threshold: Double) -> Bool {
        box.width < threshold || box.height < threshold
    }

    /// The region to crop for a refine: a square around the box, at least 160 pt, kept inside the display.
    public static func refineRegion(around box: CGRect, display: CGRect) -> CGRect {
        let side = min(max(max(box.width, box.height) * 4, 160), min(display.width, display.height))
        var region = CGRect(x: box.midX - side / 2, y: box.midY - side / 2, width: side, height: side)
        region.origin.x = min(max(region.minX, display.minX), display.maxX - side)
        region.origin.y = min(max(region.minY, display.minY), display.maxY - side)
        return region
    }

    /// Whether a refined centre agrees with the first box. Small first boxes are often one or two 0.01 steps off,
    /// so the slack is one box size (at least 1.5 % of the display) on every side.
    public static func agrees(refined: CGPoint, with box: CGRect, frame: Frame) -> Bool {
        let slack = slack(around: box, display: frame.displayFrame, floor: 0.015)
        return box.insetBy(dx: -slack, dy: -slack).contains(refined)
    }

    /// One box size on every side, but at least `floor` of the display's long side.
    static func slack(around box: CGRect, display: CGRect, floor: Double) -> CGFloat {
        max(box.width, box.height, max(display.width, display.height) * floor)
    }

    // MARK: Controls found by label

    /// Controls found by label (`Accessibility.labelled`) that may be acted on: with a size, on the observed display
    /// and not secure. The same spot reported twice counts once: clicking either is the same click.
    public static func actionable(_ candidates: [UIElement], display: CGRect) -> [UIElement] {
        var kept: [UIElement] = []
        for element in candidates where !element.isSecure && element.frame.width > 0 && element.frame.height > 0
            && element.frame.intersects(display) && !kept.contains(where: { $0.frame == element.frame }) {
            kept.append(element)
        }
        return kept
    }

    /// Among the candidates that fit `target` best, the one nearest Jev's box whose centre is within the `agrees`
    /// slack around it. A partial fit never stands in for a better one, wherever that is: with "Export All" outside the
    /// slack, "Export" isn't "the Export All button". A label that contradicts the description ("Send" for "the Don't
    /// Send button", `LabelMatch.contradicts`) never fits. Fits within `labelMargin` of the best
    /// count as equal ("Wi‑Fi" and "Wi‑Fi, connected"). The slack's floor is 2.5 % of the display instead of 1.5 %: a
    /// menu-bar item is about 22 pt, less than the one or two 0.01 steps a box for it lands off on a wide display.
    /// Menu titles and status items count only for a box in the menu bar: one just below it (a toolbar, an open
    /// menu's rows) means something in the window or the menu, never the menu bar. For a target the description places
    /// in the menu bar they count wherever the box landed (Jev's box for a tiny status item can land well below the
    /// bar), but only as a full fit: such a box is no evidence for one naming part of the description ("History" for
    /// "the Clipboard History icon in the menu bar"). `Pilot.locate` doesn't get here with such a box today: it
    /// chooses by label first (`choose(byLabel:)`, the same full fits), so this only keeps the two rules alike.
    public static func nearest(_ candidates: [UIElement], to box: CGRect, frame: Frame, target: String) -> UIElement? {
        let display = frame.displayFrame
        let match = LabelMatch(target)
        let inBar = inMenuBar(box, display: display)
        let reachable = candidates.filter {
            inBar || !isMenuBarItem($0, display: display) || (match.mentionsMenuBar && fit($0, match) >= fullFit - tolerance)
        }
        let scored = reachable.map { (element: $0, fit: fit($0, match)) }.filter { $0.fit > 0 }
        guard let best = scored.map(\.fit).max() else { return nil }
        let slack = slack(around: box, display: display, floor: 0.025)
        let area = box.insetBy(dx: -slack, dy: -slack)
        func distance(_ element: UIElement) -> CGFloat { hypot(element.frame.midX - box.midX, element.frame.midY - box.midY) }
        return scored.filter { best - $0.fit < labelMargin - tolerance && area.contains($0.element.frame.center) }
            .map(\.element).min { distance($0) < distance($1) }
    }

    /// How far below the top of a display the menu bar reaches: 24 pt, about 37 pt beside a notch, and room for a
    /// box a step off.
    static let menuBarStrip: CGFloat = 40

    /// Whether a box is in the menu bar at the top of `display`: its centre is. A box that only reaches into the strip
    /// (a toolbar button just below a 24 pt menu bar, boxed from y 30) is in the window.
    public static func inMenuBar(_ rect: CGRect, display: CGRect) -> Bool {
        rect.midY < display.minY + menuBarStrip
    }

    /// A menu title or status item: its role says so, or it lies wholly within the menu bar.
    static func isMenuBarItem(_ element: UIElement, display: CGRect) -> Bool {
        element.role == "AXMenuBarItem" || element.frame.maxY <= display.minY + menuBarStrip
    }

    /// Whether a label names any of the words that name the target. "Show Format Bar" shares "format" with "the Format
    /// Bar button", and "Delete Message" shares "delete" with "the Delete button": a hit labelled at more length than
    /// described is likely the control meant, so a lookup by label doesn't replace it.
    public static func label(_ label: String?, overlaps target: String) -> Bool {
        !LabelMatch(target).content.isDisjoint(with: LabelMatch.keys(label ?? ""))
    }

    /// Roles that are passive visual content inside an enclosing control (e.g. an `AXButton`'s inner text or icon in
    /// Electron/Chromium) rather than a separate interactive control covering it.
    static let passiveChildRoles: Set<String> = ["AXStaticText", "AXImage"]
    static let passiveWrapperRoles: Set<String> = ["AXGroup", "AXUnknown"]

    /// Whether a hit-test at `chosen`'s centre found `chosen`: the same frame, the control whose label `chosen` is
    /// (a link or button around its text: containing it within 2 pt rounding tolerance, at most 4 times its area, its
    /// own label fitting `target`), or `chosen`'s own passive inner child (`AXStaticText`, `AXImage`, or unlabelled
    /// `AXGroup`/`AXUnknown`) inside `chosen`'s frame (within 2 pt rounding tolerance) in the same app without
    /// contradicting `target`. Anything else there means a click wouldn't land on `chosen`: a sheet, a toolbar or
    /// another window covering it, a different control inside it, or a status item hidden behind the notch where AX
    /// still places it.
    public static func lands(_ hit: UIElement, on chosen: UIElement, target: String) -> Bool {
        if hit.frame == chosen.frame { return true }
        let area = { (rect: CGRect) in rect.width * rect.height }
        let match = LabelMatch(target)
        let hitLabel = hit.label?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasHitLabel = !(hitLabel?.isEmpty ?? true)
        if hit.ownerBundleID == chosen.ownerBundleID,
           hit.frame.insetBy(dx: -2, dy: -2).contains(chosen.frame),
           area(hit.frame) <= 4 * area(chosen.frame),
           match.score(label: hit.label) > 0 {
            return true
        }
        if !passiveChildRoles.contains(chosen.role),
           hit.frame.width > 0, hit.frame.height > 0,
           chosen.frame.insetBy(dx: -2, dy: -2).contains(hit.frame),
           hit.ownerBundleID == chosen.ownerBundleID,
           !match.contradicts(hit.label) {
            if passiveChildRoles.contains(hit.role) { return true }
            if passiveWrapperRoles.contains(hit.role), !hasHitLabel { return true }
        }
        return false
    }

    /// Which control found by label to act on when Jev gave no usable box.
    public enum LabelChoice: Sendable, Equatable {
        case none
        case one(UIElement)
        /// Several fit fully, and only a box could tell them apart.
        case several
    }

    /// Without a box: the one candidate whose label names every word the description names. With nothing on screen
    /// to go by, a label naming only part of it ("History" for "the Clipboard History icon") is no evidence: the
    /// control meant may simply not be there. Several full fits, even a whole label and the name before a comma
    /// ("Wi‑Fi" and "Wi‑Fi, connected"), are `.several`.
    public static func choose(byLabel candidates: [UIElement], target: String) -> LabelChoice {
        let match = LabelMatch(target)
        let full = candidates.filter { fit($0, match) >= fullFit - tolerance }
        guard let first = full.first else { return .none }
        return full.count == 1 ? .one(first) : .several
    }

    /// Minimum superset score for `chooseWindowFallback(byLabel:target:)` to accept a window control whose aria-label
    /// adds concise context around every content word of `target` (e.g. "Send message (⌘↩)" → 0.79 for "the Send
    /// button", "New thread in skyclone" → 0.82 for "the New Thread button").
    public static let strongSupersetFit = 0.78

    /// Window-button fallback when Jev gives no usable box: excludes `AXMenuBarItem` unless the description names or
    /// may name a menu-bar item, checks exact/full fits first (`>= fullFit`), and only if none exist falls back to
    /// strong superset fits (`!match.content.isEmpty`, `>= strongSupersetFit`, covering every content word of `target`).
    public static func chooseWindowFallback(byLabel candidates: [UIElement], target: String) -> LabelChoice {
        let match = LabelMatch(target)
        let allowMenuBar = match.mentionsMenuBar || match.mayNameMenuBarItem
        let eligible = allowMenuBar ? candidates : candidates.filter { $0.role != "AXMenuBarItem" }
        let scored = eligible.map { element -> (element: UIElement, fit: Double) in
            let score = element.role == "AXMenuBarItem" ? fit(element, match) : match.score(label: element.label)
            return (element, score)
        }
        let full = scored.filter { $0.fit >= fullFit - tolerance }
        if let first = full.first {
            return full.count == 1 ? .one(first.element) : .several
        }
        guard !match.content.isEmpty else { return .none }
        let superset = scored.filter {
            $0.fit >= strongSupersetFit - tolerance && match.coversContent(label: $0.element.label)
        }
        guard let first = superset.first else { return .none }
        return superset.count == 1 ? .one(first.element) : .several
    }

    static let labelMargin = 0.1
    /// The fit of a label naming every word the description names: 1 as the whole label, 0.95 as the name before its
    /// comma or in its identifier (`LabelMatch.score`). Naming all but one of up to 9 words scores below it.
    static let fullFit = 0.95
    /// Rounding room when comparing fits: 1.0 − 0.9 is 0.0999… in floating point.
    static let tolerance = 1e-9

    /// How well a control found by label fits. One whose label alone doesn't fit was matched by something not shown
    /// here (its identifier), so it counts as a full fit, unless its label contradicts the description (0).
    static func fit(_ element: UIElement, _ match: LabelMatch) -> Double {
        let score = match.score(label: element.label)
        return score > 0 || match.contradicts(element.label) ? score : 1
    }

    /// Words for where a rect sits on the display, so lookalike controls can be told apart in text.
    public static func region(of rect: CGRect, in display: CGRect) -> String {
        guard display.width > 0, display.height > 0 else { return "on screen" }
        let x = (rect.midX - display.minX) / display.width, y = (rect.midY - display.minY) / display.height
        let vertical = y < 0.33 ? "top" : y > 0.66 ? "bottom" : "middle"
        let horizontal = x < 0.33 ? "left" : x > 0.66 ? "right" : "centre"
        return vertical == "middle" && horizontal == "centre" ? "centre" : "\(vertical) \(horizontal)"
    }

    static func clamp(_ value: Double) -> Double { min(max(value, 0), 1) }

    /// Lowercased words and symbols of a description or label: "the 2 key" → ["the", "2", "key"], "×" stays.
    static func words(_ text: String) -> [String] {
        var result: [String] = []
        var current = ""
        for character in text.lowercased() {
            if character.isLetter || character.isNumber {
                current.append(character)
            } else {
                if !current.isEmpty { result.append(current); current = "" }
                if !character.isWhitespace, !character.isPunctuation || "+−-=%÷×/.".contains(character) {
                    result.append(String(character))
                }
            }
        }
        if !current.isEmpty { result.append(current) }
        return result
    }

    /// The part of a description that names the control itself, before landmarks:
    /// "the multiply button below the divide button" → "the multiply button".
    public static func head(of target: String) -> String {
        let lower = target.lowercased()
        let landmarks = [" below ", " above ", " under ", " next to ", " beside ", " left of ", " right of ", " near ",
                         " on the ", " in the ", " at the ", " of the ", " inside ", " within ", " to the ", " after ",
                         " before ", " between ", ", "]
        let cut = landmarks.compactMap { lower.range(of: $0)?.lowerBound }.min()
        return cut.map { String(target[..<$0]) } ?? target
    }

    /// Whether every word of an element's label appears in the head of the target description, and the two agree on
    /// "not" (`negated`): "Send" is never "the Don't Send button".
    public static func label(_ label: String?, fits target: String) -> Bool {
        let labelWords = words(label ?? "")
        guard !labelWords.isEmpty else { return false }
        let targetWords = words(head(of: target))
        return Set(labelWords).isSubset(of: Set(targetWords)) && negated(labelWords) == negated(targetWords)
    }

    /// Whether words say "not": "Don't Save" ("don", "t"), "Not Now", "Never". A label and a description that differ in
    /// it name opposite controls.
    static func negated(_ words: some Sequence<String>) -> Bool {
        words.contains { ["not", "never", "dont", "t"].contains($0) }
    }

    /// Points to hit-test inside a box when its centre lands between controls.
    public static func probes(in box: CGRect) -> [CGPoint] {
        [0.3, 0.7].flatMap { y in [0.3, 0.7].map { x in CGPoint(x: box.minX + box.width * x, y: box.minY + box.height * y) } }
    }

    /// Jev's box can land one control off (a neighbouring key). When the snapped control's label doesn't fit the
    /// description but a nearby control's label does, the nearby one is meant: "the 2 key" never clicks "3".
    public static func labelCorrection(for hit: UIElement, target: String, box: CGRect,
                                       nearby candidates: [UIElement]) -> UIElement? {
        guard let hitLabel = hit.label, !words(hitLabel).isEmpty, !label(hitLabel, fits: target) else { return nil }
        let radius = max(box.width, box.height, hit.frame.width, hit.frame.height) * 2.5
        let hitArea = max(hit.frame.width * hit.frame.height, 1)
        return candidates
            .filter { $0.id != hit.id || $0.snapshot != hit.snapshot }
            // Only sibling controls: same role and a similar size, never the window or panel around them.
            .filter { $0.role == hit.role && (0.25...4).contains($0.frame.width * $0.frame.height / hitArea) }
            .filter { label($0.label, fits: target) && hypot($0.frame.midX - box.midX, $0.frame.midY - box.midY) <= radius }
            .min { hypot($0.frame.midX - box.midX, $0.frame.midY - box.midY) < hypot($1.frame.midX - box.midX, $1.frame.midY - box.midY) }
    }
}

extension CGRect {
    public var center: CGPoint { CGPoint(x: midX, y: midY) }
}

/// Words that mark a control whose action can't be undone, read from the real control's label.
public enum RiskWords {
    static let words = ["send", "delete", "remove", "erase", "trash", "pay", "buy", "purchase", "order", "checkout",
                        "post", "publish", "tweet", "submit", "transfer", "confirm", "sign", "share", "reply all",
                        "unsubscribe", "empty", "format", "uninstall", "overwrite", "replace", "discard"]

    /// The words of `words` for a control that sends what was written.
    static let sendWords = ["send", "post", "publish", "tweet", "submit"]

    /// Words in a `doneWhen` condition that describe a message, email, post or form having been sent.
    static let sentDoneWords = ["sent", "posted", "published", "tweeted", "submitted"]

    public static func isRisky(_ label: String?) -> Bool { names(label, anyOf: words) }

    /// Whether `label` (a control's label, or a step's description of it) names a control that sends: "the Post button".
    public static func sends(_ label: String?) -> Bool { names(label, anyOf: sendWords) }

    /// Whether `doneWhen` describes a send/post/publish/submit result ("the message is sent", never "not sent").
    public static func describesSendResult(_ doneWhen: String?) -> Bool {
        guard let doneWhen, !doneWhen.isEmpty else { return false }
        return names(doneWhen, anyOf: sentDoneWords) && !Grounding.negated(Grounding.words(doneWhen))
    }

    static func names(_ label: String?, anyOf words: [String]) -> Bool {
        guard let label = label?.lowercased(), !label.isEmpty else { return false }
        let tokens = label.components(separatedBy: CharacterSet.letters.inverted).filter { !$0.isEmpty }
        let joined = tokens.joined(separator: " ")
        return words.contains { word in word.contains(" ") ? joined.contains(word) : tokens.contains(word) }
    }
}

/// Apps where a drag moves or deletes what it carries: files (Finder), the Dock's items, and mail. Such a drag goes
/// through the Guard whatever the plan says.
public enum DragRisk {
    static let movers: Set<String> = [SafetyRules.finder, "com.apple.dock"]

    /// Whether a drag with `app` in front, over what `owners` own (bundle IDs), may move items: Finder or the Dock
    /// among them, or a mail app by its name or its bundle ID's last part ("com.apple.mail", "com.microsoft.Outlook").
    public static func movesItems(app: AppInfo?, owners: [String?]) -> Bool {
        let bundleIDs = ([app?.bundleID] + owners).compactMap { $0 }
        if bundleIDs.contains(where: movers.contains) { return true }
        func mail(_ name: String) -> Bool { SendApps.mail.contains(where: name.lowercased().contains) }
        return mail(app?.name ?? "") || bundleIDs.contains { mail(String($0.split(separator: ".").last ?? "")) }
    }
}

/// Chat and mail apps, where Return (or a typed line break) sends. Matched within an app's name, or a window's title for
/// one in a browser ("general - Acme - Slack", "Inbox - Gmail", "Messaging | LinkedIn"; by a whole word in an app not
/// known as one, `names`). "chat" covers WeChat, Google Chat and the like.
public enum SendApps {
    public static let messaging = ["messages", "messenger", "messaging", "chat", "slack", "whatsapp", "telegram", "discord",
                                   "signal", "teams"]
    public static let mail = ["mail", "outlook", "spark", "mimestream", "superhuman", "gmail", "thunderbird"]

    public static func matches(_ name: String?) -> Bool {
        guard let name = name?.lowercased(), !name.isEmpty else { return false }
        return (messaging + mail).contains(where: name.contains)
    }

    /// Web browsers, by a whole word of their name ("Google Chrome", "Brave Browser", "Safari Technology Preview"):
    /// the apps whose window's title names the site in front.
    static let browsers: Set<String> = ["safari", "chrome", "chromium", "firefox", "edge", "brave", "arc", "opera",
                                        "vivaldi", "orion", "dia", "zen", "comet", "duckduckgo", "browser"]

    static func isBrowser(_ name: String?) -> Bool {
        guard let name = name?.lowercased() else { return false }
        return name.split(whereSeparator: { !$0.isLetter }).contains { browsers.contains(String($0)) }
    }

    /// `matches` by a whole word only, for a title that may name a document instead of a site: "general - Acme - Slack"
    /// in a browser not known by name, but not "email-parser.swift — Xcode". A document's file name never counts, even
    /// one that is such a word ("Messages.swift — Xcode", `isFileName`); a site's address does, whatever it ends in
    /// ("mail.mycompany.rs", "https://mail.example.com/index.html").
    static func names(_ title: String?) -> Bool {
        guard let title = title?.lowercased() else { return false }
        return title.split(whereSeparator: \.isWhitespace).filter { !isFileName($0) }
            .flatMap { $0.split(whereSeparator: { !$0.isLetter }) }
            .contains { (messaging + mail).contains(String($0)) }
    }

    /// Extensions of documents and source files that open in an editor named in the window's title. Only these make a
    /// dotted word a file's name: any other ending may be a site's ("mail.ru", "discord.gg", "mail.yahoo.co.jp"), and a
    /// site's name asks.
    static let fileExtensions: Set<String> = [
        "swift", "m", "h", "c", "cpp", "hpp", "java", "kt", "py", "rb", "go", "rs", "sh", "js", "jsx", "mjs", "ts", "tsx",
        "vue", "svelte", "php", "cs", "dart", "lua", "sql", "html", "htm", "css", "scss", "json", "yaml", "yml", "toml",
        "xml", "plist", "md", "txt", "rtf", "csv", "log", "ipynb", "pdf", "doc", "docx", "xls", "xlsx", "ppt", "pptx",
        "pages", "numbers", "png", "jpg", "jpeg", "gif", "svg", "heic",
    ]

    /// Whether a word of a window's title is a file's name: a name, a dot and a known extension ("messages.swift",
    /// "mail.service.ts", `fileExtensions`), or a path to one ("~/code/app/mail/handler.py"), but not a site's address
    /// ("app.slack.com", "mail.ru") or a version ("4.2"). An address with a scheme or a port, or a path after a host
    /// ("https://mail.example.com/index.html", "mail.example.com/inbox.html"), is a site's, and so is a name of two or
    /// more dots ending in a country's code that is also an extension ("mail.mycompany.rs", `hostEndings`).
    static func isFileName(_ word: Substring) -> Bool {
        let path = word.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        let parts = path.split(separator: "/")
        guard !path.contains(":"), let name = parts.last, parts.count == 1 || !parts[0].contains("."),
              let dot = name.lastIndex(of: "."), dot != name.startIndex else { return false }
        let ending = String(name[name.index(after: dot)...])
        return fileExtensions.contains(ending) && (name.firstIndex(of: ".") == dot || !hostEndings.contains(ending))
    }

    /// Of `fileExtensions`, the countries' codes a site's address may end in (Moldova, Paraguay, Serbia, St Helena).
    static let hostEndings: Set<String> = ["md", "py", "rs", "sh"]
}
