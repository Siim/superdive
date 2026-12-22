import AppKit
import Observation
import Sparkle

/// Keeps Superdive up to date with Sparkle: a daily look at the signed feed on GitHub, a download in the background, and
/// an install that waits for a quiet moment (`UpdateClock`) instead of interrupting.
@MainActor
@Observable
final class Updater: NSObject {
    /// The version that is downloaded, checked and waiting for a quiet moment.
    private(set) var ready: String?
    /// A version found by the daily look while automatic installs are off. The menu says so; no window pops up.
    private(set) var available: String?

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
    /// Called just before Superdive closes for the update.
    @ObservationIgnored private let willRelaunch: @MainActor (_ version: String) -> Void
    @ObservationIgnored private var install: (() -> Void)?
    @ObservationIgnored private var asked = false
    @ObservationIgnored private var watching: Task<Void, Never>?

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
        guard let install, let ready, clock.mayInstall(moment(), now: .now, asked: asked) else { return }
        willRelaunch(ready)
        // May be called again, should something cancel the quit.
        install()
    }

    fileprivate func found(_ version: String?) {
        if available != version { available = version }
    }

    fileprivate var isBusy: Bool { moment().isBusy }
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
        guard owner.isBusy else {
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
