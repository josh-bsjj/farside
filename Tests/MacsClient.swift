import Foundation
import os

// Several Macs on one device: migration, storage, and two helpers on loopback. Nothing here touches a real Keychain.
final class Memory: Secrets {
    var items: [String: Data] = [:]
    var locked = false, failWrites = 0
    func read(_ account: String) throws -> Data? { if locked { throw ConnectionError("locked") }; return items[account] }
    func write(_ account: String, _ data: Data) throws {
        if failWrites > 0 { failWrites -= 1; throw ConnectionError("full") }
        items[account] = data
    }
    func delete(_ account: String) { items[account] = nil }
    func accounts() throws -> [String] { if locked { throw ConnectionError("locked") }; return Array(items.keys) }
}

@main struct MacsTest {
    static func check(_ ok: Bool, _ what: String) { if !ok { print("FAILED:", what); exit(1) } }

    @MainActor static func main() async throws {
        try storage()
        let lines = [readLine()!, readLine()!]
        try await network(lines)
        print("ok")
    }

    @MainActor static func storage() throws {
        let name = "farside-macs-test-\(UUID().uuidString)", defaults = UserDefaults(suiteName: name)!
        let folder = URL.temporaryDirectory.appending(path: name)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { defaults.removePersistentDomain(forName: name); try? FileManager.default.removeItem(at: folder) }
        let a = API(hosts: ["10.0.0.2"], port: 47518, pin: String(repeating: "a", count: 64), code: "token-a")
        let b = API(hosts: ["10.0.0.3"], port: 47518, pin: String(repeating: "b", count: 64), code: "token-b")
        let oldCache = folder.appending(path: "farside-saved.json"), secrets = Memory()
        func open() -> Macs { Macs(secrets: secrets, defaults: defaults, caches: folder) }

        check(open().all.isEmpty && open().current == nil && open().problem == nil, "a new install has no Mac")

        // As a Farside for one Mac left it.
        let legacy = try JSONEncoder().encode(a), keys = Data("tunnel keys".utf8)
        secrets.items = ["paired-mac": legacy, "anywhere": keys, "device-id": Data("x".utf8)]
        try Data("sessions".utf8).write(to: oldCache)
        // A Keychain that can't be read, or a save that fails, loses nothing and shows no Welcome screen.
        secrets.locked = true
        check(open().problem != nil && open().all.isEmpty, "locked is a problem, not an empty app")
        secrets.locked = false
        secrets.failWrites = 1
        check(open().problem != nil, "a failed save is a problem")
        check(secrets.items["paired-mac"] == legacy && secrets.items["anywhere"] == keys && FileManager.default.fileExists(atPath: oldCache.path), "and keeps the old pairing")
        var macs = open()
        check(macs.all.count == 1 && macs.current?.api == a && macs.problem == nil, "the old pairing is the first Mac, with the same access")
        check(secrets.items["paired-mac"] == nil && secrets.items["anywhere"] == nil && secrets.items["device-id"] != nil, "the old items are gone, others stay")
        check(secrets.items[Macs.remoteAccount(a.pin)] == keys, "its Connect from Anywhere keys moved")
        check((try? String(contentsOf: Macs.cache(a.pin, in: folder), encoding: .utf8)) == "sessions" && !FileManager.default.fileExists(atPath: oldCache.path), "its saved list moved")
        check(defaults.string(forKey: Macs.updates) == a.pin, "its update channel is still its own")
        check(open().all == macs.all, "nothing to do the second time")
        // A crash after the copy, before the old item went: the same again. And an older Farside that paired anew in between.
        secrets.items["paired-mac"] = legacy
        check(open().all.count == 1, "no second entry after a crash")
        secrets.items["paired-mac"] = try JSONEncoder().encode(API(hosts: a.hosts, port: a.port, pin: a.pin, code: "token-new"))
        check(open().current?.api.code == "token-new", "the newer access wins")

        // A second Mac.
        macs = open()
        macs.rename(a.pin, "MacBook", chosen: false)
        try macs.add(b)
        check(macs.all.count == 2 && macs.current?.id == b.pin, "a new Mac is shown")
        check(secrets.items["mac:" + a.pin] != secrets.items["mac:" + b.pin] && Macs.cache(a.pin) != Macs.cache(b.pin), "nothing is shared")
        macs.rename(b.pin, "mini\n", chosen: false); macs.rename(b.pin, "Office"); macs.rename(b.pin, "Its own name", chosen: false); macs.rename(b.pin, "  ")
        check(macs.current?.name == "Office", "your name for it stays")
        macs.select("nobody")
        check(macs.current?.id == b.pin, "an unknown Mac is never shown")
        macs.select(a.pin)
        check(open().current?.id == a.pin && open().all.map(\.name) == ["MacBook", "Office"], "the choice and names are saved")

        // The same Mac again.
        secrets.items[Macs.remoteAccount(a.pin)] = keys; secrets.items[Macs.remoteAccount(b.pin)] = keys
        try macs.add(API(hosts: ["10.0.0.9"], port: 47518, pin: a.pin, code: "token-again"))
        check(macs.all.count == 2 && macs.current?.api.code == "token-again" && macs.current?.name == "MacBook", "pairing again replaces the access only")
        check(secrets.items[Macs.remoteAccount(a.pin)] == nil && secrets.items[Macs.remoteAccount(b.pin)] == keys, "and ends only that Mac's way in")
        // A failed save leaves the list as it was.
        let before = macs.all
        secrets.failWrites = 1
        check((try? macs.add(API(hosts: ["10.0.0.4"], port: 47518, pin: String(repeating: "c", count: 64), code: "c"))) == nil && macs.all == before, "no half-added Mac")

        try Data("a".utf8).write(to: Macs.cache(a.pin, in: folder)); try Data("b".utf8).write(to: Macs.cache(b.pin, in: folder))
        Route.to(a.pin).state.withLock { $0.found = "10.0.0.9" }; Route.to(b.pin).state.withLock { $0.found = "10.0.0.3" }
        macs.remove(a.pin)
        check(macs.all.map(\.id) == [b.pin] && macs.current?.id == b.pin, "removing one leaves the other")
        check(!secrets.items.keys.contains { $0.contains(a.pin) } && secrets.items["mac:" + b.pin] != nil && secrets.items[Macs.remoteAccount(b.pin)] == keys, "only its secrets go")
        check(!FileManager.default.fileExists(atPath: Macs.cache(a.pin, in: folder).path) && FileManager.default.fileExists(atPath: Macs.cache(b.pin, in: folder).path), "only its saved list goes")
        check(Route.to(a.pin).state.withLock { $0.found } == nil && Route.to(b.pin).state.withLock { $0.found } == "10.0.0.3", "only its route goes")
        check(defaults.string(forKey: Macs.updates) == nil && !Route.paired.withLock { $0.contains(a.pin) }, "and its update channel")
        macs.remove(b.pin)
        check(macs.all.isEmpty && open().all.isEmpty && open().current == nil, "the last one")
        Route.forget(b.pin)
    }

