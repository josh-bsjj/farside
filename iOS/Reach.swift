import Foundation
import Network
import Observation
import os

/// How a request got to a Mac. Read from the connection that Mac just answered on, never guessed from a setting.
enum Transport: String, Codable, Sendable {
    case local, tailscale, vpn, anywhere
    case direct   // it answered, but this device can't tell over what

    var label: String {
        switch self {
        case .local: "Local network"
        case .tailscale: "Tailscale"
        case .vpn: "Private VPN"
        case .anywhere: "Connect from Anywhere"
        case .direct: "Direct connection"
        }
    }
}

/// This device's network interfaces, to tell a VPN from Wi-Fi.
struct Interface: Equatable, Sendable {
    let name, address: String   // IPv4, or an IPv6 address in full
    var mask = "255.255.255.255"

    private var isTunnel: Bool { ["utun", "ipsec", "ppp", "tun", "tap"].contains { name.hasPrefix($0) } }
    // Wi-Fi, Ethernet, and the bridge of the Personal Hotspot.
    private var isLocal: Bool { ["en", "bridge", "ap"].contains { name.hasPrefix($0) } }

    private static func number(_ ip: String) -> UInt32? {
        let parts = ip.split(separator: ".", omittingEmptySubsequences: false).compactMap { UInt8($0) }
        return parts.count == 4 ? parts.reduce(0) { $0 << 8 | UInt32($1) } : nil
    }
    /// Tailscale gives each device an address in this range of its own. 100.64.0.0/10 alone proves nothing: carriers use it too.
    private static func isTailscale(_ name: String, _ all: [Interface]) -> Bool {
        all.contains { $0.name == name && $0.address.lowercased().hasPrefix("fd7a:115c:a1e0:") }
    }
    private static func kind(_ interface: Interface, _ all: [Interface]) -> Transport {
        if interface.isTunnel { return isTailscale(interface.name, all) ? .tailscale : .vpn }
        return interface.isLocal ? .local : .direct
    }

    /// What carried a connection, by the address it left from.
    static func transport(from local: String?, _ all: [Interface]) -> Transport {
        guard let local, let interface = all.first(where: { $0.address == local }) else { return .direct }
        return kind(interface, all)
    }

    /// What a connection to `host` would use, before there is one: the network it is on, else a VPN, as far as one can tell.
    static func expected(to host: String, _ all: [Interface]) -> Transport? {
        guard let to = number(host) else { return nil }
        let on = all.filter { i in
            guard let from = number(i.address), let mask = number(i.mask), mask != .max, mask != 0 else { return false }
            return from & mask == to & mask
        }.max { (number($0.mask) ?? 0) < (number($1.mask) ?? 0) }
        if let on { return kind(on, all) }
        let tunnels = all.filter { $0.isTunnel && number($0.address) != nil }
        if to >> 22 == 0x6440_0000 >> 22 { // 100.64.0.0/10
            return tunnels.first { isTailscale($0.name, all) }.map { kind($0, all) } ?? (tunnels.isEmpty ? nil : .vpn)
        }
        return nil // behind a router, or a VPN that covers it: only the connection itself tells
    }

    /// Which networks this device is on, to notice another one. Of IPv6 only the network's half: iOS changes the other half now
    /// and then on the same network.
    static func networks(_ all: [Interface]) -> String {
        Set(all.compactMap { i in
            let ip = i.address.lowercased()
            if ip.hasPrefix("fe80") || ip.hasPrefix("127.") || ip == "::1" { return nil }
            var six = in6_addr()
            guard inet_pton(AF_INET6, ip, &six) == 1 else { return "\(i.name) \(ip)" }
            return i.name + withUnsafeBytes(of: six) { $0.prefix(8).map { String(format: " %02x", $0) }.joined() }
        }).sorted().joined(separator: ",")
    }

