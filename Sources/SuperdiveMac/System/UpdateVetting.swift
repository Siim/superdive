import CryptoKit
import Foundation
import Security
import Synchronization

/// Refuses an update made by someone other than this copy's developer, before Sparkle opens it.
///
/// Sparkle 2.11 checks that the feed and the archive carry Superdive's update key and that the app inside has an intact
/// code signature, but not whose: with the update key alone, an app signed by any team, or ad hoc, would replace
/// Superdive. So the app must also meet the running copy's own designated requirement: the same bundle ID, signed by the
/// same team. That is what macOS goes by too when it keeps the privacy permissions across versions.
///
/// Sparkle's callbacks can't refuse an update once it is downloaded, and from the moment its installer has the archive,
/// quitting Superdive installs it. The one place left is just before the installer starts, where a refused archive is
/// deleted: the installer then finds nothing and gives up, and the running copy is never touched.
public struct UpdateVetting: Sendable, Equatable {
    public enum Refusal: Error, Equatable, Sendable {
        /// The archive isn't signed with Superdive's update key.
        case unsigned
        /// It isn't a zip with one app in it, the only thing `scripts/appcast.sh` publishes.
        case unexpectedContent
        /// The app inside isn't signed by this copy's developer, or its signature is broken.
        case otherDeveloper
        /// Checking took too long.
        case unchecked
    }

    /// The code requirement the app inside must meet.
    var appRequirement: String
    /// What an archive that is itself code signed (a disk image) must meet to pass on that alone. It is Sparkle's way back
    /// after a lost update key, and stays open: it takes this team's own certificate.
    var archiveRequirement: String
    /// `SUPublicEDKey`: base64 of the Ed25519 public key.
    var publicKey: String

    init(appRequirement: String, archiveRequirement: String, publicKey: String) {
        self.appRequirement = appRequirement
        self.archiveRequirement = archiveRequirement
        self.publicKey = publicKey
    }

