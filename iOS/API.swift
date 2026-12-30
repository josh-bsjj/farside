import os
import Foundation
import CryptoKit
import Security
import Network

struct Chat: Identifiable, Hashable, Codable {
    let id, title, status, updatedAt: String
    var pinned: Bool?
    var unread: Bool?
    var temporary: Bool?
    var project: String?
    var projectID: String?   // a helper before Projects sends only the name
    var provider: String?
    var modelID: String?
    var effort, speed: String?
    var pending: String?   // approval, ask-user-question, action-confirmation or secure-form while suspended
    var todos: [Todo]?
    var preview: Preview?   // the latest turn's reply, else its prompt, as one short line
    var origin: String?     // routine, subagent or sidechat, as Aside's list marks them
    var lastRunAt: String?  // the latest run's start: Aside dates and orders the list by it
    var runningSince: String?
    var archivedAt: String?
    var queued, steering: [String]?   // Aside's queue and steering lists, read-only here
    var ask: Ask?                     // what a suspended session is waiting for; never a secure form's fields
    var context: ContextWindow?
    var branchedFrom, parent: Ref?
    var routineName: String?
    var permission: String?           // "guard" (asks before sensitive actions) or "full-access"
    struct Preview: Codable, Hashable { let role, text: String }
    struct Ask: Codable, Hashable { let kind, title: String; var detail: String?; var options: [String]? }
    struct ContextWindow: Codable, Hashable { let used, total: Double }
    struct Ref: Codable, Hashable { let id: String; var title: String? }
}
struct Todo: Codable, Hashable { let text, status: String }
struct MemoryHit: Codable, Hashable, Identifiable { let path, title, snippet: String; var id: String { path } }
struct SiteSkill: Codable, Hashable { let name, description: String }
struct BrowserTab: Identifiable, Hashable, Codable, Sendable { let id, title, url: String; let active: Bool; var shortened: Bool?; var target: String? }
struct OutputFile: Identifiable, Hashable, Codable, Sendable {
    let path: String
    let size: Int
    let modified: String
    var id: String { path }
}
struct TaskLinks: Hashable, Codable, Sendable {
    struct Source: Hashable, Codable, Sendable {
        let url: String
        let title: String?
        let cited: Bool?
    }
    struct Tab: Hashable, Codable, Sendable {
        let url: String
        let title: String?
        let agent: Bool?
    }
    let sources: [Source]
    let tabs: [Tab]
}
// The web pages a running session has open, and a picture of the one shown. No picture: nothing new since `step`.
struct LiveTabsReply: Codable, Sendable {
    struct Tab: Identifiable, Hashable, Codable, Sendable { let id, title, url: String; var shortened: Bool? }
    let tabs: [Tab]
    let step: String
    var shown: String?
    var image: Data?
}
struct Routine: Identifiable, Hashable, Codable, Sendable {
    struct LastRun: Hashable, Codable, Sendable {
        let id: String
        let status: String?
        let updatedAt: String?
    }
    let id, name, prompt: String
    let schedule: String?
    let status: String
    let nextRunAt: String?
    let lastRun: LastRun?
    let runs: Int
}
struct Message: Codable, Hashable {
    let role, text: String
    var startedAt, endedAt: String?
    var images: [String]?
    var eventID: String?
    var steps: [Step]?   // role "steps": what Aside did between messages, as its side panel lists it
    var notice: Notice?  // role "notice": error, stopped, compaction or retry, where it happened
    var workedMs: Double? // on a finished turn's final reply: Aside's "Worked for"
}
struct Notice: Codable, Hashable { let kind, title: String; var detail: String? }
struct StepDetail: Codable, Hashable { var output, diff, title: String?; var exitCode: Int? }
// One tool call or thinking block. status is running, done or failed.
struct Step: Codable, Hashable {
    let kind, action, detail, status: String; var ms: Double?; var icon: String?
    var callId: String?
    var child: String?   // a subagent's session, opened read-only
}
// A successful receipt can arrive before the Mac has saved either message.
// Keep that text independent from the running/stopped state of the session.
struct PendingTurn {
    let prompt: String
    let answer: String?
    let before: [Message]

    func overlay(on history: [Message]) -> (messages: [Message], inserted: Set<Int>) {
        var messages = history
        var inserted = Set<Int>()
        func matches(_ message: Message, role: String, text: String) -> Bool {
            guard message.role == role else { return false }
            let saved = message.text.trimmingCharacters(in: .whitespacesAndNewlines)
            // Aside exec/resume prefixes a URL-leading prompt with "Open " before saving it.
            let urlPrompt = role == "user" && (text.hasPrefix("https://") || text.hasPrefix("http://"))
            let expected = urlPrompt && saved.hasPrefix("Open ") ? "Open " + text : text
            if saved == expected { return true }
            // The Mac cuts at 16,000 UTF-16 units, dropping a dangling high surrogate.
            return (16000...16001).contains(saved.utf16.count) && saved.hasSuffix("…")
                && expected.utf16.starts(with: saved.utf16.dropLast())
        }
        let start: Int
        // The finish event can arrive after its reply without adding a message.
        func sameText(_ a: Message, _ b: Message) -> Bool { a.role == b.role && a.text == b.text && a.images == b.images }
        // Only match events after the last row present at send time, even when the window moves.
        if let anchor = before.last?.eventID, let index = history.lastIndex(where: { $0.eventID == anchor }) {
            start = index + 1
        } else if history.starts(with: before, by: sameText) { start = before.count }
        else if history.suffix(before.count).elementsEqual(before, by: sameText) { start = history.count }
        else {
            // A full history window drops old rows as the new turn arrives.
            // Use its user message as the boundary, even if the reply repeats the previous one.
            start = history.lastIndex { matches($0, role: "user", text: prompt) } ?? max(0, history.count - 1)
        }
        let turn = history.dropFirst(start)
        func contains(_ role: String, _ text: String) -> Bool {
            turn.contains { matches($0, role: role, text: text) }
        }
        if !contains("user", prompt) {
            let index = turn.firstIndex { $0.role != "user" } ?? history.endIndex // before the reply or its steps
            messages.insert(Message(role: "user", text: prompt), at: index)
            inserted.insert(index)
        }
        // Aside can save the reply with other text than the CLI returned (split around steps, other whitespace or
        // citations). Any reply saved after this prompt is the server copy, so never keep a second, faded one.
        let promptRow = turn.firstIndex { matches($0, role: "user", text: prompt) }
        let replied = promptRow.map { turn[$0...].contains { $0.role == "assistant" && !$0.text.isEmpty } } ?? false
        if let answer, !answer.isEmpty, !contains("assistant", answer), !replied {
            inserted.insert(messages.count)
            messages.append(Message(role: "assistant", text: answer))
        }
        return (messages, inserted)
    }
}