    // Tests put made-up networks here.
    nonisolated(unsafe) static var current: @Sendable () -> [Interface] = { system() }
    private static func system() -> [Interface] {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0 else { return [] }
        defer { freeifaddrs(first) }
        var out: [Interface] = []
        for item in sequence(first: first, next: { $0?.pointee.ifa_next }) {
            guard let entry = item?.pointee, let address = entry.ifa_addr, entry.ifa_flags & UInt32(IFF_UP) != 0,
                  [AF_INET, AF_INET6].contains(Int32(address.pointee.sa_family)) else { continue }
            func text(_ a: UnsafeMutablePointer<sockaddr>?) -> String? {
                guard let a else { return nil }
                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                guard getnameinfo(a, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { return nil }
                return String(cString: host).split(separator: "%").first.map(String.init)
            }
            if let ip = text(address) { out.append(.init(name: String(cString: entry.ifa_name), address: ip, mask: text(entry.ifa_netmask) ?? "255.255.255.255")) }
        }
        return out
    }
}

/// Which ways to a Mac you allow, and which one to try first. The default is what Farside always did.
struct RouteRules: Codable, Hashable, Sendable {
    enum Way: String, Codable, CaseIterable, Sendable { case local, vpn, anywhere }
    var local = true, vpn = true
    /// Only whether it may be used. It still works only once you turned Connect from Anywhere on for this Mac.
    var anywhere = true
    var first: Way?

    var isDefault: Bool { self == RouteRules() }
    /// Something is shut out, so a route that can't be told isn't used either.
    var isStrict: Bool { !local || !vpn }

    func allows(_ way: Transport) -> Bool {
        switch way {
        case .local: local
        case .tailscale, .vpn: vpn
        case .anywhere: anywhere
        case .direct: !isStrict
        }
    }
    /// Whether to try an address at all. Not knowing yet is fine here: the connection is checked before anything is sent.
    func tries(_ host: String, _ all: [Interface]) -> Bool { Interface.expected(to: host, all).map(allows) ?? true }
    func prefers(_ way: Transport?) -> Bool {
        switch first {
        case nil: true
        case .local: way == .local || way == nil
        case .vpn: way == .vpn || way == .tailscale
        case .anywhere: way == .anywhere
        }
    }
}

/// What is known about reaching one Mac. "Unreachable" says only that: asleep, off, another network and a blocked port all
/// look the same from here.
enum MacStatus: Equatable, Sendable {
    case unknown, checking
    case connected(Transport)
    case unreachable
    case notAllowed        // your route rules leave nothing to try
    case signedOut         // it answered, and doesn't know this device any more
    case otherCertificate  // something answered in its place with another certificate

    var label: String {
        switch self {
        case .unknown: "Not checked yet"
        case .checking: "Checking…"
        case .connected(let way): way.label
        case .unreachable: "Can’t reach it"
        case .notAllowed: "No allowed route"
        case .signedOut: "Pair this device again"
        case .otherCertificate: "Its certificate changed"
        }
    }
    /// Trying again by itself can help. The other problems need you.
    var retries: Bool { self == .unreachable }
}

/// Waits between tries: 2, 4, 8… up to 60 s, each up to a quarter shorter or longer, so several Macs don't ask in step.
enum Backoff {
    static let tries = 8
    static func delay(_ failures: Int, random: Double = .random(in: 0.75...1.25)) -> Double { min(60, pow(2, Double(max(1, failures)))) * random }
}

/// Watches every paired Mac, each on its own: one that can't be reached never holds up another. It only asks whether a Mac
/// answers. It never sends anything of yours, so nothing goes out again by itself when a Mac is back.
@MainActor @Observable final class Reach {
    private(set) var status: [String: MacStatus] = [:]
    private(set) var contact: [String: Date] = [:]   // the last answer
    /// Counts networks. What began on an earlier one says nothing about this one.
    private(set) var network = 0
    /// Called when a Mac answers after it didn't.
    @ObservationIgnored var returned: (String) -> Void = { _ in }

    @ObservationIgnored private var away = Set<String>()   // didn't answer last time, or not yet on this network
    @ObservationIgnored private var running: [String: (id: UUID, task: Task<Void, Never>)] = [:]
    @ObservationIgnored private var changedAt = Date.distantPast
    @ObservationIgnored private var monitor: NWPathMonitor?
    @ObservationIgnored private var settle: Task<Void, Never>?
    @ObservationIgnored private var path: String?
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let wait: @Sendable (Double) async throws -> Void
    @ObservationIgnored private let ask: @Sendable (API) async throws -> Void

