import CoreGraphics
import Foundation
import Testing
@testable import SuperdiveCore

@Suite struct SpeedPresetTests {
    @Test func defaultPresetResolvesBalancedModelEffortSizingAndSettlePerHarness() {
        for (harness, expectedModel, expectedEffort) in [
            (HarnessKind.claudeCode, "claude-sonnet-5-5", "low"),
            (.codex, "gpt-6.3-astra", "low"),
            (.antigravity, "gemini-4-neon", "low"),
        ] {
            var service = ServiceSettings()
            service.brain = harness
            service.speedPreset = .default
            // Even when custom fields hold other overrides, `.default` uses balanced preset defaults.
            service.brainModel = "custom-model"
            service.brainEffort = "max"
            service.lookPixels = 1400
            service.glancePixels = 900
            service.settleQuietDuration = .milliseconds(150)

            var pilot = PilotSettings()
            pilot.settleTimeout = .milliseconds(900)
            pilot.locateDetail = .glance

            let profile = service.resolvedSpeed(pilot: pilot)
            #expect(profile.preset == .default)
            #expect(profile.model == expectedModel, "\(harness)")
            #expect(profile.effort == expectedEffort, "\(harness)")
            #expect(profile.speedTier == .standard, "\(harness)")
            #expect(profile.lookPixels == 1024)
            #expect(profile.glancePixels == 768)
            #expect(profile.locateDetail == .look)
            #expect(profile.verificationDetail == .glance)
            #expect(profile.settleQuietDuration == .milliseconds(85))
            #expect(profile.settleTimeout == .milliseconds(600))
            #expect(!profile.summary(for: harness).contains("Fast"))

            let effectivePilot = service.effectivePilotSettings(from: pilot)
            #expect(effectivePilot.locateDetail == .look)
            #expect(effectivePilot.verifyDetail == .glance)
            #expect(effectivePilot.settleTimeout == .milliseconds(600))
        }
    }

    @Test func fastestPresetResolvesFasterModelLowEffortGlanceFramesAndShorterSettle() {
        for (harness, expectedModel, expectedEffort) in [
            (HarnessKind.claudeCode, "claude-haiku-5-5", "low"),
            (.codex, "gpt-6.2-sol", "low"),
            (.antigravity, "gemini-4-hydrogen", "low"),
        ] {
            var service = ServiceSettings()
            service.brain = harness
            service.speedPreset = .fastest
            service.brainModel = "claude-opus-5-5"
            service.brainEffort = "xhigh"
            service.lookPixels = 1280
            service.glancePixels = 800
            service.settleQuietDuration = .milliseconds(120)

            var pilot = PilotSettings()
            pilot.settleTimeout = .milliseconds(600)
            pilot.replanEffort = "high"

            let profile = service.resolvedSpeed(pilot: pilot)
            #expect(profile.preset == .fastest)
            #expect(profile.model == expectedModel, "\(harness)")
            #expect(profile.effort == expectedEffort, "\(harness)")
            let expectedTier: BrainSpeedTier = harness == .antigravity ? .standard : .fast
            #expect(profile.speedTier == expectedTier, "\(harness)")
            #expect(profile.summary(for: harness).contains(", Fast,") == (expectedTier == .fast))
            #expect(profile.lookPixels == 768)
            #expect(profile.glancePixels == 768)
            #expect(profile.locateDetail == .glance)
            #expect(profile.verificationDetail == .glance)
            #expect(profile.settleQuietDuration == .milliseconds(40))
            #expect(profile.settleTimeout == .milliseconds(300))

            let defaultProfile = {
                var def = service
                def.speedPreset = .default
                return def.resolvedSpeed(pilot: pilot)
            }()
            #expect(profile.lookPixels < defaultProfile.lookPixels)
            #expect(profile.settleQuietDuration < defaultProfile.settleQuietDuration)
            #expect(profile.settleTimeout < defaultProfile.settleTimeout)

            let effectivePilot = service.effectivePilotSettings(from: pilot)
            #expect(effectivePilot.locateDetail == .glance)
            #expect(effectivePilot.verifyDetail == .glance)
            #expect(effectivePilot.settleTimeout == .milliseconds(300))
            #expect(effectivePilot.replanEffort == nil)
        }
    }

