import Foundation
import os

// Several Macs on one device: migration, storage, and two helpers on loopback. Nothing here touches a real Keychain.
final class Memory: Secrets {
    var items: [String: Data] = [:]
    var locked = false, failWrites = 0, failDeletes = false
    func read(_ account: String) throws -> Data? { if locked { throw ConnectionError("locked") }; return items[account] }
    func write(_ account: String, _ data: Data) throws {
        if failWrites > 0 { failWrites -= 1; throw ConnectionError("full") }
        items[account] = data
    }
    func delete(_ account: String) -> Bool { if !failDeletes { items[account] = nil }; return !failDeletes }
    func accounts() throws -> [String] { if locked { throw ConnectionError("locked") }; return Array(items.keys) }
}

@main struct MacsTest {
    static func check(_ ok: Bool, _ what: String) { if !ok { print("FAILED:", what); exit(1) } }

    @MainActor static func main() async throws {
        try storage()
        try leftovers()
        notices()
        ways()
        try await watching()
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
        // Your route rules are saved with their Mac.
        macs.allow(b.pin, RouteRules(local: false, anywhere: false, first: .vpn))
        check(open().current?.routes == RouteRules(local: false, anywhere: false, first: .vpn) && Route.to(b.pin).state.withLock { $0.rules.anywhere } == false, "rules stay")
        // A rule that can't be saved counts now, and says that it won't last. It never just looks saved.
        check(macs.unsaved == nil, "nothing to say yet")
        secrets.failWrites = 1
        macs.allow(b.pin, RouteRules(vpn: false))
        check(macs.unsaved?.contains("couldn’t be saved") == true && Route.to(b.pin).state.withLock { !$0.rules.vpn }, "a failed save says so")
        macs.unsaved = nil; secrets.locked = true
        macs.allow(b.pin, RouteRules(local: false, anywhere: false, first: .vpn)); macs.rename(b.pin, "Another")
        check(macs.unsaved != nil && Route.to(b.pin).state.withLock { !$0.rules.local }, "a locked Keychain too")
        secrets.locked = false; macs.unsaved = nil
        macs.rename(b.pin, "Office"); check(macs.unsaved == nil && open().current?.name == "Office" && open().current?.routes?.local == false, "and saved the next time")
        // A tapped notification: only its own Mac, though both have a session with this ID.
        try macs.add(a); macs.select(a.pin)
        check(Route.to(a.pin).state.withLock { $0.rules.isDefault }, "and are nobody else's")
        macs.follow(Tap(mac: b.pin, session: "same-id"))
        check(macs.current?.id == b.pin && macs.takeTap(for: a.pin) == nil, "the other Mac's screen doesn't take it")
        check(macs.takeTap(for: b.pin)?.session == "same-id" && macs.takeTap(for: b.pin) == nil, "its own does, once")
        macs.select(a.pin); macs.remove(b.pin)
        macs.follow(Tap(mac: b.pin, session: "same-id"))
        check(macs.tapLost && macs.current?.id == a.pin && macs.takeTap(for: a.pin) == nil, "a removed Mac's opens nothing, and says so")
        // Tapped while the Keychain is locked: it waits.
        secrets.locked = true
        let late = open()
        late.follow(Tap(mac: a.pin, session: "later"))
        check(!late.tapLost && late.takeTap(for: "x") == nil, "not lost yet")
        secrets.locked = false; late.load()
        check(late.current?.id == a.pin && late.takeTap(for: a.pin)?.session == "later", "opened once it can be read")
        secrets.failDeletes = true; macs.remove(a.pin); check(macs.unsaved != nil && open().all.count == 1, "a pairing that couldn't be deleted says it will be back")
        secrets.failDeletes = false; macs.unsaved = nil; macs.load()
        macs.remove(a.pin)
        check(macs.unsaved == nil && macs.all.isEmpty && open().all.isEmpty && open().current == nil, "the last one")
        Route.forget(b.pin)
    }

