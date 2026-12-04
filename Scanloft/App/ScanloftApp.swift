import SwiftUI

@main
struct ScanloftApp: App {
    @StateObject private var store = CaptureStore()
    @StateObject private var webShare = WebShareController()
    @StateObject private var claude = ClaudeAccess()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            LibraryView()
                .environmentObject(store)
                .environmentObject(webShare)
                .environmentObject(claude)
                .preferredColorScheme(.dark)
                .tint(Theme.accent)
        }
        .onChange(of: scenePhase) { _, phase in
            // iOS suspends the listener in the background, so stop cleanly instead of
            // leaving a link on screen that no longer works.
            if phase == .background { webShare.stop() }
        }
    }
}

enum Theme {
    static let accent = Color(red: 1.0, green: 0.48, blue: 0.27)
    static let surface = Color(red: 0.11, green: 0.115, blue: 0.13)
    static let background = Color(red: 0.05, green: 0.052, blue: 0.06)
}
