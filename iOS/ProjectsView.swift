import SwiftUI

/// The Mac's projects: tap one to see its sessions in the list. Everything here only reads.
struct ProjectsView: View {
    let list: ProjectList
    let scope: Scope
    let macName: String?
    let problem: String?
    let load: () async -> Void
    let choose: (Scope) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""

    var body: some View {
        let searching = !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let current = list.matching(query, archived: false), archived = list.matching(query, archived: true)
        NavigationStack {
            List {
                if !searching {
                    Section {
                        row("All sessions", "tray.full", list.all, .all)
                        row("No project", "tray", list.none, .none)
                    }
                }
                if !current.isEmpty { Section { ForEach(current, content: row) } header: { header("Projects") } }
                if !archived.isEmpty { Section { ForEach(archived, content: row) } header: { header("Archived") } }
                if searching, current.isEmpty, archived.isEmpty {
                    Text("No projects match “\(query)”.").font(.subheadline).foregroundStyle(.secondary)
                } else if !searching, list.items.isEmpty {
                    Text(problem ?? "No projects on \(macName ?? "your Mac") yet. Create one in Aside there.").font(.subheadline).foregroundStyle(.secondary)
                }
                Section {} footer: {
                    Text(list.isComplete ? "Aside creates projects, starts sessions in them and moves sessions only in its own app on the Mac. A session that is in a project stays in it when you continue it here."
                         : "Update Farside on your Mac to see projects without sessions, and to tell apart ones with the same name.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            .listStyle(.plain)
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search projects")
            .refreshable { await load() }
            .navigationTitle("Projects").navigationBarTitleDisplayMode(.inline)
            .modifier(StatusSubtitle(text: macName))
            .toolbar { Button("Done") { dismiss() } }
        }
        .tint(Color.ink)
        .task { await load() }
    }

    private func header(_ title: String) -> some View {
        Text(title).font(.footnote.weight(.semibold)).foregroundStyle(Color.ink.opacity(0.56)).textCase(nil).accessibilityAddTraits(.isHeader)
    }

    private func row(_ item: ProjectList.Item) -> some View {
        // Two with one name: the end of the ID, which is all that tells them apart.
        row(item.project.name, "folder", item.count, .project(item.id), detail: item.twin && !item.id.hasPrefix("name:") ? "ID …\(item.id.suffix(6))" : nil)
    }

    private func row(_ name: String, _ symbol: String, _ count: Int, _ to: Scope, detail: String? = nil) -> some View {
        Button { choose(to); dismiss() } label: {
            HStack(spacing: 12) {
                Image(systemName: symbol).foregroundStyle(.secondary).frame(width: 24)
                VStack(alignment: .leading, spacing: 2) {
                    Text(name).foregroundStyle(Color.ink).lineLimit(2)
                    if let detail { Text(detail).font(.caption.monospaced()).foregroundStyle(.secondary) }
                }
                Spacer(minLength: 8)
                Text("\(count)").font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                if to == scope { Image(systemName: "checkmark").fontWeight(.semibold).foregroundStyle(Color.activity) }
            }.contentShape(Rectangle())
        }
        .accessibilityLabel("\(name), \(count) \(count == 1 ? "session" : "sessions")")
        .accessibilityAddTraits(to == scope ? .isSelected : [])
    }
}
