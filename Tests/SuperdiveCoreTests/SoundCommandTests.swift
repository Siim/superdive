import Foundation
import Testing
@testable import SuperdiveCore

@Suite struct SoundCommandTests {
    static let apps = ["Safari", "Notes", "Music", "Spotify", "Podcasts", "Voice Memos", "Volume Mixer", "Mail", "Finder"]

    @Test(arguments: [
        ("volume 30 percent", SoundCommand.volume(percent: 30)), ("Volume 30%.", .volume(percent: 30)), ("volume thirty", .volume(percent: 30)),
        ("set the volume to thirty five percent", .volume(percent: 35)), ("turn the volume down to 20", .volume(percent: 20)),
        ("Superdive, put the volume at half please", .volume(percent: 50)), ("30 percent volume", .volume(percent: 30)),
        ("full volume", .volume(percent: 100)), ("turn the volume all the way up", .volume(percent: 100)),
        ("volume one hundred", .volume(percent: 100)), ("volume zero", .volume(percent: 0)),
        ("louder", .volumeBy(10)), ("a bit louder", .volumeBy(5)), ("much louder", .volumeBy(25)), ("make it a little louder", .volumeBy(5)),
        ("turn up the volume", .volumeBy(10)), ("turn the music up", .volumeBy(10)), ("volume up 10 percent", .volumeBy(10)),
        ("quieter", .volumeBy(-10)), ("a bit quieter", .volumeBy(-5)), ("can you turn the sound down a bit", .volumeBy(-5)),
        ("lower the volume by 15", .volumeBy(-15)), ("volume down", .volumeBy(-10)),
        ("mute the sound", .mute), ("Mute the Mac", .mute), ("turn off the sound", .mute), ("sound off", .mute),
        ("unmute the sound", .unmute), ("turn the sound back on", .unmute), ("sound on", .unmute),
        ("pause the music", .media(.pause)), ("stop the music", .media(.pause)), ("pause this song", .media(.pause)),
        ("play some music", .media(.play)), ("resume the music", .media(.play)), ("continue the podcast", .media(.play)),
        ("next song", .media(.next)), ("skip this song", .media(.next)), ("play the next track", .media(.next)),
        ("previous song", .media(.previous)), ("go back a song", .media(.previous)),
    ])
    func english(said: String, wanted: SoundCommand) {
        #expect(SoundCommand.phrase(said) == wanted)
        #expect(Grammar.parse(said, apps: Self.apps) == .mac(.sound(wanted)))
        #expect(Grammar.isFastCommand(said), "commits as soon as it is said")
    }

    @Test(arguments: [
        ("heli valjemaks", SoundCommand.volumeBy(10)), ("valjemaks", .volumeBy(10)), ("natuke valjemaks", .volumeBy(5)),
        ("pane muusika valjemaks", .volumeBy(10)), ("keera heli juurde", .volumeBy(10)), ("palju valjemaks", .volumeBy(25)),
        ("vaiksemaks", .volumeBy(-10)), ("pane heli natuke vaiksemaks", .volumeBy(-5)), ("keera heli maha", .volumeBy(-10)),
        ("heli 30 protsenti", .volume(percent: 30)), ("pane heli kolmekümne protsendi peale", .volume(percent: 30)),
        ("helitugevus viiskümmend", .volume(percent: 50)), ("pane heli poole peale", .volume(percent: 50)),
        ("sea helitugevus kolmkümmend viis", .volume(percent: 35)), ("heli kolmekümnele", .volume(percent: 30)),
        ("vaigista heli", .mute), ("pane heli kinni", .mute), ("lülita heli välja", .mute),
        ("pane heli tagasi", .unmute), ("lülita heli sisse", .unmute),
        ("pane muusika pausile", .media(.pause)), ("peata muusika", .media(.pause)), ("muusika kinni", .media(.pause)),
        ("pane muusika mängima", .media(.play)), ("mängi muusikat", .media(.play)),
        ("järgmine lugu", .media(.next)), ("järgmine laul palun", .media(.next)), ("mine järgmise loo juurde", .media(.next)),
        ("eelmine lugu", .media(.previous)), ("mängi eelmist lugu", .media(.previous)),
    ] as [(String, SoundCommand)])
    func estonian(said: String, wanted: SoundCommand) {
        #expect(SoundCommand.phrase(said) == wanted)
        #expect(Grammar.parse(said, apps: Self.apps) == .mac(.sound(wanted)))
    }