struct ModelChoice: Codable, Hashable { let provider, id, name: String }
struct Receipt: Codable { let id: String; let answer: String? }
struct AppStatus: Codable {
    struct Build: Codable { let commit, subject: String; var built, date: String? }
    let autoRenew: Bool
    let expires, renewsAt, result: String?
    let installed, latest: Build?
    let behind: Int
    let running: Bool
    var lastTry: String?   // when the Mac last tried; a change means an attempt finished or started
}
/// Update on iPhone's session for Farside's one Supabase user, from the Mac. `expiresAt`: the access token's end, Unix seconds.
struct CloudSession: Codable, Sendable {
    var url, anonKey, accessToken, refreshToken: String
    var expiresAt: Int
    var folder: String
}
struct ConnectionError: LocalizedError {
    /// Why, when it is about the connection itself.
    enum Reason: Sendable {
        case other, unreachable, notAllowed, signedOut, otherCertificate
        var status: MacStatus? {
            switch self {
            case .other: nil
            case .unreachable: .unreachable
            case .notAllowed: .notAllowed
            case .signedOut: .signedOut
            case .otherCertificate: .otherCertificate
            }
        }
    }
    let errorDescription: String?
    let reason: Reason
    /// The Mac's own words: it was reached, and said no.
    var isAnswer = false
    init(_ text: String, _ reason: Reason = .other) { (errorDescription, self.reason) = (text, reason) }
    static let signedOut = ConnectionError("Pairing expired. Run Pair.command on the Mac and scan a new code.", .signedOut)
}

private final class Pin: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    let fingerprint: String
    init(_ fingerprint: String) { self.fingerprint = fingerprint }
    // When each address last answered with another certificate: the Mac was set up again and needs a new pairing. Not when
    // it is another Mac you paired: that one just happens to be on this network.
    // Timed, so concurrent requests never clear each other's evidence and an old network's answer doesn't count.
    private let lock = NSLock()
    private var others: [String: (at: Date, pin: String)] = [:]
    func answeredWithOtherCertificate(_ hosts: [String], since: Date) -> Bool {
        let known = Route.paired.withLock { $0 }
        return lock.withLock { hosts.contains { others[$0].map { $0.at >= since && !known.contains($0.pin) } ?? false } }
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let isTrust = challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust
        let trust = isTrust ? challenge.protectionSpace.serverTrust : nil
        let leaf = trust.flatMap { SecTrustCopyCertificateChain($0) as? [SecCertificate] }?.first
        let pin = leaf.map { SHA256.hash(data: SecCertificateCopyData($0) as Data).map { String(format: "%02x", $0) }.joined() }
        guard let trust, let pin, pin == fingerprint else {
            if isTrust {
                let host = challenge.protectionSpace.host
                lock.withLock { others[host] = (.now, pin ?? "") }
            }
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        completionHandler(.useCredential, URLCredential(trust: trust))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
}

/// How to reach one Mac, by its certificate. In memory only. Two Macs never share any of it: an address, a tunnel or a
/// video that belongs to one is never tried for the other.
final class Route: Sendable {
    struct State {
        var found: String?      // the address (Bonjour or hotspot) that last reached it, tried first next time
        var tunnelled = false   // the last request went through Connect from anywhere
        var base: URL?          // where the last request reached it, through the tunnel or not
        var network = 0         // counts the changes of network: an answer that began before one writes nothing above
        // Messages and uploads under way in the tunnel. A restart would cut them off, and then nobody knows whether they arrived.
        var sending = 0
        var rules = RouteRules()   // which ways you allow (Macs.swift)
    }
    /// Another network: what was found on the last one is void. A message under way goes on, and your rules stay.
    func networkChanged() { state.withLock { ($0.found, $0.tunnelled, $0.base) = (nil, false, nil); $0.network += 1 } }
    /// Told how each request to a Mac went, and when it began (Reach.swift).
    nonisolated(unsafe) static var report: @Sendable (_ mac: String, MacStatus, _ began: Date) -> Void = { _, _, _ in }
    let state = OSAllocatedUnfairLock(initialState: State())
    private static let all = OSAllocatedUnfairLock<[String: Route]>(initialState: [:])
    static func to(_ pin: String) -> Route {
        all.withLock { routes in
            if let route = routes[pin] { return route }
            let route = Route()
            routes[pin] = route
            return route
        }
    }
    static func forget(_ pin: String) { all.withLock { $0[pin] = nil } }
    /// The certificates of every paired Mac (Macs.swift).
    static let paired = OSAllocatedUnfairLock<Set<String>>(initialState: [])
}

// Connect from anywhere (iOS/Remote.swift): a port on this device that leads to that Mac through iroh, or nil while it is
// off. The same certificate and token are checked there as on Wi-Fi.
enum Tunnel {
    nonisolated(unsafe) static var port: (@Sendable (_ mac: String) async -> Int?)?
    nonisolated(unsafe) static var restart: (@Sendable (_ port: Int) async -> Void)?   // unless it already runs on another port
}

// Finds the paired Mac on whatever network both are on. launchd advertises _farside._tcp (Mac/setup.mjs), and this
// resolves each result to an IPv4 address. Only addresses: the certificate pin still decides which device is the Mac.
enum Discovery {
    private final class Box<T>: @unchecked Sendable {
        private let lock = NSLock(); private var value: T
        init(_ value: T) { self.value = value }
        func get() -> T { lock.withLock { value } }
        func set(_ new: T) { lock.withLock { value = new } }
        func swap(_ new: T) -> T { lock.withLock { let old = value; value = new; return old } }
    }

    static func macs(within seconds: Double = 2.5) async -> [String] {
        let queue = DispatchQueue(label: "farside.discovery")
        let browser = NWBrowser(for: .bonjour(type: "_farside._tcp", domain: nil), using: NWParameters())
        let found = Box<[NWEndpoint]>([])
        browser.browseResultsChangedHandler = { results, _ in found.set(results.map(\.endpoint)) }
        browser.start(queue: queue)
        try? await Task.sleep(for: .seconds(seconds))
        browser.cancel()
        var addresses: [String] = []
        await withTaskGroup(of: String?.self) { group in
            for endpoint in found.get().prefix(6) { group.addTask { await address(of: endpoint, queue) } }
            for await ip in group { if let ip, !addresses.contains(ip) { addresses.append(ip) } }
        }
        return addresses
    }

    private static func address(of endpoint: NWEndpoint, _ queue: DispatchQueue) async -> String? {
        let parameters = NWParameters.tcp
        (parameters.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options)?.version = .v4
        let connection = NWConnection(to: endpoint, using: parameters)
        defer { connection.cancel() }
        return await withCheckedContinuation { (done: CheckedContinuation<String?, Never>) in
            let open = Box(true)
            @Sendable func finish(_ ip: String?) { if open.swap(false) { done.resume(returning: ip) } }
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if case .hostPort(let host, _)? = connection.currentPath?.remoteEndpoint, case .ipv4(let ip) = host {
                        finish("\(ip)".split(separator: "%").first.map(String.init))
                    } else { finish(nil) }
                case .failed, .cancelled: finish(nil)
                default: break
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + 3) { finish(nil) }
        }
    }
}

