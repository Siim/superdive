import AppKit
import CoreGraphics
import Foundation
import Synchronization
import Testing
import SuperdiveCore
@testable import SuperdiveMac

/// Superdive's own foreground pointer: the Mac's pointer hides only while Superdive draws its own, comes back on any
/// user input, and the drawn pointer is the app icon's split Facet with the motion it carries.
@Suite struct AgentPointerTests {
    /// Counts the WindowServer calls `SystemPointerVisibility` makes.
    private final class FakeWindowServer: Sendable {
        private let counts = Mutex((allow: 0, hide: 0, show: 0))
        let allowed: Bool

        init(allowed: Bool = true) { self.allowed = allowed }

        var calls: SystemPointerVisibility.Calls {
            SystemPointerVisibility.Calls(
                allowInBackground: { [self] in counts.withLock { $0.allow += 1 }; return allowed },
                hide: { [self] in counts.withLock { $0.hide += 1 } },
                show: { [self] in counts.withLock { $0.show += 1 } })
        }

        var allow: Int { counts.withLock { $0.allow } }
        var hides: Int { counts.withLock { $0.hide } }
        var shows: Int { counts.withLock { $0.show } }
    }

    private final class Signals: Sendable {
        private let stored = Mutex<[AgentPointerFeed.Signal]>([])
        func record(_ signal: AgentPointerFeed.Signal) { stored.withLock { $0.append(signal) } }
        var all: [AgentPointerFeed.Signal] { stored.withLock { $0 } }
    }

    // MARK: The Mac's pointer

    @Test func hidesOnceAndShowsOnlyWhatItHid() {
        let server = FakeWindowServer()
        let pointer = SystemPointerVisibility(calls: server.calls)
        pointer.show()
        #expect(server.shows == 0, "nothing hidden, nothing to show: the hide count stays balanced")
        #expect(pointer.hide())
        #expect(pointer.hide())
        #expect(server.hides == 1 && server.allow == 1, "hidden once however often asked; the switch is set once")
        #expect(pointer.isHidden)
        pointer.show()
        pointer.show()
        #expect(server.shows == 1)
        #expect(!pointer.isHidden)
        #expect(pointer.hide())
        #expect(server.hides == 2 && server.allow == 1)
    }

    @Test func neverHidesWhenTheMacWontLetABackgroundAppHideIt() {
        let server = FakeWindowServer(allowed: false)
        let pointer = SystemPointerVisibility(calls: server.calls)
        #expect(!pointer.hide())
        #expect(!pointer.hide())
        #expect(server.hides == 0, "no hide that would leave the user without a pointer")
        #expect(server.allow == 1)
    }

    // MARK: Feed