    /// Words that belong to the microphone, the task, the screen, an app or a sentence for the Brain.
    @Test(arguments: [
        "mute", "unmute", "stop", "wait", "pause", "resume", "continue", "keep going", "play", "next", "previous", "skip", "back",
        "turn it down", "turn it up", "turn it off", "turn that off", "be quiet", "quiet", "silent mode", "mute yourself",
        "turn off voice", "turn on voice replies", "mute Spotify", "mute this tab", "mute Anna", "next tab", "next page", "previous tab",
        "play the video", "play Bohemian Rhapsody", "play the song Bohemian Rhapsody", "play the next episode of Severance",
        "add this song to my playlist", "send Anna the song", "open Music", "start Music", "open Volume Mixer", "volume",
        "volume 150", "volume thirty two dogs", "what's the volume", "how loud is it", "open volume 3 of the report", "lower the price to 30",
        "make the text louder", "brighter", "dark mode on", "increase the font size", "turn the page", "turn up at five",
        "the sound of music", "type louder", "type: next song", "remember volume 30", "search for next song", "half", "30", "one", "the",
        "vait", "ole vait", "vaiki", "hääl välja", "pane hääl välja", "paus", "peata", "jätka", "järgmine", "järgmine leht", "eelmine",
        "lisa heli", "ava muusika", "lugu", "saada lugu Annale", "räägi valjemini Annaga", "pane kinni", "tume režiim sisse", "heledamaks",
        "mis lugu see on", "kirjuta lugu",
    ])
    func leavesOtherWordsAlone(said: String) {
        #expect(SoundCommand.phrase(said) == nil)
        if case .mac(.sound)? = Grammar.parse(said, apps: Self.apps) { Issue.record("\(said) is a sound command") }
    }

    /// The words the voice session reads first keep their meaning, and none of ours are theirs.
    @Test func neverMeansTheMicrophoneOrTheTask() {
        for said in ["louder", "mute the sound", "sound off", "pause the music", "stop the music", "resume the music", "vaiksemaks",
                     "lülita heli välja", "peata muusika", "next song", "a bit quieter"] {
            #expect(SpokenControl.parse(said) == nil, "\(said)")
            #expect(VoiceReplyCommand.parse(said) == nil, "\(said)")
            #expect(T3CodeVoiceCommand.parse(said) == nil, "\(said)")
            #expect(Grammar.parseStandingRule(said) == nil, "\(said)")
            #expect(Grammar.memoryCommand(said) == nil, "\(said)")
        }
        #expect(VoiceReplyCommand.parse("mute yourself") == .disable)
        #expect(SpokenControl.parse("pause") == .pause && SpokenControl.parse("keep going") == .resume)
    }

    @Test(arguments: [
        SoundCommand.volume(percent: 0), .volume(percent: 100), .volumeBy(10), .volumeBy(-25), .mute, .unmute,
        .media(.play), .media(.pause), .media(.next), .media(.previous),
    ])
    func aSpecReadsBack(command: SoundCommand) {
        #expect(SoundCommand(spec: command.spec) == command)
        #expect(MacCommand(spec: "  \(command.spec.uppercased()) ") == .sound(command))
        #expect(!command.summary.isEmpty)
    }

    @Test(arguments: ["volume", "volume loud", "volume 101", "volume -0", "volume +0", "volume +200", "volume 30 40", "music", "music stop",
                      "music louder", "brightness 30", "volume mute now", ""])
    func badSpecsAreRefused(spec: String) {
        #expect(SoundCommand(spec: spec) == nil)
    }

    @Test func theBrainHearsOfEverySpec() {
        let prompt = MacCommand.brainHelp
        for spec in ["volume 30", "volume +10", "volume -10", "volume mute", "volume unmute", "music play", "music pause", "music next", "music previous"] {
            #expect(prompt.contains(spec))
            #expect(MacCommand(spec: spec)?.spec == spec)
        }
    }

    @Test(arguments: [("nineteen", 19), ("twenty one", 21), ("ninety-nine", 99), ("üheksakümmend üheksa", 99), ("viieteistkümne", 15), ("7", 7)])
    func numbers(said: String, value: Int) {
        let words = ArraySlice(said.split(separator: " "))
        let read = SpokenNumber.read(words)
        #expect(read?.value == value && read?.count == words.count)
    }
}
