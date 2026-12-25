import PipiStorage
import SwiftUI

/// Pipi iOS 客户端主入口（iOS 26.0+，2 层扁平工作台导航）。
@main
struct PipiApp: App {
    @UIApplicationDelegateAdaptor(PipiAppDelegate.self) private var appDelegate
    @Environment(\.scenePhase) private var scenePhase
    @State private var appStore = AppStore()
    @State private var wasInBackground = false

    init() {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--ui-demo-workspace")
            || ProcessInfo.processInfo.arguments.contains("--ui-demo-review")
            || ProcessInfo.processInfo.arguments.contains("--ui-demo-diff-review") {
            let demoStore = AppStore.preview(withSampleHosts: true, singleHost: false)
            demoStore.apnsState = .registered(hostCount: 2, syncedAt: Date())
            _appStore = State(initialValue: demoStore)
        }
        #endif
    }

    var body: some Scene {
        WindowGroup {
            rootContent
                .environment(appStore)
                .preferredColorScheme(resolvedColorScheme)
                .task {
                    #if DEBUG
                    let isDemo = ProcessInfo.processInfo.arguments.contains("--ui-demo-workspace")
                        || ProcessInfo.processInfo.arguments.contains("--ui-demo-review")
                        || ProcessInfo.processInfo.arguments.contains("--ui-demo-diff-review")
                    if !isDemo {
                        await appStore.bootstrap()
                    }
                    #else
                    await appStore.bootstrap()
                    #endif
                }
                .onChange(of: scenePhase) { _, phase in
                    if phase == .inactive || phase == .background {
                        Task { await appStore.flushDrafts() }
                    }
                    if phase == .background { wasInBackground = true }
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

    @ViewBuilder
    private var rootContent: some View {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--ui-demo-review") {
            NavigationStack {
                PlanReviewView(previewViewModel: PlanReviewViewModel.previewSample())
            }
        } else if ProcessInfo.processInfo.arguments.contains("--ui-demo-diff-review") {
            NavigationStack {
                DiffReviewView(previewViewModel: DiffReviewViewModel.previewSample())
            }
        } else {
            HomeView()
        }
        #else
        HomeView()
        #endif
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
