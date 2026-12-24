import SwiftUI
import UserNotifications

@main
struct IPASourceApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var model = AppModel()
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            root
                .environmentObject(model)
                .onOpenURL { model.handleOpen($0) }
        }
        .onChange(of: phase) { _, new in
            if new == .active {
                Task {
                    await model.reload()
                    // bei laufendem VPN kostet der Abgleich der installierten Apps nichts
                    if VPN.shared.isOn, DeviceStore.shared.pairing != nil, let api = model.api {
                        await InstalledStore.shared.refresh(api: api)
                    }
                }
            }
            if new == .background { BackgroundRefresh.schedule() }
        }
        .backgroundTask(.appRefresh(BackgroundRefresh.identifier)) {
            await BackgroundRefresh.run()
        }
    }
}

extension IPASourceApp {
    @ViewBuilder private var root: some View {
        #if DEBUG
        if let s = Demo.screen { DemoScreen(name: s) } else { RootView() }
        #else
        RootView()
        #endif
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        return true
    }

    // Mitteilungen auch zeigen, wenn die App offen ist
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async
        -> UNNotificationPresentationOptions { [.banner, .sound] }
}

struct RootView: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject private var installed = InstalledStore.shared
    #if DEBUG
    @State private var tab = Demo.value("demoTab").flatMap(Tab.init(rawValue:)) ?? .overview
    #else
    @State private var tab = Tab.overview
    #endif

    enum Tab: String { case overview, library, installed, devices, more }

    var body: some View {
        TabView(selection: $tab) {
            SwiftUI.Tab("Übersicht", systemImage: "gauge.with.dots.needle.67percent", value: Tab.overview) { OverviewView(tab: $tab) }
            SwiftUI.Tab("Bibliothek", systemImage: "square.stack.3d.up", value: Tab.library) { LibraryView() }
            SwiftUI.Tab("Installiert", systemImage: "arrow.down.app", value: Tab.installed) { InstalledView() }
                .badge(installed.updates.count)
            SwiftUI.Tab("Geräte", systemImage: "iphone.and.arrow.forward", value: Tab.devices) { DevicesView() }
            SwiftUI.Tab("Mehr", systemImage: "ellipsis", value: Tab.more) { SettingsView() }
        }
        .tabBarMinimizeBehavior(.onScrollDown)
        .sheet(isPresented: Binding(get: { model.needsLogin }, set: { model.needsLogin = $0 })) {
            LoginView().interactiveDismissDisabled(!model.isConfigured)
        }
        .sheet(item: Binding(get: { model.pendingUpload.map(UploadItem.init) },
                             set: { model.pendingUpload = $0?.url })) { item in
            UploadSheet(file: item.url)
        }
    }
}

struct UploadItem: Identifiable {
    let url: URL
    var id: String { url.path }
}
