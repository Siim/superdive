import AppKit
import Observation
import Sparkle
import SuperdiveMac
import enum SuperdiveCore.SuperdiveError

/// Keeps Superdive up to date with Sparkle: a daily look at the signed feed on GitHub, a download in the background, and
/// an install that waits for a quiet moment (`UpdateClock`) instead of interrupting.
@MainActor
@Observable
final class Updater: NSObject {
    /// The version that is downloaded, checked and waiting for a quiet moment.
    private(set) var ready: String?
    /// A version found by the daily look while automatic installs are off. The menu says so; no window pops up.
    private(set) var available: String?
    /// The last downloaded version that was refused because it isn't this copy's developer's.
    private(set) var refused: String?
    /// Why the update the user asked for hasn't started yet.
    private(set) var waiting: UpdateHold?

    /// Whether Superdive looks for new versions by itself.
    var checksAutomatically: Bool {
        didSet { if controller.updater.automaticallyChecksForUpdates != checksAutomatically { controller.updater.automaticallyChecksForUpdates = checksAutomatically } }
    }
    /// Whether a new version downloads and installs by itself.
    var installsAutomatically: Bool {
        didSet { if controller.updater.automaticallyDownloadsUpdates != installsAutomatically { controller.updater.automaticallyDownloadsUpdates = installsAutomatically } }
    }

