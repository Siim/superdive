import Testing
@testable import SkycloneMac

@Suite struct SmokeTests {
    @Test func versionIsSet() {
        #expect(!SkycloneMac.version.isEmpty)
    }
}