    @Test func customPresetPreservesUserOverridesAcrossPresetSwitches() {
        var service = ServiceSettings()
        service.brain = .claudeCode
        service.speedPreset = .custom
        service.brainModel = "claude-opus-5-5"
        service.brainEffort = "high"
        service.brainSpeedTier = .fast
        service.lookPixels = 1280
        service.glancePixels = 640
        service.settleQuietDuration = .milliseconds(115)

        var pilot = PilotSettings()
        pilot.settleTimeout = .milliseconds(950)
        pilot.replanEffort = "xhigh"

        // Switching to `.fastest` then `.default` then back to `.custom` never loses custom values.
        service.speedPreset = .fastest
        #expect(service.effectiveBrainModel == "claude-haiku-5-5")
        #expect(service.effectiveBrainSpeedTier == .fast)
        #expect(service.effectiveSettleQuietDuration == .milliseconds(40))

        service.speedPreset = .default
        #expect(service.effectiveBrainModel == "claude-sonnet-5-5")
        #expect(service.effectiveBrainSpeedTier == .standard)
        #expect(service.effectiveSettleQuietDuration == .milliseconds(85))

        service.speedPreset = .custom
        let profile = service.resolvedSpeed(pilot: pilot)
        #expect(profile.model == "claude-opus-5-5")
        #expect(profile.effort == "high")
        #expect(profile.speedTier == .fast)
        #expect(profile.summary(for: .claudeCode).contains("Fast"))
        #expect(profile.lookPixels == 1280)
        #expect(profile.glancePixels == 640)
        #expect(profile.settleQuietDuration == .milliseconds(115))
        #expect(profile.settleTimeout == .milliseconds(950))

        let effectivePilot = service.effectivePilotSettings(from: pilot)
        #expect(effectivePilot == pilot)
    }

    @Test func customPresetFallsBackCleanlyOnBlankFieldsAndAntigravityEffort() {
        var service = ServiceSettings()
        service.brain = .codex
        service.speedPreset = .custom
        service.brainModel = "   "
        service.brainEffort = "  "
        #expect(service.effectiveBrainModel == "gpt-6.3-astra")
        #expect(service.effectiveBrainEffort == "low")

        service.brain = .antigravity
        service.brainModel = "gemini-4-carbon"
        service.brainEffort = "high"
        #expect(service.effectiveBrainModel == "gemini-4-carbon")
        #expect(service.effectiveBrainEffort == "high")
    }

    @Test func brainFactoryHonorsSpeedPreset() {
        let runner = FakeRunner()

        var claude = ServiceSettings()
        claude.brain = .claudeCode
        claude.speedPreset = .fastest
        let fastClaude = BrainFactory.make(settings: claude, runner: runner) as? ClaudeCodeBrain
        #expect(fastClaude?.model == "claude-haiku-5-5")
        #expect(fastClaude?.effort == "low")
        #expect(fastClaude?.speedTier == .fast)
        #expect(fastClaude?.sessionFingerprint.speedTier == .fast)

        var codex = ServiceSettings()
        codex.brain = .codex
        codex.speedPreset = .fastest
        let fastCodex = BrainFactory.make(settings: codex, runner: runner) as? CodexBrain
        #expect(fastCodex?.model == "gpt-6.2-sol")
        #expect(fastCodex?.effort == "low")
        #expect(fastCodex?.speedTier == .fast)
        #expect(fastCodex?.sessionFingerprint.speedTier == .fast)

        codex.speedPreset = .custom
        codex.brainModel = "gpt-6.3-astra"
        codex.brainEffort = "xhigh"
        codex.brainSpeedTier = .ultrafast
        let customCodex = BrainFactory.make(settings: codex, runner: runner) as? CodexBrain
        #expect(customCodex?.model == "gpt-6.3-astra")
        #expect(customCodex?.effort == "xhigh")
        #expect(customCodex?.speedTier == .ultrafast)
        #expect(customCodex?.sessionFingerprint.speedTier == .ultrafast)
    }

