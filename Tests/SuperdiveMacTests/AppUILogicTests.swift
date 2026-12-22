import CoreGraphics
import Foundation
import SuperdiveCore
import Testing

// The app target is an executable and can't be imported, so its pure helpers are compiled into this
// target through the AppUIShared*.swift symlinks (Sources/Superdive/Logic). Views are not tested.

@Suite struct AppUIScreenGeometryTests {
    /// Primary 1728 × 1117 at the origin; a second display to the right, 1080 tall, top-aligned.
    let primaryHeight: CGFloat = 1117

    @Test func flipsARectOnThePrimaryDisplay() {
        let global = CGRect(x: 100, y: 50, width: 60, height: 30)
        let appKit = ScreenGeometry.appKitRect(fromGlobal: global, primaryHeight: primaryHeight)
        #expect(appKit == CGRect(x: 100, y: 1117 - 80, width: 60, height: 30))
        #expect(ScreenGeometry.globalRect(fromAppKit: appKit, primaryHeight: primaryHeight) == global)
    }

    @Test func flipsARectOnASecondaryDisplayAboveThePrimary() {
        // A display stacked above the primary has negative global y.
        let global = CGRect(x: 200, y: -900, width: 40, height: 20)
        let appKit = ScreenGeometry.appKitRect(fromGlobal: global, primaryHeight: primaryHeight)
        #expect(appKit.minY == CGFloat(1997))
        #expect(ScreenGeometry.globalRect(fromAppKit: appKit, primaryHeight: primaryHeight) == global)
    }

    @Test func screenFramesRoundTrip() {
        // Secondary display to the right, bottom-aligned with the primary: AppKit (1728, 0, 1920, 1080).
        let secondaryAppKit = CGRect(x: 1728, y: 0, width: 1920, height: 1080)
        let global = ScreenGeometry.globalRect(fromAppKit: secondaryAppKit, primaryHeight: primaryHeight)
        #expect(global == CGRect(x: 1728, y: 37, width: 1920, height: 1080))
    }

    @Test func localCoordinatesOffsetByTheScreenOrigin() {
        let screen = CGRect(x: 1728, y: 37, width: 1920, height: 1080)
        let target = CGRect(x: 1800, y: 100, width: 50, height: 20)
        #expect(ScreenGeometry.local(target, inScreen: screen) == CGRect(x: 72, y: 63, width: 50, height: 20))
    }

    @Test func findsTheScreenThatHoldsARect() {
        let screens = [CGRect(x: 0, y: 0, width: 1728, height: 1117), CGRect(x: 1728, y: 37, width: 1920, height: 1080)]
        let straddling = CGRect(x: 1700, y: 200, width: 60, height: 20)
        #expect(ScreenGeometry.screen(holding: straddling, in: screens) == 1)
        #expect(ScreenGeometry.screen(holding: CGRect(x: 5000, y: 0, width: 1, height: 1), in: screens) == nil)
    }
}

@Suite struct AppUIPlacementTests {
    let visible = CGRect(x: 0, y: 80, width: 1728, height: 1000)

    @Test func sitsCentred24PointsAboveTheBottom() {
        let frame = HUDPlacement.frame(size: CGSize(width: 340, height: 44), visible: visible, edge: .bottom)
        #expect(frame == CGRect(x: 694, y: 104, width: 340, height: 44))
    }

    @Test func sitsBelowTheTopOnTheOppositeEdge() {
        let frame = HUDPlacement.frame(size: CGSize(width: 340, height: 44), visible: visible, edge: .top)
        #expect(frame.maxY == visible.maxY - 24)
    }

    @Test func growsUpwardAtTheBottomAndNeverSideways() {
        let strip = HUDPlacement.frame(size: CGSize(width: 340, height: 44), visible: visible, edge: .bottom)
        let card = HUDPlacement.frame(size: CGSize(width: 400, height: 300), visible: visible, edge: .bottom)
        #expect(card.minY == strip.minY)
        #expect(card.midX == strip.midX)
        let fromTop = HUDPlacement.frame(size: CGSize(width: 340, height: 44), visible: visible, edge: .top)
        let grownDown = HUDPlacement.frame(size: CGSize(width: 340, height: 200), visible: visible, edge: .top)
        #expect(grownDown.maxY == fromTop.maxY)
    }

