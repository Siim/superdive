import CoreGraphics
import Foundation
import Testing
@testable import SuperdiveCore

/// Issue #28 G27: multi-display layout in Brain observations, per-step target display switching in Pilot,
/// global coordinate mapping across negative and positive display offsets, and auto-tracking after window moves.
@Suite struct PilotMultiDisplayTests {
    private static let primaryDesc = DisplayDescriptor(
        id: 1,
        frame: CGRect(x: 0, y: 0, width: 1512, height: 982),
        isMain: true,
        scaleFactor: 2.0,
        name: "Built-in Retina Display"
    )
    private static let leftDesc = DisplayDescriptor(
        id: 2,
        frame: CGRect(x: -1920, y: -120, width: 1920, height: 1080),
        isMain: false,
        scaleFactor: 1.0,
        name: "Dell U2723QE"
    )
    private static let rightDesc = DisplayDescriptor(
        id: 3,
        frame: CGRect(x: 1512, y: 0, width: 2560, height: 1440),
        isMain: false,
        scaleFactor: 2.0,
        name: "Studio Display"
    )
    private static let allDisplays = [primaryDesc, leftDesc, rightDesc]

    /// Configures `FakeEyes` to serve frames from the requested display (`display: Int?`), or `frontDisplayID` when nil.
    private static func configureMultiDisplay(
        _ eyes: FakeEyes,
        frontDisplayID: Locked<UInt32>
    ) {
        eyes.displayTargetHandler.set { target, _ in
            let frontID = frontDisplayID.get()
            let chosen: DisplayDescriptor
            if let target, let resolved = EyesGeometry.resolveDisplay(target: target, in: allDisplays) {
                chosen = resolved
            } else {
                chosen = allDisplays.first(where: { $0.id == frontID }) ?? primaryDesc
            }
            let layout = EyesGeometry.displayLayout(
                displays: allDisplays,
                capturedID: chosen.id,
                frontWindowDisplayID: frontID
            )
            return (chosen.frame, chosen.id, layout)
        }
    }

