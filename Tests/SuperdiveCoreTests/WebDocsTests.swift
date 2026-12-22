import Foundation
import Testing
@testable import SuperdiveCore

/// The guides say what the code does.
@Suite struct WebDocsTests {
    private func read(_ page: String) throws -> String {
        try String(contentsOf: URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../docs/\(page)"), encoding: .utf8)
    }

    @Test func everyExampleInTheGuideWorks() throws {
        let guide = try read("user-guide.md")
        let section = try #require(guide.components(separatedBy: "### Websites and folders\n").last?.components(separatedBy: "\n### ").first)
        let commands = section.matches(of: /[“"]((?:open|go to|visit|search|look up|google|ava|mine|otsi) [^"”]+)[”"]/).map { String($0.1) }
        #expect(commands.count > 20)
        let sites = WebSites(own: [OwnSite(name: "wiki", address: "https://wiki.example.com/search?q={}")])
        for command in commands {
            let words = WebWords(command, apps: ["Safari", "Google Chrome", "Finder"], sites: sites)
            let works = (words.search() ?? words.folder() ?? words.open()) != nil
            #expect(works == !command.hasSuffix("and play the first one"), "\(command)")
        }
        #expect(guide.contains("It knows about \(WebSites.builtIn.count / 10 * 10) well-known sites"), "\(WebSites.builtIn.count)")
        for path in ["Downloads", "Desktop", "Documents", "Pictures", "Movies", "Music", "Applications"] {
            #expect(section.contains(path) && WebWords("open the \(path) folder", apps: [], sites: sites).folder() != nil)
        }
    }

    /// The Brain gets the names of the user's sites and not where they are.
    @Test func theBrainGetsNamesAndNotAddresses() throws {
        let line = try #require(WebSites.brainLine(WebSites(own: [OwnSite(name: "wiki", address: "https://wiki.example.com/s?q={}")])))
        #expect(line.contains("wiki") && !line.contains("example.com"))
        #expect(try read("privacy.md").contains("The names of the sites you added in Settings › Websites go to the Brain when it plans"))
    }
}
