#if DEBUG
import SwiftUI

/// Startargumente für Bildschirmfotos im Simulator (Workflow „iOS preview“). Nicht in der Release-App.
enum Demo {
    static func value(_ k: String) -> String? { UserDefaults.standard.string(forKey: k) }
    static var screen: String? { value("demoScreen") }

    @MainActor static func prepare() {
        try? DeviceStore.shared.setPairing(.init(udid: "00008150-000A1B2C3D4E5F60", name: "Marcs iPhone", model: "iPhone18,3", ios: "27.0.1",
                                                 identifier: "ipa-source", hostName: "ipa-source", rpPort: 49152, created: Date(),
                                                 uploadedPairingID: 1), data: Data("demo".utf8))
        if let d = value("demoInstalled").flatMap({ Data(base64Encoded: $0) }) { InstalledStore.shared.demo(d) }
    }
}

struct DemoScreen: View {
    let name: String
    @EnvironmentObject private var model: AppModel
    @State private var options = SignOptions(["game_mode": .bool(true), "filepicker": .bool(true), "tweaks": .ids([1])])

    var body: some View {
        if let app = model.apps.first, let build = app.latest, model.signInfo != nil {
            switch name {
            case "install": InstallSheet(app: app, build: build)
            case "options": NavigationStack { SignOptionsView(options: $options, bundleID: .constant(""), icon: .constant(nil), app: app, build: build, allowIcon: true) }
            case "app": NavigationStack { AppDetailView(appID: app.id, initial: app) }
            case "ondevice": NavigationStack { OnDeviceView() }
            case "sources": NavigationStack { SourcesView() }
            case "job": JobSheet(handle: .init(id: "demo", kind: .apple, title: "Netzvogel"))
            default: LoginView()
            }
        } else { ProgressView().task { await model.reload() } }
    }
}

extension InstalledStore {
    func demo(_ d: Data) {
        guard let l = try? JSONSerialization.jsonObject(with: d) as? [[String: Any]] else { return }
        preload(l)
    }
}
#endif