    // Two helpers, "A" and "B", on two ports. Both answer on 127.0.0.1, as two Macs on one network do on theirs.
    @MainActor static func network(_ lines: [String]) async throws {
        struct Setup: Decodable { let hosts: [String], port: Int, pin, code: String }
        var apis: [API] = []
        for line in lines {
            let s = try JSONDecoder().decode(Setup.self, from: Data(line.utf8))
            apis.append(API(hosts: s.hosts, port: s.port, pin: s.pin, code: s.code))
        }
        let (a, b) = (apis[0], apis[1])
        Route.paired.withLock { $0 = [a.pin, b.pin] }
        // Requests to both at once: each reply comes from its own Mac.
        for _ in 0..<3 {
            async let fromA = a.sessions(), fromB = b.sessions()
            let (x, y) = try await (fromA, fromB)
            check(x.map(\.title) == ["A"] && y.map(\.title) == ["B"], "each Mac's own sessions")
        }
        let names = [try await a.macName(), try await b.macName()]
        check(names == ["A", "B"], "each Mac names itself")
        // A slow message to A, and B is used meanwhile: the message still ends at A.
        async let slow = a.act("new", id: nil, prompt: "slow", model: nil)
        for _ in 0..<3 { check(try await b.act("new", id: nil, prompt: "quick", model: nil).answer == "B: quick", "B answers meanwhile") }
        check(try await slow.answer == "A: slow", "the message sent before the switch reached A")
        // Live video goes to where videoStart reached its own Mac.
        check(a.route.state.withLock { $0.base?.port } == a.port && b.route.state.withLock { $0.base?.port } == b.port, "routes are separate")

        // A is off, and its address now belongs to B: nothing of A's is sent there, and nothing says A has a new certificate.
        let stray = API(hosts: a.hosts, port: b.port, pin: a.pin, code: a.code)
        Route.forget(a.pin)
        do { _ = try await stray.act("new", id: nil, prompt: "for A", model: nil); check(false, "sent to the wrong Mac") }
        catch { check(error.localizedDescription.contains("Can’t reach"), "offline, not a new certificate: \(error.localizedDescription)") }
        // The same from a Mac that isn't paired is a changed certificate.
        Route.paired.withLock { $0 = [a.pin] }
        do { _ = try await stray.sessions(); check(false, "answered by the wrong Mac") }
        catch { check(error.localizedDescription.contains("new security certificate"), "a stranger's certificate: \(error.localizedDescription)") }
        // A's token at B is refused, even with B's certificate.
        do { _ = try await API(hosts: b.hosts, port: b.port, pin: b.pin, code: a.code).sessions(); check(false, "A's token worked at B") }
        catch { check(error.localizedDescription.contains("Pairing expired"), "each token works at its own Mac") }
        // Connect from Anywhere asks for its own Mac's tunnel only.
        let asked = OSAllocatedUnfairLock<[String]>(initialState: [])
        Tunnel.port = { mac in asked.withLock { $0.append(mac) }; return nil }
        _ = try? await stray.sessions()
        check(Set(asked.withLock { $0 }) == [a.pin], "only A's tunnel is asked for")
    }
}
