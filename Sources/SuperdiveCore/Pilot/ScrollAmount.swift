import CoreGraphics
import Foundation

/// How far a scroll goes when the user says so: "half a page", "two pages", "natuke". A scroll with no amount goes as far
/// as it always did.
public enum ScrollAmount {
    /// A page leaves this much of what was on screen out of sight, so the last lines stay as context.
    static let pageFraction = 0.85
    /// "A bit more" and "back a bit".
    static let bit = 0.2
    /// How long after a scroll "again" and "back a bit" are about it.
    static let againWindow: Duration = .seconds(15)
    static let most = 10.0

    /// The points `pages` pages are in a pane `height` high.
    public static func points(pages: Double, height: CGFloat) -> CGFloat {
        (min(max(pages, 0), most) * pageFraction * height).rounded()
    }

    /// `pages` as a scroll step's `text`, and back ("0.5"). Nil when it isn't an amount.
    static func text(_ pages: Double) -> String { pages.formatted(.number.precision(.fractionLength(0...2)).grouping(.never).locale(Locale(identifier: "en_US_POSIX"))) }

    static func pages(_ text: String?) -> Double? {
        guard let word = text?.split(separator: " ").first, let pages = Double(word), pages.isFinite, pages > 0 else { return nil }
        return min(pages, most)
    }

    /// "half a page", "2 pages", for a step's summary.
    static func words(_ pages: Double) -> String {
        switch pages {
        case bit: "a bit"
        case 0.5: "half a page"
        case 1: "a page"
        default: "\(text(pages)) pages"
        }
    }

    // MARK: Words

    /// Reads "scroll down half a page", "scroll two pages up", "keri pool lehte alla". `text` is normalised. A number
    /// needs its pages: "scroll to page 3" and "scroll down to the end of chapter 5" are for the Brain.
    static func phrase(_ text: String) -> Command? {
        var words = ArraySlice(text.split(separator: " "))
        guard let verb = words.popFirst(), ["scroll", "keri", "skrolli"].contains(verb), (1...7).contains(words.count) else { return nil }
        var direction: ScrollDirection?
        var pages: Double?
        var bit = false, again = false
        while let word = words.first {
            if let way = directions[word] {
                guard direction == nil else { return nil }
                direction = way
                words.removeFirst()
            } else if dropped.contains(word) {
                words.removeFirst()
            } else if bits.contains(word) {
                bit = true
                words.removeFirst()
            } else if more.contains(word) {
                again = true
                words.removeFirst()
            } else if lots.contains(word), pages == nil {
                pages = 3
                words.removeFirst()
            } else if let (amount, count) = amount(words), pages == nil {
                pages = amount
                words.removeFirst(count)
            } else {
                return nil
            }
        }
        guard !(bit && pages != nil), bit || again || pages != nil else { return nil }
        return .scroll(direction ?? .down, pages: pages)
    }

    /// The scroll `text` asks for just after `last`: the same again, a bit more of it, or a bit back.
    static func again(_ text: String, after last: Command) -> Command? {
        guard case .scroll(let direction, _) = last, let follow = followUps[text] else { return nil }
        let onward: ScrollDirection = [.up, .top].contains(direction) ? .up : .down
        switch follow {
        case .same: return last
        case .more: return .scroll(onward, pages: bit)
        case .back: return .scroll(onward == .down ? .up : .down, pages: bit)
        }
    }

    /// "half a page", "a page", "two pages", "pool lehte", "kaks lehekülge".
    private static func amount(_ words: ArraySlice<Substring>) -> (Double, Int)? {
        guard let first = words.first else { return nil }
        if ["half", "pool", "poole"].contains(first) {
            let rest = words.dropFirst()
            if let next = rest.first, nouns.contains(next) { return (0.5, 2) }
            if let next = rest.first, dropped.contains(next), let noun = rest.dropFirst().first, nouns.contains(noun) { return (0.5, 3) }
            return nil
        }
        if nouns.contains(first) { return (1, 1) }
        if let (count, used) = SpokenNumber.read(words), (1...Int(most)).contains(count),
           let noun = words.dropFirst(used).first, nouns.contains(noun) { return (Double(count), used + 1) }
        return nil
    }

    private enum FollowUp { case same, more, back }

    private static let directions: [Substring: ScrollDirection] = [
        "up": .up, "down": .down, "üles": .up, "ülespoole": .up, "alla": .down, "allapoole": .down,
    ]
    private static let dropped: Set<Substring> = ["a", "an", "the", "by", "back", "whole", "full", "terve", "võrra", "tagasi", "of"]
    private static let bits: Set<Substring> = ["bit", "little", "slightly", "tad", "natuke", "natukene", "veidi", "veidike", "pisut"]
    private static let more: Set<Substring> = ["again", "more", "further", "veel", "uuesti", "edasi"]
    private static let lots: Set<Substring> = ["lot", "palju"]
    private static let nouns: Set<Substring> = [
        "page", "pages", "screen", "screens", "screenful", "leht", "lehe", "lehte", "lehekülg", "lehekülge", "lehekülje",
        "ekraan", "ekraani", "ekraanitäis", "ekraanitäit", "ekraanitäie",
    ]
    private static let followUps: [String: FollowUp] = {
        var followUps: [String: FollowUp] = [:]
        for (follow, patterns) in [
            (FollowUp.same, ["(once|one time|) again", "once more", "one more time", "same again", "do (it|that) again", "more", "further",
                             "keep scrolling", "veel", "veel (üks|) kord", "veel korra", "uuesti", "(tee|) sama uuesti", "edasi"]),
            (.more, ["(a|just a|) (little|bit|little bit|tad) (more|further)", "(natuke|natukene|veidi|pisut) (veel|edasi)",
                     "veel (natuke|natukene|veidi|pisut)"]),
            (.back, ["(go|scroll|) back (up|down|) (a|just a) (little|bit|little bit|tad)", "(a|) (little|bit|little bit) back",
                     "too far", "(natuke|natukene|veidi|pisut) tagasi", "(keri|) tagasi (natuke|natukene|veidi|pisut)", "liiga palju", "liiga kaugele"]),
        ] {
            for phrase in PhraseTable.expand(patterns) { followUps[phrase] = follow }
        }
        return followUps
    }()
}
