import CryptoKit
import Foundation
import Observation

/// Optional alerts through Apple's push service (Mac/push.mjs), for a Farside built with FARSIDE_PUSH (README). Each Mac sends its
/// own, straight to Apple. You turn them on for each Mac, on each device.
enum PushEvent: String, CaseIterable, Sendable {
    case approval, question, handoff, done, failed, routineFailed, routineDone

    var label: String {
        switch self {
        case .approval: "Approvals and confirmations"
        case .question: "Questions"
        case .handoff: "Continue on your Mac"
        case .done: "Task completed"
        case .failed: "Task failed"
        case .routineFailed: "Routine failed"
        case .routineDone: "Routine finished"
        }
    }
    var isOnAtFirst: Bool { self != .routineDone }
}

/// What you chose for one Mac, kept with its pairing. `route` and `secret` are random and only this device and that Mac know
/// them: an alert names the Mac by `route`, and the session by a hash with `secret`.
struct PushChoice: Codable, Hashable, Sendable {
    var on = false
    var events: [String: Bool] = Dictionary(uniqueKeysWithValues: PushEvent.allCases.map { ($0.rawValue, $0.isOnAtFirst) })
    var route = PushChoice.random(16), secret = PushChoice.random(32)
    /// When the Mac last confirmed exactly this choice. nil: it doesn't know yet.
    var synced: Date?
    /// Which of Apple's tokens the Mac confirmed: a hash, never the token. With another one, its alerts go nowhere.
    var told: String?
    static func mark(_ token: String) -> String { SHA256.hash(data: Data(token.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined() }

    static func random(_ bytes: Int) -> String { (0..<bytes).map { _ in String(format: "%02x", UInt8.random(in: .min ... .max)) }.joined() }

    /// The Mac's name for a session in its alerts to this device: `conversation` in Mac/push.mjs.
    func conversation(_ session: String) -> String {
        var key = Data(), rest = secret[...]
        while let byte = UInt8(rest.prefix(2), radix: 16) { key.append(byte); rest = rest.dropFirst(2) }
        return String(HMAC<SHA256>.authenticationCode(for: Data("conversation \(session)".utf8), using: SymmetricKey(data: key)).map { String(format: "%02x", $0) }.joined().prefix(32))
    }
}

struct PushWish: Encodable, Sendable { let token, topic, environment, route, secret: String; let events: [String: Bool] }
struct PushInfo: Decodable, Equatable, Sendable {
    struct Last: Decodable, Equatable, Sendable { let at: Double; let status: String }
    let configured: Bool
    var topics: [String: [String]]?
    let on: Bool
    var problem: String?
    var last: Last?
}
struct PushTarget: Decodable, Sendable { let id: String; let routine: Bool }

/// An alert as it arrives. Nothing in it is an address or a name: without a paired Mac that knows `route`, it opens nothing.
struct PushAlert: Equatable, Sendable {
    let route: String
    let conversation: String?   // nil: a test

    init?(_ info: [AnyHashable: Any]) {
        guard let mine = info["farside"] as? [String: Any], let route = mine["route"] as? String, Self.isHex(route) else { return nil }
        self.route = route
        conversation = (mine["conversation"] as? String).flatMap { Self.isHex($0) ? $0 : nil }
    }
    private static func isHex(_ s: String) -> Bool { s.count == 32 && s.allSatisfy { $0.isHexDigit && !$0.isUppercase } }

    func mac(in macs: [PairedMac]) -> PairedMac? { macs.first { $0.push?.route == route } }
    /// Quiet only while you look at that very session on that Mac. An open session behind another tab is not looked at.
    func isInView(macs: [PairedMac], shown mac: String?, session: String?, onSessions: Bool = true) -> Bool {
        guard onSessions, let conversation, let session, let from = self.mac(in: macs), from.id == mac else { return false }
        return from.push?.conversation(session) == conversation
    }
}

/// The app's own signature says whether it may use push, and which of Apple's two servers its token is for. Not the build
/// configuration, and not the profile: signing again can drop the right.
enum SignedPush {
    static let environment = Bundle.main.executableURL.flatMap { try? Data(contentsOf: $0, options: .mappedIfSafe) }.flatMap(environment)

    /// "sandbox", "production", or nil for an app that wasn't signed for push.
    static func environment(in program: Data) -> String? {
        switch entitlements(in: program)?["aps-environment"] as? String {
        case "development": "sandbox"
        case "production": "production"
        default: nil
        }
    }

    static func entitlements(in file: Data) -> [String: Any]? {
        func big(_ at: Int) -> Int? { read(at, big: true) }
        func little(_ at: Int) -> Int? { read(at, big: false) }
        func read(_ at: Int, big: Bool) -> Int? {
            guard at >= 0, at + 4 <= file.count else { return nil }
            let bytes = file[(file.startIndex + at)..<(file.startIndex + at + 4)].map(Int.init)
            return (big ? bytes : bytes.reversed()).reduce(0) { $0 << 8 | $1 }
        }
        var start = 0
        if big(0) == 0xCAFE_BABE { // several architectures: the arm64 one
            guard let count = big(4), let slice = (0..<min(count, 8)).first(where: { big(8 + $0 * 20) == 0x0100_000C }), let offset = big(8 + slice * 20 + 8) else { return nil }
            start = offset
        }
        guard little(start) == 0xFEED_FACF, let commands = little(start + 16) else { return nil }
        var at = start + 32
        for _ in 0..<min(commands, 1000) {
            guard let kind = little(at), let size = little(at + 4), size >= 8 else { return nil }
            if kind == 0x1D, let offset = little(at + 8) { // LC_CODE_SIGNATURE
                let signature = start + offset
                guard big(signature) == 0xFADE_0CC0, let count = big(signature + 8) else { return nil }
                for slot in 0..<min(count, 64) where big(signature + 12 + slot * 8) == 5 { // the entitlements
                    guard let blob = big(signature + 16 + slot * 8), big(signature + blob) == 0xFADE_7171, let length = big(signature + blob + 4),
                          length > 8, signature + blob + length <= file.count else { return nil }
                    let plist = file.subdata(in: (file.startIndex + signature + blob + 8)..<(file.startIndex + signature + blob + length))
                    return try? PropertyListSerialization.propertyList(from: plist, format: nil) as? [String: Any]
                }
                return nil
            }
            at += size
        }
        return nil
    }
}

/// Keeps each Mac's idea of your choice up to date. The token is only in memory: Apple gives it at each launch.
@MainActor @Observable final class Push {
    enum Access: Equatable { case unknown, notAsked, allowed, denied }
    enum MacState: Equatable {
        case off, on(Date)        // confirmed by the Mac
        case waiting(on: Bool)    // you chose, and the Mac doesn't know yet
        case oldHelper, notSetUp, otherBuild
        case trouble(String)      // the Mac took it, and can't send
    }
    /// How it reaches the system and the Macs. The tests bring their own.
    struct Ways {
        var environment: String?
        var topic: String
        var register: @MainActor () -> Void = {}
        var unregister: @MainActor () -> Void = {}
        var info: (API) async throws -> PushInfo = { try await $0.pushInfo() }
        var set: (API, PushWish) async throws -> PushInfo = { try await $0.pushSet($1) }
        var off: (API) async throws -> PushInfo = { try await $0.pushOff() }
        var test: (API) async throws -> PushInfo = { try await $0.pushTest() }
    }

    let macs: Macs
    var access = Access.unknown
    private(set) var token: String?
    private(set) var info: [String: PushInfo] = [:]
    private(set) var problem: [String: String] = [:]
    private(set) var oldHelpers = Set<String>()
    private(set) var refused: String?   // Apple gave no token
    @ObservationIgnored let ways: Ways
    @ObservationIgnored private var line: [String: Task<Void, Never>] = [:]   // one message to a Mac at a time, in your order

    init(macs: Macs, ways: Ways) { (self.macs, self.ways) = (macs, ways) }

    /// This app wasn't signed for push: the default build, or one signed again without it.
    var isAvailable: Bool { ways.environment != nil }
    var isWanted: Bool { macs.all.contains { $0.push?.on == true } }

    func state(_ mac: PairedMac) -> MacState {
        if oldHelpers.contains(mac.id) { return .oldHelper }
        if let info = info[mac.id] {
            if !info.configured { return .notSetUp }
            if let environment = ways.environment, info.topics?[ways.topic]?.contains(environment) != true { return .otherBuild }
        }
        guard let choice = mac.push else { return .off }
        guard let synced = choice.synced else { return choice.on || info[mac.id]?.on == true ? .waiting(on: choice.on) : .off }
        guard choice.on else { return .off }
        if isUntold(choice) { return .waiting(on: true) }
        if let trouble = info[mac.id]?.problem { return .trouble(trouble) }
        return .on(synced)
    }

    /// Apple gave this device another token than the Mac knows.
    private func isUntold(_ choice: PushChoice) -> Bool { choice.on && token.map { PushChoice.mark($0) != choice.told } ?? false }

    /// The Mac alerts this device itself, so Farside's own notices for it would come twice.
    func covers(_ mac: String) -> Bool {
        guard isAvailable, access != .denied, let paired = macs.all.first(where: { $0.id == mac }) else { return false }
        if case .on = state(paired) { return true }
        return false
    }

    /// At launch, when you come back, and after a choice: Apple may hand out another token at any time.
    func start() {
        guard isAvailable, isWanted, access == .allowed else { return }
        ways.register()
    }
    func got(_ token: String) {
        (self.token, refused) = (token, nil)
        // Each launch, also when it is the same: the Mac may have dropped it. Until the Mac confirms, it only knows the old one.
        for mac in macs.all where mac.push?.on == true { Task { await sync(mac.id, again: true) } }
    }
    func failed(_ error: String) { refused = error }

    func turn(_ mac: String, on: Bool) { change(mac) { $0.on = on } }
    func want(_ mac: String, _ event: PushEvent, _ on: Bool) { change(mac) { $0.events[event.rawValue] = on } }
    private func change(_ mac: String, _ edit: (inout PushChoice) -> Void) {
        macs.choose(mac, yours: true) { edit(&$0); $0.synced = nil }
        if token == nil { start() }
        Task { await sync(mac) }
    }

    /// Tells a Mac what you chose, when it doesn't know. Called again when it can be reached. The last choice wins.
    func sync(_ mac: String, again: Bool = false) async {
        let before = line[mac]
        let mine = Task { await before?.value; await send(mac, again) }
        line[mac] = mine
        await mine.value
    }
    private func send(_ mac: String, _ again: Bool) async {
        guard let paired = macs.all.first(where: { $0.id == mac }), let choice = paired.push, choice.synced == nil || again || isUntold(choice) else { return }
        do {
            let answer: PushInfo
            var told: String?
            if choice.on {
                guard let environment = ways.environment, let token else { return }
                told = PushChoice.mark(token)
                answer = try await ways.set(paired.api, PushWish(token: token, topic: ways.topic, environment: environment, route: choice.route, secret: choice.secret, events: choice.events))
            } else { answer = try await ways.off(paired.api) }
            // You changed your mind, paired again or removed the Mac while it answered: this says nothing about now.
            guard let now = macs.all.first(where: { $0.id == mac }), now.api == paired.api, let current = now.push else { return }
            heard(mac, answer)
            if current.on == choice.on, current.events == choice.events, answer.on == choice.on { macs.choose(mac) { ($0.synced, $0.told) = (.now, told) } }
            if !isWanted { ways.unregister() }
        } catch {
            guard macs.all.contains(where: { $0.api == paired.api }) else { return }
            // It was reached and said no, say because its key is for another build now: then it doesn't alert this device.
            if choice.on, (error as? ConnectionError)?.isAnswer == true { macs.choose(mac) { $0.synced = nil } }
            missed(mac, error)
        }
    }

    /// What the Mac says about its alerts, for the screen.
    func look(_ mac: PairedMac) async {
        do { heard(mac.id, try await ways.info(mac.api)) } catch { missed(mac.id, error); return }
        // The Mac dropped this device's registration, say because Apple called the token dead: tell it again.
        if mac.push?.on == true, info[mac.id]?.on == false { macs.choose(mac.id) { $0.synced = nil } }
        await sync(mac.id)
    }
    func test(_ mac: PairedMac) async {
        do { heard(mac.id, try await ways.test(mac.api)) } catch { missed(mac.id, error) }
    }
    private func heard(_ mac: String, _ answer: PushInfo) { info[mac] = answer; problem[mac] = nil; oldHelpers.remove(mac) }
    private func missed(_ mac: String, _ error: Error) {
        if error is CancellationError || (error as? URLError)?.code == .cancelled { return }
        // A helper before this answers with an error of its own; one that can't be reached doesn't answer.
        if info[mac] == nil, let error = error as? ConnectionError, error.reason == .other, error.isAnswer { oldHelpers.insert(mac) }
        problem[mac] = error.localizedDescription
    }

    /// Before you remove a Mac. Best effort: when it can't be reached, it goes on until you sign this device out there.
    func leave(_ mac: PairedMac) {
        (info[mac.id], problem[mac.id]) = (nil, nil)
        oldHelpers.remove(mac.id)
        guard mac.push?.on == true || mac.push?.synced == nil && mac.push != nil else { return }
        let before = line.removeValue(forKey: mac.id)
        Task {
            await before?.value
            guard !macs.all.contains(where: { $0.id == mac.id }) else { return } // paired again meanwhile: the old access is gone
            // Your rules for this Mac went with it, and hold for this last message too.
            mac.api.route.state.withLock { $0.rules = mac.routes ?? RouteRules() }
            _ = try? await ways.off(mac.api)
            if !macs.all.contains(where: { $0.id == mac.id }) { API.forget(mac.id) }
            if !isWanted { ways.unregister() }
        }
    }
}