    // The old items can't be deleted after the move: they must never bring back a Mac you removed, or an access you replaced.
    @MainActor static func leftovers() throws {
        let name = "farside-macs-test-\(UUID().uuidString)", defaults = UserDefaults(suiteName: name)!
        let folder = URL.temporaryDirectory.appending(path: name)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { defaults.removePersistentDomain(forName: name); try? FileManager.default.removeItem(at: folder) }
        let a = API(hosts: ["10.0.0.2"], port: 47518, pin: String(repeating: "a", count: 64), code: "token-a"), secrets = Memory()
        func open() -> Macs { Macs(secrets: secrets, defaults: defaults, caches: folder) }
        func legacy() throws { secrets.items = ["paired-mac": try JSONEncoder().encode(a), "anywhere": Data("tunnel keys".utf8)] }

        // Removed after a move that couldn't delete: it stays removed.
        try legacy(); secrets.failDeletes = true
        var macs = open()
        check(macs.all.count == 1 && macs.unsaved != nil && secrets.items["paired-mac"] != nil, "a move that couldn't delete the old items says so")
        secrets.failDeletes = false
        macs.remove(a.pin)
        check(secrets.items.isEmpty && open().all.isEmpty, "a removed Mac doesn't come back from the old items")
        // Paired again after such a move: the new access stays.
        try legacy(); secrets.failDeletes = true
        macs = open()
        secrets.failDeletes = false
        try macs.add(API(hosts: a.hosts, port: a.port, pin: a.pin, code: "token-new"))
        check(secrets.items["paired-mac"] == nil && secrets.items["anywhere"] == nil, "pairing again ends the old items")
        check(open().current?.api.code == "token-new", "and the old access doesn't replace the new one")
        // A leftover that can't be deleted yet is tried again, and the Mac stays.
        try legacy(); secrets.failDeletes = true; _ = open(); secrets.failDeletes = false
        check(open().all.count == 1 && secrets.items["paired-mac"] == nil && open().unsaved == nil, "the next launch finishes the move")
    }

    // Delivered notices carry session titles and replies: a removed Mac's go with it, and only its own.
    static func notices() {
        let shown: [(id: String, mac: String?)] = [("1", "a"), ("2", "b"), ("3", "a"), ("4", nil)]
        check(Macs.notices(of: "a", in: shown) == ["1", "3"] && Macs.notices(of: "c", in: shown).isEmpty, "only that Mac's notices")
    }

