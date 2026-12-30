import SwiftUI
import UIKit
import QuickLook

// MARK: - Task Extras (Outputs & Links)

struct TaskExtras: View {
    private enum SectionTab: String, CaseIterable, Identifiable {
        case outputs = "Outputs"
        case links = "Links"
        var id: String { rawValue }
    }

    private struct LinkItem: Identifiable, Hashable {
        let id: String
        let title: String
        let url: URL
        let displayURL: String
        let isAgent: Bool

        var canOpenOnMac: Bool {
            url.scheme?.lowercased() == "https" && url.host?.isEmpty == false && url.user == nil && url.password == nil
        }
    }

    private let api: API
    private let chatID: String
    private let messages: [String]
    // Found once when the sheet opens, not on every parent refresh while a task runs.
    @State private var messageLinks: [LinkItem] = []

    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @Environment(\.displayScale) private var scale

    @State private var tab: SectionTab = .outputs
    @State private var query = ""

    // Outputs state
    @State private var outputs: [OutputFile]?
    @State private var loadingOutputs = false
    @State private var outputsError: String?
    @State private var downloading = Set<String>()
    @State private var downloaded: [String: URL] = [:]
    @State private var downloadError: String?
    @State private var failedOutput: OutputFile?
    @State private var previewURL: URL?
    @StateObject private var tempFolder = TempFolder()

    // Links state
    @State private var links: TaskLinks?
    @State private var loadingLinks = false
    @State private var linksError: String?
    @State private var macActionError: String?
    @State private var macActionNotice: String?
    @State private var copiedID: String?

    init(api: API, chatID: String, messages: [String]) {
        self.api = api
        self.chatID = chatID
        self.messages = messages
    }

