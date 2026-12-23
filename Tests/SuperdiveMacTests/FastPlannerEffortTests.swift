import SuperdiveCore
import SuperdiveMac
import Testing

/// Settings' Brain effort and the Instant Fast Planner (`Services.wrapFastPlanner`).
@Suite struct FastPlannerEffortTests {
    private struct SomeBrain: Brain {
        func plan(_ request: BrainRequest) async throws -> Plan { Plan(steps: []) }
    }

    /// Whoever chose careful thinking gets it for short commands too: a request itself carries no effort then.
    @Test func highEffortKeepsEveryTaskWithTheBrain() {
        for (effort, wraps) in [("low", true), ("medium", true), ("high", false), ("xhigh", false)] {
            var service = ServiceSettings()
            service.speedPreset = .custom
            service.brainEffort = effort
            service.localVision.backend = .ollama
            service.localVision.fastPlannerEnabled = true
            #expect(service.effectiveBrainEffort == effort)
            let brain = Services(service: service, jevKey: nil).wrapFastPlanner(around: SomeBrain())
            #expect((brain is HybridLocalFastBrain) == wraps, "\(effort)")
        }
    }
}
