import SwiftUI

/// Primary tabs of the Superdive Car iPhone companion interface.
enum CarAppTab: Hashable {
    case drive
    case t3Code
    case mac
    case settings
}

/// Root 4-tab iPhone companion interface hosted by `PhoneSceneDelegate`.
struct RootTabView: View {
    let controller: CarAppController
    @State private var selectedTab: CarAppTab = .drive

    init(controller: CarAppController = .shared) {
        self.controller = controller
    }

    var body: some View {
        TabView(selection: $selectedTab) {
            DriveDashboardView(
                controller: controller,
                onOpenThreads: { selectedTab = .t3Code },
                onOpenMac: { selectedTab = .mac }
            )
            .tabItem {
                Label("Drive", systemImage: "car.fill")
            }
            .tag(CarAppTab.drive)

            T3ThreadsView(
                controller: controller,
                onOpenSettings: { selectedTab = .settings }
            )
            .tabItem {
                Label("T3 Code", systemImage: "terminal.fill")
            }
            .tag(CarAppTab.t3Code)

            MacRemoteView(
                controller: controller,
                onOpenSettings: { selectedTab = .settings }
            )
            .tabItem {
                Label("Mac", systemImage: "desktopcomputer")
            }
            .badge(controller.macStatus?.pendingReview != nil ? "!" : nil)
            .tag(CarAppTab.mac)

            CarSettingsView(controller: controller)
                .tabItem {
                    Label("Settings", systemImage: "gearshape.fill")
                }
                .tag(CarAppTab.settings)
        }
        .onOpenURL { url in
            Task { @MainActor in
                await controller.handleDeepLink(url)
            }
        }
        .task {
            await controller.refreshAll()
        }
    }
}
