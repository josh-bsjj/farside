import SwiftUI
import UserNotifications

/// The system's side of alerts. Apple's token comes through the app delegate, and only there.
final class PushDelegate: NSObject, UIApplicationDelegate {
    @MainActor static var push: Push?
    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken token: Data) {
        Self.push?.got(token.map { String(format: "%02x", $0) }.joined())
    }
    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        Self.push?.failed(error.localizedDescription)
    }
}

extension Push.Ways {
    @MainActor static var system: Self {
        .init(environment: SignedPush.environment, topic: Bundle.main.bundleIdentifier ?? "",
              register: { UIApplication.shared.registerForRemoteNotifications() }, unregister: { UIApplication.shared.unregisterForRemoteNotifications() })
    }
}

extension Push {
    /// You can change it in Settings at any time, so it is read again each time you come back.
    func readAccess() async {
        access = switch await UNUserNotificationCenter.current().notificationSettings().authorizationStatus {
        case .notDetermined: .notAsked
        case .denied: .denied
        default: .allowed
        }
    }
    /// Asked when you turn alerts on, not before.
    func askAccess() async -> Bool {
        await readAccess()
        if access == .notAsked {
            _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .badge, .sound])
            await readAccess()
        }
        return access == .allowed
    }
}

/// Settings > Notifications: this device's permission, then each Mac with its own switches.
struct NotificationsView: View {
    let push: Push
    @Environment(\.dismiss) private var dismiss
    @Environment(\.place) private var place
    @Environment(\.openURL) private var openURL

    var body: some View {
        ScreenStack {
            List {
                Section {
                    if !push.isAvailable {
                        Text("This build of Farside can’t receive alerts from your Macs. It needs an Apple Developer membership and a build made for it: see “Alerts” in the README. Farside still tells you about sessions while iOS keeps it running.")
                            .font(.subheadline).foregroundStyle(.secondary)
                    } else {
                        LabeledContent("Allowed on this device", value: access)
                        if push.access == .denied {
                            Button("Open Settings") { if let url = URL(string: UIApplication.openNotificationSettingsURLString) { openURL(url) } }.foregroundStyle(Color.ink)
                        }
                        if let refused = push.refused { Text("Apple didn’t register this device: \(refused)").font(.footnote).foregroundStyle(.secondary) }
                    }
                } footer: {
                    if push.isAvailable {
                        Text("Your Mac sends alerts straight to Apple. They say only that something needs you or is done, never a title or text. The Mac must be awake and online. Focus, your settings and Apple can delay or hold back an alert, so don’t rely on it. You approve and answer on the Mac.")
                    }
                }
                if push.isAvailable { ForEach(push.macs.all) { MacAlerts(push: push, mac: $0) } }
            }
            .refreshable { await load() }
            .navigationTitle("Notifications").navigationBarTitleDisplayMode(.inline)
            .toolbar { if place == .sheet { Button("Done") { dismiss() } } }
        }
        .tint(Color.ink)
        .task { await load() }
    }

    private var access: String {
        switch push.access {
        case .allowed: "Yes"
        case .denied: "No"
        case .notAsked: "Not asked yet"
        case .unknown: "…"
        }
    }

    private func load() async {
        await push.readAccess()
        guard push.isAvailable else { return }
        push.start()
        // Each Mac on its own: one that is away doesn't hold up the others.
        await withTaskGroup(of: Void.self) { group in for mac in push.macs.all { group.addTask { await push.look(mac) } } }
    }
}

private struct MacAlerts: View {
    let push: Push
    let mac: PairedMac

    private var usable: Bool { switch push.state(mac) { case .oldHelper, .notSetUp, .otherBuild: false; default: true } }
    private var words: String {
        switch push.state(mac) {
        case .off: "Off"
        case .on(let date): "On. \(mac.name) confirmed this \(date.formatted(.relative(presentation: .named)))."
        case .waiting(on: true): push.token == nil && push.access == .allowed ? "Waiting for Apple to register this device." : "Not on yet: \(mac.name) doesn’t know. Farside tells it when it can be reached."
        case .waiting(on: false): "Off here, but \(mac.name) doesn’t know yet and may still send alerts. Farside tells it when it can be reached."
        case .oldHelper: "Update Farside on \(mac.name) to get alerts from it."
        case .notSetUp: "Run Notifications.command on \(mac.name) first. It needs a key from your Apple Developer account."
        case .otherBuild: "\(mac.name) is set up for another build of Farside. Run Notifications.command there."
        case .trouble("key"): "Apple refuses the key on \(mac.name). Run Notifications.command there."
        case .trouble("schema"): "This version of Aside on \(mac.name) keeps its sessions differently, so Farside sends nothing rather than guess. Update Farside there."
        case .trouble("account"): "Aside on \(mac.name) is signed in to another account. Pair again to get its alerts."
        case .trouble("aside"): "Farside can’t ask Aside on \(mac.name) which account it uses. Open Aside there."
        case .trouble: "The alerts on \(mac.name) stopped. Run Update.command there."
        }
    }

    var body: some View {
        Section {
            Toggle("Alerts", isOn: Binding(get: { mac.push?.on == true }, set: { on in
                Task { if !on { push.turn(mac.id, on: false) } else if await push.askAccess() { push.turn(mac.id, on: true) } }
            })).disabled(!usable && mac.push?.on != true)
            if mac.push?.on == true {
                ForEach(PushEvent.allCases, id: \.self) { event in
                    Toggle(event.label, isOn: Binding(get: { mac.push?.events[event.rawValue] ?? event.isOnAtFirst }, set: { push.want(mac.id, event, $0) }))
                }
                if case .on = push.state(mac) { Button("Send a Test Alert") { Task { await push.test(mac) } }.foregroundStyle(Color.ink) }
            }
        } header: { Text(mac.name) } footer: {
            VStack(alignment: .leading, spacing: 4) {
                Text(words)
                if let last = push.info[mac.id]?.last { Text(test(last)) }
                if let problem = push.problem[mac.id], usable { Text(problem) }
            }
        }
        .tint(.signal)
    }

    private func test(_ last: PushInfo.Last) -> String {
        let at = Date(timeIntervalSince1970: last.at / 1000).formatted(.relative(presentation: .named))
        switch last.status {
        case "accepted": return "Apple took the test \(at). That doesn’t mean it arrived: look for it on this device."
        case "refused": return "Apple refused the test \(at)."
        default: return "The test \(at) couldn’t be sent."
        }
    }
}
