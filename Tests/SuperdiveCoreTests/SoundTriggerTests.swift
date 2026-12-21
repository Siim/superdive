import CoreGraphics
import Foundation
import Testing
@testable import SuperdiveCore

@Suite struct SoundTriggerModelTests {
    @Test func soundKindMapsSoundAnalysisIdentifiers() {
        #expect(SoundKind(soundAnalysisIdentifier: "finger_snapping") == .fingerSnap)
        #expect(SoundKind(soundAnalysisIdentifier: "clapping") == .clap)
        #expect(SoundKind(soundAnalysisIdentifier: "whistling") == .whistle)
        #expect(SoundKind(soundAnalysisIdentifier: "knock") == .knock)
        // "tap" requires two rapid taps via DoubleTapDetector, never a single-shot match.
        #expect(SoundKind(soundAnalysisIdentifier: "tap") == nil)
        #expect(SoundKind(soundAnalysisIdentifier: "speech") == nil)
        #expect(SoundKind(soundAnalysisIdentifier: "unknown_sound") == nil)

        #expect(SoundKind.doubleTap.soundAnalysisIdentifier == "tap")
        for kind in SoundKind.allCases {
            #expect(SoundKind.monitoredSoundAnalysisIdentifiers.contains(kind.soundAnalysisIdentifier))
            #expect(!kind.label.isEmpty)
            #expect(!kind.verbPhrase.isEmpty)
        }
        for noise in SoundKind.competingNoiseIdentifiers {
            #expect(SoundKind.monitoredSoundAnalysisIdentifiers.contains(noise))
        }
    }

    @Test func standingRuleDefaultsAndAppFilterMatching() {
        let globalRule = StandingRule(sound: .fingerSnap, command: "  send the draft  ", appFilter: "   ")
        #expect(globalRule.minConfidence == StandingRule.defaultMinConfidence)
        #expect(StandingRule.defaultMinConfidence == 0.85)
        #expect(globalRule.appFilter == nil)
        #expect(globalRule.trimmedCommand == "send the draft")
        #expect(globalRule.hasCommand)
        #expect(globalRule.matchesApp(frontmostApp: "Safari"))
        #expect(globalRule.matchesApp(frontmostApp: nil))

        // Confidence clamping handles NaN, infinity, and out-of-range values safely.
        #expect(StandingRule(sound: .clap, command: "pause", minConfidence: .nan).minConfidence == 0.85)
        #expect(StandingRule(sound: .clap, command: "pause", minConfidence: .infinity).minConfidence == 0.85)
        #expect(StandingRule(sound: .clap, command: "pause", minConfidence: -0.2).minConfidence == 0)
        #expect(StandingRule(sound: .clap, command: "pause", minConfidence: 1.5).minConfidence == 1)

        let mailName = StandingRule(sound: .fingerSnap, command: "send the draft", appFilter: "Mail")
        #expect(mailName.matchesApp(frontmostApp: "Mail"))
        #expect(mailName.matchesApp(frontmostApp: "mail.app"))
        #expect(mailName.matchesApp(frontmostApp: nil, frontmostBundleID: "com.apple.mail"))
        #expect(!mailName.matchesApp(frontmostApp: "Safari", frontmostBundleID: "com.apple.Safari"))
        #expect(!mailName.matchesApp(frontmostApp: nil, frontmostBundleID: nil))

        let mailBundle = StandingRule(sound: .fingerSnap, command: "send the draft", appFilter: "com.apple.mail")
        #expect(mailBundle.matchesApp(frontmostApp: "Mail", frontmostBundleID: "com.apple.mail"))
        #expect(mailBundle.matchesApp(frontmostApp: "Mail Compose", frontmostBundleID: "com.apple.mail.compose"))
        #expect(!mailBundle.matchesApp(frontmostApp: "Safari", frontmostBundleID: "com.apple.Safari"))
        #expect(!mailBundle.matchesApp(frontmostApp: "Mailbox", frontmostBundleID: "com.apple.mailbox"))
    }

