import PipiStorage
import SwiftUI

/// Pipi iOS 客户端主入口（iOS 26.0+，2 层扁平工作台导航）。
@main
struct PipiApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @State private var appStore = AppStore()
    @State private var wasInBackground = false

    var body: some Scene {
        WindowGroup {
            HomeView()
                .environment(appStore)
                .preferredColorScheme(resolvedColorScheme)
                .task {
                    await appStore.bootstrap()
                }
                .onChange(of: scenePhase) { _, phase in
                    if phase == .background {
                        wasInBackground = true
                        appStore.flushDrafts()
                    }
                    if phase == .active, wasInBackground {
                        wasInBackground = false
                        Task { await appStore.reconnectOnForeground() }
                    }
                }
                .onOpenURL { url in
                    appStore.handleIncomingURL(url)
                }
        }
    }

    private var resolvedColorScheme: ColorScheme? {
        switch appStore.preferences.appearance {
        case .system:
            return nil
        case .light:
            return .light
        case .dark:
            return .dark
        }
    }
}