    @Test func brainReceivesOrderedDisplayLayoutAndStepDisplaySwitchesCaptureWithNegativeCoords() async throws {
        let frontDisplay = Locked<UInt32>(1)
        let seenFrameDisplayIDs = Locked<[UInt32?]>([])
        let reflexes = ScriptedReflexes { ask, obs, _ in
            seenFrameDisplayIDs.mutate { $0.append(obs.frame.displayID) }
            if ask.target != nil {
                return .found(obs, x: 0.5, y: 0.5, done: 0.1)
            }
            return .done(obs)
        }
        let step1 = Step(kind: .click, target: "the Play button", doneWhen: "Play is active", display: 2)
        let step2 = Step(kind: .click, target: "the Search field", doneWhen: "Search is focused", display: nil)
        let rig = PilotRig(reflexes: reflexes, plans: [Plan(reply: "Done", steps: [step1, step2])])
        Self.configureMultiDisplay(rig.eyes, frontDisplayID: frontDisplay)

        let outcome = await rig.run("click play on the left display then search on the primary display")
        #expect(outcome == .done("Done"))

        // Brain's initial observation carried the full ordered display layout.
        let brainObs = try #require(rig.brain.requests.get().first?.observation)
        #expect(brainObs.displays.map(\.index) == [1, 2, 3])
        #expect(brainObs.capturedDisplay?.id == 1)
        let prompt = BrainPrompt.user(for: rig.brain.requests.get()[0], screenshotAttached: true)
        #expect(prompt.contains("1. Built-in Retina Display [primary, captured, front window] 0,0 1512×982 @2x"))
        #expect(prompt.contains("2. Dell U2723QE -1920,-120 1920×1080 @1x"))
        #expect(prompt.contains("3. Studio Display 1512,0 2560×1440 @2x"))

        // Observe sequence: Brain look (nil) -> step 1 locate (2) -> step 1 verify (2) -> step 2 locate (nil) -> step 2 verify (nil).
        #expect(rig.eyes.observedDisplays.get() == [nil, 2, 2, nil, nil])
        #expect(seenFrameDisplayIDs.get() == [2, 2, 1, 1])

        // Step 1 clicked the exact centre of the negative-origin left display: (-1920 + 960, -120 + 540) = (-960, 420).
        // Step 2 returned to automatic tracking and clicked the centre of the primary display: (756, 491).
        #expect(rig.hands.actions.get() == [
            .click(at: CGPoint(x: -960, y: 420), button: .left, count: 1),
            .click(at: CGPoint(x: 756, y: 491), button: .left, count: 1),
        ])
    }

    @Test func locateReplanCapturesTheStepsTargetDisplayForTheBrain() async throws {
        let frontDisplay = Locked<UInt32>(1)
        let reflexes = ScriptedReflexes { ask, obs, _ in
            // Miss the first target lookup on Display 3 so Pilot asks the Brain on a sharp look of Display 3.
            if ask.target != nil {
                return .found(obs, x: 0.5, y: 0.5, visible: 0.1)
            }
            return .done(obs)
        }
        let rig = PilotRig(
            reflexes: reflexes,
            plans: [
                Plan(steps: [Step(kind: .click, target: "the Export button", display: 3)]),
                Plan(reply: "Not on Display 3.", steps: []),
            ]
        ) { $0.maxReplans = 0 }
        Self.configureMultiDisplay(rig.eyes, frontDisplayID: frontDisplay)

        let outcome = await rig.run("click Export on the studio display, then stop")
        #expect(outcome == .done("Not on Display 3."))

        let requests = rig.brain.requests.get()
        #expect(requests.count == 2)
        // First Brain turn saw Display 1; re-plan turn switched to Display 3 so the Brain can inspect Display 3 directly.
        #expect(requests[0].observation?.frame.displayID == 1)
        #expect(requests[1].observation?.frame.displayID == 3)
        #expect(requests[1].observation?.frame.displayFrame == Self.rightDesc.frame)
        #expect(requests[1].observation?.capturedDisplay?.index == 3)
    }

    @Test func continuationTurnAndWaitAndContingencyFollowStepsTargetDisplay() async throws {
        let frontDisplay = Locked<UInt32>(1)
        let dialogCleared = Locked(false)
        let checkedDisplayIDs = Locked<[UInt32?]>([])
        let reflexes = ScriptedReflexes { ask, obs, _ in
            if ask.doneWhen == "an Allow dialog is shown" {
                checkedDisplayIDs.mutate { $0.append(obs.frame.displayID) }
                return .done(obs, 0.95)
            }
            if ask.target == "the Allow button" {
                return .found(obs, x: 0.5, y: 0.5)
            }
            if ask.target == "the Play button" {
                if !dialogCleared.get() {
                    return .screen(obs, .dialog, visible: 0.05)
                }
                return .found(obs, x: 0.25, y: 0.5, done: 0.1)
            }
            return .done(obs)
        }
        let branch = Contingency(when: "an Allow dialog is shown", steps: [Step(kind: .click, target: "the Allow button")])
        let step1 = Step(kind: .click, target: "the Play button", unless: [branch], display: 3)
        let step2 = Step(kind: .wait, doneWhen: "playback started", display: 3)
        let rig = PilotRig(
            reflexes: reflexes,
            plans: [
                Plan(steps: [step1, step2], more: true),
                Plan(reply: "Playing on Studio Display.", steps: []),
            ]
        )
        Self.configureMultiDisplay(rig.eyes, frontDisplayID: frontDisplay)
        rig.hands.onPerform.set { _ in dialogCleared.set(true) }

        let outcome = await rig.run("play on the studio display and confirm it started")
        #expect(outcome == .done("Playing on Studio Display."))

        // Continuation turn after `more: true` observed Display 3 (matching step 2's display).
        let requests = rig.brain.requests.get()
        #expect(requests.count == 2)
        #expect(requests[1].observation?.frame.displayID == 3)
        // Contingency check, branch click, retried click, wait, and continuation all targeted Display 3.
        #expect(checkedDisplayIDs.get() == [3])
        // Both clicks landed on Studio Display (x >= 1512): branch at 0.5 (2792, 720), Play at 0.25 (2152, 720).
        #expect(rig.hands.actions.get() == [
            .click(at: CGPoint(x: 2792, y: 720), button: .left, count: 1),
            .click(at: CGPoint(x: 2152, y: 720), button: .left, count: 1),
        ])
    }

    @Test func movingWindowToSecondDisplayAutomaticallyCapturesAndActsOnSecondDisplay() async throws {
        // Simulates G27 live scenario: move a window from Display 1 to Display 3, then act in the app on Display 3.
        let frontDisplay = Locked<UInt32>(1)
        let reflexes = ScriptedReflexes { ask, obs, _ in
            if ask.target != nil {
                return .found(obs, x: 0.5, y: 0.5, done: 0.1)
            }
            return .done(obs)
        }
        let moveStep = Step(kind: .click, target: "Move to Studio Display", doneWhen: "window moved")
        let actOnSecond = Step(kind: .click, target: "the 7 key in Calculator", doneWhen: "Calculator shows 7")
        let rig = PilotRig(reflexes: reflexes, plans: [Plan(reply: "Moved and clicked 7.", steps: [moveStep, actOnSecond])])
        Self.configureMultiDisplay(rig.eyes, frontDisplayID: frontDisplay)

        // When the first click fires, the window moves to Display 3 (frontmost window display updates to 3).
        rig.hands.onPerform.set { _ in frontDisplay.set(3) }

        let outcome = await rig.run("move Calculator to Studio Display and press 7")
        #expect(outcome == .done("Moved and clicked 7."))
        // No explicit `display` field was needed: auto-tracking followed the moved window to Display 3.
        #expect(rig.eyes.observedDisplays.get().allSatisfy { $0 == nil })
        #expect(rig.hands.actions.get() == [
            .click(at: CGPoint(x: 756, y: 491), button: .left, count: 1),   // Display 1 centre
            .click(at: CGPoint(x: 2792, y: 720), button: .left, count: 1),  // Display 3 centre
        ])
    }
}
