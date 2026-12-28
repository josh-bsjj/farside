import SwiftUI

// Local change (not upstream): the model list grouped by provider. The same model often comes from several providers
// (Claude Opus 5.6 from Claude Code and from Aside), so every label names the provider too.

struct ModelProvider: Equatable {
    let id, name: String
    var note: String?

    // In the order the list shows them. Any other provider follows, by name.
    private static let known: [ModelProvider] = [
        .init(id: "claude-code", name: "Claude Code", note: "through your Mac"),
        .init(id: "aside", name: "Aside", note: "uses your credits"),
        .init(id: "openai-codex", name: "ChatGPT", note: "uses your subscription"),
        .init(id: "xai-grok-oauth", name: "Grok", note: "uses your sign-in"),
        .init(id: "anthropic", name: "Anthropic API", note: "uses an API key"),
        .init(id: "openai", name: "OpenAI API", note: "uses an API key"),
        .init(id: "xai", name: "xAI API", note: "uses an API key"),
        .init(id: "ollama-local", name: "Ollama (local)"),
        .init(id: "ollama", name: "Ollama"),
    ]

    static func named(_ id: String) -> ModelProvider {
        known.first { $0.id == id } ?? .init(id: id, name: ModelName.pretty(id))
    }

    var rank: Int { Self.known.firstIndex { $0.id == id } ?? Self.known.count }
}

enum ModelName {
    /// "claude-opus-5-5" → "Claude Opus 5.5", "gpt-5.6-sol" → "GPT-5.6 Sol". For IDs that Aside sends without a name.
    static func pretty(_ id: String) -> String {
        let words = (id.split(separator: "/").last.map(String.init) ?? id).split { "-:_ ".contains($0) }.map(String.init)
        var out: [String] = []
        for word in words {
            let isNumber = word.allSatisfy { $0.isNumber || $0 == "." }
            if isNumber, word.count < 3, let last = out.last, last.count < 3, last.allSatisfy(\.isNumber) {
                out[out.count - 1] = last + "." + word
            } else if isNumber, out.last == "GPT" {
                out[out.count - 1] = "GPT-" + word
            } else if word.lowercased() == "gpt" {
                out.append("GPT")
            } else if word.lowercased() == "deepseek" {
                out.append("DeepSeek")
            } else if word.last?.lowercased() == "b", word.dropLast().allSatisfy(\.isNumber), word.count > 1 {
                out.append(word.uppercased()) // a size: 9b
            } else {
                out.append(word.prefix(1).uppercased() + word.dropFirst())
            }
        }
        return out.isEmpty ? id : out.joined(separator: " ")
    }

    /// Splits "GPT-6.3 Astra" into its family ("gpt astra") and version ([6, 3]).
    static func parts(_ name: String) -> (family: String, version: [Int]) {
        var family: [String] = [], version: [Int] = []
        for word in name.lowercased().split(whereSeparator: { "- ".contains($0) }) {
            let numbers = word.split(separator: ".").map { Int($0) }
            if version.isEmpty, !numbers.contains(nil) { version = numbers.compactMap { $0 } } else { family.append(String(word)) }
        }
        return (family.joined(separator: " "), version)
    }
}

/// Names for the effort and speed menus.
enum RunOption {
    static func name(_ value: String) -> String {
        switch value {
        case "xhigh": "Extra high"
        case "default": "Standard" // the CLI's word for Aside's "standard"
        default: value.capitalized
        }
    }
    static func macDefault(_ value: String?) -> String { value.map { "Mac default · " + name($0) } ?? "Mac default" }
}

extension ModelChoice {
    private var isNamed: Bool { !name.trimmingCharacters(in: .whitespaces).isEmpty && name != id }
    var displayName: String { isNamed ? name.trimmingCharacters(in: .whitespacesAndNewlines) : ModelName.pretty(id) }
    /// Short enough for a button, and always with the provider: "Opus 5.6 · Claude Code".
    var label: String {
        let short = displayName.hasPrefix("Claude ") ? String(displayName.dropFirst(7)) : displayName
        return "\(short) · \(ModelProvider.named(provider).name)"
    }

