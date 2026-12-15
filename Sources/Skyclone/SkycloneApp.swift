import SwiftUI
import SkycloneCore
import SkycloneMac

@main
struct SkycloneApp: App {
    var body: some Scene {
        MenuBarExtra("Skyclone", systemImage: "cursorarrow.rays") {
            Button("Quit Skyclone") { NSApplication.shared.terminate(nil) }
                .keyboardShortcut("q")
        }
    }
}