    @Test func settingsDefaultOffAndDecodeLossilyAcrossFutureSoundKinds() throws {
        let defaults = SoundTriggerSettings()
        #expect(!defaults.soundTriggersEnabled, "opt-in only: off by default")
        #expect(defaults.standingRules.isEmpty)

        // Empty JSON from an older version keeps safe defaults.
        let older = try JSONDecoder().decode(SoundTriggerSettings.self, from: Data("{}".utf8))
        #expect(!older.soundTriggersEnabled)
        #expect(older.standingRules.isEmpty)

        // Round-trip persistence.
        let rule = StandingRule(sound: .fingerSnap, command: "send the draft", appFilter: "Mail",
                                isEnabled: true, minConfidence: 0.9)
        let saved = SoundTriggerSettings(soundTriggersEnabled: true, standingRules: [rule])
        let decoded = try JSONDecoder().decode(SoundTriggerSettings.self, from: JSONEncoder().encode(saved))
        #expect(decoded == saved)

        // One unknown sound kind from a newer build never drops surviving rules.
        let mixedJSON = """
        {
          "soundTriggersEnabled": true,
          "standingRules": [
            { "sound": "future_laser_chirp", "command": "do future thing" },
            { "sound": "finger_snapping", "command": "send the draft", "appFilter": "Mail" }
          ]
        }
        """
        let mixed = try JSONDecoder().decode(SoundTriggerSettings.self, from: Data(mixedJSON.utf8))
        #expect(mixed.soundTriggersEnabled)
        #expect(mixed.standingRules.count == 1)
        #expect(mixed.standingRules[0].sound == .fingerSnap)
        #expect(mixed.standingRules[0].command == "send the draft")
        #expect(mixed.standingRules[0].appFilter == "Mail")
    }
}

@Suite struct DoubleTapAndExtractionTests {
    @Test func doubleTapRequiresTwoDistinctRapidHighConfidenceTaps() {
        var detector = DoubleTapDetector(
            minInterval: .milliseconds(500),
            maxInterval: .milliseconds(1500),
            minTapConfidence: 0.70
        )

        // Single tap across two overlapping 375ms-hop windows never triggers.
        #expect(detector.observeTap(confidence: 0.90, at: .milliseconds(750)) == nil)
        #expect(detector.observeTap(confidence: 0.94, at: .milliseconds(1125)) == nil,
                "overlapping window duplicate (< minInterval) merges as same physical tap")

        // Low-confidence tap does not trigger.
        #expect(detector.observeTap(confidence: 0.40, at: .milliseconds(1500)) == nil)

        // Second distinct tap within [minInterval, maxInterval] triggers with min(firstPeak, second).
        let second = detector.observeTap(confidence: 0.88, at: .milliseconds(1500))
        #expect(second == SoundDetection(sound: .doubleTap, confidence: 0.88, timestamp: .milliseconds(1500)))

        // Slow pair (> maxInterval) re-arms without emitting.
        #expect(detector.observeTap(confidence: 0.92, at: .seconds(5)) == nil)
        #expect(detector.observeTap(confidence: 0.92, at: .seconds(7)) == nil)
        // A quick follow-up after the re-armed tap succeeds.
        let pair = detector.observeTap(confidence: 0.91, at: .milliseconds(7600))
        #expect(pair == SoundDetection(sound: .doubleTap, confidence: 0.91, timestamp: .milliseconds(7600)))
    }

    @Test func extractorFlagsCompetingNoiseAndResetsPendingDoubleTap() {
        var doubleTap = DoubleTapDetector(minInterval: .milliseconds(200), maxInterval: .milliseconds(900))

        // Clean snap extracted without competing noise.
        let clean = SoundClassificationExtractor.extract(
            from: ["finger_snapping": 0.93, "speech": 0.12, "typing_computer_keyboard": 0.05],
            timestamp: .seconds(1),
            doubleTap: &doubleTap
        )
        #expect(clean == [SoundDetection(sound: .fingerSnap, confidence: 0.93, timestamp: .seconds(1), hasCompetingNoise: false)])

        // First tap arms detector, then typing noise resets it so a later tap cannot chain across typing.
        #expect(SoundClassificationExtractor.extract(from: ["tap": 0.90], timestamp: .seconds(2), doubleTap: &doubleTap).isEmpty)
        let noisy = SoundClassificationExtractor.extract(
            from: ["finger_snapping": 0.88, "typing_computer_keyboard": 0.65],
            timestamp: .milliseconds(2300),
            doubleTap: &doubleTap
        )
        #expect(noisy.first?.hasCompetingNoise == true)
        #expect(SoundClassificationExtractor.extract(from: ["tap": 0.90], timestamp: .milliseconds(2600), doubleTap: &doubleTap).isEmpty,
                "competing noise reset the earlier pending tap")

        // Chatter also marks competing noise.
        let chatter = SoundClassificationExtractor.extract(
            from: ["clapping": 0.91, "chatter": 0.55],
            timestamp: .seconds(4),
            doubleTap: &doubleTap
        )
        #expect(chatter.first?.hasCompetingNoise == true)
    }
}

