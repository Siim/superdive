import Testing

/// Ends a live check that can't run here (a locked screen, a missing permission, nobody signed in, the user in the app) as
/// skipped, with the reason. Returning instead would count as passed. Swift Testing before 6.3 can't cancel a test from
/// inside: there the check fails with the reason, which is still not a pass.
func skipLive(_ reason: String, sourceLocation: SourceLocation = #_sourceLocation) throws -> Never {
    #if compiler(>=6.3)
    try Test.cancel(Comment(rawValue: reason), sourceLocation: sourceLocation)
    #else
    throw LiveCheckNotRun(reason: reason)
    #endif
}

struct LiveCheckNotRun: Error, CustomStringConvertible {
    let reason: String
    var description: String { "Not run: \(reason)" }
}
