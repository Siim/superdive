import Foundation

/// Why a watch can't see its window right now, or any more.
public enum WatchBlind: Error, Sendable, Equatable {
    case closed
    case minimized
    /// macOS doesn't let Superdive see it: Screen Recording, or the Downloads folder.
    case notAllowed
    /// The user hides the app from Superdive now (`HiddenApps`).
    case appHidden
    /// The app is on the list of sensitive apps now.
    case appSensitive
    case failed
}

/// One window as a watch sees it. `WindowWatchEyes` in SuperdiveMac.
public protocol WatchEyes: Sendable {
    /// The window now, as a 64 × 40 grid of brightness.
    func glance() async throws -> LumaGrid
    /// The window as of the last glance, sharp enough to read.
    func look() async throws -> Observation
    /// The text in it, read on this Mac.
    func text(in observation: Observation) async -> [String]
    func stop() async
}

/// What a watch has to say while it runs.
public enum WatchNews: Sendable, Equatable {
    /// An error or a question is in the way. It keeps watching.
    case stuck
    /// The window is minimized: it can't be seen until it is back.
    case hidden
    /// The vision model hasn't answered for a while. It keeps trying.
    case unanswered
}

public enum WatchEnd: Sendable, Equatable {
    /// `already`: it was so when the watch began.
    case happened(already: Bool)
    /// A download went away without a finished file.
    case gaveUp
    case closed
    case notAllowed
    case appHidden
    case appSensitive
    /// The time is up, and it hasn't happened.
    case expired
    /// The time is up, but the last look failed: nobody knows whether it happened.
    case unseen
}

/// Watches one window until what the user waits for has happened: a small picture every second and a half, the text in it
/// once something changed, and a question to the vision model only when that says something new.
public struct WatchLoop: Sendable {
    public static let every: Duration = .milliseconds(1500)
    /// Something is changing: looking again soon tells when it has settled.
    static let soon: Duration = .milliseconds(500)
    static let whileHidden: Duration = .seconds(5)
    /// How many looks in a row may fail before a watch whose time is up says that it couldn't look. Wi-Fi takes a while to
    /// come back after sleep.
    static let lastTries = 4
    /// And how many it takes at most then, whatever they show.
    static let lastLooks = 6

    /// The probabilities that it happened and that it is stuck.
    public typealias Ask = @Sendable (WatchQuestion, Observation) async throws -> (isTrue: Double, isStuck: Double)

    public var question: WatchQuestion
    public var until: Date
    public var eyes: any WatchEyes
    public var ask: Ask
    /// The screen is locked: nothing can be seen, so nothing is looked at.
    public var isLocked: @Sendable () -> Bool
    public var now: @Sendable () -> Date
    public var sleep: @Sendable (Duration) async throws -> Void

    public init(question: WatchQuestion, until: Date, eyes: any WatchEyes, ask: @escaping Ask,
                isLocked: @escaping @Sendable () -> Bool = { false }, now: @escaping @Sendable () -> Date = { .now },
                sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.question = question
        self.until = until
        self.eyes = eyes
        self.ask = ask
        self.isLocked = isLocked
        self.now = now
        self.sleep = sleep
    }

    /// Nil when the watch was cancelled. `news` may be called several times before it ends.
    public func run(news: @Sendable (WatchNews) async -> Void) async -> WatchEnd? {
        let end = await watch(news: news)
        await eyes.stop()
        return Task.isCancelled ? nil : end
    }

    private func watch(news: @Sendable (WatchNews) async -> Void) async -> WatchEnd {
        var sense = WatchSense(), pace = WatchPace(), verdict = WatchVerdict()
        var failures = 0, blinks = 0
        /// The model wasn't asked yet, or its answer needs a second look: ask whatever the picture says.
        var mustAsk = true
        var isHidden = false, toldUnanswered = false
        /// Only the first answers, given right away, can say it was so all along.
        var already = true
        let began = now()
        var wait = Self.every
        /// A look that was answered is still missing, and comes before the time is up: at the start (Superdive may have been
        /// closed until now), after a locked screen, and when the model didn't answer.
        var owesLook = true
        var lateLooks = 0

        while !Task.isCancelled {
            if isLocked() {
                owesLook = true
                // Whatever failed before was before: it gets its tries again.
                (failures, blinks) = (0, 0)
                guard (try? await sleep(Self.whileHidden)) != nil else { break }
                continue
            }
            if owesLook, !mustAsk { mustAsk = true }
            if now() >= until {
                if !owesLook || failures + blinks >= Self.lastTries || lateLooks >= Self.lastLooks {
                    return owesLook || blinks > 0 || isHidden ? .unseen : .expired
                }
                lateLooks += 1
            }
            wait = Self.every
            do {
                let grid = try await eyes.glance()
                isHidden = false
                blinks = 0
                let look = sense.look(at: grid, now: now())
                if look == .quiet || look == .restless { pace.rest(now: now()) }
                if look == .moving { wait = Self.soon }
                if mustAsk || ((look == .changed || look == .restless) && pace.mayAsk(now: now(), news: true)) {
                    let observation = try await eyes.look()
                    let text = await eyes.text(in: observation)
                    let isNews = !sense.newText(text).isEmpty
                    // A caret or a spinner is only known for one after a few looks, and says nothing after that.
                    if !mustAsk, !isNews, look == .restless || !sense.knowsFlicker { try await sleep(wait); continue }
                    if mustAsk || pace.mayAsk(now: now(), news: isNews) {
                        pace.asked(now: now())
                        do {
                            let reply = try await ask(question, observation)
                            failures = 0
                            toldUnanswered = false
                            if now().timeIntervalSince(began) > 20 { already = false }
                            sense.didAnswer(grid, text: text)
                            mustAsk = false
                            switch verdict.take(isTrue: reply.isTrue, isStuck: question.isStuck == nil ? 0 : reply.isStuck, now: now()) {
                            case .no:
                                already = false
                                owesLook = false
                                pace.refused(news: isNews)
                            case .again:
                                mustAsk = true
                                owesLook = true
                                wait = .milliseconds(Int(WatchVerdict.apart * 1000))
                            case .stuck:
                                already = false
                                owesLook = false
                                await news(.stuck)
                            case .happened:
                                return .happened(already: already)
                            }
                        } catch is CancellationError {
                            break
                        } catch {
                            // No network for a moment: the change still has to be asked about.
                            failures += 1
                            owesLook = true
                            mustAsk = true
                            wait = .seconds(min(60, 3 << min(failures, 5)))
                            if failures == 4, !toldUnanswered {
                                toldUnanswered = true
                                await news(.unanswered)
                            }
                        }
                    }
                }
            } catch is CancellationError {
                break
            } catch let blind as WatchBlind {
                switch blind {
                case .closed: return .closed
                case .notAllowed: return .notAllowed
                case .appHidden: return .appHidden
                case .appSensitive: return .appSensitive
                case .minimized:
                    // Trying again shows nothing until the user opens it.
                    owesLook = false
                    wait = Self.whileHidden
                    if !isHidden { await news(.hidden) }
                    isHidden = true
                case .failed:
                    // One picture that failed says nothing; a minute of them means the window can't be seen.
                    blinks += 1
                    wait = Self.whileHidden
                    if blinks == 12 { await news(.hidden) }
                }
            } catch {
                blinks += 1
                wait = Self.whileHidden
            }
            guard (try? await sleep(wait)) != nil else { break }
        }
        return .expired
    }
}
