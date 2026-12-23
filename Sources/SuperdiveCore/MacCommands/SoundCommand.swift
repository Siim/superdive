import Foundation

/// The Mac's volume (`volume 30`) and whatever plays music or video (`music pause`).
///
/// Brightness and dark mode aren't here: macOS has no public call for the first, and the second needs permission to
/// control System Events, which this app doesn't ask for. Those requests go on to the Brain.
public enum SoundCommand: Sendable, Equatable {
    case volume(percent: Int)
    /// Louder, or quieter below zero, in percentage points.
    case volumeBy(Int)
    case mute
    case unmute
    case media(MediaKey)

    /// What the media keys on a keyboard ask the app that plays.
    public enum MediaKey: String, Sendable, Equatable, CaseIterable {
        case play, pause, next, previous
    }

    public init?(spec: String) {
        let words = spec.lowercased().split(whereSeparator: \.isWhitespace)
        guard words.count == 2 else { return nil }
        switch (words[0], words[1]) {
        case ("volume", "mute"): self = .mute
        case ("volume", "unmute"): self = .unmute
        case ("volume", let level):
            let digits = level.hasSuffix("%") ? level.dropLast() : level
            guard let number = Int(digits) else { return nil }
            if digits.hasPrefix("+") || digits.hasPrefix("-") {
                guard number != 0, abs(number) <= 100 else { return nil }
                self = .volumeBy(number)
            } else {
                guard (0...100).contains(number) else { return nil }
                self = .volume(percent: number)
            }
        case ("music", let key):
            guard let key = MediaKey(rawValue: String(key)) else { return nil }
            self = .media(key)
        default: return nil
        }
    }

    /// The specs the Brain may write, one a line, with what each does.
    static let brainHelp = """
          volume 30 (percent), volume +10, volume -10, volume mute, volume unmute: how loud the Mac is.
          music play, music pause, music next, music previous: whatever plays now (Music, Spotify, a video).
        """

    public var spec: String {
        switch self {
        case .volume(let percent): "volume \(percent)"
        case .volumeBy(let points): points > 0 ? "volume +\(points)" : "volume \(points)"
        case .mute: "volume mute"
        case .unmute: "volume unmute"
        case .media(let key): "music \(key.rawValue)"
        }
    }

    public var summary: String {
        switch self {
        case .volume(let percent): "Set the volume to \(percent)%"
        case .volumeBy(let points): points > 0 ? "Turn the volume up" : "Turn the volume down"
        case .mute: "Mute the sound"
        case .unmute: "Turn the sound back on"
        case .media(.play): "Play the music"
        case .media(.pause): "Pause the music"
        case .media(.next): "Skip to the next song"
        case .media(.previous): "Go back to the previous song"
        }
    }

    // MARK: Words

    /// How far "a bit louder", "louder" and "much louder" go, in percentage points. A press of the keyboard's volume key is 6.
    static let small = 5, usual = 10, large = 25

    /// Reads "louder", "volume 30 percent", "mute the sound", "pause the music", "järgmine lugu". The sound or the music
    /// has to be named, except in "louder" and "quieter": "mute" alone is the microphone's, and "stop", "pause" and
    /// "turn it down" may be about the task.
    static func phrase(_ request: String) -> SoundCommand? {
        let text = Grammar.normalize(request)
        // Runs on every partial transcript: most sentences go here, on their first word.
        let first = text.prefix { $0 != " " && $0 != "," }
        guard Phrases.openers.contains(first) || first.first?.isNumber == true, text.utf8.count <= 80 else { return nil }

        var words = ArraySlice(text.split { $0 == " " || $0 == "," })
        guard words.count <= 12 else { return nil }
        var key: [Substring] = []
        var step: Int?
        var level: (value: Int, named: Bool)?
        while let word = words.first {
            if Phrases.dropped.contains(word) {
                words.removeFirst()
            } else if let size = Phrases.sizes[word] {
                guard step == nil || step == size else { return nil }
                step = size
                words.removeFirst()
            } else if let read = percent(words) {
                guard level == nil else { return nil }
                level = (read.value, read.named)
                key.append("#")
                words.removeFirst(read.count)
            } else {
                key.append(Phrases.classes[word] ?? word)
                words.removeFirst()
            }
        }
        guard let meaning = Phrases.table[key.joined(separator: " ")] else { return nil }
        switch (meaning, level, step) {
        case (.change(let sign), nil, _):
            return .volumeBy(sign * (step ?? usual))
        // "volume up 10 percent", never "half louder".
        case (.change(let sign), let level?, nil):
            return level.value > 0 && !level.named ? .volumeBy(sign * level.value) : nil
        case (.set, let level?, nil):
            return .volume(percent: level.value)
        case (.does(let command), nil, nil):
            return command
        default:
            return nil
        }
    }