    private let bg = Color.paper
    private let ink = Color.ink
    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: 10, style: .continuous) }
    private var trimmed: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var isLoadingCurrent: Bool { tab == .outputs ? loadingOutputs : loadingLinks }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if tab == .outputs {
                        outputsContent
                    } else {
                        linksContent
                    }
                }
                .padding(.top, 8)
                .padding(.bottom, 20)
            }
            .background(bg.ignoresSafeArea())
            .sheetPaperToolbar()
            .refreshable { await refreshCurrent() }
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always),
                        prompt: tab == .outputs ? "Filter outputs" : "Filter links")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
                ToolbarItem(placement: .principal) {
                    Picker("Section", selection: $tab) {
                        ForEach(SectionTab.allCases) { item in
                            Text(item.rawValue).tag(item)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(maxWidth: 220)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { Task { await refreshCurrent() } } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .accessibilityLabel(tab == .outputs ? "Refresh outputs" : "Refresh links")
                    .disabled(isLoadingCurrent)
                }
            }
        }
        .tint(ink)
        .quickLookPreview($previewURL)
        .onChange(of: tab) { _, _ in query = "" }
        .task { if messageLinks.isEmpty { messageLinks = Self.extractMessageLinks(from: messages) } }
        .task(id: tab) {
            if tab == .outputs, outputs == nil { await loadOutputs() }
            else if tab == .links, links == nil { await loadLinks() }
        }
        .task(id: copiedID) {
            guard copiedID != nil else { return }
            try? await Task.sleep(for: .seconds(1.5))
            if !Task.isCancelled { copiedID = nil }
        }
        .task(id: macActionNotice) {
            guard macActionNotice != nil else { return }
            try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled { macActionNotice = nil }
        }
    }

    // MARK: - Outputs

    private var filteredOutputs: [OutputFile] {
        let items = outputs ?? []
        guard !trimmed.isEmpty else { return items }
        return items.filter {
            fileName(for: $0.path).localizedCaseInsensitiveContains(trimmed)
                || $0.path.localizedCaseInsensitiveContains(trimmed)
        }
    }

    @ViewBuilder private var outputsContent: some View {
        if let outputsError, outputs != nil {
            errorBanner(outputsError, disabled: loadingOutputs) { Task { await loadOutputs() } }
        }
        if let downloadError {
            errorBanner(downloadError, disabled: failedOutput.map { downloading.contains($0.path) } ?? false) {
                if let file = failedOutput { Task { await download(file, preview: true) } }
                else { self.downloadError = nil }
            }
        }
        if let outputs {
            if outputs.isEmpty {
                statusView("No Outputs", "Files created or attached in this session appear here.", "Refresh", disabled: loadingOutputs) {
                    Task { await loadOutputs() }
                }
            } else if filteredOutputs.isEmpty {
                statusView("No Matching Outputs", "No files match “\(trimmed)”.", nil, disabled: false) {}
            } else {
                let visible = filteredOutputs
                LazyVStack(spacing: 0) {
                    ForEach(visible) { file in
                        if file.id != visible.first?.id { dividerLine }
                        outputRow(file)
                    }
                }
                .padding(.horizontal, 8)
            }
        } else if let outputsError {
            statusView("Couldn’t Load Outputs", outputsError, "Retry", disabled: loadingOutputs) {
                Task { await loadOutputs() }
            }
        } else {
            loadingView("Loading outputs…")
        }
    }

    private func outputRow(_ file: OutputFile) -> some View {
        let name = fileName(for: file.path)
        let folder = folderName(for: file.path)
        let sizeText = ByteCountFormatter.string(fromByteCount: Int64(file.size), countStyle: .file)
        let dateText = ExtrasFormat.relativeDate(from: file.modified)
        let meta = [folder, sizeText, dateText].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
        let busy = downloading.contains(file.path)
        let style = ExtrasRowPress(ink: ink, shape: shape)

        return Button {
            Task { await download(file, preview: true) }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: Self.symbolName(for: name))
                    .font(.body)
                    .foregroundStyle(ink.opacity(0.72))
                    .frame(width: 24, alignment: .center)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(name)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(ink)
                        .lineLimit(2)
                    if !meta.isEmpty {
                        Text(meta)
                            .font(.footnote)
                            .foregroundStyle(ink.opacity(0.56))
                            .lineLimit(2)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if busy {
                    ProgressView()
                        .tint(Color.activity)
                        .accessibilityLabel("Downloading \(name)")
                }
            }
            .padding(.vertical, 10)
            .padding(.horizontal, 10)
            .frame(minHeight: 44)
        }
        .buttonStyle(style)
        .hoverEffect(.highlight)
        .disabled(busy)
        .padding(.vertical, 2)
        .accessibilityHint("Downloads and previews file")
        .contextMenu {
            Button("Preview", systemImage: "eye") {
                Task { await download(file, preview: true) }
            }
            if let localURL = downloaded[file.cacheKey], FileManager.default.fileExists(atPath: localURL.path) {
                ShareLink(item: localURL) {
                    Label("Share", systemImage: "square.and.arrow.up")
                }
            } else {
                Button("Download", systemImage: "arrow.down.circle") {
                    Task { await download(file, preview: false) }
                }
            }
        }
    }

    // MARK: - Links

    private var citedSources: [LinkItem] {
        filterLinks((links?.sources ?? []).filter { $0.cited == true }.enumerated().compactMap { i, s in
            Self.makeLinkItem(id: "cited-\(i)-\(s.url)", urlString: s.url, title: s.title, isAgent: false)
        })
    }

    private var otherSources: [LinkItem] {
        filterLinks((links?.sources ?? []).filter { $0.cited != true }.enumerated().compactMap { i, s in
            Self.makeLinkItem(id: "other-\(i)-\(s.url)", urlString: s.url, title: s.title, isAgent: false)
        })
    }

    private var taskTabs: [LinkItem] {
        filterLinks((links?.tabs ?? []).enumerated().compactMap { i, t in
            Self.makeLinkItem(id: "tab-\(i)-\(t.url)", urlString: t.url, title: t.title, isAgent: t.agent == true)
        })
    }

    // Citations already show under Cited or Other sources, and tabs under Task tabs: list only the rest.
    private var filteredMessageLinks: [LinkItem] {
        let known = Set((links?.sources.map(\.url) ?? []) + (links?.tabs.map(\.url) ?? []))
        return filterLinks(messageLinks.filter { !known.contains($0.url.absoluteString) })
    }

    private func filterLinks(_ items: [LinkItem]) -> [LinkItem] {
        guard !trimmed.isEmpty else { return items }
        return items.filter {
            $0.title.localizedCaseInsensitiveContains(trimmed)
                || $0.url.absoluteString.localizedCaseInsensitiveContains(trimmed)
        }
    }

    @ViewBuilder private var linksContent: some View {
        if let linksError, (links != nil || !messageLinks.isEmpty) {
            errorBanner(linksError, disabled: loadingLinks) { Task { await loadLinks() } }
        }
        if let macActionError {
            errorBanner(macActionError, actionTitle: "Dismiss", disabled: false) { self.macActionError = nil }
        }
        if let macActionNotice {
            Text(macActionNotice)
                .font(.footnote.weight(.medium))
                .foregroundStyle(ink)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
                .sheetNoticeSurface(in: shape)
                .padding(.horizontal, 12)
        }

        let cited = citedSources
        let other = otherSources
        let tabs = taskTabs
        let inMessages = filteredMessageLinks
        let hasAny = !cited.isEmpty || !other.isEmpty || !tabs.isEmpty || !inMessages.isEmpty

        if links == nil && messageLinks.isEmpty {
            if let linksError {
                statusView("Couldn’t Load Links", linksError, "Retry", disabled: loadingLinks) {
                    Task { await loadLinks() }
                }
            } else {
                loadingView("Loading links…")
            }
        } else if !hasAny {
            if !trimmed.isEmpty {
                statusView("No Matching Links", "No links match “\(trimmed)”.", nil, disabled: false) {}
            } else if loadingLinks {
                loadingView("Loading links…")
            } else {
                statusView("No Links", "Sources, session tabs, and links from messages appear here.", "Refresh", disabled: loadingLinks) {
                    Task { await loadLinks() }
                }
            }
        } else {
            if loadingLinks && links == nil {
                HStack(spacing: 8) {
                    ProgressView().tint(Color.activity)
                    Text("Loading Mac sources and tabs…").font(.footnote).foregroundStyle(ink.opacity(0.56))
                }
                .padding(.horizontal, 16)
            }
            if !cited.isEmpty { linkSection("Cited sources", items: cited) }
            if !other.isEmpty { linkSection("Other sources", items: other) }
            if !tabs.isEmpty { linkSection("Session tabs", items: tabs) }
            if !inMessages.isEmpty { linkSection("In messages", items: inMessages) }
        }
    }

    private func linkSection(_ title: String, items: [LinkItem]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(ink.opacity(0.56))
                .textCase(.uppercase)
                .padding(.horizontal, 18)
                .padding(.top, 8)
                .accessibilityAddTraits(.isHeader)
            LazyVStack(spacing: 0) {
                ForEach(items) { item in
                    if item.id != items.first?.id { dividerLine }
                    linkRow(item)
                }
            }
            .padding(.horizontal, 8)
        }
    }

    private func linkRow(_ item: LinkItem) -> some View {
        let style = ExtrasRowPress(ink: ink, shape: shape)
        let isCopied = copiedID == item.id

        return HStack(spacing: 4) {
            Button {
                openURL(item.url)
            } label: {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(item.title)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(ink)
                            .lineLimit(2)
                        if item.isAgent {
                            Text("Agent")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(Color.activity)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(Color.activity.opacity(0.14), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        }
                    }
                    Text(item.displayURL)
                        .font(.footnote)
                        .foregroundStyle(ink.opacity(0.56))
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 9)
                .padding(.leading, 10)
                .padding(.trailing, 4)
                .frame(minHeight: 44)
            }
            .buttonStyle(style)
            .hoverEffect(.highlight)
            .accessibilityHint("Opens link in Safari")

            Button {
                UIPasteboard.copyLocally(item.url.absoluteString)
                copiedID = item.id
            } label: {
                Image(systemName: isCopied ? "checkmark" : "doc.on.doc")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(isCopied ? Color.activity : ink.opacity(0.56))
                    .frame(minWidth: 44, minHeight: 44)
            }
            .buttonStyle(style)
            .padding(.trailing, 4)
            .accessibilityLabel(isCopied ? "Link copied" : "Copy link")
        }
        .padding(.vertical, 2)
        .contextMenu {
            Button("Copy Link", systemImage: "doc.on.doc") {
                UIPasteboard.copyLocally(item.url.absoluteString)
                copiedID = item.id
            }
            if item.canOpenOnMac {
                Button("Open on Mac", systemImage: "macbook") {
                    Task { await openOnMac(item.url) }
                }
            }
        }
    }

    // MARK: - Shared UI Helpers

    private var dividerLine: some View {
        Rectangle()
            .fill(ink.opacity(0.10))
            .frame(height: 1 / max(scale, 1))
            .padding(.horizontal, 16)
    }

    private func errorBanner(_ message: String, actionTitle: String = "Retry", disabled: Bool, action: @escaping () -> Void) -> some View {
        HStack(spacing: 10) {
            Text(message)
                .font(.footnote)
                .foregroundStyle(ink)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button(actionTitle, action: action)
                .font(.footnote.weight(.medium))
                .sheetGlassButton()
                .disabled(disabled)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
        .background(ink.opacity(0.06), in: shape)
        .overlay(shape.stroke(ink.opacity(0.10), lineWidth: 1 / max(scale, 1)))
        .padding(.horizontal, 12)
    }

    private func statusView(_ title: String, _ message: String, _ actionTitle: String?, disabled: Bool, action: @escaping () -> Void) -> some View {
        VStack(spacing: 8) {
            Text(title).font(.callout.weight(.semibold)).foregroundStyle(ink)
            Text(message).font(.footnote).foregroundStyle(ink.opacity(0.56)).multilineTextAlignment(.center)
            if let actionTitle {
                Button(actionTitle, action: action)
                    .font(.footnote.weight(.medium))
                    .sheetGlassButton()
                    .padding(.top, 4)
                    .disabled(disabled)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 28)
        .padding(.top, 64)
    }

    private func loadingView(_ text: String) -> some View {
        VStack(spacing: 10) {
            ProgressView().tint(Color.activity)
            Text(text).font(.footnote).foregroundStyle(ink.opacity(0.56))
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 72)
    }

    // MARK: - Actions

    @MainActor private func refreshCurrent() async {
        if tab == .outputs { await loadOutputs() }
        else { await loadLinks() }
    }

    @MainActor private func loadOutputs() async {
        guard !loadingOutputs else { return }
        loadingOutputs = true
        if outputs == nil { outputsError = nil }
        defer { loadingOutputs = false }
        do {
            outputs = try await api.outputs(chatID)
            outputsError = nil
        } catch let err where err is CancellationError || (err as? URLError)?.code == .cancelled {}
        catch { outputsError = error.localizedDescription }
    }

    @MainActor private func download(_ file: OutputFile, preview: Bool) async {
        if let existing = downloaded[file.cacheKey], FileManager.default.fileExists(atPath: existing.path) {
            if preview { previewURL = existing }
            return
        }
        guard !downloading.contains(file.path) else { return }
        downloading.insert(file.path)
        downloadError = nil
        failedOutput = nil
        defer { downloading.remove(file.path) }
        do {
            let data = try await api.file(chatID, path: file.path)
            let localURL = try tempFolder.write(data: data, filename: fileName(for: file.path))
            downloaded[file.cacheKey] = localURL
            if preview { previewURL = localURL }
        } catch let err where err is CancellationError || (err as? URLError)?.code == .cancelled {}
        catch {
            downloadError = error.localizedDescription
            failedOutput = file
        }
    }

    @MainActor private func loadLinks() async {
        guard !loadingLinks else { return }
        loadingLinks = true
        if links == nil { linksError = nil }
        defer { loadingLinks = false }
        do {
            links = try await api.links(chatID)
            linksError = nil
        } catch let err where err is CancellationError || (err as? URLError)?.code == .cancelled {}
        catch { linksError = error.localizedDescription }
    }

    @MainActor private func openOnMac(_ url: URL) async {
        macActionError = nil
        do {
            try await api.openOnMac(url)
            macActionNotice = "Opened on your Mac."
        } catch let err where err is CancellationError || (err as? URLError)?.code == .cancelled {}
        catch { macActionError = error.localizedDescription }
    }

    // MARK: - Parsing Helpers

    private func fileName(for path: String) -> String {
        let name = URL(fileURLWithPath: path).lastPathComponent
        return name.isEmpty ? path : name
    }

    private func folderName(for path: String) -> String? {
        let parts = path.split(separator: "/")
        guard parts.count > 1 else { return nil }
        return parts.dropLast().joined(separator: "/")
    }

    private static func symbolName(for filename: String) -> String {
        switch URL(fileURLWithPath: filename).pathExtension.lowercased() {
        case "pdf": return "doc.richtext"
        case "csv", "tsv", "xls", "xlsx", "numbers": return "tablecells"
        case "png", "jpg", "jpeg", "gif", "webp", "heic", "svg", "tiff": return "photo"
        case "mp4", "mov", "m4v", "webm": return "film"
        case "mp3", "wav", "m4a", "aac", "flac": return "waveform"
        case "zip", "tar", "gz", "7z", "rar": return "doc.zipper"
        case "json", "xml", "yaml", "yml", "html", "css", "js", "ts", "swift", "py", "sh", "sql":
            return "chevron.left.forwardslash.chevron.right"
        case "md", "txt", "rtf", "doc", "docx", "pages": return "doc.text"
        default: return "doc"
        }
    }

    private static func clean(_ s: String) -> String {
        String(s.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) })
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func makeLinkItem(id: String, urlString: String, title: String?, isAgent: Bool) -> LinkItem? {
        let cleanedURL = clean(urlString)
        guard let url = URL(string: cleanedURL),
              let scheme = url.scheme?.lowercased(), (scheme == "http" || scheme == "https"),
              let host = url.host, !host.isEmpty else { return nil }
        let display = url.absoluteString.replacingOccurrences(
            of: #"^https?://"#, with: "", options: [.regularExpression, .caseInsensitive]
        )
        let cleanedTitle = clean(title ?? "")
        return LinkItem(
            id: id,
            title: cleanedTitle.isEmpty ? (display.isEmpty ? url.absoluteString : display) : cleanedTitle,
            url: url,
            displayURL: display.isEmpty ? url.absoluteString : display,
            isAgent: isAgent
        )
    }

    private static func extractMessageLinks(from messages: [String]) -> [LinkItem] {
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else {
            return []
        }
        var seen = Set<String>()
        var result: [LinkItem] = []
        for text in messages {
            let range = NSRange(text.startIndex..<text.endIndex, in: text)
            for match in detector.matches(in: text, options: [], range: range) {
                guard let url = match.url,
                      let scheme = url.scheme?.lowercased(), (scheme == "http" || scheme == "https"),
                      let host = url.host, !host.isEmpty, url.user == nil, url.password == nil else { continue }
                let key = url.absoluteString
                guard seen.insert(key).inserted else { continue }
                if let item = makeLinkItem(id: "msg-\(key)", urlString: key, title: nil, isAgent: false) {
                    result.append(item)
                }
            }
        }
        return result
    }
}

