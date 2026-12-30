import SwiftUI

/// Where you are in the app. It belongs to no Mac: showing another one keeps the tab, and nothing of the last one's.
@MainActor @Observable final class Navigation {
    enum Tab: Hashable, CaseIterable {
        case sessions, routines, memory, settings
        var title: String {
            switch self { case .sessions: "Sessions"; case .routines: "Routines"; case .memory: "Memory"; case .settings: "Settings" }
        }
        var symbol: String {
            switch self {
            case .sessions: "bubble.left.and.bubble.right"
            case .routines: "clock.arrow.circlepath"
            case .memory: "brain"
            case .settings: "gearshape"
            }
        }
    }
    enum Setting: Hashable { case macs, notifications, app }
    var tab = Tab.sessions
    var settings: [Setting] = []

    func open(_ setting: Setting) { (settings, tab) = ([setting], .settings) }

    /// The call to close sheets and covers (`makesWay`).
    fileprivate(set) var closing = 0

    /// Something lies over the app: a sheet, a cover, an alert, a picker. Asked of the system, so it is never out of step.
    private var isCovered: Bool {
        UIApplication.shared.connectedScenes.contains { ($0 as? UIWindowScene)?.windows.contains { $0.rootViewController?.presentedViewController != nil } == true }
    }

    /// Closes what lies over the app, so what comes next is seen: a session from a tapped notification, or a question.
    func closeSheets() { if isCovered { closing += 1 } }

    /// Returns once nothing lies over the app any more. iOS shows one thing at a time, and drops what comes second.
    func uncovered() async {
        while isCovered, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(150)) }
    }
}

extension View {
    /// On what a sheet or cover shows: it closes when something else has to be seen.
    func makesWay() -> some View { modifier(MakesWay()) }
}

private struct MakesWay: ViewModifier {
    @Environment(Navigation.self) private var navigation: Navigation?
    @Environment(\.dismiss) private var dismiss
    func body(content: Content) -> some View {
        content
            .onChange(of: navigation?.closing) { dismiss() }
    }
}

/// How a screen is shown. The same screens work as a sheet with its own Done, as a tab, and pushed inside Settings.
enum Place { case sheet, tab, pushed }
private struct PlaceKey: EnvironmentKey { static let defaultValue = Place.sheet }
extension EnvironmentValues {
    var place: Place { get { self[PlaceKey.self] } set { self[PlaceKey.self] = newValue } }
}

/// A screen's own navigation stack, unless it is already in one.
struct ScreenStack<Content: View>: View {
    @Environment(\.place) private var place
    @ViewBuilder let content: Content
    var body: some View { if place == .pushed { content } else { NavigationStack { content } } }
}

/// The Settings tab: the app's own screens, and this Mac's pairing.
struct SettingsView: View {
    let macs: Macs
    let mac: PairedMac
    let push: Push
    let remove: (PairedMac) -> Void
    let disconnect: () -> Void
    @Bindable var navigation: Navigation
    @Environment(Reach.self) private var reach

    var body: some View {
        NavigationStack(path: $navigation.settings) {
            List {
                Section {
                    row("Macs", mac.symbol, .macs, detail: "\(mac.name) · \(reach.label(mac, shown: true))")
                    row("Notifications", "bell", .notifications)
                    row("Farside App", "arrow.down.app", .app, detail: "Connect from Anywhere, signing and updates")
                }
                Section {
                    Button("Disconnect from \(mac.name)", systemImage: "xmark.circle", role: .destructive, action: disconnect).foregroundStyle(.red)
                } footer: { Text("You will need to pair again to see its sessions here. Your other Macs stay paired.") }
            }
            .navigationTitle("Settings").navigationBarTitleDisplayMode(.inline)
            .toolbar { SidebarButton() }
            .navigationDestination(for: Navigation.Setting.self) { setting in
                Group {
                    switch setting {
                    case .macs: MacsView(macs: macs, remove: remove)
                    case .notifications: NotificationsView(push: push)
                    case .app: AppUpdates(api: mac.api)
                    }
                }.environment(\.place, .pushed)
            }
        }
    }

    private func row(_ title: String, _ symbol: String, _ to: Navigation.Setting, detail: String? = nil) -> some View {
        NavigationLink(value: to) {
            HStack(spacing: 12) {
                Image(systemName: symbol).foregroundStyle(.secondary).frame(width: 28)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).foregroundStyle(Color.ink)
                    if let detail { Text(detail).font(.caption).foregroundStyle(.secondary) }
                }
            }
        }
    }
}