    /// What updates of the running copy must meet. Nil for a copy without a team (signed ad hoc, or not at all): it has no
    /// developer to compare with, so Sparkle's own checks are all there is.
    public static func ofThisCopy(_ bundle: Bundle = .main) -> UpdateVetting? {
        var code: SecCode?, copy: SecStaticCode?, info: CFDictionary?, requirement: SecRequirement?, text: CFString?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCopyStaticCode(code, [], &copy) == errSecSuccess, let copy,
              SecCodeCopySigningInformation(copy, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let team = (info as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] as? String, !team.isEmpty,
              SecCodeCopyDesignatedRequirement(copy, [], &requirement) == errSecSuccess, let requirement,
              SecRequirementCopyString(requirement, [], &text) == errSecSuccess, let text else { return nil }
        return UpdateVetting(
            appRequirement: text as String,
            archiveRequirement: "anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] and "
                + "certificate leaf[field.1.2.840.113635.100.6.1.13] and certificate leaf[subject.OU] = \"\(team)\"",
            publicKey: bundle.object(forInfoDictionaryKey: "SUPublicEDKey") as? String ?? "")
    }

    /// Where Sparkle keeps an archive between downloading it and handing it to its installer.
    public static func downloads(bundleID: String, caches: URL = .cachesDirectory) -> URL {
        caches.appending(path: "\(bundleID)/org.sparkle-project.Sparkle/PersistentDownloads", directoryHint: .isDirectory)
    }

    /// Checks every archive in `downloads` (normally one) and deletes it unless it passes. Returns why, or nil when all
    /// passed. `signature`: the feed's `sparkle:edSignature` for this update.
    ///
    /// Blocks the caller while the archive is unpacked and read, about a second for the current app on a busy Mac: Sparkle
    /// hands the archive to its installer as soon as its callback returns, so there is no later. The work itself runs
    /// elsewhere, so nothing else gets to run on the caller's thread in between, and it is given up after `limit`.
    public func clear(_ downloads: URL, signature: String, within limit: Duration = .seconds(10)) -> Refusal? {
        let archives = Self.files(in: downloads)
        let box = Box()
        DispatchQueue.global(qos: .userInitiated).async {
            let refused = Dictionary(uniqueKeysWithValues: archives.compactMap { archive in
                self.refusal(of: archive, signature: signature).map { (archive, $0) }
            })
            box.finish(refused)
        }
        let refused = box.wait(limit) ?? Dictionary(uniqueKeysWithValues: archives.map { ($0, .unchecked) })
        for archive in refused.keys {
            // Emptied first: should deleting it fail, its signature no longer fits.
            try? Data().write(to: archive)
            try? FileManager.default.removeItem(at: archive)
        }
        return refused.values.first
    }

    /// Why `archive` must not be installed, or nil when it may.
    func refusal(of archive: URL, signature: String) -> Refusal? {
        if Self.meets(archiveRequirement, archive, flags: []) { return nil }
        // Before anything opens it: only an archive made with the update key is worth reading.
        guard Self.isSigned(archive, signature: signature, publicKey: publicKey) else { return .unsigned }
        guard archive.pathExtension == "zip" else { return .unexpectedContent }
        let folder = FileManager.default.temporaryDirectory.appending(path: "superdive-update-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        guard (try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])) != nil,
              Self.unzip(archive, into: folder) else { return .unexpectedContent }
        // One app and nothing beside it, so Sparkle can't pick another one than the app checked here.
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        guard names.count == 1, let name = names.first, name.hasSuffix(".app") else { return .unexpectedContent }
        let app = folder.appending(path: name)
        guard (try? app.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == false else { return .unexpectedContent }
        let all = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSCheckNestedCode | kSecCSStrictValidate)
        return Self.meets(appRequirement, app, flags: all) ? nil : .otherDeveloper
    }

    /// Sparkle's folders are <download>/<name and version>/<archive>.
    private static func files(in folder: URL) -> [URL] {
        guard let all = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.isRegularFileKey]) else { return [] }
        return all.compactMap { $0 as? URL }.filter { (try? $0.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true }
    }

    private static func isSigned(_ archive: URL, signature: String, publicKey: String) -> Bool {
        guard let signature = Data(base64Encoded: signature.trimmingCharacters(in: .whitespacesAndNewlines)),
              let raw = Data(base64Encoded: publicKey.trimmingCharacters(in: .whitespacesAndNewlines)),
              let key = try? Curve25519.Signing.PublicKey(rawRepresentation: raw),
              let data = try? Data(contentsOf: archive, options: .mappedIfSafe) else { return false }
        return key.isValidSignature(signature, for: data)
    }

    /// As Sparkle's installer does it, from standard input, so both see the same files.
    private static func unzip(_ archive: URL, into folder: URL) -> Bool {
        guard let input = try? FileHandle(forReadingFrom: archive) else { return false }
        let ditto = Process()
        ditto.executableURL = URL(filePath: "/usr/bin/ditto")
        ditto.arguments = ["-x", "-k", "-", folder.path]
        ditto.standardInput = input
        ditto.standardOutput = FileHandle.nullDevice
        ditto.standardError = FileHandle.nullDevice
        guard (try? ditto.run()) != nil else { return false }
        ditto.waitUntilExit()
        return ditto.terminationStatus == 0
    }

    private static func meets(_ requirement: String, _ url: URL, flags: SecCSFlags) -> Bool {
        var parsed: SecRequirement?, code: SecStaticCode?
        guard SecRequirementCreateWithString(requirement as CFString, [], &parsed) == errSecSuccess, let parsed,
              SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code else { return false }
        return SecStaticCodeCheckValidity(code, flags, parsed) == errSecSuccess
    }

    /// The check's result, handed from the thread that works to the one that waits.
    private final class Box: Sendable {
        private let refused = Mutex<[URL: Refusal]?>(nil)
        private let done = DispatchSemaphore(value: 0)

        func finish(_ result: [URL: Refusal]) {
            refused.withLock { $0 = result }
            done.signal()
        }

        func wait(_ limit: Duration) -> [URL: Refusal]? {
            let seconds = Double(limit.components.seconds) + Double(limit.components.attoseconds) / 1e18
            guard done.wait(timeout: .now() + seconds) == .success else { return nil }
            return refused.withLock { $0 }
        }
    }
}
