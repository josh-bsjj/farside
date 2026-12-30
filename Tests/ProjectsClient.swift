import Foundation

// Projects by ID (iOS/Projects.swift), with made-up sessions.
@main struct ProjectsTest {
    static func check(_ ok: Bool, _ what: String) { if !ok { print("FAILED:", what); exit(1) } }
    static func chat(_ id: String, _ project: String? = nil, _ projectID: String? = nil) -> Chat {
        Chat(id: id, title: id, status: "idle", updatedAt: "2026-09-01T00:00:00Z", project: project, projectID: projectID)
    }
    static func main() throws {
        let mac = [Project(id: "p1", name: "Trips"), Project(id: "p2", name: "trips"), Project(id: "p3", name: "Empty"), Project(id: "p4", name: "Old", archived: true)]
        let chats = [chat("a", "Trips", "p1"), chat("b", "Trips", "p1"), chat("c", "trips", "p2"), chat("d"), chat("e", "Old", "p4")]
        let list = ProjectList(mac, sessions: chats)
        check(list.items.map(\.id) == ["p3", "p4", "p1", "p2"], "by name, then ID: \(list.items.map(\.id))")
        check(list.items.map(\.count) == [0, 1, 2, 1] && list.all == 5 && list.none == 1 && list.isComplete, "counts, also for an empty one")
        check(list.items.filter(\.twin).map(\.id) == ["p1", "p2"], "two with one name are marked")
        func shown(_ scope: Scope) -> [String] { chats.filter { ProjectList.holds(scope, $0) }.map(\.id) }
        check(shown(.project("p1")) == ["a", "b"] && shown(.project("p2")) == ["c"], "each has only its own sessions")
        check(shown(.none) == ["d"] && shown(.all).count == 5 && shown(.project("p3")).isEmpty, "no project, all, empty")
        check(list.matching(" TRI ", archived: false).map(\.id) == ["p1", "p2"] && list.matching("", archived: true).map(\.id) == ["p4"] && list.matching("zzz", archived: false).isEmpty, "search")

        // Renamed on the Mac: the session list knows first. The choice is by ID, so it stays.
        let renamed = ProjectList(mac, sessions: [chat("a", "Japan", "p1")])
        check(renamed.project(.project("p1"))?.name == "Japan" && !renamed.isGone(.project("p1")), "renamed")
        // Removed: Aside takes its sessions out. The choice isn't silently another one.
        let removed = ProjectList(Array(mac.dropFirst()), sessions: [chat("a"), chat("c", "trips", "p2")])
        check(removed.isGone(.project("p1")) && !removed.isGone(.none) && !removed.isGone(.all) && removed.upgraded(.project("p1")) == .project("p1"), "removed")
        check(ProjectList(mac, sessions: [chat("n", "New", "p9")]).items.contains { $0.id == "p9" && $0.count == 1 }, "a new one, before the list has it")

        // A helper before Projects: names only.
        let before = ProjectList(nil, sessions: [chat("a", "Trips"), chat("b", "Trips"), chat("d")])
        check(!before.isComplete && before.items.map(\.id) == ["name:Trips"] && before.items[0].count == 2 && before.none == 1, "by name when there is nothing else")
        check(ProjectList.holds(.project("name:Trips"), chat("a", "Trips")) && !ProjectList.holds(.project("name:Trips"), chat("a", "Trips", "p1")), "a name never passes for an ID")
        let one = [Project(id: "p1", name: "Trips"), Project(id: "p3", name: "Empty")]
        check(ProjectList(one, sessions: []).upgraded(.project("name:Trips")) == .project("p1"), "after the Mac's update, the same project")
        let two = [Project(id: "p1", name: "Trips"), Project(id: "p2", name: "Trips")]
        check(ProjectList(two, sessions: []).upgraded(.project("name:Trips")) == .project("name:Trips"), "never a guess between two")

        // The list is fetched again after a failure, or from a helper that was older, once sessions carry IDs. Not over and over before that.
        let fresh = [chat("a", "Trips", "p1")], plain = [chat("a", "Trips"), chat("d")]
        check(ProjectList.needsFetch(nil, failed: false, sessions: plain), "the first time")
        check(!ProjectList.needsFetch(nil, failed: true, sessions: plain) && !ProjectList.needsFetch(nil, failed: true, sessions: []), "an older helper isn't asked again and again")
        check(ProjectList.needsFetch(nil, failed: true, sessions: fresh), "after a failure or an older helper, sessions with an ID ask again")
        check(!ProjectList.needsFetch(mac, failed: false, sessions: chats) && ProjectList.needsFetch(one, failed: false, sessions: chats), "a list that lacks a session's project, or has it under another name")

        // An older saved list or helper has no ID, and the choice survives being saved.
        let old = try JSONDecoder().decode(Chat.self, from: Data(#"{"id":"a","title":"A","status":"idle","updatedAt":"","project":"Trips"}"#.utf8))
        check(old.projectID == nil && old.projectKey == "name:Trips", "decodes without an ID")
        for scope in [Scope.all, .none, .project("p1")] { check(try JSONDecoder().decode(Scope.self, from: JSONEncoder().encode(scope)) == scope, "saved") }
        print("ok")
    }
}