private final class TempFolder: ObservableObject {
    private let root: URL

    init() {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("farside-outputs-\(UUID().uuidString)", isDirectory: true)
    }

    func write(data: Data, filename: String) throws -> URL {
        let cleaned = String(filename.unicodeScalars.filter {
            !CharacterSet.controlCharacters.contains($0) && $0 != "/" && $0 != ":"
        }).trimmingCharacters(in: .whitespacesAndNewlines)
        let safeName = (cleaned.isEmpty || cleaned == "." || cleaned == "..") ? "file" : cleaned
        let dir = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let fileURL = dir.appendingPathComponent(safeName, isDirectory: false)
        try data.write(to: fileURL, options: [.atomic, .completeFileProtection])
        return fileURL
    }

    deinit {
        try? FileManager.default.removeItem(at: root)
    }
}

// MARK: - Routines

struct Routines: View {
    private let api: API
    private let onOpenChat: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.place) private var place
    @Environment(\.displayScale) private var scale

    @State private var routines: [Routine]?
    @State private var loading = false
    @State private var error: String?
    @State private var expandedIDs = Set<String>()
    @State private var filter = RoutineList.Filter.all
    @State private var search = ""

    init(api: API, onOpenChat: @escaping (String) -> Void) {
        self.api = api
        self.onOpenChat = onOpenChat
    }

    private let bg = Color.paper
    private let ink = Color.ink
    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: 10, style: .continuous) }

    var body: some View {
        ScreenStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if let error, routines != nil {
                        HStack(spacing: 10) {
                            Text(error)
                                .font(.footnote)
                                .foregroundStyle(ink)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            Button("Retry") { Task { await load() } }
                                .font(.footnote.weight(.medium))
                                .sheetGlassButton()
                                .disabled(loading)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 4)
                        .background(ink.opacity(0.06), in: shape)
                        .overlay(shape.stroke(ink.opacity(0.10), lineWidth: 1 / max(scale, 1)))
                        .padding(.horizontal, 12)
                    }
                    content
                    Text("Run, pause or edit routines in Aside on your Mac.")
                        .font(.footnote)
                        .foregroundStyle(ink.opacity(0.56))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 18)
                        .padding(.top, 8)
                }
                .padding(.top, 8)
                .padding(.bottom, 20)
            }
            .background(bg.ignoresSafeArea())
            .sheetPaperToolbar()
            .refreshable { await load() }
            .searchable(text: $search, prompt: "Search routines")
            .navigationTitle("Routines")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if place == .sheet { ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } } } else { SidebarButton() }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { Task { await load() } } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .accessibilityLabel("Refresh routines")
                    .disabled(loading)
                }
            }
        }
        .tint(ink)
        .task { if routines == nil { await load() } }
    }

    @ViewBuilder private var content: some View {
        if let routines {
            let list = RoutineList(routines: routines), groups = list.groups(filter, search: search)
            if routines.isEmpty {
                status("No Routines", "Scheduled routines from Aside on your Mac appear here.", "Refresh")
            } else {
                chips(list.filters)
                if groups.isEmpty {
                    VStack(spacing: 8) {
                        Text("No Matching Routines").font(.callout.weight(.semibold)).foregroundStyle(ink)
                        Button("Clear Filters") { filter = .all; search = "" }.font(.footnote.weight(.medium)).sheetGlassButton()
                    }.frame(maxWidth: .infinity).padding(.top, 48)
                }
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(groups) { group in
                        Text(group.title).font(.footnote.weight(.medium)).foregroundStyle(.secondary)
                            .padding(.horizontal, 10).padding(.top, 14).padding(.bottom, 2)
                            .accessibilityAddTraits(.isHeader)
                        ForEach(group.routines) { routine in
                            if routine.id != group.routines.first?.id {
                                Rectangle().fill(ink.opacity(0.10)).frame(height: 1 / max(scale, 1)).padding(.horizontal, 10)
                            }
                            row(routine, words: list.words)
                        }
                    }
                }
                .padding(.horizontal, 8)
            }
        } else if let error {
            status("Couldn’t Load Routines", error, "Retry")
        } else {
            VStack(spacing: 10) {
                ProgressView().tint(Color.activity)
                Text("Loading routines…").font(.footnote).foregroundStyle(ink.opacity(0.56))
            }
            .frame(maxWidth: .infinity)
            .padding(.top, 72)
        }
    }

    // Like the chips over the sessions.
    private func chips(_ filters: [RoutineList.Filter]) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(filters, id: \.self) { one in
                    let on = filter == one
                    Button { filter = one } label: {
                        Text(one.rawValue).font(.subheadline.weight(.medium)).foregroundStyle(on ? Color.white : ink)
                            .padding(.horizontal, 14).frame(minHeight: 34)
                            .glass(Capsule(), tint: on ? .signal : nil, interactive: true, fill: on ? .signal : ink.opacity(0.06))
                            .frame(minHeight: 44).contentShape(Rectangle())
                    }.buttonStyle(.plain).accessibilityAddTraits(on ? .isSelected : [])
                }
            }.glassGroup().padding(.vertical, 2).padding(.horizontal, 18)
        }
    }

    private func row(_ routine: Routine, words: Words) -> some View {
        let isExpanded = expandedIDs.contains(routine.id), active = routine.status == "active"
        let schedule = Schedule(routine.schedule)
        let next = active ? RoutineList.date(routine.nextRunAt) : nil, last = RoutineList.date(routine.lastRun?.updatedAt)
        let failed = RoutineList.failed(routine)
        let prompt = routine.prompt.trimmingCharacters(in: .whitespacesAndNewlines)

        return VStack(alignment: .leading, spacing: 8) {
            Button {
                withAnimation(.easeInOut(duration: 0.18)) {
                    if isExpanded { expandedIDs.remove(routine.id) }
                    else { expandedIDs.insert(routine.id) }
                }
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(routine.name).font(.subheadline.weight(.semibold)).foregroundStyle(ink)
                        if let schedule { line(schedule.isOnce ? "calendar" : "repeat", schedule.text) }
                        if let next { line("clock", next < words.now ? "Due since \(words.dayAndTime(next).lowercasedFirst)" : "Next: \(words.dayAndTime(next).lowercasedFirst)") }
                        if failed {
                            line("exclamationmark.triangle", "Last run failed" + (last.map { ", \(words.day($0).lowercasedFirst)" } ?? ""), .red)
                        } else if !active, let last { line("checkmark", "Last run: \(words.day(last).lowercasedFirst)") }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    Image(systemName: "chevron.down").font(.caption.weight(.semibold)).foregroundStyle(ink.opacity(0.4))
                        .rotationEffect(.degrees(isExpanded ? 180 : 0)).accessibilityHidden(true)
                }
                .padding(.vertical, 10)
                .padding(.horizontal, 10)
                .frame(minHeight: 44)
            }
            .buttonStyle(ExtrasRowPress(ink: ink, shape: shape))
            .hoverEffect(.highlight)
            .accessibilityHint(isExpanded ? "Hides what it does" : "Shows what it does and its last run")

            if isExpanded {
                VStack(alignment: .leading, spacing: 10) {
                    if !prompt.isEmpty {
                        Text(prompt).font(.footnote).foregroundStyle(ink.opacity(0.78)).textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let lastRun = routine.lastRun {
                        Button {
                            onOpenChat(lastRun.id)
                            if place == .sheet { dismiss() }
                        } label: {
                            HStack(spacing: 6) {
                                Text("Open last run (\(routine.runs == 1 ? "1 run" : "\(routine.runs) runs"))").font(.footnote.weight(.medium))
                                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).accessibilityHidden(true)
                            }
                        }
                        .sheetGlassButton() // large: a full tap target by itself
                    } else {
                        Text(routine.runs == 0 ? "No runs yet" : "\(routine.runs) \(routine.runs == 1 ? "run" : "runs")")
                            .font(.footnote).foregroundStyle(ink.opacity(0.56))
                    }
                }
                .padding(.horizontal, 10).padding(.bottom, 10)
            }
        }
        .padding(.vertical, 2)
    }

    private func line(_ symbol: String, _ text: String, _ color: Color = .secondary) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: symbol).font(.caption).frame(width: 16).accessibilityHidden(true)
            Text(text).font(.footnote).fixedSize(horizontal: false, vertical: true)
        }.foregroundStyle(color)
    }

    private func status(_ title: String, _ message: String, _ action: String?) -> some View {
        VStack(spacing: 8) {
            Text(title).font(.callout.weight(.semibold)).foregroundStyle(ink)
            Text(message).font(.footnote).foregroundStyle(ink.opacity(0.56)).multilineTextAlignment(.center)
            if let action {
                Button(action) { Task { await load() } }
                    .font(.footnote.weight(.medium))
                    .sheetGlassButton()
                    .padding(.top, 4)
                    .disabled(loading)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 28)
        .padding(.top, 64)
    }

    @MainActor private func load() async {
        guard !loading else { return }
        loading = true
        if routines == nil { error = nil }
        defer { loading = false }
        do {
            routines = try await api.routines()
            error = nil
        } catch let err where err is CancellationError || (err as? URLError)?.code == .cancelled {}
        catch { self.error = error.localizedDescription }
    }
}

