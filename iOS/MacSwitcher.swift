import SwiftUI

extension PairedMac {
    var symbol: String {
        let name = name.lowercased()
        if name.contains("mini") { return "macmini" }
        if name.contains("studio") { return "macstudio" }
        if name.contains("imac") { return "desktopcomputer" }
        if name.contains("mac pro") { return "macpro.gen3" }
        return "macbook"
    }
}

/// The Mac's name where it matters which one it is. nil with a single Mac: then "your Mac" says it.
private struct MacNameKey: EnvironmentKey { static let defaultValue: String? = nil }
extension EnvironmentValues {
    var macName: String? { get { self[MacNameKey.self] } set { self[MacNameKey.self] = newValue } }
}

extension Reach {
    /// The status in words. Another Mac's Connect from Anywhere isn't tried until you show it, so say that.
    func label(_ mac: PairedMac, shown: Bool) -> String {
        let status = status[mac.id] ?? .unknown
        if status == .unreachable, !shown, Remote.isOn(mac.id), mac.routes?.anywhere != false { return "Not reachable directly" }
        // Another Mac is asked only now and then: an old answer is no status.
        if status.isConnected, !shown, !isFresh(mac.id), let last = lastContact(mac.id) { return "Answered \(last.formatted(.relative(presentation: .named)))" }
        return status.label
    }
}

/// Next to the title of Sessions, with two or more Macs: whose sessions these are, how that Mac is reached, and the way to the others.
struct MacSwitcher: View {
    let macs: Macs
    let mac: PairedMac
    let manage: () -> Void
    @Environment(Reach.self) private var reach

    var body: some View {
        let status = reach.status[mac.id] ?? .unknown
        Menu {
            ForEach(macs.all) { one in
                Toggle(isOn: Binding(get: { one.id == mac.id }, set: { _ in macs.select(one.id) })) {
                    Label(one.name, systemImage: one.symbol)
                    Text(reach.label(one, shown: one.id == mac.id))
                }
            }
            Divider()
            Button("Check Again", systemImage: "arrow.clockwise") { for one in macs.all { reach.check(one.api) } }
            Button("Manage Macs", systemImage: "slider.horizontal.3", action: manage)
        } label: {
            // One text: the bar keeps only the icon of a label made of several views, and the name is the point. It also ignores a
            // width, so a long name is cut here. A Mac that doesn't answer shows here too, not only in the menu.
            let away = !status.isConnected && status != .unknown && status != .checking
            Text("\(Image(systemName: away ? "exclamationmark.triangle" : mac.symbol)) \(mac.name.count > 18 ? mac.name.prefix(17).trimmingCharacters(in: .whitespaces) + "…" : mac.name) \(Image(systemName: "chevron.down"))")
                .font(.subheadline.weight(.semibold))
        }
        .accessibilityLabel("Mac").accessibilityValue("\(mac.name), \(status.label)").accessibilityHint("Shows another Mac’s sessions")
    }
}

/// Every paired Mac: show, connection, rename, remove, add.
struct MacsView: View {
    let macs: Macs
    let remove: (PairedMac) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(Reach.self) private var reach
    @State private var adding = false
    @State private var open: String?
    @Environment(\.place) private var place

    var body: some View {
        ScreenStack {
            List {
                Section {
                    ForEach(macs.all) { mac in
                        HStack(spacing: 12) {
                            Button { if place == .sheet { dismiss() }; macs.select(mac.id) } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: mac.symbol).foregroundStyle(.secondary).frame(width: 28)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(mac.name).foregroundStyle(Color.ink)
                                        Text(reach.label(mac, shown: mac.id == macs.selected)).font(.caption).foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    if mac.id == macs.selected { Image(systemName: "checkmark").fontWeight(.semibold).foregroundStyle(Color.activity) }
                                }.contentShape(Rectangle())
                            }
                            .accessibilityAddTraits(mac.id == macs.selected ? .isSelected : [])
                            Button { open = mac.id } label: { Image(systemName: "info.circle").frame(width: 36, height: 44).contentShape(Rectangle()) }
                                .foregroundStyle(.secondary).accessibilityLabel("Connection and name of \(mac.name)")
                        }.buttonStyle(.plain)
                    }
                } footer: {
                    Text("Each Mac has its own Aside sessions, and its own pairing and Connect from Anywhere.")
                }
                Section { Button("Add a Mac", systemImage: "plus") { adding = true }.foregroundStyle(Color.ink) }
            }
            .refreshable { for mac in macs.all { reach.check(mac.api) } }
            .navigationTitle("Macs").navigationBarTitleDisplayMode(.inline)
            .navigationDestination(item: $open) { id in
                if let mac = macs.all.first(where: { $0.id == id }) {
                    MacDetail(macs: macs, mac: mac) {
                        open = nil
                        if place == .sheet, mac.id == macs.selected { dismiss() } // it takes this sheet with it
                        remove(mac)
                    }
                }
            }
            .toolbar { if place == .sheet { Button("Done") { dismiss() } } }
        }
        .tint(Color.ink)
        .task { for mac in macs.all { reach.check(mac.api, quietly: true) } }
        .fullScreenCover(isPresented: $adding) {
            Welcome { try macs.add($0) } sample: { try? macs.add($0, keep: false) } cancel: { adding = false }.makesWay()
        }
    }
}