    func matches(_ query: String) -> Bool {
        let text = [displayName, id, provider, ModelProvider.named(provider).name].joined(separator: " ")
        return query.split(separator: " ").allSatisfy { text.localizedCaseInsensitiveContains($0) }
    }

    /// The models of one provider: current ones, and the rest (older versions, special editions, IDs without a name).
    static func split(_ models: [ModelChoice]) -> (main: [ModelChoice], more: [ModelChoice]) {
        var newest: [String: [Int]] = [:]
        for model in models {
            let (family, version) = ModelName.parts(model.displayName)
            if let best = newest[family], !best.lexicographicallyPrecedes(version) { continue }
            newest[family] = version
        }
        let anyNamed = models.contains(where: \.isNamed)
        func isMain(_ model: ModelChoice) -> Bool {
            let (family, version) = ModelName.parts(model.displayName)
            return version == newest[family] && (model.isNamed || !anyNamed)
                && !family.hasSuffix("healthcare") && !family.hasSuffix("cyber")
        }
        return (models.filter(isMain), models.filter { !isMain($0) })
    }
}

extension Chat {
    var modelChoice: ModelChoice? {
        guard let provider, let modelID else { return nil }
        return ModelChoice(provider: provider, id: modelID, name: modelID)
    }
    var modelLabel: String? { modelChoice?.label ?? modelID.map(ModelName.pretty) }
}

enum ModelSelection: Hashable {
    case macDefault
    case discovered(ModelChoice)
    case manual(provider: String, id: String)

    var apiModel: ModelChoice? {
        switch self {
        case .macDefault:
            return nil
        case .discovered(let choice):
            return choice
        case .manual(let provider, let id):
            let trimmedProvider = provider.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmedID = id.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedProvider.isEmpty, !trimmedID.isEmpty else { return nil }
            return ModelChoice(provider: trimmedProvider, id: trimmedID, name: trimmedID)
        }
    }

    func isSame(as choice: ModelChoice) -> Bool {
        apiModel.map { $0.provider == choice.provider && $0.id == choice.id } ?? false
    }
}

struct ModelPickerSheet: View {
    let models: [ModelChoice]
    let recent: [ModelChoice]
    let macDefault: ModelChoice?
    let isLoading: Bool
    let error: String?
    let refresh: () async -> Void
    @Binding var selection: ModelSelection
    @Environment(\.dismiss) private var dismiss

    @State private var filterText = ""
    @State private var expanded = Set<String>()
    @State private var showManual = false
    @State private var manualProvider = ""
    @State private var manualModelID = ""