    @Test func brainSpeedTierSupportAndMappingAcrossHarnesses() {
        #expect(BrainSpeedTier.supported(for: .codex) == [.standard, .fast, .ultrafast])
        #expect(BrainSpeedTier.supported(for: .claudeCode) == [.standard, .fast])
        #expect(BrainSpeedTier.supported(for: .antigravity) == [.standard])

        #expect(BrainSpeedTier.standard.codexServiceTier == nil)
        #expect(BrainSpeedTier.fast.codexServiceTier == "priority")
        #expect(BrainSpeedTier.ultrafast.codexServiceTier == "ultrafast")
        #expect(!BrainSpeedTier.standard.claudeFastMode)
        #expect(BrainSpeedTier.fast.claudeFastMode)
        #expect(BrainSpeedTier.ultrafast.claudeFastMode)

        #expect(BrainSpeedTier.ultrafast.effective(for: .codex) == .ultrafast)
        #expect(BrainSpeedTier.ultrafast.effective(for: .claudeCode) == .fast)
        #expect(BrainSpeedTier.fast.effective(for: .antigravity) == .standard)

        #expect(BrainEffort.max < .ultra)
        #expect(BrainEffort.higher("max", "ultra") == "ultra")
        #expect(ServiceSettings().framesPerSecond == 60)
    }

    @Test func eyesGeometryEncodesLookFramesAtGlanceSizeForFastest() {
        let source = CGSize(width: 1568, height: 1018)

        var standard = ServiceSettings()
        standard.speedPreset = .default
        #expect(EyesGeometry.encodeSize(sourcePixelSize: source, detail: .look, settings: standard) == PixelSize(width: 1024, height: 664))
        #expect(EyesGeometry.encodeSize(sourcePixelSize: source, detail: .glance, settings: standard) == PixelSize(width: 768, height: 498))

        var fastest = ServiceSettings()
        fastest.speedPreset = .fastest
        #expect(EyesGeometry.encodeSize(sourcePixelSize: source, detail: .look, settings: fastest) == PixelSize(width: 768, height: 498))
        #expect(EyesGeometry.encodeSize(sourcePixelSize: source, detail: .glance, settings: fastest) == PixelSize(width: 768, height: 498))

        var custom = ServiceSettings()
        custom.speedPreset = .custom
        custom.lookPixels = 1280
        custom.glancePixels = 640
        #expect(EyesGeometry.encodeSize(sourcePixelSize: source, detail: .look, settings: custom).width == 1280)
        #expect(EyesGeometry.encodeSize(sourcePixelSize: source, detail: .glance, settings: custom).width == 640)
    }

    @Test func pilotObservesWithGlanceDetailUnderFastestPreset() async {
        let step = Step(kind: .click, target: "the OK button", doneWhen: "the sheet closed")
        let plan = Plan(steps: [step])

        func makeReflexes() -> ScriptedReflexes {
            ScriptedReflexes { ask, obs, _ in
                if ask.target != nil {
                    return Verdict(frameSequence: obs.frame.sequence,
                                   target: JevBox(top: 0.4, bottom: 0.5, left: 0.4, right: 0.5),
                                   targetConfidence: 0.95, targetVisible: 0.95, screen: .ready, targetCount: .one)
                }
                return Verdict(frameSequence: obs.frame.sequence, done: 0.95, screen: .ready)
            }
        }

        var fastest = ServiceSettings()
        fastest.speedPreset = .fastest
        let fastSettings = fastest.effectivePilotSettings(from: PilotSettings())
        let fastRig = PilotRig(reflexes: makeReflexes(), plans: [plan]) {
            $0 = fastSettings
            $0.settleTimeout = .milliseconds(5)
        }
        #expect(await fastRig.run("click ok and close it") == .done(nil))
        let fastDetails = fastRig.eyes.details.get()
        #expect(!fastDetails.isEmpty)
        #expect(fastDetails.values.allSatisfy { $0 == .glance }, "Fastest preset uses glance-size frames throughout")

        var standard = ServiceSettings()
        standard.speedPreset = .default
        let defaultSettings = standard.effectivePilotSettings(from: PilotSettings())
        let defaultRig = PilotRig(reflexes: makeReflexes(), plans: [plan]) {
            $0 = defaultSettings
            $0.settleTimeout = .milliseconds(5)
        }
        #expect(await defaultRig.run("click ok and close it") == .done(nil))
        let defaultDetails = defaultRig.eyes.details.get()
        #expect(defaultDetails.values.contains(.look))
        #expect(defaultDetails.values.contains(.glance))
    }

