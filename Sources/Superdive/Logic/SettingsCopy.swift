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
                + "checking steps. When your Brain plans a task, it gets a screenshot too. The server has to be running, with "
                + "a vision model such as qwen3-vl:4b: Jev doesn't stand in for it. Detect Local Models lists what it has."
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

    /// What an open mic with side talk filtered takes when there is no Jev key to ask with (`VoiceRouting.runsUnjudged`).
    private static let takenWithoutJev = "only sentences that start with “Superdive”, direct follow-ups to what it showed, "
        + "and “stop”, “wait” or “resume” during a task are acted on"

    /// What an open mic that takes every sentence still leaves out: `SpokenRouter.heard`, `allowsActiveTaskOpenMicSentence`.
    private static let neverTaken = "what may have come from the speakers and, during a task, single words other than "
        + "“stop”, “wait” and “resume”"

    /// `engine`: the one in use (`AppPreferences.effectiveSpeechEngine`).
    static func voice(_ mode: VoiceMode, filtersSideTalk: Bool, engine: SpeechEngine, hasJevKey: Bool) -> String {
        switch mode {
        case .openMic:
            let check = if !filtersSideTalk {
                ", and Superdive acts on every sentence. It leaves out \(neverTaken)."
            } else if hasJevKey {
                ", and Jev reads each sentence to tell whether it was said to Superdive."
            } else {
                ". Telling whether a sentence was said to Superdive needs a Jev key: until you add one, \(takenWithoutJev)."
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
        + "are acted on. Needs a Jev key: without one, \(takenWithoutJev). Off: every sentence is acted on, except "
        + "\(neverTaken). Nothing is sent for this check."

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

    // MARK: Custom instructions and repeated tasks

    static let customInstructions = "How you like things done. Superdive follows them in every task of yours that the Brain "
        + "plans, unless you ask otherwise. Simple commands, such as “open Notes”, don't use them."

    static let repeatedTasksHelp = "When a task the Brain planned finishes cleanly, Superdive keeps its steps. Asked the same "
        + "thing again, it runs them without waiting for the Brain, and hands over to the Brain at the first step that "
        + "doesn't fit. If the steps don't begin with opening an app, you have to be in the same app as the first time."

    /// `Pilot.keepableRecipe` and `Recipe.replayable`.
    static let repeatedTasks = "Saved privately on this Mac only (~/Library/Application Support/Superdive/recipes.json). Never "
        + "kept: tasks that send, delete, pay or post, tasks in sensitive or hidden apps or in the background, tasks the Brain "
        + "had to plan again or that you corrected, stopped or declined, questions, text that wasn't in your own words, drags "
        + "and drawings, and tasks of more than \(Recipe.maxSteps) steps."

    // MARK: Later

    static let later = "Schedules run while Superdive is open and the Mac is awake and unlocked, up to an hour late. Anything "
        + "that sends, deletes or pays waits for your OK, except a message to T3 Code, which goes at once. “Tell me when the "
        + "export finishes” watches one window until it has happened."

    // MARK: Coding agents

    static let codingAgents = "An agent's task shows on the HUD with its name. Sending, deleting, paying and posting wait for "
        + "your click. Stop ends the task, and so does Escape twice, whatever app you are in. What you ask for goes first. "
        + "Agents can't use or look at terminals, password managers or System Settings, but while an agent's task works in "
        + "front, the picture of the display can show such a window beside the app. A picture of a window goes only to the "
        + "agent that asked for it."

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
                + "Your Type and Dictate shortcuts stop it too. A click, scroll or key outside the card also pauses the task. Restarting, "
                + "shutting down and logging out, payments, new recipients, sensitive data, off-scope actions, deleting "
                + "several files, Terminal, password managers and System Settings always wait for your answer."
        case .automatic:
            "Superdive acts at once, without a review card, also in Terminal and for sending, paying and deleting. When you "
                + "ask it to restart, shut down or log out, it does that without a card too. It still asks before a "
                + "task may see an app you hid. What a coding agent, a schedule or a watch asks for still waits "
                + "for you. Shell commands that delete folders, wipe a disk or run as an administrator are still refused, and "
                + "so are macOS password prompts."
        }
    }

    /// Settings › Background mode. A coding agent's task differs: Escape twice stops that one in any app.
    static let backgroundMode = "Off by default. Sensitive apps, games and Screen Sharing always stay in front. Some steps "
        + "need the app in front, such as scrolling, dragging, a right-click, opening a menu, Save or Undo. Superdive asks "
        + "before it brings the app forward; with Never ask (fully automatic), your own tasks don't ask. While a task of yours works in "
        + "the background, Escape twice stops it only in that app or in Superdive's own panel; Stop always works."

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
