import Foundation
import SuperdiveMac

/// `superdive bgcheck`: the measuring stick for background mode. Prints one row per technique or open question. Exits
/// 0 when some row ran and none failed, 1 when a row failed, and 2 when nothing ran (every row skipped: a locked screen,
/// no Accessibility permission, no fixture), so a script never takes an empty run for a pass.
enum BGCheckCommand {
    static let usage = """
      bgcheck [--app fixture|calculator|safari|<bundle id>] [--json] [--intrusive] [--fixture <path>] [--soak <s>]
                                         Measure background techniques on a test app launched without activation;
                                         --intrusive adds rows that may show a menu, sheet, window or Dock animation,
                                         and lets it start Calculator, Safari or another app (its window may land in
                                         front of yours). Exits 0 pass, 1 fail, 2 not run
    """

    static func run(_ arguments: [String]) async -> Int32 {
        let switches: Set<String> = ["--json", "--intrusive"]
        let given = Set(arguments.filter { switches.contains($0) })
        let options = Options(arguments.filter { !switches.contains($0) })
        let executable = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
        let soak = Double(options.flags["soak"] ?? "") ?? 5
        let report = await BGCheck.run(BGCheck.Options(
            app: options.flags["app"] ?? options.words.first ?? "fixture", intrusive: given.contains("--intrusive"),
            fixturePath: options.flags["fixture"], soak: .milliseconds(Int(max(1, soak) * 1000)), executable: executable))
        print(given.contains("--json") ? report.json() : report.table())
        return report.exitCode
    }
}