    @Test func staysInsideTheVisibleFrame() {
        let frame = HUDPlacement.frame(size: CGSize(width: 340, height: 44), visible: visible, edge: .bottom, centerX: 10)
        #expect(frame.minX == visible.minX)
    }

    @Test func coversDetectsATargetUnderTheHUD() {
        let hud = CGRect(x: 694, y: 104, width: 340, height: 44)
        #expect(HUDPlacement.covers(hud: hud, target: CGRect(x: 800, y: 120, width: 40, height: 20)))
        #expect(HUDPlacement.covers(hud: hud, target: CGRect(x: 800, y: 150, width: 40, height: 20))) // within 8 pt
        #expect(!HUDPlacement.covers(hud: hud, target: CGRect(x: 800, y: 400, width: 40, height: 20)))
    }

    @Test func panelPositionRoundTripsUpperHalfAndGrowsDownward() {
        // Upper half (midY = 820 >= visible.midY = 580): pins maxY so cards grow downward.
        let dragged = CGRect(x: 240, y: 800, width: 340, height: 40)
        let position = PanelPosition.from(frame: dragged, in: visible)
        #expect(position.edge == .top)
        let restored = position.frame(size: dragged.size, in: visible)
        #expect(abs(restored.minX - dragged.minX) < 0.001)
        #expect(abs(restored.minY - dragged.minY) < 0.001)

        let card = position.frame(size: CGSize(width: 400, height: 260), in: visible)
        #expect(abs(card.maxY - dragged.maxY) < 0.001, "upper-half card stays pinned at dragged maxY and grows downward")
        #expect(abs(card.midX - dragged.midX) < 0.001, "horizontal centre stays put across resize")
    }

    @Test func panelPositionRoundTripsLowerHalfAndGrowsUpward() {
        // Lower half (midY = 220 < visible.midY = 580): pins minY so cards grow upward.
        let dragged = CGRect(x: 980, y: 200, width: 340, height: 40)
        let position = PanelPosition.from(frame: dragged, in: visible)
        #expect(position.edge == .bottom)
        let restored = position.frame(size: dragged.size, in: visible)
        #expect(abs(restored.minX - dragged.minX) < 0.001)
        #expect(abs(restored.minY - dragged.minY) < 0.001)

        let card = position.frame(size: CGSize(width: 400, height: 260), in: visible)
        #expect(abs(card.minY - dragged.minY) < 0.001, "lower-half card stays pinned at dragged minY and grows upward")
        #expect(abs(card.midX - dragged.midX) < 0.001)
    }

    @Test func panelPositionClampsOffScreenFramesInsideSafeInset() {
        let safe = visible.insetBy(dx: PanelPosition.screenInset, dy: PanelPosition.screenInset)
        let tooFarRight = PanelPosition.from(frame: CGRect(x: 1650, y: 950, width: 340, height: 40), in: visible)
        let clampedRight = tooFarRight.frame(size: CGSize(width: 340, height: 40), in: visible)
        #expect(safe.contains(clampedRight))
        #expect(clampedRight.maxX == safe.maxX)

        let tooFarBottomLeft = PanelPosition.from(frame: CGRect(x: -120, y: 20, width: 340, height: 40), in: visible)
        let clampedBottomLeft = tooFarBottomLeft.frame(size: CGSize(width: 340, height: 40), in: visible)
        #expect(safe.contains(clampedBottomLeft))
        #expect(clampedBottomLeft.minX == safe.minX)
        #expect(clampedBottomLeft.minY == safe.minY)

        // Corrupt out-of-range or NaN fractions also clamp safely inside the screen.
        let corrupt = PanelPosition(xFraction: .nan, yFraction: 5.0, edge: .top)
        let safeCorrupt = corrupt.frame(size: CGSize(width: 340, height: 40), in: visible)
        #expect(safe.contains(safeCorrupt))
    }

    @Test func panelPositionWorksOnNegativeOriginDisplayAndRoundTripsJSON() throws {
        let secondary = CGRect(x: -1920, y: 0, width: 1920, height: 1050)
        let dragged = CGRect(x: -1400, y: 180, width: 340, height: 40)
        let position = PanelPosition.from(frame: dragged, in: secondary)
        #expect(position.edge == .bottom)
        let decoded = try JSONDecoder().decode(PanelPosition.self, from: JSONEncoder().encode(position))
        #expect(decoded == position)
        let restored = decoded.frame(size: dragged.size, in: secondary)
        #expect(abs(restored.minX - dragged.minX) < 0.001)
        #expect(abs(restored.minY - dragged.minY) < 0.001)
    }
}