/// One Mac: how it is reached, which ways you allow, its name.
struct MacDetail: View {
    let macs: Macs
    let mac: PairedMac
    let remove: () -> Void
    @Environment(Reach.self) private var reach
    @State private var naming = false
    @State private var name = ""
    @State private var removing = false

    private var status: MacStatus { reach.status[mac.id] ?? .unknown }
    private func rule<T>(_ key: WritableKeyPath<RouteRules, T>) -> Binding<T> {
        Binding(get: { (mac.routes ?? RouteRules())[keyPath: key] }, set: {
            var rules = mac.routes ?? RouteRules()
            rules[keyPath: key] = $0
            macs.allow(mac.id, rules)
            reach.check(mac.api)
        })
    }

    var body: some View {
        List {
            Section {
                LabeledContent("Status") {
                    HStack(spacing: 8) {
                        if status == .checking { ProgressView().controlSize(.small) }
                        Text(reach.label(mac, shown: mac.id == macs.selected))
                    }
                }
                if !status.isConnected || !reach.isFresh(mac.id), let last = reach.lastContact(mac.id) {
                    LabeledContent("Last contact", value: last.formatted(.relative(presentation: .named)))
                }
                Button("Try Again", systemImage: "arrow.clockwise") { reach.check(mac.api) }.foregroundStyle(Color.ink).disabled(status == .checking)
            } header: { Text("Connection") } footer: { if let explained { Text(explained) } }
            Section {
                Toggle("Local network", isOn: rule(\.local))
                Toggle("Tailscale or another VPN", isOn: rule(\.vpn))
                Toggle("Connect from Anywhere", isOn: rule(\.anywhere))
                Picker("Try first", selection: rule(\.first)) {
                    Text("Automatic").tag(nil as RouteRules.Way?)
                    Text("Local network").tag(RouteRules.Way?.some(.local))
                    Text("VPN").tag(RouteRules.Way?.some(.vpn))
                    Text("Connect from Anywhere").tag(RouteRules.Way?.some(.anywhere))
                }
            } header: { Text("Ways to this Mac") } footer: {
                Text(Remote.isOn(mac.id) ? "For this Mac only. When you shut out the local network or VPNs, nothing of yours is sent over a connection it can’t tell, except one check, inside the pinned, encrypted connection, that the Mac answers."
                     : "For this Mac only. Connect from Anywhere is off: turn it on under Settings → Farside App. When you shut out the local network or VPNs, nothing of yours is sent over a connection it can’t tell, except one check, inside the pinned, encrypted connection, that the Mac answers.")
            }
            .tint(.signal)
            Section {
                Button("Rename", systemImage: "pencil") { name = mac.name; naming = true }.foregroundStyle(Color.ink)
                Button("Remove", systemImage: "trash", role: .destructive) { removing = true }
            }
        }
        .navigationTitle(mac.name).navigationBarTitleDisplayMode(.inline)
        .alert("Rename Mac", isPresented: $naming) {
            TextField("Name", text: $name)
            Button("Save") { macs.rename(mac.id, name) }
            Button("Cancel", role: .cancel) {}
        }
        .alert("Remove \(mac.name)?", isPresented: $removing) {
            Button("Remove", role: .destructive, action: remove)
            Button("Cancel", role: .cancel) {}
        } message: { Text("Sessions already running there keep running. You will need to pair again to see them here.") }
    }

    private var explained: String? {
        switch status {
        case .unreachable: "It may be asleep, off, or on another network. Farside can’t tell which."
        case .notAllowed: "Nothing you allow below is available now. Connect your VPN, or allow another way."
        case .signedOut: "It answered, but doesn’t know this device any more. Run Pair.command there and add it again."
        case .otherCertificate: "Something answered in its place with another certificate, so nothing was sent. If you set up Farside there again, run Pair.command and add it again."
        case .connected(.direct): "It answers. This device can’t tell which network carries the connection."
        default: nil
        }
    }
}
