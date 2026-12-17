import SwiftUI
import UserNotifications

@main
struct IPASourceApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var model = AppModel()
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(model)
                .onOpenURL { model.handleOpen($0) }
        }
        .onChange(of: phase) { _, new in
            if new == .active { Task { await model.reload() } }
            if new == .background { BackgroundRefresh.schedule() }
        }
        .backgroundTask(.appRefresh(BackgroundRefresh.identifier)) {
            await BackgroundRefresh.run()
        }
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
    @State private var tab: Tab = .overview

    enum Tab { case overview, library, appleid, devices, settings }

    var body: some View {
        TabView(selection: $tab) {
            OverviewView(tab: $tab)
                .tabItem { Label("Übersicht", systemImage: "gauge.with.dots.needle.67percent") }
                .tag(Tab.overview)
            LibraryView()
                .tabItem { Label("Bibliothek", systemImage: "square.stack.3d.up") }
                .tag(Tab.library)
            SideloadsView()
                .tabItem { Label("Apple-ID", systemImage: "person.badge.clock") }
                .tag(Tab.appleid)
            DevicesView()
                .tabItem { Label("Geräte", systemImage: "iphone.and.arrow.forward") }
                .tag(Tab.devices)
            SettingsView()
                .tabItem { Label("Mehr", systemImage: "ellipsis.circle") }
                .tag(Tab.settings)
        }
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
