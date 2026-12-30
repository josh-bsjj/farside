import Foundation
import os

// Alerts on the app's side (iOS/Push.swift): what an alert opens, when it is quiet, and what each Mac was told. All made up.
final class Memory: Secrets {
    var items: [String: Data] = [:]
    func read(_ account: String) throws -> Data? { items[account] }
    func write(_ account: String, _ data: Data) throws { items[account] = data }
    func delete(_ account: String) -> Bool { items[account] = nil; return true }
    func accounts() throws -> [String] { Array(items.keys) }
}

@main struct PushTest {
    static func check(_ ok: Bool, _ what: String) { if !ok { print("FAILED:", what); exit(1) } }

    @MainActor static func main() async throws {
        let args = CommandLine.arguments
        // The same value as Mac/push.mjs makes.
        var choice = PushChoice()
        choice.secret = args[1]
        check(choice.conversation(args[2]) == args[3], "both sides name a session alike")
        // What really signed programs say: for push on either server, without it, and unsigned.
        check(args[4...].map { SignedPush.environment(in: try! Data(contentsOf: URL(fileURLWithPath: $0))) ?? "none" } == ["sandbox", "production", "none", "none", "sandbox"], "the signature decides")
        for junk in [Data(), Data([1, 2, 3]), Data(repeating: 0xCA, count: 64), Data([0xCF, 0xFA, 0xED, 0xFE] + [UInt8](repeating: 0xFF, count: 60))] { check(SignedPush.environment(in: junk) == nil, "junk says nothing") }
        alerts()
        try await syncing()
        print("ok")
    }

    @MainActor static func alerts() {
        let a = API(hosts: [], port: 1, pin: "aaaa", code: "1"), b = API(hosts: [], port: 1, pin: "bbbb", code: "2")
        let macs = [PairedMac(api: a, name: "A", push: PushChoice(on: true)), PairedMac(api: b, name: "B", push: PushChoice(on: true)), PairedMac(api: API(hosts: [], port: 1, pin: "cccc", code: ""), name: "C")]
        let (one, two) = (macs[0].push!, macs[1].push!)
        check(one.route != two.route && one.secret != two.secret && one.route.count == 32 && one.secret.count == 64, "random, for each Mac")
        check(one.conversation("same-id") != two.conversation("same-id"), "one session ID on two Macs is two conversations")
        func info(_ route: Any?, _ talk: Any?) -> [AnyHashable: Any] { var f: [String: Any] = [:]; f["route"] = route; f["conversation"] = talk; return ["aps": ["alert": "x"], "farside": f] }
        let alert = PushAlert(info(two.route, two.conversation("same-id")))!
        check(alert.mac(in: macs)?.id == "bbbb", "from B, whichever Mac is on screen")
        check(alert.isInView(macs: macs, shown: "bbbb", session: "same-id"), "quiet: you are looking at it")
        check(!alert.isInView(macs: macs, shown: "bbbb", session: "same-id", onSessions: false), "shown: the session is open, but another tab is in front")
        check(!alert.isInView(macs: macs, shown: "aaaa", session: "same-id"), "not for the other Mac's session with that ID")
        check(!alert.isInView(macs: macs, shown: "bbbb", session: "other") && !alert.isInView(macs: macs, shown: "bbbb", session: nil) && !alert.isInView(macs: macs, shown: nil, session: nil), "shown otherwise")
        let test = PushAlert(info(one.route, nil))!
        check(test.conversation == nil && !test.isInView(macs: macs, shown: "aaaa", session: "s"), "a test always shows")
        for bad in [info(nil, nil), info("https://evil.example", nil), info("../../x", nil), info(String(repeating: "G", count: 32), nil), info(12, nil), [:], ["farside": "x"]] as [[AnyHashable: Any]] { check(PushAlert(bad) == nil, "not one of ours") }
        check(PushAlert(info(one.route, "https://evil.example"))?.conversation == nil && PushAlert(info(String(repeating: "0", count: 32), nil))!.mac(in: macs) == nil, "no address, no unknown Mac")
    }

