import SuperdiveMac
import Testing

/// The startup walk: one macOS dialog at a time, each permission at most once per launch.
@Suite struct PermissionWalkTests {
    private func statuses(granted: Set<Permission> = []) -> [Permission: PermissionStatus] {
        Dictionary(uniqueKeysWithValues: Permission.allCases.map { ($0, granted.contains($0) ? .granted : .denied) })
    }

    /// Input Monitoring granted along with Accessibility is skipped; still missing after it, it's asked last.
    @Test func asksForInputMonitoringOnlyWhenAccessibilityDidNotBringIt() {
        var walk = PermissionWalk()
        #expect(walk.start(statuses(granted: [.screenRecording])) == .accessibility)
        #expect(walk.advance(statuses(granted: [.screenRecording, .accessibility, .inputMonitoring]), returned: false) == nil)
        var other = PermissionWalk()
        #expect(other.start(statuses(granted: [.screenRecording])) == .accessibility)
        #expect(other.advance(statuses(granted: [.screenRecording, .accessibility]), returned: false) == .inputMonitoring)
    }

    @Test func asksTheFirstMissingInOrderAndOnlyOnce() {
        var walk = PermissionWalk()
        #expect(walk.start(statuses(granted: [.screenRecording])) == .accessibility)
        #expect(walk.start(statuses()) == nil)
    }

    /// With nothing to ask the walk stays unstarted, so a permission revoked later is still asked for.
    @Test func asksNothingWhenAllAreGrantedButStaysReady() {
        var walk = PermissionWalk()
        #expect(walk.start(statuses(granted: [.screenRecording, .accessibility, .inputMonitoring])) == nil)
        #expect(walk.advance(statuses(), returned: true) == nil)
        #expect(walk.start(statuses(granted: [.screenRecording, .inputMonitoring])) == .accessibility)
    }

    @Test func movesOnOnceTheAskedOneIsGranted() {
        var walk = PermissionWalk()
        #expect(walk.start(statuses()) == .screenRecording)
        #expect(walk.advance(statuses(), returned: false) == nil)
        #expect(walk.advance(statuses(granted: [.screenRecording]), returned: false) == .accessibility)
        #expect(walk.advance(statuses(granted: [.screenRecording, .accessibility]), returned: false) == .inputMonitoring)
        #expect(walk.advance(statuses(granted: [.screenRecording, .accessibility]), returned: false) == nil)
    }

    /// A refused dialog doesn't block the rest: coming back to Superdive after leaving it asks for the next one.
    @Test func movesOnWhenTheUserComesBackAfterLeaving() {
        var walk = PermissionWalk()
        #expect(walk.start(statuses()) == .screenRecording)
        // Becoming active without having left (Setup's own activation at launch) doesn't skip ahead.
        #expect(walk.advance(statuses(), returned: true) == nil)
        walk.left()
        #expect(walk.advance(statuses(), returned: false) == nil)
        #expect(walk.advance(statuses(), returned: true) == .accessibility)
        #expect(walk.advance(statuses(), returned: true) == nil)
        walk.left()
        #expect(walk.advance(statuses(), returned: true) == .inputMonitoring)
        walk.left()
        #expect(walk.advance(statuses(), returned: true) == nil)
    }

    @Test func neverAsksBeforeItStarts() {
        var walk = PermissionWalk()
        walk.left()
        #expect(walk.advance(statuses(), returned: true) == nil)
    }

    /// Setup's button already asked: the walk skips it, but still starts for the others.
    @Test func skipsWhatSetupAlreadyAsked() {
        var walk = PermissionWalk()
        let asked = walk.markAsked(.screenRecording)
        #expect(asked)
        #expect(walk.start(statuses()) == .accessibility)
    }

    /// After the walk's dialog was refused, Setup's button opens the pane without a second dialog over it.
    @Test func setupAsksOnlyWhatTheWalkHasNot() {
        var walk = PermissionWalk()
        #expect(walk.start(statuses()) == .screenRecording)
        let screenAgain = walk.markAsked(.screenRecording)
        let accessibilityFirst = walk.markAsked(.accessibility)
        let accessibilityAgain = walk.markAsked(.accessibility)
        #expect(!screenAgain)
        #expect(accessibilityFirst)
        #expect(!accessibilityAgain)
    }
}