    static var version: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "" }
    static var build: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "" }

    @ObservationIgnored private let controller: SPUStandardUpdaterController
    @ObservationIgnored private let events = UpdaterEvents()
    @ObservationIgnored private let quiet: Double
    @ObservationIgnored private let moment: @MainActor () -> UpdateMoment
    /// Called just before Superdive closes for the update. Settings and Setup close here.
    @ObservationIgnored private let willRelaunch: @MainActor (_ version: String) -> Void
    @ObservationIgnored private var install: (() -> Void)?
    @ObservationIgnored private var asked = false
    @ObservationIgnored private var watching: Task<Void, Never>?
    @ObservationIgnored private var checkingLater: Task<Void, Never>?

    /// Nil outside an app bundle (a bare `swift run` has nothing to replace).
    init?(quiet: Double, moment: @escaping @MainActor () -> UpdateMoment,
          willRelaunch: @escaping @MainActor (_ version: String) -> Void) {
        guard Bundle.main.bundleURL.pathExtension == "app",
              Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") != nil else { return nil }
        self.quiet = quiet
        self.moment = moment
        self.willRelaunch = willRelaunch
        controller = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: events, userDriverDelegate: events)
        checksAutomatically = controller.updater.automaticallyChecksForUpdates
        installsAutomatically = controller.updater.automaticallyDownloadsUpdates
        super.init()
        events.owner = self
        controller.startUpdater()
    }

    /// The menu item and Settings' button: installs what is ready, or looks now and shows the result.
    func checkOrInstall() {
        if install != nil {
            asked = true
            installIfQuiet()
        } else {
            NSApp.activate()
            controller.checkForUpdates(nil)
        }
    }

    func stop() {
        watching?.cancel()
        watching = nil
        checkingLater?.cancel()
        checkingLater = nil
    }

    fileprivate func hold(version: String, asked: Bool, install: @escaping () -> Void) {
        self.install = install
        self.asked = asked
        ready = version
        available = nil
        watching?.cancel()
        clock = UpdateClock(quiet: quiet, now: .now)
        watching = Task { [weak self] in
            while !Task.isCancelled {
                self?.installIfQuiet()
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }

    @ObservationIgnored private var clock = UpdateClock(now: .distantPast)

    private func installIfQuiet() {
        guard let install, let ready else { return }
        let moment = moment()
        let goes = clock.mayInstall(moment, now: .now, asked: asked)
        let hold = asked ? moment.hold : nil
        if waiting != hold { waiting = hold }
        guard goes else { return }
        willRelaunch(ready)
        // May be called again, should something cancel the quit.
        install()
    }

    fileprivate func found(_ version: String?) {
        if available != version { available = version }
    }

    /// Runs the look that came at a bad moment as soon as Superdive has nothing to do.
    fileprivate func checkWhenQuiet() {
        checkingLater?.cancel()
        checkingLater = Task { [weak self] in
            repeat {
                try? await Task.sleep(for: .seconds(30))
            } while !Task.isCancelled && self?.isBusy == true
            guard !Task.isCancelled, let updater = self?.controller.updater, !updater.sessionInProgress else { return }
            updater.checkForUpdatesInBackground()
        }
    }

    /// The archive of `version` is downloaded and goes to Sparkle's installer next (`UpdateVetting`).
    fileprivate func vet(version: String, signature: String) {
        guard let vetting = UpdateVetting.ofThisCopy(), let bundleID = Bundle.main.bundleIdentifier else { return }
        let refusal = vetting.clear(UpdateVetting.downloads(bundleID: bundleID), signature: signature)
        refused = refusal == nil ? nil : version
        if let refusal { NSLog("Refused the update to %@: %@", version, String(describing: refusal)) }
    }

    fileprivate var isBusy: Bool { moment().isBusy }
    /// Whether an update the user asked for has to wait.
    fileprivate var holdsAsked: Bool { moment().hold != nil }
    fileprivate func relaunching(to version: String) { willRelaunch(version) }

    /// Sparkle's own window has a "do this automatically from now on" box, which changes the setting behind ours.
    fileprivate func syncSettings() {
        let updater = controller.updater
        if checksAutomatically != updater.automaticallyChecksForUpdates { checksAutomatically = updater.automaticallyChecksForUpdates }
        if installsAutomatically != updater.automaticallyDownloadsUpdates { installsAutomatically = updater.automaticallyDownloadsUpdates }
    }
}

/// Sparkle's callbacks, passed on to `Updater`.
@MainActor
private final class UpdaterEvents: NSObject, SPUUpdaterDelegate, @preconcurrency SPUStandardUserDriverDelegate {
    weak var owner: Updater?

    // The daily look may end in `vet`, which holds the main thread for a moment: never in the middle of anything.
    func updater(_ updater: SPUUpdater, mayPerform updateCheck: SPUUpdateCheck) throws {
        guard updateCheck == .updatesInBackground, let owner, owner.isBusy else { return }
        owner.checkWhenQuiet()
        throw SuperdiveError.refused("Superdive is busy. It looks for a new version once it isn't.")
    }

    // Sparkle checks the update key, not who made the app inside. This is the last moment to look: from here on, quitting
    // Superdive installs it.
    func updater(_ updater: SPUUpdater, willExtractUpdate item: SUAppcastItem) {
        let enclosure = item.propertiesDictionary["enclosure"] as? [String: Any]
        owner?.vet(version: item.displayVersionString, signature: enclosure?["sparkle:edSignature"] as? String ?? "")
    }

    // A downloaded update: Superdive picks the moment.
    func updater(_ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem,
                 immediateInstallationBlock immediateInstallHandler: @escaping () -> Void) -> Bool {
        guard let owner else { return false }
        owner.hold(version: item.displayVersionString, asked: false, install: immediateInstallHandler)
        return true
    }

    // "Install and Relaunch" in Sparkle's window: at once, or as soon as the running task is over.
    func updater(_ updater: SPUUpdater, shouldPostponeRelaunchForUpdate item: SUAppcastItem,
                 untilInvokingBlock installHandler: @escaping () -> Void) -> Bool {
        guard let owner else { return false }
        guard owner.holdsAsked else {
            owner.relaunching(to: item.displayVersionString)
            return false
        }
        owner.hold(version: item.displayVersionString, asked: true, install: installHandler)
        return true
    }

    func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: (any Error)?) {
        owner?.syncSettings()
    }

    func updaterDidNotFindUpdate(_ updater: SPUUpdater, error: any Error) { owner?.found(nil) }

    // The daily look found something while automatic installs are off: the menu says so.
    var supportsGentleScheduledUpdateReminders: Bool { true }

    func standardUserDriverShouldHandleShowingScheduledUpdate(_ update: SUAppcastItem, andInImmediateFocus immediateFocus: Bool) -> Bool {
        false
    }

    func standardUserDriverWillHandleShowingUpdate(_ handleShowingUpdate: Bool, forUpdate update: SUAppcastItem,
                                                   state: SPUUserUpdateState) {
        if !handleShowingUpdate { owner?.found(update.displayVersionString) }
    }

    func standardUserDriverWillFinishUpdateSession() { owner?.found(nil) }
}
