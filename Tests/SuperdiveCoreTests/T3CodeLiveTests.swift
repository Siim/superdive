import Foundation
import Testing
@testable import SuperdiveCore

/// Read-only checks against a real T3 Code server: run with `SUPERDIVE_T3_TOKEN` (and `SUPERDIVE_T3_URL`, default
/// `http://127.0.0.1:3773`) set. Nothing is sent to any thread; only counts and timings are printed.
@Suite struct T3CodeLiveTests {
    private static let token = ProcessInfo.processInfo.environment["SUPERDIVE_T3_TOKEN"]

    @Test(.enabled(if: token != nil))
    func threadListAndLatestReplyComeBackQuickly() async throws {
        let env = ProcessInfo.processInfo.environment
        let url = try #require(URL(string: env["SUPERDIVE_T3_URL"] ?? "http://127.0.0.1:3773"))
        let token = try #require(Self.token)
        let client = T3CodeClient()
        let clock = ContinuousClock()

        let listStart = clock.now
        let snapshot = try await client.snapshot(serverURL: url, bearerToken: token)
        let listTime = listStart.duration(to: clock.now)
        #expect(!snapshot.threads.isEmpty)
        #expect(listTime < .seconds(5))

        let finished = snapshot.threads
            .filter { !$0.agentSpawned && !T3CodeReplyText.isActive(status: $0.status) }
            .sorted { ($0.updatedAt ?? "") > ($1.updatedAt ?? "") }
        let thread = try #require(finished.first)
        let replyStart = clock.now
        let reply = try await client.latestReply(threadID: thread.id, serverURL: url, bearerToken: token)
        let replyTime = replyStart.duration(to: clock.now)
        #expect(replyTime < .seconds(2))
        #expect(reply != nil)
        let spoken = T3CodeReplyText.spoken(reply?.text ?? "")
        let agents = snapshot.threads.filter(\.agentSpawned).count
        print("live T3: \(snapshot.threads.count) threads (\(agents) agent-started) in \(listTime); "
              + "latest reply found: \(reply != nil), "
              + "\(reply?.text.count ?? 0) chars read as \(spoken.count) in \(replyTime)")
    }
}