@Suite struct SoundTriggerEngineTests {
    @Test func disabledByDefaultAndZeroActiveWithoutEnabledRules() {
        var engine = SoundTriggerEngine(rules: [StandingRule(sound: .fingerSnap, command: "send the draft")])
        #expect(!engine.isEnabled)
        #expect(!engine.isActive)
        let match = engine.evaluate(sound: .fingerSnap, confidence: 0.99, timestamp: .seconds(1),
                                    isSpeechActive: false, frontmostApp: "Mail")
        #expect(match == nil)

        // Enabled, but only disabled or empty-command rules: still inactive (zero CPU).
        engine.update(rules: [
            StandingRule(sound: .fingerSnap, command: "send the draft", isEnabled: false),
            StandingRule(sound: .clap, command: "   ", isEnabled: true),
        ], isEnabled: true)
        #expect(!engine.isActive)
    }

    @Test func enforcesConfidenceThresholdSpeechEchoAndNoiseSuppression() {
        let rule = StandingRule(sound: .fingerSnap, command: "send the draft", appFilter: "Mail")
        var engine = SoundTriggerEngine(rules: [rule], isEnabled: true, cooldown: .seconds(3))

        // Below 0.85 threshold -> suppressed.
        #expect(engine.evaluate(sound: .fingerSnap, confidence: 0.84, timestamp: .seconds(1),
                                isSpeechActive: false, frontmostApp: "Mail") == nil)
        // Active speech -> suppressed (and does not burn cooldown).
        #expect(engine.evaluate(sound: .fingerSnap, confidence: 0.95, timestamp: .seconds(2),
                                isSpeechActive: true, frontmostApp: "Mail") == nil)
        // Unprotected speaker playback -> suppressed.
        #expect(engine.evaluate(sound: .fingerSnap, confidence: 0.95, timestamp: .seconds(2),
                                isSpeechActive: false, frontmostApp: "Mail", speakersMayEcho: true) == nil)
        // Concurrent typing/speech in same analysis window -> suppressed.
        #expect(engine.evaluate(sound: .fingerSnap, confidence: 0.95, timestamp: .seconds(2),
                                isSpeechActive: false, frontmostApp: "Mail", hasCompetingNoise: true) == nil)
        // Clean snap at threshold -> fires immediately because suppressed events didn't consume cooldown.
        let match = engine.evaluate(sound: .fingerSnap, confidence: 0.85, timestamp: .seconds(2),
                                    isSpeechActive: false, frontmostApp: "Mail")
        #expect(match?.command == "send the draft")
        #expect(match?.rule.id == rule.id)
    }

    @Test func cooldownPreventsDoubleFiringAndDoesNotFallThroughToGlobalRule() {
        let mailRule = StandingRule(sound: .fingerSnap, command: "send the draft", appFilter: "Mail")
        let globalRule = StandingRule(sound: .fingerSnap, command: "scroll down", appFilter: nil)
        var engine = SoundTriggerEngine(rules: [globalRule, mailRule], isEnabled: true, cooldown: .seconds(3))

        // App-specific rule beats global rule even when listed second.
        let first = engine.evaluate(sound: .fingerSnap, confidence: 0.93, timestamp: .seconds(10),
                                    isSpeechActive: false, frontmostApp: "Mail", frontmostBundleID: "com.apple.mail")
        #expect(first?.rule.id == mailRule.id)
        #expect(first?.command == "send the draft")

        // Overlapping window 375ms later must NOT double-fire and must NOT fall through to globalRule.
        let overlap = engine.evaluate(sound: .fingerSnap, confidence: 0.96, timestamp: .milliseconds(10_375),
                                      isSpeechActive: false, frontmostApp: "Mail", frontmostBundleID: "com.apple.mail")
        #expect(overlap == nil)

        // Still in cooldown at 2.9s later.
        #expect(engine.evaluate(sound: .fingerSnap, confidence: 0.96, timestamp: .milliseconds(12_900),
                                isSpeechActive: false, frontmostApp: "Mail") == nil)

        // Global rule still fires in Safari (independent rule cooldown).
        let inSafari = engine.evaluate(sound: .fingerSnap, confidence: 0.91, timestamp: .seconds(11),
                                       isSpeechActive: false, frontmostApp: "Safari", frontmostBundleID: "com.apple.Safari")
        #expect(inSafari?.rule.id == globalRule.id)

        // Mail rule fires again once 3.0s cooldown has elapsed.
        let second = engine.evaluate(sound: .fingerSnap, confidence: 0.92, timestamp: .seconds(13),
                                     isSpeechActive: false, frontmostApp: "Mail")
        #expect(second?.rule.id == mailRule.id)
    }

    @Test func repeatableNavigationCommandsUseSnappierCooldownWhileRiskyRulesKeepThreeSeconds() {
        #expect(SoundTriggerEngine.defaultCooldown == .seconds(3))
        #expect(SoundTriggerEngine.effectiveCooldown(for: "scroll down") == SoundTriggerEngine.repeatableNavigationCooldown)
        #expect(SoundTriggerEngine.effectiveCooldown(for: "next tab") == SoundTriggerEngine.repeatableNavigationCooldown)
        #expect(SoundTriggerEngine.effectiveCooldown(for: "keri alla") == SoundTriggerEngine.repeatableNavigationCooldown)
        #expect(SoundTriggerEngine.effectiveCooldown(for: "send the draft") == .seconds(3))
        #expect(SoundTriggerEngine.effectiveCooldown(for: "pause music") == .seconds(3))

        let scrollRule = StandingRule(sound: .fingerSnap, command: "scroll down")
        var engine = SoundTriggerEngine(rules: [scrollRule], isEnabled: true)
        #expect(engine.evaluate(sound: .fingerSnap, confidence: 0.94, timestamp: .seconds(1),
                                isSpeechActive: false, frontmostApp: "Safari")?.command == "scroll down")
        // Overlapping analysis hops (< 900 ms) stay suppressed.
        #expect(engine.evaluate(sound: .fingerSnap, confidence: 0.96, timestamp: .milliseconds(1_375),
                                isSpeechActive: false, frontmostApp: "Safari") == nil)
        // Deliberate second snap 1.0 s later fires smoothly.
        #expect(engine.evaluate(sound: .fingerSnap, confidence: 0.94, timestamp: .seconds(2),
                                isSpeechActive: false, frontmostApp: "Safari")?.command == "scroll down")
    }

    @Test func tenMinutesOfNormalTypingAndTalkingProducesZeroFalseTriggers() {
        let rule = StandingRule(sound: .fingerSnap, command: "send the draft", appFilter: "Mail")
        let tapRule = StandingRule(sound: .doubleTap, command: "pause music")
        var engine = SoundTriggerEngine(rules: [rule, tapRule], isEnabled: true, cooldown: .seconds(3))
        var doubleTap = DoubleTapDetector(minInterval: .milliseconds(500), maxInterval: .milliseconds(1500))

        // 1,600 overlapping 375 ms hops = 10 full minutes of typing, talking, chatter, isolated taps, and low-confidence noise.
        var triggers = 0
        for step in 0..<1600 {
            let timestamp: Duration = .milliseconds(step * 375)
            let scores: [String: Double]
            let speechActive: Bool
            switch step % 5 {
            case 0:
                // Keyboard typing occasionally resembling a snap/tap in the same window.
                scores = ["typing_computer_keyboard": 0.82, "finger_snapping": 0.89, "tap": 0.88]
                speechActive = false
            case 1:
                // Active speech with sharp plosives.
                scores = ["speech": 0.91, "finger_snapping": 0.87, "clapping": 0.60]
                speechActive = true
            case 2:
                // Sub-threshold snap noise while quiet.
                scores = ["finger_snapping": 0.72, "tap": 0.65]
                speechActive = false
            case 3:
                // Background chatter.
                scores = ["chatter": 0.70, "finger_snapping": 0.90]
                speechActive = false
            default:
                // Active VAD even before classifier labels speech.
                scores = ["finger_snapping": 0.92]
                speechActive = true
            }
            for detection in SoundClassificationExtractor.extract(from: scores, timestamp: timestamp, doubleTap: &doubleTap) {
                if engine.evaluate(detection, isSpeechActive: speechActive, frontmostApp: "Mail") != nil {
                    triggers += 1
                }
            }
        }
        #expect(triggers == 0, "no false triggers across 10 minutes of typing and talking")

        // A clean finger snap when quiet immediately fires the Mail rule.
        let cleanDetections = SoundClassificationExtractor.extract(
            from: ["finger_snapping": 0.94, "speech": 0.04, "typing_computer_keyboard": 0.02],
            timestamp: .seconds(605),
            doubleTap: &doubleTap
        )
        let match = cleanDetections.compactMap {
            engine.evaluate($0, isSpeechActive: false, frontmostApp: "Mail", frontmostBundleID: "com.apple.mail")
        }.first
        #expect(match?.command == "send the draft")
    }
}