    /// "30", "30%", "thirty percent", "half", "maximum". `named`: said without a number.
    private static func percent(_ words: ArraySlice<Substring>) -> (value: Int, count: Int, named: Bool)? {
        guard var first = words.first else { return nil }
        if let level = Phrases.levels[first] { return (level, 1, true) }
        var signed = false
        if first.count > 1, first.hasSuffix("%") {
            first = first.dropLast()
            signed = true
        }
        guard let read = SpokenNumber.read([first] + words.dropFirst()) else { return nil }
        let unit = words.dropFirst(read.count).first
        return (read.value, read.count + (!signed && unit.map(Phrases.units.contains) == true ? 1 : 0), false)
    }

    private enum Meaning {
        case change(Int)
        case set
        case does(SoundCommand)
    }

    private enum Phrases {
        /// Words that change nothing.
        static let dropped: Set<Substring> = [
            "the", "a", "an", "my", "some", "even", "just", "right", "now",
            "veel", "õige", "nüüd", "mulle", "minu",
        ]
        static let sizes: [Substring: Int] = [
            "bit": small, "little": small, "slightly": small, "tad": small,
            "natuke": small, "natukene": small, "veidi": small, "veidike": small, "pisut": small,
            "much": large, "lot": large, "palju": large, "tunduvalt": large, "kõvasti": large,
        ]
        static let units: Set<Substring> = ["percent", "%", "protsenti", "protsent", "protsendi", "protsendile"]
        static let levels: [Substring: Int] = [
            "half": 50, "full": 100, "max": 100, "maximum": 100,
            "pool": 50, "poole": 50, "poolele": 50, "pooleks": 50,
            "maksimum": 100, "maksimumi": 100, "maksimumile": 100, "maksimumini": 100, "põhja": 100,
        ]
        /// V: the volume. S: other words for the sound. M: what plays. T: one piece of it. C: the Mac.
        static let classes: [Substring: Substring] = {
            var classes: [Substring: Substring] = [:]
            for (name, words) in [
                "V": "volume volüüm volüümi heli helitugevus helitugevust helitugevuse",
                "S": "sound audio speakers speaker",
                "M": "music playback podcast audiobook radio muusika muusikat muusikaga taskuhääling taskuhäälingu raadio",
                "T": "song track tune lugu loo laul laulu laulule loole pala",
                "C": "computer mac laptop arvuti",
                "NEXT": "järgmine järgmist järgmise järgmisele",
                "LAST": "eelmine eelmist eelmise eelmisele",
            ] as KeyValuePairs<Substring, String> {
                for word in words.split(separator: " ") { classes[word] = name }
            }
            return classes
        }()