    init(defaults: UserDefaults = .standard, wait: @escaping @Sendable (Double) async throws -> Void = { try await Task.sleep(for: .seconds($0)) },
         ask: @escaping @Sendable (API) async throws -> Void = { try await $0.check() }) {
        (self.defaults, self.wait, self.ask) = (defaults, wait, ask)
        // Every request says how it went, so the status needs no extra ones while you use a Mac.
        Route.report = { [weak self] mac, outcome, began in Task { @MainActor in self?.heard(mac, outcome, began: began) } }
    }

    private static func key(_ mac: String) -> String { "mac.contact." + mac }
    func lastContact(_ mac: String) -> Date? { contact[mac] ?? defaults.object(forKey: Self.key(mac)) as? Date }

    /// Whether what is known is from now. Only the Mac on screen is asked all the time.
    func isFresh(_ mac: String, now: Date = .now) -> Bool { lastContact(mac).map { now.timeIntervalSince($0) < 120 } ?? false }

    /// An answer, or none, to a request that began at `began`.
    func heard(_ mac: String, _ outcome: MacStatus, began: Date) {
        guard began >= changedAt, Route.paired.withLock({ $0.contains(mac) }) else { return } // an old network's, or a removed Mac's
        if case .connected = outcome {
            let last = contact[mac] ?? .distantPast
            contact[mac] = .now
            if last.timeIntervalSinceNow < -30 { defaults.set(Date.now, forKey: Self.key(mac)) }
        }
        if status[mac] != outcome { status[mac] = outcome }
        if outcome.isConnected {
            stop(mac)
            if away.remove(mac) != nil { returned(mac) }
        } else { away.insert(mac) }
    }

    /// Asks now, and again after longer and longer waits while it can't be reached.
    func check(_ api: API, quietly: Bool = false) {
        let mac = api.pin, id = UUID()
        stop(mac)
        let before = status[mac]
        if !quietly || before == nil { status[mac] = .checking }
        running[mac] = (id, Task { [weak self, ask, wait] in
            for failures in 1...Backoff.tries {
                let began = Date.now
                do { try await ask(api) } catch {
                    guard !Task.isCancelled, let self, self.running[mac]?.id == id else { return }
                    let outcome = (error as? ConnectionError)?.reason.status
                    // An answer that is an error is still an answer: `check` reported it. Anything unknown is "can't reach".
                    if case .connected? = self.status[mac] { return }
                    self.heard(mac, outcome ?? .unreachable, began: began)
                    guard self.status[mac]?.retries == true else { return }
                    do { try await wait(Backoff.delay(failures)) } catch { return }
                    continue
                }
                guard let self, self.running[mac]?.id == id else { return }
                // `ask` reported how. Without a report (a test's), at least that it answered.
                if self.status[mac]?.isConnected != true { self.heard(mac, .connected(.direct), began: began) }
                return
            }
        })
    }

    func stop(_ mac: String) { running.removeValue(forKey: mac)?.task.cancel() }
    func forget(_ mac: String) {
        stop(mac)
        (status[mac], contact[mac]) = (nil, nil)
        away.remove(mac)
        defaults.removeObject(forKey: Self.key(mac))
    }

    /// Wi-Fi, mobile data or a VPN came or went: what was known about the ways to each Mac is void. `macs`: all of them.
    func networkChanged(_ macs: [API]) {
        network += 1
        changedAt = .now
        for api in macs { away.insert(api.pin); api.route.networkChanged(); check(api) }
    }

    /// Follows the network while the app is on screen.
    func watch(_ macs: @escaping @MainActor () -> [API]) {
        guard monitor == nil else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let now = "\(path.status) " + Interface.networks(Interface.current())
            Task { @MainActor in
                guard let self, self.path != now else { return }
                let first = self.path == nil
                self.path = now
                guard !first else { return }
                // A change comes in several steps: wait for the last.
                self.settle?.cancel()
                self.settle = Task { do { try await Task.sleep(for: .seconds(0.7)) } catch { return }; self.networkChanged(macs()) }
            }
        }
        monitor.start(queue: .global(qos: .utility))
        self.monitor = monitor
    }

    /// In the background nothing is asked.
    func pause() { for mac in running.keys { stop(mac) } }
}

extension MacStatus {
    var isConnected: Bool { if case .connected = self { true } else { false } }
}
