import CryptoKit
import Foundation
import Testing
@testable import SuperdiveMac

/// Which downloaded updates reach Sparkle's installer. The apps are small stand-ins signed ad hoc, so a bundle ID in the
/// signature takes the place of a developer's team.
@Suite struct UpdateVettingTests {
    private let folder = FileManager.default.temporaryDirectory.appending(path: "superdive-vetting-\(UUID().uuidString)")
    private let key = Curve25519.Signing.PrivateKey()

    private var vetting: UpdateVetting {
        UpdateVetting(appRequirement: "identifier \"com.example.ours\"", archiveRequirement: "identifier \"com.example.disk\"",
                      publicKey: key.publicKey.rawRepresentation.base64EncodedString())
    }

    private func run(_ tool: String, _ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(filePath: tool)
        process.arguments = arguments
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        try #require(process.terminationStatus == 0, "\(tool)")
    }

    /// An app in its own folder, signed as `identity`, or not at all.
    private func app(_ name: String = "Superdive.app", signedAs identity: String?, in place: String) throws -> URL {
        let app = folder.appending(path: "\(place)/\(name)")
        let files = FileManager.default
        try files.createDirectory(at: app.appending(path: "Contents/MacOS"), withIntermediateDirectories: true)
        try files.createDirectory(at: app.appending(path: "Contents/Resources"), withIntermediateDirectories: true)
        try files.copyItem(atPath: "/usr/bin/true", toPath: app.appending(path: "Contents/MacOS/Superdive").path)
        try Data("notes".utf8).write(to: app.appending(path: "Contents/Resources/notes.txt"))
        let info = ["CFBundleExecutable": "Superdive", "CFBundleIdentifier": "com.example.ours", "CFBundlePackageType": "APPL"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: app.appending(path: "Contents/Info.plist"))
        if let identity { try run("/usr/bin/codesign", ["--force", "--sign", "-", "--identifier", identity, app.path]) }
        return app
    }

    /// `content` zipped as `appcast.sh` publishes it, in the place Sparkle downloads to.
    private func download(_ content: URL, keepParent: Bool = true, named name: String = "Superdive.zip") throws -> URL {
        let place = folder.appending(path: "downloads/\(UUID().uuidString)/Superdive 999")
        try FileManager.default.createDirectory(at: place, withIntermediateDirectories: true)
        let archive = place.appending(path: name)
        try run("/usr/bin/ditto", ["-c", "-k"] + (keepParent ? ["--keepParent"] : []) + [content.path, archive.path])
        return archive
    }

    private func signature(of archive: URL) throws -> String {
        try key.signature(for: Data(contentsOf: archive)).base64EncodedString()
    }

    @Test func thisDevelopersAppPasses() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let archive = try download(app(signedAs: "com.example.ours", in: "new"))
        #expect(try vetting.refusal(of: archive, signature: signature(of: archive)) == nil)
        #expect(try vetting.clear(folder.appending(path: "downloads"), signature: signature(of: archive)) == nil)
        #expect(FileManager.default.fileExists(atPath: archive.path), "the installer gets it")
    }

    /// The case Sparkle lets through: feed and archive carry the update key, the app is someone else's.
    @Test func anotherDevelopersAppIsRefusedAndDeleted() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let archive = try download(app(signedAs: "com.example.theirs", in: "new"))
        let signature = try signature(of: archive)
        #expect(vetting.refusal(of: archive, signature: signature) == .otherDeveloper)
        #expect(vetting.clear(folder.appending(path: "downloads"), signature: signature) == .otherDeveloper)
        #expect(!FileManager.default.fileExists(atPath: archive.path))
    }

    @Test func anUnsignedOrChangedAppIsRefused() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let unsigned = try download(app(signedAs: nil, in: "unsigned"))
        #expect(try vetting.refusal(of: unsigned, signature: signature(of: unsigned)) == .otherDeveloper)
        let changed = try app(signedAs: "com.example.ours", in: "changed")
        try Data("other notes".utf8).write(to: changed.appending(path: "Contents/Resources/notes.txt"))
        let archive = try download(changed)
        #expect(try vetting.refusal(of: archive, signature: signature(of: archive)) == .otherDeveloper)
    }

    /// Nothing opens an archive that lacks the update key.
    @Test func anArchiveWithoutTheUpdateKeyIsRefusedUnopened() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let archive = try download(app(signedAs: "com.example.ours", in: "new"))
        let good = try signature(of: archive)
        let other = try Curve25519.Signing.PrivateKey().signature(for: Data(contentsOf: archive)).base64EncodedString()
        for bad in ["", "not base64", other] { #expect(vetting.refusal(of: archive, signature: bad) == .unsigned, "\(bad)") }
        var data = try Data(contentsOf: archive)
        data.append(0)
        try data.write(to: archive)
        #expect(vetting.refusal(of: archive, signature: good) == .unsigned)
    }

    /// Two apps, or something beside the app, could make Sparkle install another one than the one checked.
    @Test func onlyAZipWithOneAppIsTaken() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        _ = try app(signedAs: "com.example.ours", in: "both")
        _ = try app("Other.app", signedAs: "com.example.theirs", in: "both")
        let both = try download(folder.appending(path: "both"), keepParent: false)
        #expect(try vetting.refusal(of: both, signature: signature(of: both)) == .unexpectedContent)
        let nested = try download(folder.appending(path: "both"))
        #expect(try vetting.refusal(of: nested, signature: signature(of: nested)) == .unexpectedContent)
        let disk = try download(app(signedAs: "com.example.ours", in: "disk"), named: "Superdive.dmg")
        #expect(try vetting.refusal(of: disk, signature: signature(of: disk)) == .unexpectedContent)
    }

    /// Whatever a check that takes too long would have said, the update isn't installed.
    @Test func aCheckThatTakesTooLongRefuses() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let archive = try download(app(signedAs: "com.example.ours", in: "new"))
        #expect(try vetting.clear(folder.appending(path: "downloads"), signature: signature(of: archive), within: .zero) == .unchecked)
        #expect(!FileManager.default.fileExists(atPath: archive.path))
    }

    /// Where Sparkle puts a download, and that the app looks there at the last moment it can.
    @Test func theCheckSitsWhereSparkleHandsTheArchiveOver() throws {
        #expect(UpdateVetting.downloads(bundleID: "com.haugas.superdive", caches: URL(filePath: "/c")).path
            == "/c/com.haugas.superdive/org.sparkle-project.Sparkle/PersistentDownloads")
        let events = try AppSource("Sources/Superdive/Support/Updater.swift")
        #expect(try #require(events.body(of: "willExtractUpdate item: SUAppcastItem)")).contains("owner?.vet("))
        // Built here without a team, there is no developer to compare with.
        #expect(UpdateVetting.ofThisCopy() == nil || UpdateVetting.ofThisCopy()?.appRequirement.contains("anchor apple") == true)
    }
}