@Suite struct AppUIAnnotationLayoutTests {
    let display = CGRect(x: 0, y: 0, width: 1728, height: 1117)

    @Test func ringIsAtLeast44Points() {
        let ring = AnnotationLayout.ring(around: CGRect(x: 100, y: 100, width: 10, height: 10))
        #expect(ring.width == 44 && ring.height == 44)
        #expect(ring.midX == 105 && ring.midY == 105)
    }

    @Test func ringAtTheScreenEdgeIsNudgedInside() {
        let appleMenu = CGRect(x: 10, y: 0, width: 30, height: 37)
        let ring = AnnotationLayout.ring(around: appleMenu, display: display)
        #expect(ring.minY >= 3)
        #expect(ring.minX >= 3)
    }

    @Test func labelGoesBelowTheRingWhenThereIsRoom() {
        let ring = CGRect(x: 500, y: 300, width: 44, height: 44)
        let label = AnnotationLayout.label(size: CGSize(width: 200, height: 28), ring: ring, display: display)
        #expect(label.minY == ring.maxY + 8)
        #expect(label.midX == ring.midX)
    }

    @Test func labelNearTheBottomGoesAbove() {
        let ring = CGRect(x: 500, y: 1080, width: 30, height: 30)
        let label = AnnotationLayout.label(size: CGSize(width: 200, height: 28), ring: ring, display: display)
        #expect(label.maxY == ring.minY - 8)
    }

    @Test func labelNearTheLeftEdgeIsClampedInsideTheDisplay() {
        let ring = CGRect(x: 3, y: 3, width: 44, height: 44)
        let label = AnnotationLayout.label(size: CGSize(width: 320, height: 44), ring: ring, display: display)
        #expect(label.minX >= 8)
        #expect(display.insetBy(dx: 8, dy: 8).contains(label))
    }

    @Test func oversizedLabelIsStillClampedIntoTheDisplay() {
        let small = CGRect(x: 0, y: 0, width: 300, height: 200)
        let label = AnnotationLayout.label(size: CGSize(width: 250, height: 150), ring: CGRect(x: 120, y: 80, width: 44, height: 44),
                                           display: small)
        #expect(small.contains(label))
    }
}

@Suite struct AppUIStatusDebouncerTests {
    let start = ContinuousClock.now

    @Test func shortPlanningIsSkipped() {
        var debouncer = StatusDebouncer()
        #expect(debouncer.receive(.planning, at: start) == nil)
        #expect(debouncer.receive(.acting, at: start + .milliseconds(120)) == .acting)
        #expect(debouncer.flush(at: start + .milliseconds(400)) == nil)
        #expect(debouncer.shown == .acting)
    }

    @Test func planningThatLastsIsShownAfter250ms() {
        var debouncer = StatusDebouncer()
        _ = debouncer.receive(.planning, at: start)
        #expect(debouncer.deadline == start + .milliseconds(250))
        #expect(debouncer.flush(at: start + .milliseconds(200)) == nil)
        #expect(debouncer.flush(at: start + .milliseconds(250)) == .planning)
    }

    @Test func stopAndPausedAreNeverDelayed() {
        var debouncer = StatusDebouncer()
        _ = debouncer.receive(.acting, at: start)
        _ = debouncer.receive(.waiting, at: start + .milliseconds(10))
        #expect(debouncer.receive(.paused, at: start + .milliseconds(20)) == .paused)
        #expect(debouncer.pending == nil)
        _ = debouncer.receive(.planning, at: start + .milliseconds(30))
        #expect(debouncer.receive(.stopped, at: start + .milliseconds(40)) == .stopped)
        #expect(debouncer.flush(at: start + .seconds(1)) == nil)
    }

    @Test func aRunOfTransientStatesKeepsTheFirstDeadline() {
        var debouncer = StatusDebouncer()
        _ = debouncer.receive(.routing, at: start)
        _ = debouncer.receive(.planning, at: start + .milliseconds(200))
        #expect(debouncer.flush(at: start + .milliseconds(260)) == .planning)
    }