    // Which network carries a connection, from made-up interfaces.
    static func ways() {
        let wifi = Interface(name: "en0", address: "192.168.1.20", mask: "255.255.255.0"), cell = Interface(name: "pdp_ip0", address: "10.20.30.40", mask: "255.255.255.255")
        let wire = Interface(name: "utun3", address: "10.8.0.2", mask: "255.255.255.0")
        let tail = [Interface(name: "utun4", address: "100.101.102.103"), Interface(name: "utun4", address: "fd7a:115c:a1e0::1", mask: "ffff:ffff:ffff::")]
        let other = Interface(name: "utun5", address: "100.70.1.1")
        check(Interface.transport(from: "192.168.1.20", [wifi, wire] + tail) == .local, "Wi-Fi")
        check(Interface.transport(from: "10.8.0.2", [wifi, wire] + tail) == .vpn, "a VPN")
        check(Interface.transport(from: "100.101.102.103", [wifi, wire] + tail) == .tailscale, "Tailscale, by its own address range")
        check(Interface.transport(from: "100.70.1.1", [wifi, other] + tail) == .vpn, "100.64/10 alone isn't Tailscale")
        check(Interface.transport(from: "10.20.30.40", [cell]) == .direct && Interface.transport(from: nil, [wifi]) == .direct && Interface.transport(from: "1.2.3.4", [wifi]) == .direct, "neutral when it can't be told")
        check(Interface.expected(to: "192.168.1.9", [wifi, wire]) == .local && Interface.expected(to: "10.8.0.1", [wifi, wire]) == .vpn, "by network")
        check(Interface.expected(to: "100.99.1.1", [wifi] + tail) == .tailscale && Interface.expected(to: "100.99.1.1", [cell]) == nil && Interface.expected(to: "172.16.0.4", [wifi]) == nil, "unknown stays unknown")

        // Another network, or only other addresses on the same one.
        func v6(_ a: String, _ name: String = "en0") -> Interface { Interface(name: name, address: a, mask: "ffff:ffff:ffff:ffff::") }
        let home6 = Interface.networks([wifi, v6("2001:db8::1"), v6("fe80::1")])
        check(home6 == Interface.networks([v6("2001:db8::77"), v6("2001:db8::78"), wifi]), "a new IPv6 address is no new network")
        check(home6 != Interface.networks([wifi, v6("2001:db8::1")] + tail) && home6 != Interface.networks([cell, v6("2001:db8::9", "pdp_ip0")]), "a VPN and mobile data are")
        check(home6 != Interface.networks([Interface(name: "en0", address: "192.168.9.20", mask: "255.255.255.0"), v6("2001:db8::1")]), "so is another Wi-Fi")
        check(home6 != Interface.networks([wifi, v6("2001:db8:0:9::1")]), "also one that gives out the same IPv4 address")

        let normal = RouteRules(), vpnOnly = RouteRules(local: false, anywhere: false), home = RouteRules(vpn: false)
        check(normal.isDefault && [.local, .tailscale, .vpn, .anywhere, .direct].allSatisfy(normal.allows), "the default allows what it always did")
        check(!vpnOnly.allows(.local) && !vpnOnly.allows(.direct) && !vpnOnly.allows(.anywhere) && vpnOnly.allows(.tailscale) && vpnOnly.allows(.vpn), "VPN only")
        check(!vpnOnly.tries("192.168.1.9", [wifi] + tail) && vpnOnly.tries("100.99.1.1", [wifi] + tail), "the local network isn't even tried")
        check(!home.tries("100.99.1.1", [wifi] + tail) && home.tries("192.168.1.9", [wifi] + tail), "and the other way round")
        check((1...20).allSatisfy { (1.5...75).contains(Backoff.delay($0)) } && Backoff.delay(1, random: 1) == 2 && Backoff.delay(5, random: 1) == 32 && Backoff.delay(99, random: 1) == 60, "bounded waits")
    }