/// How the Mac tells its paired devices apart. `id` is random and made by the app, so the same device takes its old place
/// when it pairs again. `name` is what Devices.command lists. Neither gives access: only the token does.
enum ThisDevice {
    nonisolated(unsafe) static var id: String?
    nonisolated(unsafe) static var name = "iPhone"
}

// The address a request left from says whether Wi-Fi or a VPN carried it.
private final class Trace: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var address: String?
    var local: String? { lock.withLock { address } }
    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        let last = metrics.transactionMetrics.last { $0.localAddress != nil }?.localAddress
        lock.withLock { address = last?.split(separator: "%").first.map(String.init) }
    }
}

struct API: Codable, Hashable, Sendable {
    let hosts: [String]
    let port: Int
    let pin, code: String
    var route: Route { .to(pin) }

    static func pair(_ raw: String) async throws -> API {
        guard raw.utf8.count < 2048,
              let invite = try? JSONDecoder().decode(Self.self, from: Data(raw.utf8)),
              (1...8).contains(invite.hosts.count), invite.hosts.allSatisfy(privateIP),
              invite.port == Self.port, invite.pin.count == 64, invite.pin.allSatisfy(\.isHexDigit),
              invite.code.range(of: "^[a-zA-Z0-9_-]{43}$", options: .regularExpression) != nil else {
            throw ConnectionError("Scan the code shown by the Mac setup tool.")
        }
        struct Pair: Decodable { let access: String }
        let result: Pair = try await invite.send("pair")
        return API(hosts: invite.hosts, port: invite.port, pin: invite.pin, code: result.access)
    }

    private static func privateIP(_ ip: String) -> Bool {
        let parts = ip.split(separator: ".", omittingEmptySubsequences: false)
        let bytes = parts.compactMap { UInt8($0) }
        guard bytes.count == 4, bytes.map(String.init).joined(separator: ".") == ip else { return false }
        #if targetEnvironment(simulator) || os(macOS)
        if ip == "127.0.0.1" { return true }
        #endif
        return bytes[0] == 10 || (bytes[0] == 192 && bytes[1] == 168)
            || (bytes[0] == 172 && (16...31).contains(bytes[1]))
            || (bytes[0] == 100 && (64...127).contains(bytes[1]))
    }

