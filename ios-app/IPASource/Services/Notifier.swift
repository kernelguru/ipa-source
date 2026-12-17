import Foundation
import UserNotifications
import BackgroundTasks

enum Prefs {
    static let notifyEnabledKey = "notifyEnabled"
    static let notifyLeadKey = "notifyLeadHours"

    static var notifyEnabled: Bool {
        UserDefaults.standard.object(forKey: notifyEnabledKey) as? Bool ?? true
    }
    static var notifyLeadHours: Int {
        let v = UserDefaults.standard.integer(forKey: notifyLeadKey)
        return v > 0 ? v : 24
    }
}

/// Lokale Mitteilungen vor dem Ablauf von Apple-ID-Apps – ganz ohne Push-Server.
enum Notifier {
    private static let prefix = "expiry-"
    private static let failPrefix = "failed-"

    static func requestPermission() async -> Bool {
        (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])) ?? false
    }

    static func removeAll() {
        let c = UNUserNotificationCenter.current()
        c.getPendingNotificationRequests { reqs in
            c.removePendingNotificationRequests(withIdentifiers: reqs.map(\.identifier).filter { $0.hasPrefix(prefix) })
        }
    }

    /// Plant pro App zwei Erinnerungen: `leadHours` vorher und 3 Stunden vorher.
    static func reschedule(_ sideloads: [Sideload], enabled: Bool, leadHours: Int) async {
        let c = UNUserNotificationCenter.current()
        let pending = await c.pendingNotificationRequests()
        c.removePendingNotificationRequests(withIdentifiers: pending.map(\.identifier).filter { $0.hasPrefix(prefix) })
        guard enabled else { return }
        let settings = await c.notificationSettings()
        guard settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional else { return }

        let now = Date()
        for s in sideloads {
            guard let exp = s.expiry, exp > now else { continue }
            let device = (s.device?.isEmpty == false ? s.device! : "deinem Gerät")
            for hours in Set([leadHours, 3]).sorted(by: >) {
                let at = exp.addingTimeInterval(-Double(hours) * 3600)
                guard at > now.addingTimeInterval(60) else { continue }
                let content = UNMutableNotificationContent()
                content.title = "\(s.title) läuft bald ab"
                content.body = s.via == "safari"
                    ? "Auf \(device) noch \(hours) Std. gültig. Zum Erneuern in ipa-source neu signieren und per Safari installieren."
                    : (s.auto_refresh
                        ? "Auf \(device) noch \(hours) Std. gültig. Die automatische Erneuerung hat noch nicht geklappt – iPhone entsperren und im WLAN lassen oder in der App „Jetzt erneuern“."
                        : "Auf \(device) noch \(hours) Std. gültig. In der App „Jetzt erneuern“ tippen.")
                content.sound = .default
                content.threadIdentifier = "expiry"
                content.userInfo = ["sideload": s.id]
                let comps = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute], from: at)
                let trigger = UNCalendarNotificationTrigger(dateMatching: comps, repeats: false)
                let req = UNNotificationRequest(identifier: "\(prefix)\(s.id)-\(hours)", content: content, trigger: trigger)
                try? await c.add(req)
            }
        }
    }

    /// Sofort-Mitteilung, wenn eine Erneuerung fehlgeschlagen ist (je Ablaufdatum nur einmal).
    static func reportFailures(_ sideloads: [Sideload]) async {
        guard Prefs.notifyEnabled else { return }
        let defaults = UserDefaults.standard
        var seen = Set(defaults.stringArray(forKey: "reportedFailures") ?? [])
        let c = UNUserNotificationCenter.current()
        for s in sideloads {
            guard let err = s.last_error, !err.isEmpty, let exp = s.expiry,
                  exp.timeIntervalSinceNow < 48 * 3600 else { continue }
            let key = "\(s.id)-\(s.expires_at ?? "")"
            guard !seen.contains(key) else { continue }
            seen.insert(key)
            let content = UNMutableNotificationContent()
            content.title = "Erneuerung von \(s.title) fehlgeschlagen"
            content.body = err
            content.sound = .default
            try? await c.add(UNNotificationRequest(identifier: "\(failPrefix)\(key)", content: content, trigger: nil))
        }
        defaults.set(Array(seen.suffix(200)), forKey: "reportedFailures")
    }
}

/// Hintergrund-Aktualisierung: holt den Stand vom Server, plant Mitteilungen neu.
enum BackgroundRefresh {
    static let identifier = "com.kernelguru.ipasource.refresh"

    static func schedule() {
        let req = BGAppRefreshTaskRequest(identifier: identifier)
        req.earliestBeginDate = Date().addingTimeInterval(4 * 3600)
        try? BGTaskScheduler.shared.submit(req)
    }

    static func run() async {
        schedule()
        guard let api = APIClient.shared(), let s = try? await api.appleStatus() else { return }
        await Notifier.reschedule(s.sideloads, enabled: Prefs.notifyEnabled, leadHours: Prefs.notifyLeadHours)
        await Notifier.reportFailures(s.sideloads)
    }
}
