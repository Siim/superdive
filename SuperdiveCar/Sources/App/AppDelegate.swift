import AppIntents
import CarPlay
import SwiftUI
import UIKit

/// Application delegate orchestrating dual-scene iPhone + CarPlay sessions reliably on both
/// Simulator and physical CarPlay head units.
@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        SuperdiveShortcuts.updateAppShortcutParameters()
        return true
    }

    func application(
        _ application: UIApplication,
        configurationForConnecting connectingSceneSession: UISceneSession,
        options: UIScene.ConnectionOptions
    ) -> UISceneConfiguration {
        if connectingSceneSession.role == .carTemplateApplication {
            let configuration = UISceneConfiguration(
                name: "CarPlay Configuration",
                sessionRole: connectingSceneSession.role
            )
            configuration.sceneClass = CPTemplateApplicationScene.self
            configuration.delegateClass = CarPlaySceneDelegate.self
            return configuration
        }

        let configuration = UISceneConfiguration(
            name: "Default Configuration",
            sessionRole: connectingSceneSession.role
        )
        configuration.delegateClass = PhoneSceneDelegate.self
        return configuration
    }
}

/// iPhone companion window scene hosting `RootTabView` and forwarding pairing deep links
/// (`superdive://pair?...` and `t3code://pair?...`) into `CarAppController.shared`.
@MainActor
final class PhoneSceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?

    func scene(
        _ scene: UIScene,
        willConnectTo session: UISceneSession,
        options connectionOptions: UIScene.ConnectionOptions
    ) {
        guard let windowScene = scene as? UIWindowScene else { return }

        let rootView = RootTabView(controller: CarAppController.shared)
        let hostingController = UIHostingController(rootView: rootView)

        let window = UIWindow(windowScene: windowScene)
        window.rootViewController = hostingController
        window.makeKeyAndVisible()
        self.window = window

        handleURLContexts(connectionOptions.urlContexts)
    }

    func scene(_ scene: UIScene, openURLContexts URLContexts: Set<UIOpenURLContext>) {
        handleURLContexts(URLContexts)
    }

    func sceneDidBecomeActive(_ scene: UIScene) {
        Task { @MainActor in
            await CarAppController.shared.refreshAll()
        }
    }

    private func handleURLContexts(_ contexts: Set<UIOpenURLContext>) {
        for context in contexts {
            let url = context.url
            Task { @MainActor in
                await CarAppController.shared.handleDeepLink(url)
            }
        }
    }
}