    func savesChats() async throws -> Bool { try await send("savesChats") }
    func sessions() async throws -> [Chat] { try await send("sessions") }
    /// A session's messages, with the Mac's tag for them. Given the last ones, the Mac sends only what changed since.
    struct History: Decodable {
        var messages: [Message], tag: String?, drop = 0, keep = 0
        private enum CodingKeys: CodingKey { case messages, tag, drop, keep }
        init(from decoder: Decoder) throws {
            if let all = try? [Message](from: decoder) { messages = all; return } // a Mac helper before 1.6
            let c = try decoder.container(keyedBy: CodingKeys.self)
            messages = try c.decode([Message].self, forKey: .messages)
            tag = try c.decode(String.self, forKey: .tag)
            (drop, keep) = (try c.decode(Int.self, forKey: .drop), try c.decode(Int.self, forKey: .keep))
        }
        func applied(to last: [Message]) throws -> History {
            guard drop >= 0, keep >= 0, keep <= last.count - drop else { throw ConnectionError("Pull to load this session again.") }
            var whole = self
            whole.messages = last[drop..<(drop + keep)] + messages
            return whole
        }
    }
    func history(_ id: String, limit: Int = 200, last: History? = nil) async throws -> History {
        let reply: History = try await send("history", id: id, limit: limit, have: last?.tag ?? "")
        return try reply.applied(to: last?.messages ?? [])
    }
    func image(_ id: String, path: String) async throws -> Data {
        struct ImageData: Decodable { let data: Data }
        let result: ImageData = try await send("image", id: id, path: path)
        return result.data
    }
    /// The Mac's projects, also those without sessions. A helper before Projects answers with an error.
    func projects() async throws -> [Project] { try await send("projects") }
    func skills() async throws -> [SiteSkill] { try await send("skills") }
    func tabs() async throws -> [BrowserTab] { try await send("tabs") }
    func outputs(_ id: String) async throws -> [OutputFile] { try await send("outputs", id: id) }
    func file(_ id: String, path: String) async throws -> Data {
        struct Download: Decodable { let name, data: String }
        let reply: Download = try await send("file", id: id, path: path)
        guard let bytes = Data(base64Encoded: reply.data, options: .ignoreUnknownCharacters) else {
            throw ConnectionError("Unexpected file data from the Mac.")
        }
        return bytes
    }
    func links(_ id: String) async throws -> TaskLinks { try await send("links", id: id) }
    /// Waits on the Mac, up to 12 s, for the agent's current step to end. `after` is the last reply's step.
    func tabView(_ id: String, tab: String?, after: String?) async throws -> LiveTabsReply { try await send("tabView", id: id, prompt: after, path: tab) }
    /// Starts live video of a tab: one of a session's, or any that `tabs` lists. Returns the key for `videoNext`.
    func videoStart(_ id: String?, tab: String) async throws -> String {
        struct Reply: Decodable { let key: String }
        let reply: Reply = try await send("videoStart", id: id, path: tab)
        return reply.key
    }
    /// The video that is ready, or what comes within 10 s, and what the Mac's camera is doing. Asked several times a second,
    /// so it goes straight to where videoStart reached the Mac. An error means: start again.
    func videoNext(_ key: String) async throws -> (data: Data, state: String) {
        guard let base = route.state.withLock({ $0.base }) else { throw ConnectionError("Can’t reach the paired Mac.") }
        var req = request(base.appendingPathComponent("chat"), body: try JSONEncoder().encode(["action": "videoNext", "path": key]))
        req.timeoutInterval = 20
        let (data, response) = try await Self.session(pin: pin, pairing: false).data(for: req)
        guard let reply = response as? HTTPURLResponse, reply.statusCode == 200, let state = reply.value(forHTTPHeaderField: "X-Farside-Video") else {
            throw ConnectionError((try? JSONDecoder().decode(Failure.self, from: data))?.error ?? "Live view stopped.")
        }
        return (data, state)
    }
    func routines() async throws -> [Routine] { try await send("routines") }
    func archived() async throws -> [Chat] { try await send("archived") }
    func stepDetail(_ id: String, callId: String) async throws -> StepDetail { try await send("stepDetail", id: id, path: callId) }
    /// Aside's own search, run on the Mac over titles and the latest prompt and reply. Returns matching session ids.
    func search(_ query: String) async throws -> [String] { try await send("search", prompt: query) }
    func memory(_ query: String) async throws -> [MemoryHit] { try await send("memory", prompt: query) }
    static func destination(_ input: String) throws -> URL {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !text.contains(where: { $0.isNewline }) else {
            throw ConnectionError("Enter a web search or an HTTPS address.")
        }
        if text.contains("://") || Self.looksLikeAddress(text) {
            let raw = text.contains("://") ? text : "https://" + text
            guard !text.contains(where: { $0.isWhitespace }), let url = URL(string: raw),
                  url.scheme?.lowercased() == "https", let host = url.host, !host.isEmpty,
                  url.user == nil, url.password == nil,
                  var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
                throw ConnectionError("Use an HTTPS address without login details.")
            }
            parts.scheme = "https"
            parts.host = host.lowercased()
            if parts.path.isEmpty { parts.path = "/" }
            if parts.port == 443 { parts.port = nil }
            guard let address = parts.url else { throw ConnectionError("Check the address.") }
            return address
        }
        let safe = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        guard let encoded = text.addingPercentEncoding(withAllowedCharacters: safe),
              let url = URL(string: "https://duckduckgo.com/?q=" + encoded) else {
            throw ConnectionError("Check the search text.")
        }
        return url
    }
    // A host with a real-looking top-level domain (or an IP), an optional port and path: "example.org/x", "10.0.0.2:8080".
    // Searches like "Node.js", "iOS18.2", "12:30" or "@openai" stay searches.
    static func looksLikeAddress(_ text: String) -> Bool {
        guard !text.contains(where: \.isWhitespace) else { return false } // "example.org/foo bar" is a search
        let host = #"^(localhost|\d{1,3}(\.\d{1,3}){3}|([A-Za-z0-9-]+\.)+([A-Za-z]{2,63}))(:\d{1,5})?([/?#].*)?$"#
        guard text.range(of: host, options: .regularExpression) != nil else { return false }
        let name = text.split(whereSeparator: { "/?#:".contains($0) }).first ?? ""
        let tld = name.split(separator: ".").last.map { $0.lowercased() } ?? ""
        return !["js", "ts", "py", "json", "txt", "swift", "html", "css", "rs", "cpp", "java", "kt", "mjs", "jsx", "tsx"].contains(tld)
    }
    func openOnMac(_ url: URL) async throws {
        let _: Receipt = try await send("open", prompt: url.absoluteString)
    }
    func remove(_ id: String, permanently: Bool) async throws {
        let _: Receipt = try await send(permanently ? "delete" : "archive", id: id, confirm: permanently)
    }
    func models() async throws -> [ModelChoice] { try await send("models") }
    /// Whether the Mac answers, and knows this device. Sends nothing else.
    func check() async throws {
        struct Ready: Decodable {}
        let _: Ready = try await send("ready")
    }
    func appStatus() async throws -> AppStatus { try await send("appStatus") }
    // Alerts (Push.swift). Each is about this device only: the Mac goes by who is signed in.
    func pushInfo() async throws -> PushInfo { try await send("pushInfo") }
    func pushSet(_ wish: PushWish) async throws -> PushInfo { try await send("pushSet", push: wish) }
    func pushOff() async throws -> PushInfo { try await send("pushOff") }
    func pushTest() async throws -> PushInfo { try await send("pushTest") }
    /// The session an alert from this Mac was about.
    func pushOpen(_ conversation: String) async throws -> PushTarget { try await send("pushOpen", path: conversation) }
    /// What the Mac calls itself. A helper before several Macs answers with an error.
    func macName() async throws -> String {
        struct Info: Decodable { let name: String }
        let info: Info = try await send("macInfo")
        return info.name
    }
    func updateApp() async throws {
        struct Queued: Decodable { let queued: Bool }
        let _: Queued = try await send("updateApp")
    }
    /// Turns Connect from Anywhere on with this phone's public key, or off without one. Returns the Mac's public key.
    func remote(_ key: String?) async throws -> String? {
        struct Reply: Decodable { let mac: String? }
        let reply: Reply = try await send("remote", path: key)
        return reply.mac
    }
    /// Update on iPhone's session (AppUpdate.connect). A write action, so it carries a nonce.
    func cloudSession() async throws -> CloudSession { try await send("cloudSession") }
    func act(_ action: String, id: String?, prompt: String?, model: ModelChoice?,
             effort: String? = nil, speed: String? = nil, permission: String? = nil, photos: [Data] = [], path: String? = nil) async throws -> Receipt {
        if !photos.isEmpty && Self.photoVerbs[action] == nil {
            throw ConnectionError("Wait for the current turn to finish before sending photos.")
        }
        return try await send(action, id: id, prompt: prompt, path: path, model: model, effort: effort, speed: speed, permission: permission, photos: photos)
    }

    // Distinct actions prevent an older Mac helper from silently sending just the caption.
    private static let photoVerbs = ["new": "photoNew", "resume": "photoResume", "fork": "photoFork"]

    private struct Payload: Encodable {
        let action: String
        let id, prompt, path: String?
        let model: ModelChoice?
        let effort, speed, permission: String?
        let limit: Int?
        let confirm: Bool?
        let photos: [Data]?
        let have: String?
        let push: PushWish?
        let nonce = UUID().uuidString
    }
    private struct Failure: Decodable { let error: String }

    private func send<T: Decodable>(_ action: String, id: String? = nil,
                                     prompt: String? = nil, path: String? = nil, model: ModelChoice? = nil,
                                     effort: String? = nil, speed: String? = nil, permission: String? = nil, limit: Int? = nil,
                                     confirm: Bool? = nil, photos: [Data] = [], have: String? = nil, push: PushWish? = nil) async throws -> T {
        let verb = photos.isEmpty ? action : Self.photoVerbs[action] ?? action
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        let body = try encoder.encode(Payload(action: verb, id: id, prompt: prompt, path: path, model: model,
                                              effort: effort, speed: speed, permission: permission, limit: limit, confirm: confirm,
                                              photos: photos.isEmpty ? nil : photos, have: have, push: push))
        #if targetEnvironment(simulator) && DEBUG
        if hosts.isEmpty {
            Route.report(pin, .connected(.local), .now)
            if action == "ready" { return try JSONDecoder().decode(T.self, from: Data("{}".utf8)) }
            return try await Samples.of(pin).response(action, id: id, prompt: prompt, path: path, model: model, photos: photos)
        }
        #endif
        let pairing = action == "pair"
        let session = Self.session(pin: pin, pairing: pairing)
        defer { if pairing { session.finishTasksAndInvalidate() } }
        let route = route
        let rules = pairing ? RouteRules() : route.state.withLock { $0.rules }, asked = Date.now, network = route.state.withLock { $0.network }
        let write = !["ready", "sessions", "projects", "macInfo", "pushInfo", "pushOpen", "models", "history", "pair", "savesChats", "tabs", "skills", "appStatus",
                      "outputs", "file", "image", "links", "tabView", "videoStart", "routines", "memory", "archived", "search", "stepDetail"].contains(action)
        // Only race read-only probes. A pairing code or chat command is submitted once.
        // Returns nil when no address answered, so nothing was sent and another set of addresses may be tried.
        func attempt(_ candidates: [String], tunnel: Bool = false) async throws -> T? {
            let direct = OSAllocatedUnfairLock(initialState: false) // the Mac answered without the tunnel
            let ways = OSAllocatedUnfairLock<[URL: Transport]>(initialState: [:])
            return try await withThrowingTaskGroup(of: URL?.self) { routes in
            defer { routes.cancelAll() }
            for host in candidates + (tunnel ? [nil] : []) {
                routes.addTask {
                    var port: Int? = port
                    // The way you prefer gets a head start.
                    if let host, !rules.prefers(Interface.expected(to: host, Interface.current())) {
                        try await Task.sleep(for: .seconds(1.5))
                    }
                    if host == nil {
                        // A head start for the direct addresses: Wi-Fi is faster and needs no relay.
                        if rules.first != .anywhere { try await Task.sleep(for: .seconds(route.state.withLock { $0.tunnelled } ? 0.15 : 1.5)) }
                        port = direct.withLock { $0 } ? nil : await Tunnel.port?(pin)
                    }
                    guard let port, let url = URL(string: "https://\(host ?? "127.0.0.1"):\(port)/") else { return nil }
                    // Always probe, even with one address: a Mac that can't be reached then fails in 5 s, not 45 s.
                    // The shared session keeps the connection, so the real request right after costs no new handshake.
                    var check = request(url.appendingPathComponent("ready"), body: Data("{}".utf8))
                    check.timeoutInterval = pairing ? 8 : host == nil ? 12 : 5
                    do {
                        // A kept connection can be one the helper closed as it went idle: try a fresh one once.
                        let response: URLResponse, trace = Trace()
                        do { (_, response) = try await session.data(for: check, delegate: trace) }
                        catch let error as URLError where error.code == .networkConnectionLost { (_, response) = try await session.data(for: check, delegate: trace) }
                        let status = (response as? HTTPURLResponse)?.statusCode
                        if status == 401 { throw ConnectionError.signedOut }
                        guard status == 204 else { return nil }
                        let way = host == nil ? Transport.anywhere : Interface.transport(from: trace.local, Interface.current())
                        // Not over a way you shut out, or one that can't be told while something is: nothing more is sent. The probe above went first, inside the pinned connection, as the way is only known once it answered.
                        guard rules.allows(way) else { return nil }
                        if host != nil { direct.withLock { $0 = true } }
                        ways.withLock { $0[url] = way }
                        return url
                    } catch let error as ConnectionError { throw error }
                    catch {
                        try Task.checkCancellation()
                        // Stuck, for example after a change of network, or only slow behind an upload.
                        if host == nil, route.state.withLock({ $0.sending }) == 0 { await Tunnel.restart?(port) }
                        return nil
                    }
                }
            }
            for try await base in routes {
                try Task.checkCancellation()
                guard let base else { continue }
                let way = ways.withLock { $0[base] } ?? .direct
                if !pairing { Route.report(pin, .connected(way), asked) }
                if action == "ready" { return try JSONDecoder().decode(T.self, from: Data("{}".utf8)) }
                var req = request(base.appendingPathComponent(pairing ? "pair" : "chat"), body: body)
                if !photos.isEmpty { req.setValue("1", forHTTPHeaderField: "X-Farside-Photos") }
                let sending = write && base.port != port ? 1 : 0
                route.state.withLock { $0.sending += sending }
                defer { route.state.withLock { $0.sending -= sending } }
                do {
                    let (data, response) = try await session.data(for: req)
                    switch (response as? HTTPURLResponse)?.statusCode {
                    case 200:
                        route.state.withLock {
                            guard $0.network == network else { return } // began on another network: what it found is void
                            ($0.tunnelled, $0.base) = (base.port != port, base)
                            if base.port == port, let host = base.host, !hosts.contains(host) { $0.found = host }
                        }
                        return try JSONDecoder().decode(T.self, from: data)
                    case 401: throw ConnectionError.signedOut
                    case 413: throw ConnectionError("Photos are too large or the Mac helper needs an update.")
                    case 409: throw ConnectionError("Already sent. Refresh the chat to see the result.")
                    default:
                        var error = ConnectionError((try? JSONDecoder().decode(Failure.self, from: data))?.error ?? "Farside is busy. Check the Mac before trying again.")
                        error.isAnswer = (response as? HTTPURLResponse)?.statusCode == 422
                        throw error
                    }
                } catch let error as ConnectionError { throw error }
                catch is DecodingError {
                    throw ConnectionError("Unexpected response. Check that both Farside versions match.")
                } catch {
                    try Task.checkCancellation()
                    if (error as? URLError)?.code == .cancelled { throw error }
                    if pairing { throw ConnectionError("Pairing failed. Run Pair.command and scan the new code.") }
                    if action == "open" { throw ConnectionError("Connection lost. Check the Mac’s tabs before opening again.") }
                    if write { throw ConnectionError("Connection lost. Check the chat before sending again.") }
                }
            }
            return nil
            }
        }
        // First the Mac's saved addresses (and the found address that last worked). If none answers, look for the Mac
        // on this network with Bonjour, and among the Personal Hotspot's client addresses.
        let remembered = route.state.withLock { $0.found }.map { [$0] } ?? []
        let began = Date.now, interfaces = Interface.current()
        func fail(_ error: ConnectionError) -> ConnectionError {
            if !pairing, let status = error.reason.status { Route.report(pin, status, asked) }
            return error
        }
        do {
        var tried = (remembered + hosts.filter { !remembered.contains($0) }).filter { rules.tries($0, interfaces) }
        let tunnel = !pairing && rules.anywhere
        if let reply = try await attempt(tried, tunnel: tunnel) { return reply }
        try Task.checkCancellation()
        // A Mac that you set up for Tailscale alone, or a rule against the local network, isn't looked for on this one.
        if !pairing, rules.local, !hosts.allSatisfy({ $0.hasPrefix("100.") }) {
            // The macOS test clients stay on loopback: the Mac they run on may have a real helper, which answers on Bonjour.
            #if os(macOS)
            let found: [String] = [], hotspot: [String] = []
            #else
            let found = await Discovery.macs(), hotspot = Self.hotspot
            #endif
            let seen = Set(tried)
            let next = (found + hotspot).filter { rules.tries($0, interfaces) }.reduce(into: [String]()) { if !seen.contains($1) && !$0.contains($1) { $0.append($1) } }
            tried += next
            if let reply = try await attempt(next) { return reply }
        }
        try Task.checkCancellation()
        // Only after every address failed: a saved one may now belong to another device, and Bonjour may still find the Mac.
        if !pairing, (session.delegate as? Pin)?.answeredWithOtherCertificate(tried, since: began) == true {
            throw ConnectionError("Your Mac has a new security certificate. Run Pair.command on the Mac and scan the new code.", .otherCertificate)
        }
        if pairing {
            throw ConnectionError("Couldn’t reach your Mac. Keep it awake and retry on the same Wi-Fi, or connect both devices to Tailscale.")
        }
        let away = tunnel ? await Tunnel.port?(pin) : nil
        if tried.isEmpty, away == nil {
            throw ConnectionError("None of the ways you allow for this Mac is available now. Connect your VPN, or change its connection under Settings → Macs.", .notAllowed)
        }
        if !rules.isDefault, away == nil {
            throw ConnectionError("Can’t reach the paired Mac over the ways you allow for it. Check your connection, or change this under Settings → Macs.", .unreachable)
        }
        throw ConnectionError(away == nil
            ? "Can’t reach the paired Mac. Check Wi-Fi, your VPN or your Personal Hotspot, and keep the Mac awake. For mobile data, turn on Connect from Anywhere (Settings → Farside App) while you’re on your Mac’s Wi-Fi."
            : "Can’t reach the paired Mac. Check that this iPhone and the Mac are online, and keep the Mac awake.", .unreachable)
        } catch let error as ConnectionError { throw fail(error) }
    }

    // One session per paired Mac, so requests reuse its TLS connection instead of a new handshake each time.
    // Pairing gets its own short-lived session.
    private static let sessionLock = NSLock()
    nonisolated(unsafe) private static var sessions: [String: URLSession] = [:]
    private static func session(pin: String, pairing: Bool) -> URLSession {
        let make = {
            let config = URLSessionConfiguration.ephemeral
            config.urlCache = nil
            config.urlCredentialStorage = nil
            config.httpCookieStorage = nil
            // Up to 300 s for a slow photo upload (the Mac's own limit), then Aside's 20 s and the reply.
            config.timeoutIntervalForResource = pairing ? 12 : 340
            // iOS can suspend a first LAN request while the user grants Local Network access.
            config.waitsForConnectivity = pairing
            return URLSession(configuration: config, delegate: Pin(pin), delegateQueue: nil)
        }
        if pairing { return make() }
        sessionLock.lock(); defer { sessionLock.unlock() }
        if let cached = sessions[pin] { return cached }
        let fresh = make()
        sessions[pin] = fresh
        return fresh
    }

    /// After you remove a Mac: closes its connections and drops what was known about reaching it.
    static func forget(_ pin: String) {
        sessionLock.withLock { sessions.removeValue(forKey: pin) }?.invalidateAndCancel()
        Route.forget(pin)
    }

    // The helper's port. The macOS test client (Tests/Client.swift) pairs on another port, because the installed
    // helper already holds 47518 on every address.
    #if os(macOS)
    static let port = Int(ProcessInfo.processInfo.environment["FARSIDE_TEST_PORT"] ?? "") ?? 47518
    #else
    static let port = 47518
    #endif

    // iOS gives Personal Hotspot clients 172.20.10.2 to 172.20.10.14. The certificate pin still decides which one is the Mac.
    static let hotspot = (2...14).map { "172.20.10.\($0)" }

    private func request(_ url: URL, body: Data) -> URLRequest {
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("Bearer " + code, forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(ThisDevice.id, forHTTPHeaderField: "X-Farside-Device")
        req.setValue(ThisDevice.name.addingPercentEncoding(withAllowedCharacters: .alphanumerics), forHTTPHeaderField: "X-Farside-Name")
        req.httpBody = body
        req.timeoutInterval = 45
        return req
    }
}

