import PipiStorage
import SwiftUI

/// Pipi iOS 客户端主入口（iOS 26.0+，2 层扁平工作台导航）。
@main
struct PipiApp: App {
    @State private var appStore = AppStore()

    var body: some Scene {
        WindowGroup {
            HomeView()
                .environment(appStore)
                .preferredColorScheme(resolvedColorScheme)
                .task {
                    await appStore.bootstrap()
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