// MARK: - Formatting Helpers

private extension String {
    // "Today at 8:00 AM" inside a sentence. Names of days and months keep their capital.
    var lowercasedFirst: String { ["Today", "Tomorrow", "Yesterday"].contains(where: hasPrefix) ? prefix(1).lowercased() + dropFirst() : self }
}

private extension OutputFile {
    // A task can overwrite a file with the same name: a changed size or date means a new download.
    var cacheKey: String { "\(path)|\(modified)|\(size)" }
}

private enum ExtrasFormat {
    static func relativeDate(from isoString: String) -> String? {
        guard let date = (try? Date(isoString, strategy: .iso8601.time(includingFractionalSeconds: true)))
            ?? (try? Date(isoString, strategy: .iso8601)) else { return nil }
        return date.formatted(.relative(presentation: .numeric, unitsStyle: .abbreviated))
    }
}

private struct ExtrasRowPress: ButtonStyle {
    let ink: Color
    let shape: RoundedRectangle
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(ink.opacity(configuration.isPressed ? 0.06 : 0), in: shape)
            .contentShape(shape)
    }
}

extension View {
    // Let native iOS 26 Liquid Glass navigation bars float over paper; keep solid paper bars on iOS 18.
    @ViewBuilder func sheetPaperToolbar() -> some View {
        if #available(iOS 26, *) { self }
        else { toolbarBackground(Color.paper, for: .navigationBar) }
    }

