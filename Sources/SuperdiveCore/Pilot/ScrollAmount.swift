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
        guard let said = Said(text) else { return nil }
        if let direction = said.direction { return .scroll(direction, pages: said.pages) }
        // "Scroll again" and "scroll back a bit" go by the last scroll (`again`), which is asked first. Without one, "back two
        // pages" is up, to what was read before, and "back a bit" may be either way. "More" is down: people read on.
        if said.isBack { return said.pages.map { .scroll(.up, pages: $0) } }
        return .scroll(.down, pages: said.pages)
    }

    /// The scroll `text` asks for just after `last`: the same again, a bit more of it, or a bit back.
    static func again(_ text: String, after last: Command) -> Command? {
        guard case .scroll(let direction, let lastPages) = last else { return nil }
        let onward: ScrollDirection = [.up, .top].contains(direction) ? .up : .down
        let back: ScrollDirection = onward == .down ? .up : .down
        switch followUps[text] {
        case .same: return last
        case .more: return .scroll(onward, pages: bit)
        case .back: return .scroll(back, pages: bit)
        case nil: break
        }
        // The same with its verb: "scroll back a page", "scroll a bit more", "keri veel".
        guard let said = Said(text), said.direction == nil, said.isBack || said.isAgain else { return nil }
        let pages = said.pages ?? (said.isBit ? bit : nil)
        if said.isBack { return .scroll(back, pages: pages ?? lastPages) }
        return pages.map { .scroll(onward, pages: $0) } ?? last
    }

    /// The words of a sentence that starts with "scroll" or "keri", when it has no others.
    private struct Said {
        var direction: ScrollDirection?
        var pages: Double?
        var isBit = false, isAgain = false, isBack = false

        init?(_ text: String) {
            var words = ArraySlice(text.split(separator: " "))
            guard let verb = words.popFirst(), ["scroll", "keri", "skrolli"].contains(verb), (1...7).contains(words.count) else { return nil }
            while let word = words.first {
                // "two more pages"
                if let (_, used) = SpokenNumber.read(words), let next = words.dropFirst(used).first, more.contains(next) {
                    isAgain = true
                    words.remove(at: words.startIndex + used)
                }
                if let way = directions[word] {
                    guard direction == nil else { return nil }
                    direction = way
                    words.removeFirst()
                } else if dropped.contains(word) || word == "some" && words.dropFirst().first.map(more.contains) == true {
                    words.removeFirst()
                } else if backwards.contains(word) {
                    isBack = true
                    words.removeFirst()
                } else if bits.contains(word) {
                    isBit = true
                    words.removeFirst()
                } else if more.contains(word) {
                    isAgain = true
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
            guard !(isBit && pages != nil), isBit || isAgain || isBack || pages != nil else { return nil }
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
    private static let dropped: Set<Substring> = ["a", "an", "the", "by", "just", "whole", "full", "once", "terve", "võrra", "of", "kord", "korra"]
    private static let backwards: Set<Substring> = ["back", "tagasi"]
    private static let bits: Set<Substring> = ["bit", "little", "slightly", "tad", "natuke", "natukene", "veidi", "veidike", "pisut"]
    private static let more: Set<Substring> = ["again", "more", "further", "another", "veel", "uuesti", "edasi"]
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
