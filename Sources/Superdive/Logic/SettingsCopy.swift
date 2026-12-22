import SuperdiveCore

/// What Settings says a choice does and where its data goes. Kept here, away from the views, so tests can hold the words
/// against the code they describe. Each text names the engine in use, not the default one.
enum SettingsCopy {
    // MARK: Vision

    /// `modelsReady`: every model the chosen MLX profile needs is on this Mac (`ResilientReflexes` uses Jev until then).
    static func vision(_ vision: LocalVisionSettings, modelsReady: Bool, hasJevKey: Bool, hasGroqKey: Bool) -> String {
        switch vision.backend {
        case .localMLX:
            let place = "Finding controls and checking steps happens on this Mac. When your Brain plans a task, it still "
                + "gets a screenshot."
            let until = modelsReady || !hasJevKey ? ""
                : " Until the model is downloaded, Jev does these checks and gets the screenshots."
            let profile = switch vision.mlxProfile {
            case .unified: " Unified uses one model for both."
            case .dualTurbo: " Dual-Model Turbo uses a small model for screen checks and a larger one for finding controls."
            case .custom: " Custom combines any of the models here, or other MLX vision models from Hugging Face."
            }
            return place + until + profile
        case .ollama:
            return "The Ollama server above (this Mac unless you change it) gets the screenshots for finding controls and "
                + "checking steps. When your Brain plans a task, it gets a screenshot too. Keep a vision model pulled, such "
                + "as qwen3-vl:4b, and click Detect Local Models to refresh."
        case .groq:
            return "Experimental. Groq gets the screenshots for finding controls and checking steps, and short commands to "
                + "plan. When your Brain plans a task, it gets a screenshot too. Needs a Groq API key"
                + (hasGroqKey || !hasJevKey ? "." : "; until you add one, Jev does these checks.")
        case .jev:
            return "Jev gets the screenshots for finding controls and checking steps. When your Brain plans a task, it gets "
                + "a screenshot too."
        }
    }

    static let ocrHelp = "Apple's text recognition, on this Mac, finds visible text to click in web pages, Electron apps "
        + "and custom buttons before a vision model is asked."
    static let fastPlannerHelp = "The vision model you chose plans everyday commands of 1–3 steps. Longer, unsure or "
        + "sensitive ones go to your Brain, and so does everything while the Brain's effort is high."

    // MARK: Listening

    private static func hears(_ engine: SpeechEngine) -> String {
        switch engine {
        case .elevenLabs: "ElevenLabs turns what it hears into text"
        case .local: "What it hears becomes text on this Mac"
        }
    }

    private static let micCloses = "The mic closes a minute after the last thing you said to Superdive (a running task keeps "
        + "it open), or when the screen locks."

    /// `engine`: the one in use (`AppPreferences.effectiveSpeechEngine`).
    static func voice(_ mode: VoiceMode, filtersSideTalk: Bool, engine: SpeechEngine, hasJevKey: Bool) -> String {
        switch mode {
        case .openMic:
            let check = if !filtersSideTalk {
                ", and Superdive acts on every sentence."
            } else if hasJevKey {
                ", and Jev reads each sentence to tell whether it was said to Superdive."
            } else {
                ". Telling whether a sentence was said to Superdive needs a Jev key: until you add one, only sentences that "
                    + "start with “Superdive”, and direct follow-ups to what it showed, are acted on."
            }
            return "The mic stays open while you work. \(hears(engine))\(check) \(micCloses)"
        case .wakePhrase:
            let speech = engine == .elevenLabs
                ? "ElevenLabs still gets everything the open mic hears, to find the name in it."
                : "What the mic hears becomes text on this Mac."
            return "The mic stays open, but Superdive takes only requests that start with “Superdive”. During a task, "
                + "“stop” and “wait” work without the name. \(speech) Good for calls."
        case .pushToTalk:
            return "Talk opens the mic for one request: press it again to send, or hold it while you speak and let go. "
                + "Good for noisy rooms."
        }
    }

    static let sideTalkHelp = "On: Jev gets the text of each sentence the open mic hears, and only those said to Superdive "
        + "are acted on. Needs a Jev key: without one, only sentences that start with “Superdive”, and direct follow-ups to "
        + "what it showed, are acted on. Off: every sentence is acted on, and nothing is sent for this check."

    static func computerAudio(_ engine: SpeechEngine) -> String {
        "Lets you say “reply to what she just said”. While this is on, what your Mac plays is turned into text "
            + (engine == .elevenLabs ? "by ElevenLabs" : "on this Mac")
            + ". Superdive keeps the last 5 minutes in memory and sends them to your Brain when it plans. Turning this off "
            + "forgets Superdive's copy, not what the Brain already got."
    }

    static let spokenReplies = "Speaking an answer sends its text, up to \(VoiceReplyCodec.maxSpokenCharacters) characters, "
        + "to ElevenLabs, also with On-Device speech."

    static let soundTriggers = "Apple's sound classifier listens on this Mac while the session mic is open; it doesn't run "
        + "when this is off or no rule is on. Suppressed while you speak, type, or speakers play. A triggered command follows "
        + "your Staying in control setting: with Never ask, it runs without a card."

    // MARK: Memory

    static let memory = "Saved in a file on this Mac (~/Library/Application Support/Superdive/memory.json). Facts that fit a "
        + "request are sent to your Brain with it. Superdive saves only what you ask it to remember. It refuses what looks "
        + "like a password, key or card number, but can miss one."

    // MARK: Staying in control

    static func approval(_ mode: ApprovalMode) -> String {
        switch mode {
        case .explicit:
            "Superdive shows what it's about to do and waits for you. Return never approves."
        case .countdown:
            "Escape or Cancel declines the step. Touching the mouse stops the countdown, and the card waits for your answer. "
                + "A click, scroll or key outside the card also pauses the task. Payments, new recipients, "
                + "sensitive data, off-scope actions, deleting several files, Terminal, password managers and System "
                + "Settings always ask."
        case .automatic:
            "Superdive acts at once, with no review cards, also in Terminal and for sending, paying and deleting. What a "
                + "coding agent or a schedule asks for still waits for you. Catastrophic shell wipes and macOS password "
                + "prompts are still blocked."
        }
    }

    static let autoResumeHelp = "Off: after you take over, Superdive waits for Resume. On: once you let go of the mouse and "
        + "keyboard, the HUD counts down, and Superdive looks at the screen again and goes on if the task's app is still in "
        + "front. A click, scroll or key during the countdown cancels it, and Superdive waits for Resume. Moving the mouse "
        + "starts the countdown over."

    // MARK: Phone remote

    static func phoneRemote(port: UInt16) -> String {
        "While this is on, Superdive listens on port \(port) on every network this Mac is on, without encryption: someone on "
            + "the same network could read what passes. Use it on a network you trust, or over Tailscale, which encrypts it. "
            + "A paired phone can start, pause, resume and stop tasks and decline review cards; with Never ask, its tasks run "
            + "without a card. It sees this Mac's name, the app in front, the current request, the last reply or error, and "
            + "what a waiting card asks. A pairing code works once, for 10 minutes. A paired phone keeps its access until you "
            + "revoke it."
    }
}
