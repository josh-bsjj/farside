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

/// Under the list's title, with two Macs or more: whose sessions these are, and the way to the others.
struct MacSwitcher: View {
    let macs: Macs
    let mac: PairedMac
    let manage: () -> Void

    var body: some View {
        if macs.all.count > 1 {
            Menu {
                Picker("Mac", selection: Binding(get: { mac.id }, set: { macs.select($0) })) {
                    ForEach(macs.all) { Label($0.name, systemImage: $0.symbol).tag($0.id) }
                }
                Button("Manage Macs", systemImage: "slider.horizontal.3", action: manage)
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: mac.symbol)
                    Text(mac.name).lineLimit(1)
                    Image(systemName: "chevron.down").font(.caption2.bold())
                }
                .font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
                .frame(minHeight: 44).contentShape(Rectangle())
            }
            .accessibilityLabel("Mac").accessibilityValue(mac.name).accessibilityHint("Shows another Mac’s sessions")
        }
    }
}

/// Every paired Mac: show, rename, remove, add.
struct MacsView: View {
    let macs: Macs
    let remove: (PairedMac) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var adding = false
    @State private var renaming: PairedMac?
    @State private var name = ""
    @State private var removing: PairedMac?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(macs.all) { mac in
                        Button { dismiss(); macs.select(mac.id) } label: {
                            HStack(spacing: 12) {
                                Image(systemName: mac.symbol).foregroundStyle(.secondary).frame(width: 28)
                                Text(mac.name).foregroundStyle(Color.ink)
                                Spacer()
                                if mac.id == macs.selected { Image(systemName: "checkmark").fontWeight(.semibold).foregroundStyle(Color.activity) }
                            }.contentShape(Rectangle())
                        }
                        .accessibilityAddTraits(mac.id == macs.selected ? .isSelected : [])
                        .swipeActions {
                            Button("Remove", systemImage: "trash", role: .destructive) { removing = mac }
                            Button("Rename", systemImage: "pencil") { rename(mac) }
                        }
                        .contextMenu {
                            Button("Rename", systemImage: "pencil") { rename(mac) }
                            Button("Remove", systemImage: "trash", role: .destructive) { removing = mac }
                        }
                    }
                } footer: {
                    Text("Each Mac has its own Aside sessions, and its own pairing and Connect from Anywhere. Swipe to rename or remove one.")
                }
                Section { Button("Add a Mac", systemImage: "plus") { adding = true }.foregroundStyle(Color.ink) }
            }
            .navigationTitle("Macs").navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() } }
            .alert("Rename Mac", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } }), presenting: renaming) { mac in
                TextField("Name", text: $name)
                Button("Save") { macs.rename(mac.id, name) }
                Button("Cancel", role: .cancel) {}
            }
            .alert("Remove \(removing?.name ?? "this Mac")?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), presenting: removing) { mac in
                Button("Remove", role: .destructive) {
                    // The Mac on screen takes this sheet with it.
                    if mac.id == macs.selected { dismiss() }
                    remove(mac)
                }
                Button("Cancel", role: .cancel) {}
            } message: { _ in Text("Sessions already running there keep running. You will need to pair again to see them here.") }
        }
        .tint(Color.ink)
        .fullScreenCover(isPresented: $adding) {
            Welcome { try macs.add($0) } sample: { try? macs.add($0, keep: false) } cancel: { adding = false }
        }
    }

    private func rename(_ mac: PairedMac) { name = mac.name; renaming = mac }
}
