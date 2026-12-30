import Foundation

/// One of Aside's projects. Two can have the same name, and a name can change, so only `id` says which one it is.
struct Project: Codable, Hashable, Identifiable, Sendable {
    let id: String
    var name: String
    var archived: Bool?
}

/// Which sessions the list shows.
enum Scope: Hashable, Codable, Sendable {
    case all, none          // every session; those in no project
    case project(String)    // by ID
}

extension Chat {
    /// A helper before Projects sends a name and no ID. Then the name has to do, marked so that it never matches a real ID.
    var projectKey: String? { projectID ?? project.map { "name:" + $0 } }
}

/// Every project worth showing, from the Mac's own list and from the sessions, with how many sessions each has here.
struct ProjectList: Equatable {
    struct Item: Identifiable, Equatable {
        let project: Project
        let count: Int
        let twin: Bool   // another one has the same name
        var id: String { project.id }
    }
    private(set) var items: [Item] = []
    private(set) var all = 0, none = 0
    /// The Mac sent its list. Without it (an older helper), only projects with sessions are known.
    let isComplete: Bool

    init(_ projects: [Project]?, sessions: [Chat]) {
        isComplete = projects != nil
        var known = Dictionary((projects ?? []).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a }), counts: [String: Int] = [:]
        for chat in sessions {
            all += 1
            guard let key = chat.projectKey else { none += 1; continue }
            counts[key, default: 0] += 1
            // The session list is newer than the project list: a new project, or a new name.
            if let name = chat.project { known[key, default: Project(id: key, name: name)].name = name }
        }
        let names = Dictionary(grouping: known.values) { $0.name.lowercased() }
        items = known.values.map { Item(project: $0, count: counts[$0.id] ?? 0, twin: names[$0.name.lowercased()]!.count > 1) }
            .sorted { a, b in
                let order = a.project.name.lowercased().localizedStandardCompare(b.project.name.lowercased())
                return order == .orderedSame ? a.id < b.id : order == .orderedAscending
            }
    }

    func matching(_ query: String, archived: Bool) -> [Item] {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return items.filter { ($0.project.archived == true) == archived && (query.isEmpty || $0.project.name.localizedCaseInsensitiveContains(query)) }
    }
    func project(_ scope: Scope) -> Project? {
        guard case .project(let id) = scope else { return nil }
        return items.first { $0.id == id }?.project
    }
    /// A project that was deleted on the Mac, or whose name is all an older helper gave and changed. Its sessions are elsewhere now.
    func isGone(_ scope: Scope) -> Bool {
        if case .project = scope { project(scope) == nil } else { false }
    }
    static func holds(_ scope: Scope, _ chat: Chat) -> Bool {
        switch scope {
        case .all: true
        case .none: chat.projectKey == nil
        case .project(let id): chat.projectKey == id
        }
    }
    /// Whether to ask the Mac for its list now. After a failure, or from an older helper, only once a session carries an ID: then the helper is new, and a name can move to its ID.
    static func needsFetch(_ projects: [Project]?, failed: Bool, sessions: [Chat]) -> Bool {
        guard let list = projects else { return !failed || sessions.contains { $0.projectID != nil } }
        return sessions.contains { chat in chat.projectID != nil && !list.contains { $0.id == chat.projectID && $0.name == chat.project } }
    }
    /// The same project once a newer helper sends IDs: a name chosen before finds its ID, when only one project has it.
    func upgraded(_ scope: Scope) -> Scope {
        guard isComplete, case .project(let id) = scope, id.hasPrefix("name:"), !items.contains(where: { $0.id == id }) else { return scope }
        let same = items.filter { "name:" + $0.project.name == id }
        return same.count == 1 ? .project(same[0].id) : scope
    }
}