@Suite struct StandingRuleGrammarTests {
    @Test(arguments: [
        ("when I snap, send the draft", StandingRuleCommand.add(sound: .fingerSnap, command: "send the draft", appFilter: nil)),
        ("Hey Superdive, whenever I snap my fingers, send the draft!", .add(sound: .fingerSnap, command: "send the draft", appFilter: nil)),
        ("In Mail, when I snap, send the draft", .add(sound: .fingerSnap, command: "send the draft", appFilter: "Mail")),
        ("When I snap in Mail, send the draft.", .add(sound: .fingerSnap, command: "send the draft", appFilter: "Mail")),
        ("when I snap in the Mail app then send the draft", .add(sound: .fingerSnap, command: "send the draft", appFilter: "Mail")),
        ("when I snap send the draft", .add(sound: .fingerSnap, command: "send the draft", appFilter: nil)),
        ("when I clap, pause the music", .add(sound: .clap, command: "pause the music", appFilter: nil)),
        ("when I whistle, open Notes", .add(sound: .whistle, command: "open Notes", appFilter: nil)),
        ("when I knock on the desk, scroll down", .add(sound: .knock, command: "scroll down", appFilter: nil)),
        ("when I double tap, \"click Next\"", .add(sound: .doubleTap, command: "click Next", appFilter: nil)),
        ("In İMail, when I snap, send the draft", .add(sound: .fingerSnap, command: "send the draft", appFilter: "İMail")),
        ("list sound rules", .list),
        ("what are my standing rules?", .list),
        ("show all current sound triggers", .list),
        ("remove snap rule", .remove(sound: .fingerSnap, appFilter: nil)),
        ("delete the finger snap rule in Mail", .remove(sound: .fingerSnap, appFilter: "Mail")),
        ("remove all snap rules", .remove(sound: .fingerSnap, appFilter: nil)),
        ("clear all sound rules", .removeAll),
        ("forget all standing rules", .removeAll),
    ])
    func parsesStandingRuleCommands(request: String, expected: StandingRuleCommand) {
        #expect(Grammar.parseStandingRule(request) == expected)
    }