    @Test func returningToTheShownStateCancelsThePending() {
        var debouncer = StatusDebouncer()
        _ = debouncer.receive(.waiting, at: start)
        _ = debouncer.flush(at: start + .milliseconds(300))
        _ = debouncer.receive(.acting, at: start + .milliseconds(310))
        _ = debouncer.receive(.waiting, at: start + .milliseconds(320))
        #expect(debouncer.receive(.acting, at: start + .milliseconds(330)) == nil)
        #expect(debouncer.shown == .acting)
    }
}

@Suite struct AppUIReviewSummaryTests {
    let plan = Plan(steps: [
        Step(kind: .openApp, app: "Mail"),
        Step(kind: .type, target: "the To field", text: "Anna Kask"),
        Step(kind: .type, target: "the Subject field", text: "Running late"),
        Step(kind: .type, target: "the message body", text: "Hi Anna, I'm running late."),
        Step(kind: .click, target: "the blue Send button in the Mail toolbar", risky: true),
    ])

    @Test func sendingMailUsesASpecificVerbAndSaysTheRecipientIsOnlyWhatWasTyped() {
        let summary = ReviewSummary.make(step: plan.steps[4], plan: plan, index: 4, app: nil)
        // The recipient field wasn't read off the screen: what was typed may have been completed to someone else.
        #expect(summary.title == "Send email?")
        #expect(summary.approve == "Send email")
        #expect(summary.countdownVerb == "Sending")
        #expect(summary.rows.map(\.label) == ["To (as typed)", "Subject", "Message", "Action"])
        #expect(summary.rows[0].value == "Anna Kask")
        #expect(summary.rows[2].value == "“Hi Anna, I'm running late.”")
        // Read off the screen, it names the recipient.
        let read = ReviewSummary.make(step: plan.steps[4], plan: plan, index: 4, app: nil,
                                      place: ReviewPlace(app: "Mail", window: "Running late", recipient: "Anna Kask"))
        #expect(read.title == "Send email to Anna Kask?")
        #expect(read.rows.map(\.label) == ["In", "To", "Subject", "Message", "Action"])
    }

    @Test func neverSaysOK() {
        let steps = [
            Step(kind: .click, target: "the Delete button", risky: true),
            Step(kind: .click, target: "the Place order button", text: "Total €24.90", risky: true),
            Step(kind: .key, keys: "return", risky: true),
            Step(kind: .click, target: "the Continue button", risky: true),
        ]
        for step in steps {
            let summary = ReviewSummary.make(step: step, plan: nil, index: nil, app: "Slack")
            #expect(summary.approve.lowercased() != "ok")
            #expect(!summary.approve.isEmpty)
        }
        #expect(ReviewSummary.make(step: steps[0], plan: nil, index: nil, app: nil).approve == "Delete")
        #expect(ReviewSummary.make(step: steps[2], plan: nil, index: nil, app: "Slack").approve == "Send message")
    }

    @Test func returnIsSendOnlyInMailAndChatApps() {
        let enter = Step(kind: .key, keys: "return", risky: true)
        #expect(ReviewSummary.make(step: enter, plan: nil, index: nil, app: "Mail").approve == "Send email")
        #expect(ReviewSummary.make(step: enter, plan: nil, index: nil, app: "Terminal").approve == "Press return")
    }

    @Test func verbsMatchWholeWordsOfTheControlOnly() {
        let unsubscribe = Step(kind: .click, target: "the Unsubscribe link", risky: true)
        #expect(ReviewSummary.make(step: unsubscribe, plan: nil, index: nil, app: nil).approve == "Click")
        for (target, approve) in [("Shut Down… in the Apple menu", "Shut Down"), ("the Restart button", "Restart"), ("Log Out Jane…", "Log Out"),
                                  // A control keeps its Estonian name; what the card does is said as everywhere.
                                  ("Kustuta", "Delete"), ("Eemalda in com.google.Chrome", "Delete"), ("Saada kiri", "Send"), ("Postita", "Post"), ("Jaga", "Post"),
                                  ("Esita taotlus", "Submit"), ("Maksa 24,90 €", "Pay"), ("Taaskäivita", "Restart"), ("Logi välja", "Log Out"),
                                  ("Saadetud", "Click"), ("Kustutatud", "Click"), ("Kinnita", "Click")] {
            #expect(ReviewSummary.make(step: Step(kind: .click, target: target), plan: nil, index: nil, app: nil).approve == approve)
        }
        // A menu's own name is no verb.
        for (target, approve) in [("Share > Refresh", "Click"), ("Edit > Delete Note", "Delete")] {
            #expect(ReviewSummary.make(step: Step(kind: .click, target: target), plan: nil, index: nil, app: nil).approve == approve)
        }
        let typed = Step(kind: .type, target: "the comment box", text: "please send me the report", risky: true)
        #expect(ReviewSummary.make(step: typed, plan: nil, index: nil, app: nil).approve != "Send")
        let post = Step(kind: .click, target: "the blue Post button", risky: true)
        #expect(ReviewSummary.make(step: post, plan: nil, index: nil, app: "X").approve == "Post")
    }