    @MainActor static func syncing() async throws {
        let suite = "farside-push-test-\(UUID().uuidString)", defaults = UserDefaults(suiteName: suite)!, folder = URL.temporaryDirectory.appending(path: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        let secrets = Memory(), a = API(hosts: ["10.0.0.2"], port: 1, pin: "aaaa", code: "1"), b = API(hosts: ["10.0.0.3"], port: 1, pin: "bbbb", code: "2")
        let macs = Macs(secrets: secrets, defaults: defaults, caches: folder)
        try macs.add(a); try macs.add(b)
        // The Macs' side.
        final class World: @unchecked Sendable {
            var on: [String: PushWish] = [:], log: [String] = [], away = Set<String>(), old = Set<String>(), slow = false, registered = 0, unregistered = 0, configured = true, problem: String?, environments = ["sandbox"], rulesAtOff: RouteRules?, no = false
            func answer(_ api: API) throws -> PushInfo {
                if away.contains(api.pin) { throw ConnectionError("away", .unreachable) }
                if old.contains(api.pin) { var e = ConnectionError("This chat is no longer available."); e.isAnswer = true; throw e }
                return PushInfo(configured: configured, topics: ["com.example.farside": environments], on: on[api.pin] != nil, problem: problem)
            }
        }
        let w = World()
        let ways = Push.Ways(environment: "sandbox", topic: "com.example.farside", register: { w.registered += 1 }, unregister: { w.unregistered += 1 },
            info: { try w.answer($0) },
            set: { api, wish in w.log.append("set \(api.pin)"); if w.slow { try await Task.sleep(for: .milliseconds(80)) }; _ = try w.answer(api); if w.no { var e = ConnectionError("not set up for this build"); e.isAnswer = true; throw e }; w.on[api.pin] = wish; return try w.answer(api) },
            off: { api in w.log.append("off \(api.pin)"); w.rulesAtOff = api.route.state.withLock { $0.rules }; _ = try w.answer(api); w.on[api.pin] = nil; return try w.answer(api) },
            test: { try w.answer($0) })
        let push = Push(macs: macs, ways: ways)
        func mac(_ id: String) -> PairedMac { macs.all.first { $0.id == id }! }
        func settle(_ ms: Int = 40) async throws { try await Task.sleep(for: .milliseconds(ms)) }

        push.start(); check(w.registered == 0 && push.state(mac("aaaa")) == .off && !push.covers("aaaa"), "nothing until you turn it on")
        push.access = .allowed
        push.turn("aaaa", on: true); try await settle()
        check(w.registered == 1 && w.log.isEmpty && push.state(mac("aaaa")) == .waiting(on: true) && !push.covers("aaaa"), "first Apple's token. Until the Mac knows, Farside's own notices go on")
        push.got("t1"); try await settle()
        if case .on = push.state(mac("aaaa")) {} else { check(false, "confirmed: \(push.state(mac("aaaa")))") }
        check(push.covers("aaaa") && !push.covers("bbbb") && w.on["aaaa"]?.token == "t1" && w.on["bbbb"] == nil, "each Mac on its own")
        check(!secrets.items.values.contains { String(decoding: $0, as: UTF8.self).contains("t1") }, "the token isn't kept")
        check(w.on["aaaa"]?.events["routineDone"] == false && w.on["aaaa"]?.events["done"] == true, "the defaults")
        // Another token.
        push.got("t2"); try await settle(); check(w.on["aaaa"]?.token == "t2", "a new token is passed on")
        // Another token while the Mac is away: it only knows the old one, so nothing is claimed, and it is told once it is back.
        w.away = ["aaaa"]; push.got("t3"); try await settle()
        check(w.on["aaaa"]?.token == "t2" && !push.covers("aaaa") && push.state(mac("aaaa")) == .waiting(on: true), "not covered with a token the Mac doesn't know")
        w.away = []; await push.sync("aaaa"); check(w.on["aaaa"]?.token == "t3" && push.covers("aaaa"), "told when it is back")
        // The same token again, as at most launches: still covered while the Mac is away.
        w.away = ["aaaa"]; push.got("t3"); try await settle(); check(push.covers("aaaa"), "the same token is known"); w.away = []
        // The Mac says no.
        w.no = true; push.got("t3"); try await settle(); check(!push.covers("aaaa"), "refused: not covered"); w.no = false; await push.sync("aaaa"); check(push.covers("aaaa"), "and again")
        // B is away: the choice waits, and goes out once it is back.
        w.away = ["bbbb"]; push.turn("bbbb", on: true); try await settle()
        check(push.state(mac("bbbb")) == .waiting(on: true) && !push.covers("bbbb") && push.problem["bbbb"] == "away", "not claimed")
        w.away = []; await push.sync("bbbb"); check(push.covers("bbbb"), "when it can be reached")
        // Off while away isn't off yet.
        w.away = ["bbbb"]; push.turn("bbbb", on: false); try await settle()
        check(push.state(mac("bbbb")) == .waiting(on: false) && w.on["bbbb"] != nil && w.unregistered == 0, "off here, not there")
        w.away = []; await push.sync("bbbb"); check(push.state(mac("bbbb")) == .off && w.on["bbbb"] == nil && w.on["aaaa"] != nil, "off there too, and only there")
        // Quick changes reach the Mac in your order, and the last one counts.
        w.slow = true; w.log = []; push.turn("aaaa", on: false); push.turn("aaaa", on: true); push.want("aaaa", .done, false); push.turn("aaaa", on: false); push.turn("aaaa", on: true); try await settle(400); w.slow = false
        check(w.on["aaaa"]?.events["done"] == false && push.covers("aaaa") && mac("aaaa").push?.synced != nil, "the last choice: \(w.log)")
        // What a Mac says about itself.
        await push.look(mac("aaaa")); w.problem = "key"; await push.look(mac("aaaa"))
        check(push.state(mac("aaaa")) == .trouble("key") && !push.covers("aaaa"), "it can't send: Farside's own notices are back"); w.problem = nil
        w.on["aaaa"] = nil; await push.look(mac("aaaa")); check(w.on["aaaa"] != nil && push.state(mac("aaaa")) != .off, "it had dropped this device: told again")
        w.environments = ["production"]; await push.look(mac("aaaa")); check(push.state(mac("aaaa")) == .otherBuild, "another build's Mac"); w.environments = ["sandbox"]
        w.configured = false; await push.look(mac("bbbb")); check(push.state(mac("bbbb")) == .notSetUp, "no key there"); w.configured = true
        await push.look(mac("aaaa"))
        // Pairing again: the Mac forgot, so it is told again.
        try macs.add(API(hosts: ["10.0.0.2"], port: 1, pin: "aaaa", code: "new")); check(push.state(mac("aaaa")) == .waiting(on: true), "not claimed after pairing again")
        await push.sync("aaaa"); check(push.covers("aaaa"), "and told")
        // Denied in Settings.
        push.access = .denied; check(!push.covers("aaaa"), "denied: nothing arrives, so it covers nothing"); push.access = .allowed
        // A helper before alerts.
        let c = API(hosts: ["10.0.0.4"], port: 1, pin: "cccc", code: "3"); try macs.add(c); w.old = ["cccc"]
        await push.look(mac("cccc")); check(push.state(mac("cccc")) == .oldHelper, "an older helper"); w.old = []
        await push.look(mac("cccc")); check(push.state(mac("cccc")) == .off, "until it is updated")
        w.away = ["cccc"]; await push.look(mac("cccc")); check(push.state(mac("cccc")) == .off, "away isn't old"); w.away = []
        // The choice survives a launch, the token doesn't.
        let next = Push(macs: Macs(secrets: secrets, defaults: defaults, caches: folder), ways: ways); next.access = .allowed
        check(next.token == nil && next.covers("aaaa"), "covered from the start"); w.registered = 0; next.start(); check(w.registered == 1, "and asks Apple again")
        // Removing a Mac tells it.
        let strict = RouteRules(local: false, anywhere: false); macs.allow("aaaa", strict)
        let gone = mac("aaaa"); macs.remove("aaaa"); push.leave(gone); try await settle()
        check(w.rulesAtOff == strict, "by the ways you allowed for it")
        check(w.on["aaaa"] == nil && w.unregistered > 0, "the last one: this device stops too")
        // The default build.
        var bare = ways; bare.environment = nil
        let plain = Push(macs: macs, ways: bare); plain.access = .allowed; w.log = []; w.registered = 0
        plain.turn("bbbb", on: true); plain.start(); try await settle()
        check(!plain.isAvailable && !plain.covers("bbbb") && w.registered == 0 && w.log.isEmpty, "a build without the right does nothing")
    }
}