    // Interactive Liquid Glass capsule on iOS 26; matching bordered capsule on iOS 18.
    func sheetGlassButton() -> some View {
        Group {
            if #available(iOS 26, *) { buttonStyle(.glass) }
            else { buttonStyle(.bordered).buttonBorderShape(.capsule) }
        }
        .controlSize(.large)
        .tint(Color.activity)
    }

    // Translucent confirmation banner on iOS 26; subtle tinted paper fill on iOS 18.
    @ViewBuilder func sheetNoticeSurface<S: Shape>(in shape: S) -> some View {
        if #available(iOS 26, *) {
            glassEffect(.regular.tint(Color.activity.opacity(0.08)), in: shape)
        } else {
            background(Color.activity.opacity(0.10), in: shape)
        }
    }
}

// MARK: - Previews

#if targetEnvironment(simulator) && DEBUG
#Preview("Task Extras") {
    TaskExtras(
        api: API(hosts: [], port: 0, pin: "", code: ""),
        chatID: "one",
        messages: [
            "Check https://example.org/kyoto-map for walking routes.",
            "Also see http://example.org/local-bus and https://example.org/kyoto-map again."
        ]
    )
}

#Preview("Routines") {
    Routines(api: API(hosts: [], port: 0, pin: "", code: "")) { _ in }
}
#endif