    /// Settings saved before the open mic had a Jev of its own get the one its limits are set for.
    @Test func theOpenMicsJevReachesSavedSettings() throws {
        func read(_ json: String) throws -> ServiceSettings { try JSONDecoder().decode(ServiceSettings.self, from: Data(json.utf8)) }
        let saved = try read(#"{"jevModel":"jev-1.14.0"}"#)
        #expect(saved.jevModel == "jev-1.14.0" && saved.jevVoiceModel == ServiceSettings().jevVoiceModel)
        var chosen = ServiceSettings()
        chosen.jevVoiceModel = "jev-1.14.0"
        #expect(try JSONDecoder().decode(ServiceSettings.self, from: JSONEncoder().encode(chosen)) == chosen)
    }

    @Test func serviceSettingsBackwardCompatibleDecoding() throws {
        // Empty JSON -> defaults with `.default` preset.
        let empty = try JSONDecoder().decode(ServiceSettings.self, from: Data("{}".utf8))
        #expect(empty == ServiceSettings())
        #expect(empty.speedPreset == .default)

        // Old JSON with default Claude settings (no `speedPreset` key) -> stays `.default`.
        let oldDefaultClaude = try JSONDecoder().decode(ServiceSettings.self, from: Data("""
        {"jevModel":"jev-1.14.0","brain":"claude-code","brainModel":"claude-sonnet-5-5","brainEffort":"low","lookPixels":1024,"glancePixels":768,"framesPerSecond":24}
        """.utf8))
        #expect(oldDefaultClaude.speedPreset == .default)
        #expect(oldDefaultClaude.effectiveBrainModel == "claude-sonnet-5-5")

        // Old JSON with default Codex settings (no `speedPreset` key) -> stays `.default`.
        let oldDefaultCodex = try JSONDecoder().decode(ServiceSettings.self, from: Data("""
        {"brain":"codex","brainModel":"gpt-6.3-astra","brainEffort":"low"}
        """.utf8))
        #expect(oldDefaultCodex.speedPreset == .default)
        #expect(oldDefaultCodex.effectiveBrainModel == "gpt-6.3-astra")

        // Old JSON with Codex harness only (no model key) -> stays `.default` with Codex's default model.
        let oldCodexOnly = try JSONDecoder().decode(ServiceSettings.self, from: Data(#"{"brain":"codex"}"#.utf8))
        #expect(oldCodexOnly.speedPreset == .default)
        #expect(oldCodexOnly.brainModel == "gpt-6.3-astra")

        // Old JSON with default Antigravity settings -> stays `.default`.
        let oldDefaultAntigravity = try JSONDecoder().decode(ServiceSettings.self, from: Data("""
        {"brain":"antigravity","brainModel":"gemini-4-neon","brainEffort":"low"}
        """.utf8))
        #expect(oldDefaultAntigravity.speedPreset == .default)

        // Old JSON with custom model (no `speedPreset` key) -> migrates to `.custom` and preserves it.
        let oldCustomModel = try JSONDecoder().decode(ServiceSettings.self, from: Data("""
        {"brain":"claude-code","brainModel":"claude-opus-5-5","brainEffort":"low"}
        """.utf8))
        #expect(oldCustomModel.speedPreset == .custom)
        #expect(oldCustomModel.effectiveBrainModel == "claude-opus-5-5")

        // Old JSON with custom effort (no `speedPreset` key) -> migrates to `.custom` and preserves it.
        let oldCustomEffort = try JSONDecoder().decode(ServiceSettings.self, from: Data("""
        {"brain":"claude-code","brainModel":"claude-sonnet-5-5","brainEffort":"high"}
        """.utf8))
        #expect(oldCustomEffort.speedPreset == .custom)
        #expect(oldCustomEffort.effectiveBrainEffort == "high")

        // Old JSON with custom speedTier (no `speedPreset` key) -> migrates to `.custom` and preserves it.
        let oldCustomTier = try JSONDecoder().decode(ServiceSettings.self, from: Data("""
        {"brain":"codex","brainModel":"gpt-6.3-astra","brainEffort":"low","brainSpeedTier":"fast"}
        """.utf8))
        #expect(oldCustomTier.speedPreset == .custom)
        #expect(oldCustomTier.effectiveBrainSpeedTier == .fast)

        // Unknown future `speedPreset` and `brainSpeedTier` fall back cleanly without losing other keys.
        let futurePreset = try JSONDecoder().decode(ServiceSettings.self, from: Data("""
        {"brain":"codex","speedPreset":"warp","brainSpeedTier":"ludicrous","framesPerSecond":30}
        """.utf8))
        #expect(futurePreset.speedPreset == .default)
        #expect(futurePreset.brainSpeedTier == .standard)
        #expect(futurePreset.brain == .codex)
        #expect(futurePreset.framesPerSecond == 30)

        // Full round-trip preserves `.fastest` and custom overrides alongside it.
        var saved = ServiceSettings()
        saved.brain = .codex
        saved.speedPreset = .fastest
        saved.brainModel = "gpt-6-luna"
        saved.brainEffort = "xhigh"
        saved.brainSpeedTier = .ultrafast
        saved.lookPixels = 1200
        saved.glancePixels = 600
        saved.settleQuietDuration = .milliseconds(55)
        let decoded = try JSONDecoder().decode(ServiceSettings.self, from: JSONEncoder().encode(saved))
        #expect(decoded == saved)
    }
}

@Suite struct ActionSpeedAndPacingTests {
    @Test func actionSpeedCasesAndLabels() {
        #expect(ActionSpeed.allCases == [.deliberate, .balanced, .fast])
        #expect(ActionSpeed.allCases.map(\.label) == ["Deliberate", "Balanced", "Fast"])
    }

    @Test func pacingTableStrictlyOrdersDeliberateOverBalancedOverFast() {
        let deliberate = ActionSpeed.deliberate.pacing(reduceMotion: false)
        let balanced = ActionSpeed.balanced.pacing(reduceMotion: false)
        let fast = ActionSpeed.fast.pacing(reduceMotion: false)

        // Glide duration across short, medium, and cross-display moves.
        for distance: CGFloat in [100, 800, 2000] {
            let d = deliberate.glideDuration(forDistance: distance)
            let b = balanced.glideDuration(forDistance: distance)
            let f = fast.glideDuration(forDistance: distance)
            #expect(d > b, "deliberate glide > balanced glide at \(distance) pt")
            #expect(b > f, "balanced glide > fast glide at \(distance) pt")
            #expect(f == .zero, "fast glide is instant")
        }
        #expect(deliberate.glideDuration(forDistance: 100) >= .milliseconds(140))
        #expect(deliberate.glideDuration(forDistance: 5000) == .milliseconds(280))
        #expect(balanced.glideDuration(forDistance: 100) <= .milliseconds(45))
        #expect(balanced.glideDuration(forDistance: 5000) == .milliseconds(45))
        // Sub-point move is always zero.
        #expect(deliberate.glideDuration(forDistance: 0.5) == .zero)
        #expect(balanced.glideDuration(forDistance: 1.0) == .zero)

        // Post-move dwell, click hold, multi-click gap, typing interval, key tap, and inter-key delay.
        #expect(deliberate.postMoveDwell == .milliseconds(12))
        #expect(balanced.postMoveDwell == .milliseconds(6))
        #expect(fast.postMoveDwell == .milliseconds(5))
        #expect(deliberate.postMoveDwell > balanced.postMoveDwell)
        #expect(balanced.postMoveDwell > fast.postMoveDwell)
        #expect(fast.postMoveDwell > .zero)

        #expect(deliberate.clickHold == .milliseconds(25))
        #expect(balanced.clickHold == .milliseconds(12))
        #expect(fast.clickHold == .milliseconds(12))
        #expect(deliberate.clickHold > balanced.clickHold)
        #expect(balanced.clickHold >= fast.clickHold)
        #expect(fast.clickHold > .zero)
        #expect(deliberate.postMoveDwell + deliberate.clickHold > balanced.postMoveDwell + balanced.clickHold)
        #expect(balanced.postMoveDwell + balanced.clickHold > fast.postMoveDwell + fast.clickHold)

        #expect(deliberate.multiClickGap == .milliseconds(35))
        #expect(balanced.multiClickGap == .milliseconds(20))
        #expect(fast.multiClickGap == .milliseconds(14))
        #expect(deliberate.multiClickGap > balanced.multiClickGap)
        #expect(balanced.multiClickGap > fast.multiClickGap)
        #expect(fast.multiClickGap > .zero)

        #expect(deliberate.typingInterval == .milliseconds(14))
        #expect(balanced.typingInterval == .milliseconds(2))
        #expect(fast.typingInterval == .milliseconds(1))
        #expect(deliberate.typingInterval > balanced.typingInterval)
        #expect(balanced.typingInterval > fast.typingInterval)
        #expect(fast.typingInterval > .zero)

        #expect(deliberate.keyTapDuration == .milliseconds(16))
        #expect(balanced.keyTapDuration == .milliseconds(6))
        #expect(fast.keyTapDuration == .milliseconds(4))
        #expect(deliberate.keyTapDuration > balanced.keyTapDuration)
        #expect(balanced.keyTapDuration > fast.keyTapDuration)
        #expect(fast.keyTapDuration > .zero)

        #expect(deliberate.interKeyDelay == .milliseconds(12))
        #expect(balanced.interKeyDelay == .milliseconds(2))
        #expect(fast.interKeyDelay == .milliseconds(1))
        #expect(deliberate.interKeyDelay > balanced.interKeyDelay)
        #expect(balanced.interKeyDelay > fast.interKeyDelay)
        #expect(fast.interKeyDelay > .zero)

        // Scroll pacing: identical 288 px total travel per gesture, fewer/faster ticks at faster speeds.
        #expect(deliberate.scrollSteps == 6 && deliberate.scrollStepDelta == 48 && deliberate.scrollStepInterval == .milliseconds(6))
        #expect(balanced.scrollSteps == 4 && balanced.scrollStepDelta == 72 && balanced.scrollStepInterval == .milliseconds(5))
        #expect(fast.scrollSteps == 3 && fast.scrollStepDelta == 96 && fast.scrollStepInterval == .milliseconds(3))
        #expect(deliberate.scrollSteps > balanced.scrollSteps && balanced.scrollSteps > fast.scrollSteps)
        #expect(deliberate.scrollStepDelta < balanced.scrollStepDelta && balanced.scrollStepDelta < fast.scrollStepDelta)
        #expect(deliberate.scrollStepInterval > balanced.scrollStepInterval && balanced.scrollStepInterval > fast.scrollStepInterval)
        #expect(Int32(deliberate.scrollSteps) * deliberate.scrollStepDelta == 288)
        #expect(Int32(balanced.scrollSteps) * balanced.scrollStepDelta == 288)
        #expect(Int32(fast.scrollSteps) * fast.scrollStepDelta == 288)

        // Drag pacing: deliberate > balanced > fast on hold, dwell, and sample cap; coarser spacing at faster speeds.
        #expect(deliberate.dragHold == .milliseconds(40) && deliberate.dragDwell == .milliseconds(50))
        #expect(balanced.dragHold == .milliseconds(30) && balanced.dragDwell == .milliseconds(30))
        #expect(fast.dragHold == .milliseconds(20) && fast.dragDwell == .milliseconds(20))
        #expect(deliberate.dragHold > balanced.dragHold && balanced.dragHold > fast.dragHold && fast.dragHold > .zero)
        #expect(deliberate.dragDwell > balanced.dragDwell && balanced.dragDwell > fast.dragDwell && fast.dragDwell > .zero)
        #expect(deliberate.dragSpacing == 10 && balanced.dragSpacing == 18 && fast.dragSpacing == 32)
        #expect(deliberate.dragMaxSamples == 60 && balanced.dragMaxSamples == 36 && fast.dragMaxSamples == 20)
        #expect(deliberate.dragSpacing < balanced.dragSpacing && balanced.dragSpacing < fast.dragSpacing)
        #expect(deliberate.dragMaxSamples > balanced.dragMaxSamples && balanced.dragMaxSamples > fast.dragMaxSamples)
    }

    @Test func reduceMotionCollapsesPointerGlideWhileKeepingClickAndKeyPacing() {
        for speed in ActionSpeed.allCases {
            let normal = speed.pacing(reduceMotion: false)
            let reduced = speed.pacing(reduceMotion: true)
            #expect(reduced.reduceMotion)
            #expect(reduced.glideDuration(forDistance: 1500) == .zero, "\(speed) glide must be zero under Reduce Motion")
            #expect(reduced.postMoveDwell == normal.postMoveDwell)
            #expect(reduced.clickHold == normal.clickHold)
            #expect(reduced.multiClickGap == normal.multiClickGap)
            #expect(reduced.typingInterval == normal.typingInterval)
            #expect(reduced.keyTapDuration == normal.keyTapDuration)
            #expect(reduced.interKeyDelay == normal.interKeyDelay)
            #expect(reduced.scrollSteps == normal.scrollSteps)
            #expect(reduced.scrollStepDelta == normal.scrollStepDelta)
            #expect(reduced.scrollStepInterval == normal.scrollStepInterval)
            #expect(reduced.dragHold == normal.dragHold)
            #expect(reduced.dragDwell == normal.dragDwell)
            #expect(reduced.dragSpacing == normal.dragSpacing)
            #expect(reduced.dragMaxSamples == normal.dragMaxSamples)
        }
    }
}