    /// By key too it says what it does, and what it may cost.
    @Test func endingTheSessionSaysSoAndWarns() {
        let cases: [(Step, SessionEnd, String)] = [
            (Step(kind: .key, keys: "cmd+shift+q"), .logOut, "Log Out"), (Step(kind: .click, target: "the Install and Restart button"), .restart, "Restart"),
            (Step(kind: .key, keys: "return"), .shutDown, "Shut Down"),
        ]
        for (step, end, approve) in cases {
            var step = step
            step.sessionEnd = end
            let summary = ReviewSummary.make(step: step, plan: nil, index: nil, app: "Finder")
            #expect(summary.approve == approve && summary.title == "\(approve)?")
            #expect(summary.rows.first == .init(label: "Careful", value: "Unsaved work may be lost.", emphasized: true))
        }
        let other = ReviewSummary.make(step: Step(kind: .click, target: "the Delete button", risky: true), plan: nil, index: nil, app: nil)
        #expect(!other.rows.contains { $0.emphasized })
    }

    @Test func showsTheTotalPrice() {
        let step = Step(kind: .click, target: "the Pay €24.90 button", risky: true)
        let summary = ReviewSummary.make(step: step, plan: nil, index: nil, app: nil)
        #expect(summary.approve == "Pay")
        #expect(summary.title == "Pay €24.90?")
        #expect(summary.rows.contains(.init(label: "Total", value: "€24.90")))

        // Generic Confirm button on a payment page surfaces Pay verb and visible Total from page context.
        let confirm = Step(kind: .click, target: "the Confirm button", risky: true)
        let checkout = ReviewPlace(app: "Safari", window: "Checkout — Store", total: "$49.99", isPaymentPage: true)
        let pageSummary = ReviewSummary.make(step: confirm, plan: nil, index: nil, app: nil, place: checkout)
        #expect(pageSummary.approve == "Pay")
        #expect(pageSummary.title == "Pay $49.99?")
        #expect(pageSummary.rows.contains(.init(label: "Total", value: "$49.99")))

        // A Remove button on a payment page keeps Delete instead of Pay.
        let remove = Step(kind: .click, target: "the Remove button", risky: true)
        let removeSummary = ReviewSummary.make(step: remove, plan: nil, index: nil, app: nil, place: checkout)
        #expect(removeSummary.approve == "Delete")
        #expect(!removeSummary.rows.contains { $0.label == "Total" })
    }

    @Test func fallsBackToTheStepSummary() {
        let step = Step(kind: .click, target: "the Continue button", risky: true)
        let summary = ReviewSummary.make(step: step, plan: nil, index: nil, app: nil)
        #expect(summary.title == "Click the Continue button?")
        #expect(summary.rows == [.init(label: "Action", value: "Click the Continue button")])
    }

    /// The Guard is asked about the control found, by its real label and the app owning it when that isn't the one in
    /// front (`Pilot.asFound`): text typed earlier in the task fills the card's rows but never hides them.
    @Test func theCardAlwaysNamesTheControlFoundAndItsApp() {
        let plan = Plan(steps: [
            Step(kind: .openApp, app: "Safari"),
            Step(kind: .type, target: "the search field", text: "superdive release notes"),
            Step(kind: .click, target: "the Archive button", risky: true),
        ])
        let found = Step(kind: .click, target: "Delete All in com.example.other", risky: true)
        let card = ReviewSummary.make(step: found, plan: plan, index: 2, app: nil, place: ReviewPlace(app: "Safari"))
        #expect(card.rows.contains(.init(label: "Action", value: "Click Delete All in com.example.other")), "\(card)")
    }