// Search Aside's memory on the Mac (read-only). Aside writes its memory itself; the phone only reads it.
struct MemorySearch: View {
    let api: API
    @Environment(\.dismiss) private var dismiss
    @Environment(\.place) private var place
    @State private var query = ""
    @State private var hits: [MemoryHit]?
    @State private var searched = ""
    @State private var search: Task<Void, Never>?
    @State private var error: String?
    @State private var loading = false

    var body: some View {
        ScreenStack {
            List {
                if loading { HStack { Spacer(); ProgressView().tint(Color.activity); Spacer() } }
                else if let error { Text(error).foregroundStyle(.secondary) }
                else if let hits, hits.isEmpty { Text("No memories match “\(searched)”.").foregroundStyle(.secondary) }
                else if let hits {
                    ForEach(Array(hits.enumerated()), id: \.offset) { _, hit in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(hit.title).font(.body.weight(.semibold))
                            Text(hit.snippet).font(.subheadline).foregroundStyle(.secondary)
                            Text(hit.path).font(.caption).foregroundStyle(.tertiary)
                        }
                        .padding(.vertical, 4)
                        .contextMenu { Button("Copy", systemImage: "doc.on.doc") { UIPasteboard.copyLocally(hit.snippet) } }
                    }
                } else {
                    Text("Search what Aside remembers about you and your work. Results come from the Mac.")
                        .foregroundStyle(.secondary)
                }
            }
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search memory")
            .onSubmit(of: .search) {
                // A new search replaces one still running, so results always match the latest query.
                search?.cancel(); search = Task { await run() }
            }
            .navigationTitle("Memory").navigationBarTitleDisplayMode(.inline)
            .toolbar { if place == .sheet { ToolbarItem { Button("Done") { dismiss() } } } else { SidebarButton() } }
        }
        .tint(Color.ink)
    }

    @MainActor private func run() async {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        loading = true; error = nil
        do {
            let found = try await api.memory(text)
            guard !Task.isCancelled else { return }
            hits = found; searched = text
        } catch {
            guard !Task.isCancelled else { return }
            self.error = error.localizedDescription
        }
        loading = false
    }
}