    @Test(arguments: [
        "when I snap a photo",
        "when I knock on the door",
        "open Safari",
        "send the draft",
        "delete all files",
        "when I snap,",
        "when I snap then",
        "list my notes",
    ])
    func ignoresOrdinaryRequests(request: String) {
        #expect(Grammar.parseStandingRule(request) == nil)
    }

    @Test func applyManagesRuleStoreDeterministically() {
        var rules: [StandingRule] = []

        let emptyList = StandingRuleGrammar.apply(.list, to: &rules, soundTriggersEnabled: false)
        #expect(emptyList.contains("No standing sound rules yet"))

        let added = StandingRuleGrammar.apply(.add(sound: .fingerSnap, command: "send the draft", appFilter: "Mail"),
                                              to: &rules, soundTriggersEnabled: false)
        #expect(rules.count == 1)
        #expect(added.contains("when you snap in Mail"))
        #expect(added.contains("Turn on Sound triggers in Settings"))

        // Updating same (sound, appFilter) replaces the command in place instead of duplicating.
        let updated = StandingRuleGrammar.apply(.add(sound: .fingerSnap, command: "archive the email", appFilter: "mail"),
                                                to: &rules, soundTriggersEnabled: true)
        #expect(rules.count == 1)
        #expect(rules[0].command == "archive the email")
        #expect(!updated.contains("Turn on Sound triggers"))

        _ = StandingRuleGrammar.apply(.add(sound: .fingerSnap, command: "scroll down", appFilter: nil),
                                      to: &rules, soundTriggersEnabled: true)
        #expect(rules.count == 2)

        let listed = StandingRuleGrammar.apply(.list, to: &rules, soundTriggersEnabled: true)
        #expect(listed.contains("Finger snap (mail): “archive the email”"))
        #expect(listed.contains("Finger snap: “scroll down”"))

        // App-scoped remove leaves the global snap rule intact.
        let removedScoped = StandingRuleGrammar.apply(.remove(sound: .fingerSnap, appFilter: "Mail"),
                                                      to: &rules, soundTriggersEnabled: true)
        #expect(removedScoped.contains("Removed 1"))
        #expect(rules.count == 1)
        #expect(rules[0].appFilter == nil)

        let removedAll = StandingRuleGrammar.apply(.removeAll, to: &rules, soundTriggersEnabled: true)
        #expect(removedAll.contains("Removed all 1"))
        #expect(rules.isEmpty)
    }
}