    @Test func aDragIsReviewedAsDrag() {
        let canvas = Step(kind: .drag, target: "the canvas", path: [[0.2, 0.3], [0.6, 0.7]])
        #expect(ReviewSummary.Verb.classify(step: canvas, app: nil).approve == "Drag")
        let trash = Step(kind: .drag, target: "the Trash icon in the Dock", path: [[0.2, 0.3], [0.6, 0.7]])
        #expect(ReviewSummary.Verb.classify(step: trash, app: "Finder").approve == "Delete")
    }

    @Test func longMessagesArePreviewed() {
        let long = String(repeating: "word ", count: 60)
        #expect(ReviewSummary.preview(long).count == ReviewSummary.previewLimit)
        #expect(ReviewSummary.preview(long).hasSuffix("…"))
    }

    @Test func longMultilineTerminalScriptKeepsReviewTitleAndActionCompact() {
        let script = (1...45).map { "echo \"line \($0): drawing cool terminal art ############\"" }.joined(separator: "\n")
        let step = Step(kind: .type, text: script)
        let card = ReviewSummary.make(step: step, plan: Plan(steps: [step]), index: 0, app: "Terminal",
                                      place: ReviewPlace(app: "Terminal"))
        #expect(!card.title.contains("\n"))
        #expect(card.title.count <= ReviewSummary.genericTitleLimit + 1)
        #expect(card.title.hasSuffix("…?"))
        let actionRow = card.rows.first { $0.label == "Action" }
        #expect(actionRow != nil)
        #expect((actionRow?.value.count ?? 0) <= ReviewSummary.actionRowLimit)
        #expect(actionRow?.value.hasSuffix("…") == true)
    }
}

@Suite struct AppUICopyAndShortcutTests {
    @Test func statusCopyMatchesTheUXReview() {
        #expect(HUDCopy.planning == "Planning your request…")
        #expect(HUDCopy.waiting(app: "Mail") == "Waiting for Mail to load…")
        #expect(HUDCopy.paused == "You're in control.")
        #expect(HUDCopy.outcome(.stopped("Stopped. Nothing sent.")) == "Stopped. Nothing sent.")
        #expect(HUDCopy.outcome(.failed("Couldn't find Export.")) == "Couldn't find Export.")
        #expect(HUDCopy.outcome(.done(nil)) == "Done.")
        #expect(HUDCopy.pill(.confirming) == "Needs you")
        #expect(HUDCopy.teach("Click Export") == "Your turn · Click Export")
        #expect(HUDCopy.progress(index: 1, count: 5) == "2 of 5")
    }

    @Test func timingIsInMilliseconds() {
        let timing = Timing(observe: .milliseconds(42), reflex: .milliseconds(286), act: .microseconds(18_400))
        #expect(HUDCopy.timing(timing) == "obs 42 jev 286 act 18 ms")
        // Stages that took no time are left out; grounding shows when it took any.
        #expect(HUDCopy.timing(Timing(.key, act: .milliseconds(4))) == "act 4 ms")
        #expect(HUDCopy.timing(Timing(.click, observe: .milliseconds(40), reflex: .milliseconds(250),
                                      ground: .milliseconds(3), act: .milliseconds(12)))
                == "obs 40 jev 250 hit 3 act 12 ms")
        #expect(HUDCopy.timing(Timing(.brain, firstStep: .milliseconds(2_900), turn: .milliseconds(5_200)))
                == "first 2900 end 5200 ms")
        #expect(HUDCopy.timing(Timing(.brain, firstStep: .milliseconds(2_900))) == "first 2900 end – ms")
    }

    @Test func defaultShortcuts() {
        #expect(Shortcut.talk.display == "⌥Space")
        #expect(Shortcut.type.display == "⌥⇧Space")
        #expect(Shortcut.type.spoken == "Option Shift Space")
        #expect(Shortcut(keyCode: 40, modifiers: Shortcut.Modifier.command | Shortcut.Modifier.control, key: "K").display == "⌃⌘K")
    }

    @Test func shortcutsNeedARealModifier() {
        #expect(!Shortcut(keyCode: 49, modifiers: Shortcut.Modifier.shift, key: "Space").isUsable)
        #expect(Shortcut.talk.isUsable)
    }

    @Test func shortcutsRoundTripThroughJSON() throws {
        let data = try JSONEncoder().encode(Shortcut.type)
        #expect(try JSONDecoder().decode(Shortcut.self, from: data) == .type)
        #expect(Shortcut.keyName(keyCode: 49, characters: " ") == "Space")
        #expect(Shortcut.keyName(keyCode: 40, characters: "k") == "K")
    }
}
