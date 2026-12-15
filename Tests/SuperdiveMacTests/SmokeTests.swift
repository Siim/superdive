import Testing
@testable import SuperdiveMac

@Suite struct SmokeTests {
    @Test func versionIsSet() {
        #expect(!SuperdiveMac.version.isEmpty)
    }
}
