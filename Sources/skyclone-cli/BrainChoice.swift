import SkycloneCore
import SkycloneMac

/// Picks the Brain for the CLI. Until the harnesses land, every choice falls back to `NoBrain`.
enum BrainChoice {
    static func make(_ service: ServiceSettings?) -> any Brain {
        guard service != nil else { return NoBrain(reason: "Started with --brain none.") }
        return NoBrain()
    }
}