    // Two Macs, watched on their own, with no network and no real waiting.
    @MainActor static func watching() async throws {
        let name = "farside-reach-test-\(UUID().uuidString)", defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name); Route.report = { _, _, _ in } }
        let a = API(hosts: ["10.0.0.2"], port: 1, pin: "aa", code: ""), b = API(hosts: ["10.0.0.3"], port: 1, pin: "bb", code: "")
        Route.paired.withLock { $0 = ["aa", "bb"] }
        let down = OSAllocatedUnfairLock<[String: ConnectionError.Reason]>(initialState: ["bb": .unreachable])
        let asked = OSAllocatedUnfairLock<[String]>(initialState: []), waits = OSAllocatedUnfairLock<[Double]>(initialState: [])
        let hang = OSAllocatedUnfairLock(initialState: false)
        let reach = Reach(defaults: defaults, wait: { s in waits.withLock { $0.append(s) }; try await Task.sleep(for: .milliseconds(5)) }, ask: { api in
            asked.withLock { $0.append(api.pin) }
            if api.pin == "bb", hang.withLock({ $0 }) { try await Task.sleep(for: .seconds(30)) }
            if let reason = down.withLock({ $0[api.pin] }) { throw ConnectionError("x", reason) }
        })
        var back: [String] = []
        reach.returned = { back.append($0) }
        func settle(_ ms: Int = 60) async throws { try await Task.sleep(for: .milliseconds(ms)) }

        reach.check(b); reach.check(a)
        check(reach.status == ["aa": .checking, "bb": .checking], "checking")
        try await settle(250)
        check(reach.status["aa"]?.isConnected == true && reach.status["bb"] == .unreachable, "one that is away doesn't hold up the other")
        check(reach.lastContact("aa") != nil && reach.lastContact("bb") == nil, "the last contact is each Mac's own")
        check(reach.isFresh("aa") && !reach.isFresh("aa", now: .now + 600) && !reach.isFresh("bb"), "an answer gets old")
        check(asked.withLock { $0.filter { $0 == "bb" }.count } == Backoff.tries && waits.withLock { $0.allSatisfy { $0 <= 75 } }, "it stops asking after a while")
        check(asked.withLock { $0.filter { $0 == "aa" }.count } == 1 && back.isEmpty, "and a reachable one is asked once")

        // B is back: found by Retry, told once.
        down.withLock { $0["bb"] = nil }
        reach.check(b); try await settle()
        check(reach.status["bb"]?.isConnected == true && back == ["bb"], "back")
        // Or by an ordinary request.
        reach.heard("bb", .unreachable, began: .now); reach.heard("bb", .connected(.local), began: .now)
        check(reach.status["bb"] == .connected(.local) && back == ["bb", "bb"], "back, by a request")

        // Wrong pairing or certificate: not a network problem, and no use in asking again.
        for reason in [ConnectionError.Reason.signedOut, .otherCertificate, .notAllowed] {
            asked.withLock { $0 = [] }; down.withLock { $0["bb"] = reason }
            reach.check(b); try await settle()
            check(reach.status["bb"] == reason.status && asked.withLock { $0 } == ["bb"], "\(reason) is its own status, asked once")
        }
        down.withLock { $0["bb"] = nil }; back = []

        // Wi-Fi to mobile data while B's check hangs: a late answer from the old network changes nothing.
        hang.withLock { $0 = true }; reach.check(b); try await settle(20)
        let old = Date.now
        a.route.state.withLock { ($0.found, $0.base, $0.sending) = ("192.168.1.9", URL(string: "https://192.168.1.9:1/"), 1) }
        hang.withLock { $0 = false }
        try await settle(5)
        reach.networkChanged([a, b]); try await settle()
        check(a.route.state.withLock { $0.found == nil && $0.base == nil && $0.sending == 1 }, "old addresses are void; a message under way isn't")
        check(reach.status["aa"]?.isConnected == true && reach.status["bb"]?.isConnected == true && Set(back) == ["aa", "bb"], "both are asked again and load again")
        reach.heard("aa", .unreachable, began: old)
        check(reach.status["aa"]?.isConnected == true, "a stale failure is ignored")
        reach.forget("bb"); Route.paired.withLock { $0 = ["aa"] }
        reach.heard("bb", .connected(.local), began: .now)
        check(reach.status["bb"] == nil && reach.lastContact("bb") == nil, "a removed Mac stays removed")
        reach.stop("aa")
        Route.forget("aa"); Route.forget("bb")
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

        // A slow request that began on the old network and ends after the change: it doesn't bring the old address back.
        async let late = b.act("new", id: nil, prompt: "slow late", model: nil)
        try await Task.sleep(for: .milliseconds(400))
        b.route.networkChanged()
        _ = try await late
        check(b.route.state.withLock { $0.base == nil && $0.found == nil && !$0.tunnelled }, "an answer from before a change of network writes nothing back")
        _ = try await b.sessions()
        check(b.route.state.withLock { $0.base?.port } == b.port, "and the next one does")

        // Your rules, with loopback as Wi-Fi, a VPN, or something unknown.
        let heard = OSAllocatedUnfairLock<[MacStatus]>(initialState: [])
        Route.report = { mac, status, _ in if mac == a.pin { heard.withLock { $0.append(status) } } }
        func on(_ interface: String?, _ rules: RouteRules, _ prompt: String) async -> Result<String?, Error> {
            Interface.current = { interface.map { [Interface(name: $0, address: "127.0.0.1")] } ?? [] }
            a.route.state.withLock { $0.rules = rules }; heard.withLock { $0 = [] }
            do { return .success(try await a.act("new", id: nil, prompt: prompt, model: nil).answer) } catch { return .failure(error) }
        }
        func refused(_ r: Result<String?, Error>) -> Bool { if case .failure(let e) = r { (e as? ConnectionError)?.reason == .unreachable } else { false } }
        let vpnOnly = RouteRules(local: false, anywhere: false)
        check((try? await on("en0", RouteRules(), "wifi").get()) == "A: wifi" && heard.withLock { $0 } == [.connected(.local)], "verified: local network")
        check((try? await on("utun4", vpnOnly, "vpn").get()) == "A: vpn" && heard.withLock { $0 } == [.connected(.vpn)], "VPN only, over a VPN")
        check(refused(await on("en0", vpnOnly, "leak-1")), "VPN only never goes over Wi-Fi")
        check(refused(await on(nil, vpnOnly, "leak-2")), "nor over something unknown")
        check((try? await on(nil, RouteRules(), "unknown").get()) == "A: unknown" && heard.withLock { $0 } == [.connected(.direct)], "without rules, a neutral label")
        check(refused(await on("utun4", RouteRules(vpn: false), "leak-3")), "no VPN means none")
        // Connect from Anywhere: a "tunnel" to A, whose own address doesn't answer.
        let far = API(hosts: a.hosts, port: 9, pin: a.pin, code: a.code), tunnels = OSAllocatedUnfairLock(initialState: 0)
        Tunnel.port = { [port = a.port] mac in tunnels.withLock { $0 += 1 }; return mac == a.pin ? port : nil }
        a.route.state.withLock { $0 = .init() }
        check(try await far.act("new", id: nil, prompt: "far", model: nil).answer == "A: far" && heard.withLock { $0.last } == .connected(.anywhere), "allowed: through Connect from Anywhere")
        a.route.state.withLock { $0.rules.anywhere = false }; tunnels.withLock { $0 = 0 }
        do { _ = try await far.act("new", id: nil, prompt: "leak-4", model: nil); check(false, "used a way you shut out") }
        catch { check(tunnels.withLock { $0 } == 0 && (error as? ConnectionError)?.reason == .unreachable, "not allowed: not even asked for") }
        // Nothing allowed is there at all.
        Interface.current = { [Interface(name: "en0", address: "127.0.0.2", mask: "255.0.0.0")] }
        a.route.state.withLock { $0.rules = vpnOnly }
        do { _ = try await a.sessions(); check(false, "no way was allowed") } catch { check((error as? ConnectionError)?.reason == .notAllowed, "says so") }
        Interface.current = { [Interface(name: "en0", address: "127.0.0.1")] }; Tunnel.port = nil
        a.route.state.withLock { $0 = .init() }

        // The line drops after a message reached the Mac: nobody knows, so it is never sent again, also not once it is back.
        do { _ = try await a.act("new", id: nil, prompt: "lost", model: nil); check(false, "no answer came") }
        catch { check(error.localizedDescription.contains("Check the chat"), "says to look: \(error.localizedDescription)") }
        try await a.check(); _ = try await a.sessions()
        Route.report = { _, _, _ in }

        // A is off, and its address now belongs to B: nothing of A's is sent there, and nothing says A has a new certificate.
        let stray = API(hosts: a.hosts, port: b.port, pin: a.pin, code: a.code)
        Route.forget(a.pin)
        do { _ = try await stray.act("new", id: nil, prompt: "for A", model: nil); check(false, "sent to the wrong Mac") }
        catch { check(error.localizedDescription.contains("Can’t reach"), "offline, not a new certificate: \(error.localizedDescription)") }
        // The same from a Mac that isn't paired is a changed certificate.
        Route.paired.withLock { $0 = [a.pin] }
        do { _ = try await stray.sessions(); check(false, "answered by the wrong Mac") }
        catch { check((error as? ConnectionError)?.reason == .otherCertificate && error.localizedDescription.contains("new security certificate"), "a stranger's certificate: \(error.localizedDescription)") }
        // A's token at B is refused, even with B's certificate.
        do { _ = try await API(hosts: b.hosts, port: b.port, pin: b.pin, code: a.code).sessions(); check(false, "A's token worked at B") }
        catch { check((error as? ConnectionError)?.reason == .signedOut && error.localizedDescription.contains("Pairing expired"), "each token works at its own Mac") }
        // Connect from Anywhere asks for its own Mac's tunnel only.
        let asked = OSAllocatedUnfairLock<[String]>(initialState: [])
        Tunnel.port = { mac in asked.withLock { $0.append(mac) }; return nil }
        _ = try? await stray.sessions()
        check(Set(asked.withLock { $0 }) == [a.pin], "only A's tunnel is asked for")
    }
}