        static let table: [String: Meaning] = {
            var table: [String: Meaning] = [:]
            func add(_ meaning: Meaning, _ patterns: [String]) {
                for phrase in PhraseTable.expand(patterns) { table[phrase] = meaning }
            }
            add(.change(1), [
                "louder", "make (it|V|S|M) louder", "(V|S|M) (louder|up)", "turn up (V|S|M)", "turn (V|S|M) up",
                "(raise|increase) (V|S)", "V up (by|) #", "turn V up (by|) #", "turn up V by #", "(raise|increase) V by #",
                "valjemaks", "valjemini", "(pane|keera|tee|muuda|sea) (V|M|) valjemaks", "(V|M) (valjemaks|valjemini)",
                "tee see valjemaks", "(keera|pane|) V (suuremaks|üles)", "keera V juurde", "(pane|) hääl valjemaks",
                "(keera|pane|tee|) V # (võrra|) valjemaks",
            ])
            add(.change(-1), [
                "quieter", "make (it|V|S|M) quieter", "(V|S|M) (quieter|down)", "turn down (V|S|M)", "turn (V|S|M) down",
                "(lower|decrease|reduce) (V|S|M)", "V down (by|) #", "turn V down (by|) #", "turn down V by #",
                "(lower|decrease|reduce) V by #",
                "vaiksemaks", "vaiksemini", "vaiksemalt", "(pane|keera|tee|muuda|sea) (V|M|) vaiksemaks",
                "(V|M) (vaiksemaks|vaiksemini|vaiksemalt)", "tee see vaiksemaks", "(pane|) hääl vaiksemaks",
                "(keera|pane|tee|) V (väiksemaks|madalamaks|maha|alla)", "(keera|pane|tee|) V # (võrra|) vaiksemaks",
            ])
            add(.set, [
                "V #", "# V", "V (to|at) #", "(set|put|change|turn|bring|make) (V|S|M) (to|at|) #",
                "turn V (up|down) to #", "turn (up|down) V to #", "(raise|increase|lower|decrease|reduce) V to #",
                "V # peale", "(pane|keera|sea|seadista|määra|muuda|tee) V # (peale|)",
            ])
            add(.does(.volume(percent: 100)), ["(turn|) V all way up", "turn up V all way"])
            add(.does(.volume(percent: 0)), ["(turn|) V all way down", "turn down V all way"])
            add(.does(.mute), [
                "mute (V|S|M|C)", "silence (V|S|C)", "turn off (V|S)", "turn (V|S) off", "(V|S) off",
                "(vaigista|summuta) (V|M|C)", "(pane|lülita|keera|) V (välja|kinni)",
            ])
            add(.does(.unmute), [
                "unmute (V|S|M|C)", "turn (back|) on (V|S)", "turn (V|S) (back|) on", "(V|S) (back|) on",
                "(pane|lülita|keera|) V (tagasi|) (sisse|peale)", "(pane|lülita|too) V tagasi",
            ])
            add(.does(.media(.play)), [
                "play (M|T)", "(resume|continue|unpause) (M|T)", "start (T|playing M)", "turn on M", "turn M (back|) on",
                "(mängi|lase|jätka) (M|T)", "(pane|) M (mängima|käima|tööle)", "(pane|lülita) M (tagasi|) sisse",
            ])
            add(.does(.media(.pause)), [
                "(pause|stop) (this|) (M|T)", "stop playing M", "turn off M", "turn M off",
                "(pane|) (M|T) (pausile|seisma)", "(peata|pausi|lõpeta|seiska) (M|T)", "(pane|lülita|) M (kinni|välja)",
            ])
            add(.does(.media(.next)), [
                "next T", "(play|skip to|go to) next T", "skip (this|) T",
                "NEXT T (juurde|)", "(pane|mängi|lase) NEXT T", "(mine|liigu|hüppa) NEXT T (juurde|)",
                "jäta (see|) T vahele",
            ])
            add(.does(.media(.previous)), [
                "previous T", "(play|go to|go back to|skip back to) previous T", "go back T",
                "LAST T (juurde|)", "(pane|mängi|lase) LAST T", "(mine|liigu) (tagasi|) LAST T (juurde|)",
            ])
            return table
        }()

        /// Every word a phrase can start with.
        static let openers: Set<Substring> = {
            var starts = Set(table.keys.compactMap { $0.split(separator: " ").first })
            for (word, name) in classes where starts.contains(name) { starts.insert(word) }
            return starts.union(dropped).union(sizes.keys).union(levels.keys)
        }()
    }
}