#if targetEnvironment(simulator) && DEBUG
// Camera scanning is unavailable on Simulator. Keep these examples entirely in memory.
private actor Samples {
    // Each sample Mac has sessions of its own.
    private static let all = OSAllocatedUnfairLock<[String: Samples]>(initialState: [:])
    static func of(_ pin: String) -> Samples {
        all.withLock { macs in
            if let mac = macs[pin] { return mac }
            let mac = Samples()
            macs[pin] = mac
            return mac
        }
    }
    var chats = [Chat(id: "one", title: "Plan a weekend in Kyoto", status: "idle",
                      updatedAt: Date.now.ISO8601Format(), pinned: true, project: "Japan", projectID: "p1", provider: "sample", modelID: "Example model",
                      preview: .init(role: "assistant", text: "Try Higashiyama for early morning walks near the temples."),
                      context: .init(used: 84_000, total: 200_000), branchedFrom: .init(id: "three", title: "Review the spring itinerary")),
                 Chat(id: "two", title: "Compare train schedules", status: "running",
                      updatedAt: Date.now.addingTimeInterval(-500).ISO8601Format(), project: "Japan", projectID: "p1",
                      effort: "high", todos: [Todo(text: "Open the rail operator timetable", status: "completed"),
                                              Todo(text: "Compare the first three departures", status: "in_progress"),
                                              Todo(text: "Summarize the best option", status: "pending")],
                      runningSince: Date.now.addingTimeInterval(-500).ISO8601Format(),
                      queued: ["Then check the return trip on Sunday"], steering: ["Prefer reserved seats"]),
                 Chat(id: "five", title: "Morning briefing", status: "suspended",
                      updatedAt: Date.now.addingTimeInterval(-120).ISO8601Format(), pending: "ask-user-question",
                      preview: .init(role: "assistant", text: "Should I include tomorrow's weather too?"), origin: "routine",
                      ask: .init(kind: "ask-user-question", title: "Should I include tomorrow’s weather too?", options: ["Yes", "No, just transit"]),
                      routineName: "Morning briefing"),
                 Chat(id: "three", title: "Review the spring itinerary", status: "idle",
                      updatedAt: Date.now.addingTimeInterval(-3500).ISO8601Format(), unread: true, project: "Japan", projectID: "p1",
                      preview: .init(role: "assistant", text: "Allow two hours for the garden before lunch.")),
                 Chat(id: "four", title: "Find a café near the station", status: "idle",
                      updatedAt: Date.now.addingTimeInterval(-87000).ISO8601Format(), temporary: true,
                      preview: .init(role: "user", text: "Find a café near the station"))]
    var messages = ["four": [Message(role: "assistant", text: "There are three cafés within a five-minute walk.")],
                    "one": (1...12).flatMap { day -> [Message] in
                        let start = Date.now.addingTimeInterval(Double(day - 13) * 180)
                        return [Message(role: "user", text: "What should I see on day \(day)?", startedAt: start.ISO8601Format()),
                                Message(role: "assistant", text: "Day \(day): start at a quiet temple before 8 AM, walk the old lanes, then take the train out to a garden for the afternoon. Book dinner near the river.", endedAt: start.addingTimeInterval(28).ISO8601Format())]
                    } + [Message(role: "user", text: "Which neighborhood should I stay in?", startedAt: Date.now.addingTimeInterval(-19).ISO8601Format()),
                         Message(role: "notice", text: "", notice: Notice(kind: "retry", title: "Retrying…", detail: "attempt 2 of 5")),
                         Message(role: "assistant", text: "### Where to stay\nTry **Higashiyama** for early morning walks near the temples. [1](https://example.org/kyoto-guide)\n\n1. Higashiyama: quiet lanes\n2. Gion: evenings\n   - near the river\n\n| Area | From station | Price |\n|:--|:-:|--:|\n| Higashiyama | 15 min | $$ |\n| Gion | 10 min | $$$ |\n\n> Book early in spring.\n\n```sh\nopen https://example.org/kyoto-guide\n```", endedAt: Date.now.ISO8601Format(), workedMs: 19_000)],
                    "three": [Message(role: "user", text: "Review the spring itinerary", startedAt: Date.now.addingTimeInterval(-3600).ISO8601Format()),
                              Message(role: "notice", text: "", notice: Notice(kind: "error", title: "Rate limit reached", detail: "The provider asked Aside to wait. Try again in a minute.")),
                              Message(role: "user", text: "Try again", startedAt: Date.now.addingTimeInterval(-3550).ISO8601Format()),
                              Message(role: "notice", text: "", notice: Notice(kind: "compaction", title: "Context compacted", detail: "41,200 tokens summarized")),
                              Message(role: "assistant", text: "Allow two hours for the garden before lunch.", endedAt: Date.now.addingTimeInterval(-3500).ISO8601Format(), workedMs: 50_000),
                              Message(role: "notice", text: "", notice: Notice(kind: "stopped", title: "Interrupted"))],
                    "sub-1": [Message(role: "user", text: "Read the JR West timetable and list the first three departures."),
                              Message(role: "assistant", text: "5:39, 5:52 and 6:05 from Kyoto.")],
                    "two": [Message(role: "user", text: "Find an early departure.", startedAt: Date.now.addingTimeInterval(-500).ISO8601Format())]]
    private var samplePhotos: [String: Data] = [:]
    static let started = Date.now
    static let stepTemplates: [Step] = [
        Step(kind: "thinking", action: "Thought", detail: "The user wants the earliest train. Check the operator timetable first, then compare.", status: "done", ms: 2100),
        Step(kind: "tool", action: "Ran", detail: "Open the JR West timetable", status: "done", ms: 3400, icon: "subagent", callId: "c1", child: "sub-1"),
        Step(kind: "tool", action: "Searched", detail: "Kyoto to Osaka first train", status: "done", ms: 1800, icon: "search"),
        Step(kind: "tool", action: "Fetched", detail: "jr-odekake.net", status: "done", ms: 900, icon: "browser"),
        Step(kind: "tool", action: "Read", detail: "timetable.csv", status: "done", ms: 120, icon: "file"),
        Step(kind: "tool", action: "Ran", detail: "Compare the first three departures", status: "failed", ms: 2600, icon: "terminal", callId: "c5"),
        Step(kind: "tool", action: "Ran", detail: "Retry the comparison with platform data", status: "done", ms: 4100, icon: "terminal"),
        Step(kind: "thinking", action: "Thought", detail: "The 5:39 departure is fastest and has a reserved seat option.", status: "done", ms: 1300),
        Step(kind: "tool", action: "Wrote", detail: "summary.md", status: "done", ms: 80, icon: "edit", callId: "c8"),
    ]
    static func steps(count: Int, live: Bool) -> [Step] {
        var list = Array(stepTemplates.prefix(count))
        if live, let last = list.popLast() {
            list.append(Step(kind: last.kind, action: last.kind == "thinking" ? "Thinking" : "Working on", detail: last.detail,
                             status: "running", icon: last.icon))
        }
        return list
    }

    func response<T: Decodable>(_ action: String, id: String?, prompt: String?, path: String?, model: ModelChoice?, photos: [Data]) throws -> T {
        let key = action == "fork" ? UUID().uuidString : id ?? UUID().uuidString
        let data: Data
        switch action {
        case "savesChats": data = Data("true".utf8)
        case "projects": data = try JSONEncoder().encode([Project(id: "p1", name: "Japan"), Project(id: "p2", name: "Japan"), Project(id: "p3", name: "Kitchen remodel"),
                                                          Project(id: "p4", name: "Last year’s taxes", archived: true)])
        case "skills": data = try JSONEncoder().encode([SiteSkill(name: "calendar", description: "Check availability and plan events.")])
        case "tabs": data = try JSONEncoder().encode([
            BrowserTab(id:"1", title:"Kyoto City Guide", url:"https://example.org/kyoto", active:true, target:"t2"),
            BrowserTab(id:"2", title:"Train timetables", url:"https://example.org/trains", active:false, shortened:true, target:"t1")])
        case "outputs":
            data = try JSONEncoder().encode([
                OutputFile(path: "artifacts/kyoto-itinerary.md", size: 4_820, modified: Date.now.addingTimeInterval(-420).ISO8601Format()),
                OutputFile(path: "output/train-times.csv", size: 1_940, modified: Date.now.addingTimeInterval(-1_800).ISO8601Format()),
                OutputFile(path: "attachments/higashiyama-notes.txt", size: 612, modified: Date.now.addingTimeInterval(-7_200).ISO8601Format())
            ])
        case "file":
            let name = path.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "sample.txt"
            let sampleText: String
            switch path {
            case "artifacts/kyoto-itinerary.md":
                sampleText = "# Kyoto Weekend\n\n- 07:30 Walk through Higashiyama\n- 10:00 Nanzen-ji garden\n- 12:30 Lunch near Okazaki\n"
            case "output/train-times.csv":
                sampleText = "departure,arrival,line\n07:12,07:27,JR Kyoto Line\n07:30,07:45,JR Kyoto Line\n"
            default:
                sampleText = "Sample output preview for \(name).\n"
            }
            data = try JSONEncoder().encode(["name": name, "data": Data(sampleText.utf8).base64EncodedString()])
        case "links":
            data = try JSONEncoder().encode(TaskLinks(
                sources: [
                    .init(url: "https://example.org/kyoto-guide", title: "Kyoto City Guide", cited: true),
                    .init(url: "https://example.org/jr-west", title: "JR West Timetables", cited: true),
                    .init(url: "https://example.org/philosophers-path", title: "Philosopher’s Path Map", cited: false)
                ],
                tabs: [
                    .init(url: "https://example.org/trains", title: "Express Departures", agent: true),
                    .init(url: "http://example.org/nishiki", title: "Nishiki Market Hours", agent: false)
                ]
            ))
        case "tabView":
            let step = min(Int(Date.now.timeIntervalSince(Self.started) / 3), Self.stepTemplates.count)
            let tabs = [LiveTabsReply.Tab(id: "t1", title: "Express Departures", url: "https://example.org/trains"),
                        LiveTabsReply.Tab(id: "t2", title: "Kyoto City Guide", url: "https://example.org/kyoto-guide"),
                        LiveTabsReply.Tab(id: "t3", title: "Nishiki Market Hours", url: "https://example.org/nishiki", shortened: true)]
            let tab = tabs.first { $0.id == path } ?? tabs[step / 3 % 3]
            data = try JSONEncoder().encode(LiveTabsReply(tabs: tabs, step: "\(step)", shown: tab.id,
                                                    image: prompt == "\(step)" ? nil : SamplePage.draw(tab.title, rows: 3 + step)))
        case "videoStart": throw ConnectionError("Sample mode has no live video.")
        case "memory": data = try JSONEncoder().encode([
            MemoryHit(path: "travel/japan.md", title: "Japan trip", snippet: "Prefers early trains and quiet temples. Staying near Higashiyama.")])
        case "routines":
            data = try JSONEncoder().encode([
                Routine(id: "r1", name: "Morning briefing",
                        prompt: "Check transit alerts and weather for Kyoto, then summarize any changes for today’s itinerary.",
                        schedule: "DTSTART;TZID=\(TimeZone.current.identifier):20260105T090000\nRRULE:FREQ=DAILY", status: "active",
                        nextRunAt: Date.now.addingTimeInterval(14_400).ISO8601Format(),
                        lastRun: .init(id: "one", status: "idle", updatedAt: Date.now.addingTimeInterval(-72_000).ISO8601Format()),
                        runs: 14),
                Routine(id: "r2", name: "Weekday digest",
                        prompt: "Collect open tasks and recent notes into a short three-bullet summary before standup.",
                        schedule: "FREQ=WEEKLY;BYDAY=MO,TU,WE,TH,FR;BYHOUR=8;BYMINUTE=30", status: "active",
                        nextRunAt: Date.now.addingTimeInterval(50_400).ISO8601Format(),
                        lastRun: .init(id: "three", status: "idle", updatedAt: Date.now.addingTimeInterval(-86_400).ISO8601Format()),
                        runs: 28),
                Routine(id: "r3", name: "Fare drop monitor",
                        prompt: "Watch rail pass listings and report when a seasonal discount appears.",
                        schedule: "FREQ=HOURLY;INTERVAL=2", status: "paused",
                        nextRunAt: nil,
                        lastRun: .init(id: "two", status: "idle", updatedAt: Date.now.addingTimeInterval(-172_800).ISO8601Format()),
                        runs: 6),
                Routine(id: "r4", name: "Spring trip checklist",
                        prompt: "Verify hotel reservations and museum entry windows before departure.",
                        schedule: "DTSTART;TZID=\(TimeZone.current.identifier):20260302T100000\nRRULE:FREQ=DAILY;COUNT=1", status: "completed",
                        nextRunAt: nil, lastRun: nil, runs: 1)
            ])
        case "open": throw ConnectionError("Sample mode cannot open pages on your Mac.")
        case "appStatus": data = Data(#"{"autoRenew":true,"expires":"\#(Date.now.addingTimeInterval(500_000).ISO8601Format())","renewsAt":"\#(Date.now.addingTimeInterval(327_200).ISO8601Format())","installed":{"commit":"5315b2f","subject":"Farside 1.0"},"latest":{"commit":"a1b2c3d","subject":"Jump to latest"},"behind":1,"running":false,"result":"ok"}"#.utf8)
        case "updateApp": throw ConnectionError("Sample mode cannot update the app.")
        case "archived": data = try JSONEncoder().encode([Chat(id: "arch", title: "Old packing list", status: "archived",
                                updatedAt: Date.now.addingTimeInterval(-900_000).ISO8601Format(),
                                preview: .init(role: "assistant", text: "Pack light layers and a compact umbrella."),
                                archivedAt: Date.now.addingTimeInterval(-800_000).ISO8601Format())])
        case "search": data = try JSONEncoder().encode(chats.filter { $0.title.localizedCaseInsensitiveContains(prompt ?? "") ||
                                ($0.preview?.text.localizedCaseInsensitiveContains(prompt ?? "") ?? false) }.map(\.id))
        case "stepDetail":
            data = try JSONEncoder().encode(path == "c8"
                ? StepDetail(diff: "@@ -1,2 +1,3 @@\n # Trains\n-6:05 Kyoto\n+5:39 Kyoto (reserved)\n+5:52 Kyoto", title: "summary.md")
                : StepDetail(output: "python3 compare.py\nTraceback (most recent call last):\n  KeyError: 'platform'", title: "Ran", exitCode: 1))
        case "remote": throw ConnectionError("Pair with your Mac first. Sample mode has no Mac.")
        case "cloudSession": throw ConnectionError("Sample mode has no update server. Pair with your Mac to check for updates.")
        case "delete", "archive":
            chats.removeAll { $0.id == key }
            messages[key] = nil
            data = try JSONEncoder().encode(Receipt(id:key,answer:nil))
        case "sessions": data = try JSONEncoder().encode(chats)
        case "history":
            var rows = messages[key] ?? []
            // Steps: a finished group before the last reply, and a live group that grows every 3 s in the running task.
            if key == "one", rows.count > 1 { rows.insert(Message(role: "steps", text: "", steps: Self.steps(count: 9, live: false)), at: rows.count - 2) }
            if key == "two" {
                let count = min(2 + Int(Date.now.timeIntervalSince(Self.started) / 3), Self.stepTemplates.count)
                rows.append(Message(role: "steps", text: "", steps: Self.steps(count: count, live: true)))
            }
            data = try JSONEncoder().encode(rows)
        case "image":
            guard let image = samplePhotos[path ?? ""] else { throw ConnectionError("Sample image unavailable.") }
            data = try JSONEncoder().encode(["data": image])
        case "models": data = try JSONEncoder().encode([ModelChoice(provider: "sample", id: "example", name: "Example model")])
        default:
            if action == "new" || action == "fork" {
                let source = chats.first { action == "fork" && $0.id == id }
                chats.insert(Chat(id: key, title: prompt ?? "New", status: "idle", updatedAt: Date.now.ISO8601Format(), provider:model?.provider, modelID:model?.id,
                                  branchedFrom: source.map { .init(id: $0.id, title: $0.title) }), at: 0)
            }
            if action == "stop", let i = chats.firstIndex(where: { $0.id == key }) {
                chats[i] = Chat(id: key, title: chats[i].title, status: "interrupted", updatedAt: Date.now.ISO8601Format())
            }
            let answer = ["new","fork","resume"].contains(action) ? "Sample reply. Nothing was sent to your Mac." : nil
            if let prompt {
                let paths = photos.map { image in
                    let path = UUID().uuidString
                    samplePhotos[path] = image
                    return path
                }
                messages[key, default: []].append(Message(role: "user", text: prompt,
                    startedAt: answer == nil ? nil : Date.now.ISO8601Format(), images: paths.isEmpty ? nil : paths))
            }
            if let answer { messages[key, default: []].append(Message(role: "assistant", text: answer, endedAt: Date.now.ISO8601Format())) }
            data = try JSONEncoder().encode(Receipt(id: key, answer: answer))
        }
        return try JSONDecoder().decode(T.self, from: data)
    }
}
#endif
