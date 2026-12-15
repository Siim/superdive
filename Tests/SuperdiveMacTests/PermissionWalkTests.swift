import SuperdiveMac
import Testing

/// The startup walk: one macOS dialog at a time, each permission at most once per launch.
@Suite struct PermissionWalkTests {
    private func statuses(granted: Set<Permission> = []) -> [Permission: PermissionStatus] {
        Dictionary(uniqueKeysWithValues: Permission.allCases.map { ($0, granted.contains($0) ? .granted : .denied) })
    }

    @Test func asksTheFirstMissingInOrderAndOnlyOnce() {
        var walk = PermissionWalk()
        #expect(walk.start(statuses(granted: [.screenRecording])) == .accessibility)
        #expect(walk.start(statuses()) == nil)
    }

    @Test func asksNothingWhenAllAreGranted() {
        var walk = PermissionWalk()
        #expect(walk.start(statuses(granted: [.screenRecording, .accessibility, .inputMonitoring])) == nil)
        #expect(walk.advance(statuses(), returned: true) == nil)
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
        walk.markAsked(.screenRecording)
        #expect(walk.start(statuses()) == .accessibility)
    }
}