    @Test func firstSyntheticMoveTakesOverAndLaterMovesStayOffTheMainThread() {
        let signals = Signals()
        let feed = AgentPointerFeed(system: SystemPointerVisibility(calls: FakeWindowServer().calls))
        feed.receive = { signals.record($0) }
        feed.note(.move(CGPoint(x: 1, y: 1)))
        #expect(signals.all.isEmpty, "the Mac pointer style never draws")
        feed.enabled = true
        feed.note(.move(CGPoint(x: 2, y: 2)))
        feed.note(.move(CGPoint(x: 3, y: 3)))
        feed.note(.down(CGPoint(x: 3, y: 3)))
        feed.note(.up(CGPoint(x: 3, y: 3)))
        #expect(signals.all == [.pointer(.move(CGPoint(x: 2, y: 2))), .pointer(.down(CGPoint(x: 3, y: 3))),
                                .pointer(.up(CGPoint(x: 3, y: 3)))],
                "one move asks to take over; the drawn pointer follows the rest itself; presses always go")
        feed.disengaged()
        feed.note(.drag(CGPoint(x: 4, y: 4)))
        #expect(signals.all.last == .pointer(.drag(CGPoint(x: 4, y: 4))), "let go, the next move asks again")
    }

    @Test func syntheticSequenceAdvancesOnMovesDragsAndDownsOnly() {
        let feed = AgentPointerFeed(system: SystemPointerVisibility(calls: FakeWindowServer().calls))
        feed.enabled = true
        #expect(feed.syntheticSequence == 0)
        feed.note(.move(CGPoint(x: 10, y: 10)))
        #expect(feed.syntheticSequence == 1)
        feed.note(.move(CGPoint(x: 40, y: 40)))
        #expect(feed.syntheticSequence == 2, "subsequent moves still advance the sequence while engaged")
        feed.note(.drag(CGPoint(x: 50, y: 50)))
        #expect(feed.syntheticSequence == 3)
        feed.note(.down(CGPoint(x: 50, y: 50)))
        #expect(feed.syntheticSequence == 4)
        feed.note(.up(CGPoint(x: 50, y: 50)))
        #expect(feed.syntheticSequence == 4, "releasing the button does not re-pulse movement")
    }

    @Test func takeoverShowsTheMacPointerOnTheTapThreadBeforeTheMainThreadHears() {
        let server = FakeWindowServer()
        let system = SystemPointerVisibility(calls: server.calls)
        let feed = AgentPointerFeed(system: system)
        let shownWhenSignalled = Mutex<Bool?>(nil)
        feed.receive = { signal in
            if signal == .takeover { shownWhenSignalled.withLock { $0 = !system.isHidden } }
        }
        #expect(system.hide())
        feed.userTookOver()
        #expect(server.shows == 1)
        #expect(shownWhenSignalled.withLock { $0 } == true)
    }

    @Test func userMoveIsAPointerOffTheLastSyntheticEventOnceSuperdiveWentQuiet() {
        let feed = AgentPointerFeed(system: SystemPointerVisibility(calls: FakeWindowServer().calls))
        let start = ContinuousClock.now
        #expect(!feed.isUserMove(to: CGPoint(x: 500, y: 500), now: start), "no synthetic event yet")
        feed.note(.move(CGPoint(x: 100, y: 100)), now: start)
        #expect(!feed.isUserMove(to: CGPoint(x: 160, y: 140), now: start + .milliseconds(10)),
                "mid-glide the pointer lags the last posted point")
        #expect(!feed.isUserMove(to: CGPoint(x: 102, y: 101), now: start + .milliseconds(200)), "within the jitter")
        #expect(feed.isUserMove(to: CGPoint(x: 110, y: 100), now: start + .milliseconds(200)))
    }

    @Test func blockedWhileTheBrakeHolds() {
        let brake = ActionBrake()
        let feed = AgentPointerFeed(system: SystemPointerVisibility(calls: FakeWindowServer().calls))
        feed.isBlocked = { brake.isEngaged }
        #expect(!feed.blocked)
        brake.engage()
        #expect(feed.blocked)
    }

    // MARK: Motion

    @Test func growsInBanksWithTheDiveAndFadesWhenItLetsGo() {
        var motion = AgentPointerMotion()
        motion.appear(at: .zero)
        #expect(motion.pose.presence >= 0.4, "visible at once where the Mac's pointer just went")
        var x: CGFloat = 0
        for _ in 0..<12 {
            x += 30  // 3600 pt/s to the right at 120 Hz
            motion.step(to: CGPoint(x: x, y: 0), dt: 1.0 / 120)
        }
        #expect(motion.pose.presence > 0.9, "grown in within a tenth of a second")
        #expect(motion.pose.tilt > 0.1, "moving right, the body trails left")
        #expect(motion.pose.tilt <= AgentPointerMotion.maxTilt)
        #expect(motion.pose.streak > 0.3 && motion.pose.travel.dx > 0.99)
        #expect(motion.pose.glow > 0.8, "fast travel lights up the movement aura")
        for _ in 0..<150 { motion.step(to: CGPoint(x: x, y: 0), dt: 1.0 / 120) }
        #expect(motion.pose.tilt == 0 && motion.pose.streak == 0 && motion.pose.glow == 0,
                "at rest it stands upright again with no lingering glow")
        #expect(motion.pose.presence == 1)
        #expect(!motion.isAnimating)

        motion.disappear()
        #expect(!motion.isGone)
        for _ in 0..<60 { motion.step(to: CGPoint(x: x, y: 0), dt: 1.0 / 120) }
        #expect(motion.isGone)
    }

    @Test func aClickWithinOneFrameStillShutsTheSeamAndRipples() {
        var motion = AgentPointerMotion()
        motion.appear(at: .zero)
        motion.press()
        motion.release()
        var deepest: CGFloat = 0
        var rippled = false
        for _ in 0..<60 {
            motion.step(to: .zero, dt: 1.0 / 120)
            deepest = max(deepest, motion.pose.press)
            if motion.pose.ripple != nil { rippled = true }
        }
        #expect(deepest >= AgentPointerMotion.pressShown)
        #expect(rippled)
        #expect(motion.pose.press == 0 && motion.pose.ripple == nil, "and opens again")
    }

    @Test func reduceMotionOnlySwapsAndShutsTheSeam() {
        var motion = AgentPointerMotion(reduceMotion: true)
        motion.appear(at: .zero)
        #expect(motion.pose.presence == 1)
        motion.step(to: CGPoint(x: 60, y: 0), dt: 1.0 / 120)
        motion.step(to: CGPoint(x: 120, y: 0), dt: 1.0 / 120)
        #expect(motion.pose.tilt == 0 && motion.pose.streak == 0 && motion.pose.glow == 0)
        motion.pulseMovement()
        motion.step(to: CGPoint(x: 120, y: 0), dt: 1.0 / 120)
        #expect(motion.pose.glow == 0)
        motion.press()
        motion.release()
        motion.step(to: CGPoint(x: 120, y: 0), dt: 1.0 / 120)
        #expect(motion.pose.press == 1 && motion.pose.ripple == nil && motion.pose.glow == 0)
        motion.step(to: CGPoint(x: 120, y: 0), dt: 1.0 / 120)
        #expect(motion.pose.press == 0)
        motion.disappear()
        #expect(motion.isGone)
    }

    @Test func movementGlowRisesOnAppearNormalSpeedAndPulseAndDecaysToZeroAtRest() {
        var motion = AgentPointerMotion()
        motion.appear(at: .zero)
        for _ in 0..<10 { motion.step(to: .zero, dt: 1.0 / 120) }
        #expect(motion.pose.glow > 0.7, "appear() lights up the aura immediately")
        #expect(motion.isAnimating)

        for _ in 0..<150 { motion.step(to: .zero, dt: 1.0 / 120) }
        #expect(motion.pose.glow == 0 && !motion.isAnimating, "fades completely to zero at rest")

        // Normal glide (~300 pt/s at 120 Hz): lights up glow without needing extreme streak speeds.
        var x: CGFloat = 0
        for _ in 0..<24 {
            x += 2.5
            motion.step(to: CGPoint(x: x, y: 0), dt: 1.0 / 120)
        }
        #expect(motion.pose.glow > 0.4, "normal ~300 pt/s motion raises the silhouette glow")
        #expect(motion.pose.streak == 0, "streaks stay reserved for faster dives")

        for _ in 0..<150 { motion.step(to: CGPoint(x: x, y: 0), dt: 1.0 / 120) }
        #expect(motion.pose.glow == 0 && !motion.isAnimating)

        // Single-hop instant jump: pulseMovement() lights up the aura even without intermediate velocity frames.
        motion.pulseMovement()
        #expect(motion.isAnimating)
        for _ in 0..<10 { motion.step(to: CGPoint(x: x, y: 0), dt: 1.0 / 120) }
        #expect(motion.pose.glow > 0.7, "pulseMovement() triggers a full glow impulse")

        for _ in 0..<150 { motion.step(to: CGPoint(x: x, y: 0), dt: 1.0 / 120) }
        #expect(motion.pose.glow == 0 && !motion.isAnimating)
    }

    // MARK: When it lets go

    @Test func letsGoWhenTheTaskStopsBeingSuperdivesToDrive() {
        for state in PilotState.allCases {
            let keeps: Set<PilotState> = [.planning, .acting, .confirming]
            #expect(AgentPointerPolicy.releases(on: .state(state)) == !keeps.contains(state), "\(state)")
        }
        #expect(AgentPointerPolicy.releases(on: .outcome(.done(nil))))
        #expect(AgentPointerPolicy.releases(on: .outcome(.stopped("stopped"))))
        #expect(!AgentPointerPolicy.releases(on: .venue(.foreground)))
        #expect(!AgentPointerPolicy.releases(on: .stepFinished(index: 0)))
    }

    // MARK: Art

    /// Rows of `image` where opaque pointer, a seam and opaque pointer again follow each other (the seam is the rim's
    /// dark line, so a row is split where its brightness dips between two bright runs).
    private func seamRows(_ image: CGImage) -> Int {
        let rep = NSBitmapImageRep(cgImage: image)
        var rows = 0
        for y in 0..<rep.pixelsHigh {
            var bright: [Int] = []
            for x in 0..<rep.pixelsWide {
                guard let color = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                      color.alphaComponent > 0.95 else { continue }
                if color.brightnessComponent > 0.6 { bright.append(x) }
            }
            guard let first = bright.first, let last = bright.last, last > first else { continue }
            let gap = zip(bright, bright.dropFirst()).contains { $1 - $0 > 1 }
            if gap { rows += 1 }
        }
        return rows
    }

    @MainActor @Test func thePointerIsTheIconsSplitFacetAndAPressShutsTheSeam() throws {
        let size = CGSize(width: 96, height: 96), tip = CGPoint(x: 36, y: 36)
        let rest = try #require(AgentPointerArt.image(style: .glass, size: size, tip: tip, scale: 2))
        let pressed = try #require(AgentPointerArt.image(style: .glass, size: size, tip: tip,
                                                         pose: AgentPointerArt.Pose(press: 1), scale: 2))
        #expect(seamRows(rest) > 20, "split down its spine, as in the app icon")
        #expect(seamRows(pressed) < seamRows(rest) / 4, "pressed, the two planes close up")

        // The tip is the hot spot: the pointer starts there, never above or left of it.
        let rep = NSBitmapImageRep(cgImage: rest)
        func opaque(_ x: Int, _ y: Int) -> Bool { (rep.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.5 }
        #expect(opaque(Int(tip.x * 2) + 2, Int(tip.y * 2) + 4))
        #expect(!opaque(Int(tip.x * 2) - 6, Int(tip.y * 2) - 6))
    }

    @MainActor @Test func movementGlowEmitsLuminousHaloOutsideSilhouetteAndZeroesUnderIncreaseContrast() throws {
        // Palette contrast invariants: normal contrast carries luminous glow alpha; Increase Contrast zeroes blur.
        let standardGlass = AgentPointerArt.palette(for: .glass, increasedContrast: false)
        let contrastGlass = AgentPointerArt.palette(for: .glass, increasedContrast: true)
        let contrastSky = AgentPointerArt.palette(for: .sky, increasedContrast: true)
        #expect(standardGlass.glowOuter.alpha > 0.4 && standardGlass.glowInner.alpha > 0.7)
        #expect(contrastGlass.glowOuter.alpha == 0 && contrastGlass.glowInner.alpha == 0)
        #expect(contrastSky.glowOuter.alpha == 0 && contrastSky.glowInner.alpha == 0)

        let size = CGSize(width: 108, height: 108), tip = CGPoint(x: 42, y: 42)
        let rest = try #require(AgentPointerArt.image(style: .glass, size: size, tip: tip,
                                                      pose: AgentPointerArt.Pose(glow: 0), scale: 2))
        let glowing = try #require(AgentPointerArt.image(style: .glass, size: size, tip: tip,
                                                         pose: AgentPointerArt.Pose(glow: 1), scale: 2))
        let contrastGlowing = try #require(AgentPointerArt.image(style: .glass, size: size, tip: tip,
                                                                 pose: AgentPointerArt.Pose(glow: 1), scale: 2,
                                                                 increasedContrast: true))

        // Flank band 5...10 pt strictly left of the arrow's vertical edge (tip is at pixel (84, 84)).
        let restRep = NSBitmapImageRep(cgImage: rest)
        let glowRep = NSBitmapImageRep(cgImage: glowing)
        let contrastRep = NSBitmapImageRep(cgImage: contrastGlowing)

        func haloStats(_ rep: NSBitmapImageRep) -> (visible: Int, cyanTinted: Int) {
            var visible = 0
            var cyanTinted = 0
            for y in 84..<124 {
                for x in 64..<74 {
                    guard let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                    if c.alphaComponent > 0.04 {
                        visible += 1
                        if c.blueComponent > c.redComponent + 0.1 { cyanTinted += 1 }
                    }
                }
            }
            return (visible, cyanTinted)
        }

        let restStats = haloStats(restRep)
        let glowStats = haloStats(glowRep)
        let contrastStats = haloStats(contrastRep)

        #expect(restStats.visible == 0, "at rest (glow: 0) outside the silhouette stays completely clean, no round background")
        #expect(glowStats.visible > 80 && glowStats.cyanTinted > 80,
                "glow: 1 emits an unmistakable luminous sky-cyan halo outside the arrow silhouette")
        #expect(contrastStats.visible == 0, "Increase Contrast zeroes out all blurred glow outside the silhouette")
    }

    // MARK: Settings

    @Test func superdivesPointerIsTheDefaultAndAnUnknownStyleFallsBackToIt() throws {
        #expect(AppPreferences().agentPointer == .glass)
        let decoded = try JSONDecoder().decode(AppPreferences.self, from: Data("{}".utf8))
        #expect(decoded.agentPointer == .glass)
        let future = try JSONDecoder().decode(AppPreferences.self, from: Data(#"{"agentPointer":"hologram"}"#.utf8))
        #expect(future.agentPointer == .glass)
        var preferences = AppPreferences()
        preferences.agentPointer = .system
        let roundTrip = try JSONDecoder().decode(AppPreferences.self, from: JSONEncoder().encode(preferences))
        #expect(roundTrip.agentPointer == .system)
        #expect(!AgentPointerStyle.system.drawsOwnPointer && AgentPointerStyle.sky.drawsOwnPointer)
    }

    // MARK: Hands

    private struct NoApps: AppCatalog { func appNames() async -> [String] { [] } }

    private final class Poster: EventPoster {
        let last = Mutex<CGPoint>(.zero)
        func post(_ event: CGEvent) {
            if event.type == .mouseMoved || event.type == .leftMouseDown || event.type == .leftMouseUp {
                last.withLock { $0 = event.location }
            }
        }
    }

    @Test func handsReportWhatEachPointerEventDidAfterPostingIt() async throws {
        let poster = Poster()
        let seen = Mutex<[SyntheticPointerEvent]>([])
        let hands = CGEventHands(accessibility: AXAccessibility(), apps: NoApps(), actionSpeed: .fast, brake: nil,
                                 poster: poster, pointer: { poster.last.withLock { $0 } }, pause: { _ in },
                                 secureFocus: { false })
        hands.onPointerEvent = { event in seen.withLock { $0.append(event) } }
        let target = CGPoint(x: 120, y: 80)
        try await hands.perform(.click(at: target, button: .left, count: 1))
        #expect(seen.withLock { $0 } == [.move(target), .down(target), .up(target)])
    }

    // MARK: Wiring

    @Test func theAppWiresThePointerToTheEventsTheSettingAndTakeover() throws {
        let app = try AppSource("Sources/Superdive/AppModel.swift")
        #expect(app.text.contains("self.agentPointer?.apply(event)"))
        #expect(app.text.contains("AgentPointerController(feed: (session as? LiveSessionController)?.agentPointer"))
        #expect(app.text.contains("self.settings.app.agentPointer"))
        let session = try AppSource("Sources/Superdive/Session/LiveSessionController.swift")
        let takeover = try #require(session.body(of: "monitor.onTakeover = "))
        #expect(takeover.contains("agentPointer.userTookOver()"), "the Mac's pointer comes back on the tap's thread")
        #expect(session.text.contains("let agentPointer = AgentPointerFeed()"), "every engine is wired to the same feed")
        #expect(session.text.contains("fresh.services.hands.onPointerEvent"))
        #expect(session.text.contains("services.hands.onPointerEvent = nil"))
    }
}
