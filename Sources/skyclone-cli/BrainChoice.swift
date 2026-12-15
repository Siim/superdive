import SkycloneCore
import SkycloneMac

/// Picks the Brain for the CLI from the service settings; `--brain none` keeps only the fast paths.
enum BrainChoice {
    static func make(_ service: ServiceSettings?) -> any Brain {
        guard let service else { return NoBrain(reason: "Started with --brain none.") }
        return BrainFactory.make(kind: service.brain, model: service.brainModel, effort: service.brainEffort,
                                 runner: FoundationProcessRunner())
    }
}