@Suite struct SoundTriggerPilotSafetyTests {
    @Test func soundTriggeredSendDraftAlwaysGoesThroughActionGuard() async throws {
        let mail = AppInfo(name: "Mail", bundleID: "com.apple.mail", pid: 99)
        let sendButton = button(1, "Send", CGRect(x: 480, y: 480, width: 40, height: 40))

        // 1. Standing rule fires on finger snap in Mail.
        let rule = StandingRule(sound: .fingerSnap, command: "send the draft", appFilter: "Mail")
        var engine = SoundTriggerEngine(rules: [rule], isEnabled: true)
        let evaluated = engine.evaluate(
            sound: .fingerSnap,
            confidence: 0.94,
            timestamp: .seconds(1),
            isSpeechActive: false,
            frontmostApp: mail.name,
            frontmostBundleID: mail.bundleID
        )
        let match = try #require(evaluated)
        #expect(match.command == "send the draft")

        // 2. Run the triggered command through normal Pilot with Guard declining -> nothing is clicked.
        let sendStep = Step(kind: .click, target: "the Send button", risky: true)
        let declinedRig = PilotRig(reflexes: readyReflexes(), plans: [Plan(steps: [sendStep])])
        declinedRig.ax.front.set(mail)
        declinedRig.eyes.app.set(mail)
        declinedRig.ax.elements.set([sendButton])
        declinedRig.guardian.answer.set(false)

        let declinedOutcome = await declinedRig.run(match.command)
        #expect(declinedRig.guardian.steps.get().count == 1, "sound-triggered Send MUST ask ActionGuard")
        #expect(declinedRig.hands.actions.get().isEmpty, "declined Mail send card performs zero actions")
        if case .stopped = declinedOutcome {} else { Issue.record("expected stopped outcome, got \(declinedOutcome)") }

        // 3. Run the triggered command with Guard approving -> clicks Send after explicit confirmation.
        let approvedRig = PilotRig(reflexes: readyReflexes(), plans: [Plan(steps: [sendStep])])
        approvedRig.ax.front.set(mail)
        approvedRig.eyes.app.set(mail)
        approvedRig.ax.elements.set([sendButton])
        approvedRig.guardian.answer.set(true)

        let approvedOutcome = await approvedRig.run(match.command)
        #expect(approvedRig.guardian.steps.get().count == 1)
        #expect(approvedRig.hands.actions.get().count == 1)
        #expect(approvedOutcome == .done(nil))
    }

    @Test func pilotPrepareSkipsStandingRulePartials() async {
        let rig = PilotRig(reflexes: readyReflexes(), plans: [Plan(steps: [Step(kind: .scroll, direction: .down)])])
        await rig.pilot.prepare("when I snap, send the draft")
        #expect(rig.brain.requests.get().isEmpty, "standing rule partials never invoke the Brain")
        #expect(rig.eyes.observeCount.get() == 0, "standing rule partials never capture the screen")
    }
}