/// `scripts/appcast.sh --check`, which `bundle.sh --release` asks before its long build.
@Suite struct ReleaseFeedCheckTests {
    /// Runs the check on a copy of the script beside a stand-in for `security` that ends with `keychain`.
    private func check(keychain: Int, notes: Bool) throws -> (code: Int32, says: String) {
        let files = FileManager.default
        let root = files.temporaryDirectory.appending(path: "superdive-feed-\(UUID().uuidString)")
        defer { try? files.removeItem(at: root) }
        for folder in ["scripts", "bin", "docs/releases", "Sources/Superdive"] {
            try files.createDirectory(at: root.appending(path: folder), withIntermediateDirectories: true)
        }
        try files.copyItem(at: DocsTests.root.appending(path: "scripts/appcast.sh"), to: root.appending(path: "scripts/appcast.sh"))
        try PropertyListSerialization.data(fromPropertyList: ["CFBundleShortVersionString": "7.8.9"], format: .xml, options: 0)
            .write(to: root.appending(path: "Sources/Superdive/Info.plist"))
        if notes { try Data("New".utf8).write(to: root.appending(path: "docs/releases/7.8.9.md")) }
        let security = root.appending(path: "bin/security")
        try Data("#!/bin/sh\nexit \(keychain)\n".utf8).write(to: security)
        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: security.path)
        let process = Process(), output = Pipe()
        process.executableURL = URL(filePath: "/bin/zsh")
        process.arguments = ["-f", root.appending(path: "scripts/appcast.sh").path, "--check"]
        process.environment = ["PATH": "\(root.path)/bin:/usr/bin:/bin"]
        process.standardError = output
        try process.run()
        let said = try output.fileHandleForReading.readToEnd() ?? Data()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: said, as: UTF8.self))
    }

    @Test func missingReleaseNotesFailBeforeTheBuild() throws {
        let missing = try check(keychain: 0, notes: false)
        #expect(missing.code == 1)
        #expect(missing.says.contains("docs/releases/7.8.9.md"))
        #expect(try check(keychain: 0, notes: true).code == 0)
        // Only "no such item" means there is no key; a locked Keychain mustn't quietly skip the feed.
        #expect(try check(keychain: 36, notes: true).code == 0)
    }

    /// Anyone else can build and share the app: no key, no feed, and no notes needed for it.
    @Test func withoutTheSigningKeyTheFeedIsSkipped() throws {
        let skipped = try check(keychain: 44, notes: false)
        #expect(skipped.code == 3)
        #expect(skipped.says.contains("signing key"))
        let bundle = try String(contentsOf: DocsTests.root.appending(path: "scripts/bundle.sh"), encoding: .utf8)
        let asked = try #require(bundle.range(of: "scripts/appcast.sh --check")?.lowerBound)
        let built = try #require(bundle.range(of: "swift build -c")?.lowerBound)
        #expect(asked < built)
        #expect(bundle.contains("3) echo \"Going on without the update feed.\""))
    }
}

@Suite struct BundleScriptTests {
    /// The command line runs the app's code: with another signature after each build macOS would ask for the Keychain
    /// again, and without the entitlements the hardened runtime refuses it the microphone.
    @Test func theCommandLineIsSignedAsTheAppIs() throws {
        let script = try String(contentsOf: DocsTests.root.appending(path: "scripts/bundle.sh"), encoding: .utf8)
            .replacing("\\\n", with: " ").split(separator: "\n").map { $0.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
        func signing(_ what: String) -> [String] { script.filter { $0.hasPrefix("codesign --force") && $0.contains("\"\(what)\" >/dev/null") } }
        let app = signing("$APP"), cli = signing("$CLI")
        #expect(cli.count == 2 && cli.allSatisfy { $0.contains("--identifier \"$CLI_ID\"") }, "by a Developer ID, and ad hoc without one")
        let signed = try #require(app.first), cliSigned = try #require(cli.first { $0.contains("$IDENTITY") })
        for option in ["--options runtime", "\"$TIMESTAMP\"", "--entitlements \"Sources/Superdive/Superdive.entitlements\"", "--sign \"$IDENTITY\""] {
            #expect(signed.contains(option) && cliSigned.contains(option), "\(option)")
        }
        let copied = try #require(script.firstIndex { $0.hasPrefix("cp ") && $0.hasSuffix("\"$CLI\"") })
        #expect(try #require(script.firstIndex(of: cliSigned)) > copied && script.contains("codesign --verify --strict \"$CLI\""))
    }
}
