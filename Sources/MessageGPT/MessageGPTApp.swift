import SwiftUI

@main
struct rcGPTApp: App {
    var body: some Scene {
        WindowGroup {
            SettingsView()
                .frame(minWidth: 760, minHeight: 640)
                .containerBackground(.ultraThinMaterial, for: .window)
        }
        .defaultSize(width: 900, height: 740)
    }
}