    private var query: String { filterText.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var groups: [(provider: ModelProvider, models: [ModelChoice])] {
        Dictionary(grouping: query.isEmpty ? models : models.filter { $0.matches(query) }, by: \.provider)
            .map { (ModelProvider.named($0.key), $0.value) }
            .sorted { a, b in
                // The provider of the Mac's default model comes first.
                let first = (a.provider.id == macDefault?.provider, b.provider.id == macDefault?.provider)
                if first.0 != first.1 { return first.0 }
                return (a.provider.rank, a.provider.name) < (b.provider.rank, b.provider.name)
            }
    }

    var body: some View {
        NavigationStack {
            List {
                if query.isEmpty {
                    Section {
                        row(title: "Mac default", detail: macDefault?.label ?? "The default model set in Aside on your Mac",
                            selected: selection == .macDefault) { selection = .macDefault }
                    }
                    if !recent.isEmpty {
                        Section {
                            ForEach(recent, id: \.self) { choice in
                                row(title: choice.displayName, detail: ModelProvider.named(choice.provider).name,
                                    selected: selection.isSame(as: choice)) { selection = .discovered(choice) }
                            }
                        } header: { header("Recent") }
                    }
                }
                if models.isEmpty { emptyState }
                else if groups.isEmpty {
                    Text("No models match “\(query)”.").font(.subheadline).foregroundStyle(.secondary)
                }
                ForEach(groups, id: \.provider.id) { group in
                    Section { rows(group.provider, group.models) } header: { header(group.provider.name, note: group.provider.note) }
                }
                if query.isEmpty { manual }
            }
            .listStyle(.plain)
            .navigationTitle("Model")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $filterText, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search models or providers")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                ToolbarItem(placement: .primaryAction) {
                    if isLoading { ProgressView() }
                    else { Button("Refresh", systemImage: "arrow.clockwise") { Task { await refresh() } } }
                }
            }
            .onAppear {
                if case .manual(let provider, let id) = selection, !models.contains(where: selection.isSame) {
                    (manualProvider, manualModelID, showManual) = (provider, id, true)
                }
            }
            .task { if models.isEmpty { await refresh() } }
        }
        .tint(Color.ink)
        .presentationDetents([.large])
    }

    // Like the session list's headings: small and gray.
    private func header(_ title: String, note: String? = nil) -> some View {
        (Text(title).fontWeight(.semibold) + Text(note.map { " · " + $0 } ?? ""))
            .font(.footnote).foregroundStyle(Color.ink.opacity(0.56)).textCase(nil)
            .accessibilityAddTraits(.isHeader)
    }

    @ViewBuilder private func rows(_ provider: ModelProvider, _ all: [ModelChoice]) -> some View {
        let (main, more) = ModelChoice.split(all)
        // A search shows every match. A closed list still shows the selected model.
        let open = !query.isEmpty || expanded.contains(provider.id)
        ForEach(open ? main + more : main + more.filter(selection.isSame), id: \.self) { choice in
            row(title: choice.displayName, selected: selection.isSame(as: choice)) { selection = .discovered(choice) }
                .accessibilityHint(provider.name)
        }
        if query.isEmpty, !more.isEmpty {
            Button {
                withAnimation { if open { expanded.remove(provider.id) } else { expanded.insert(provider.id) } }
            } label: {
                HStack(spacing: 6) {
                    Text(open ? "Show fewer" : "\(more.count) more")
                    Image(systemName: "chevron.down").font(.caption2.bold()).rotationEffect(.degrees(open ? 180 : 0))
                }
                .font(.subheadline).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }
            .accessibilityLabel(open ? "Show fewer \(provider.name) models" : "Show \(more.count) more \(provider.name) models")
        }
    }

    private func row(title: String, detail: String? = nil, selected: Bool,
                     pick: @escaping () -> Void) -> some View {
        Button { pick(); dismiss() } label: {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.body).foregroundStyle(Color.ink)
                    if let detail { Text(detail).font(.caption).foregroundStyle(.secondary) }
                }
                Spacer()
                if selected { Image(systemName: "checkmark").fontWeight(.semibold).foregroundStyle(Color.activity) }
            }
            .contentShape(Rectangle())
        }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    @ViewBuilder private var emptyState: some View {
        if isLoading {
            HStack(spacing: 10) {
                ProgressView()
                Text("Loading models from Mac…").font(.subheadline).foregroundStyle(.secondary)
            }
        } else {
            VStack(alignment: .leading, spacing: 8) {
                Text(error ?? "Your Mac reported no models.").font(.subheadline).foregroundStyle(.secondary)
                Button("Retry") { Task { await refresh() } }.font(.subheadline.weight(.medium))
            }
        }
    }

    private var manual: some View {
        Section {
            DisclosureGroup("Enter a model ID", isExpanded: $showManual) {
                TextField("Provider (e.g. claude-code)", text: $manualProvider)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                TextField("Model ID", text: $manualModelID)
                    .textInputAutocapitalization(.never).autocorrectionDisabled().font(.body.monospaced())
                Button("Use This Model") {
                    selection = .manual(provider: manualProvider, id: manualModelID)
                    dismiss()
                }
                .fontWeight(.medium)
                .disabled(ModelSelection.manual(provider: manualProvider, id: manualModelID).apiModel == nil)
            }
        } footer: {
            Text("Models come from Aside on your Mac. Aside checks access when you send.").font(.footnote).foregroundStyle(.secondary)
        }
    }
}
