import SwiftUI
import CryptoKit
import os

/// Connect from Anywhere: lets this device reach a Mac's helper over iroh (Tunnel/src/lib.rs), with no VPN. This device and
/// the Mac each hold a key made when you turn it on, and exchange the public halves over the connection they already trust.
/// Each Mac has keys and a switch of its own. One tunnel runs at a time, to the Mac on screen.
enum Remote {
    private struct Keys: Codable { let phone, mac: Data }   // this phone's secret key, the Mac's public key
    private static let secrets = PairingKeychain()
    // Starting and stopping block for a moment, so they run here, one at a time.
    private static let queue = DispatchQueue(label: "farside.tunnel")

    private static func keys(_ mac: String) -> Keys? {
        (try? secrets.read(Macs.remoteAccount(mac))).flatMap { $0 }.flatMap { try? JSONDecoder().decode(Keys.self, from: $0) }
    }
    static func isOn(_ mac: String) -> Bool { keys(mac) != nil }

    static func turnOn(_ api: API) async throws {
        let key = Curve25519.Signing.PrivateKey()
        let hex = try await api.remote(key.publicKey.rawRepresentation.map { String(format: "%02x", $0) }.joined()) ?? ""
        let mac = Data(stride(from: 0, to: hex.count, by: 2).compactMap { UInt8(hex.dropFirst($0).prefix(2), radix: 16) })
        guard mac.count == 32 else { throw ConnectionError("Unexpected response. Check that both Farside versions match.") }
        forget(api.pin)
        do { try secrets.write(Macs.remoteAccount(api.pin), try JSONEncoder().encode(Keys(phone: key.rawRepresentation, mac: mac))) }
        catch { throw ConnectionError("Couldn’t save the key on this device. Try again.") }
        guard await Tunnel.port?(api.pin) != nil else { // find out now, not when you're away
            try? await turnOff(api)
            forget(api.pin)
            throw ConnectionError("This app was built without Rust. Install Rust on the Mac (see the README), then update Farside.")
        }
    }

    static func turnOff(_ api: API) async throws {
        _ = try await api.remote(nil)
        forget(api.pin)
    }

    /// Also when you disconnect or pair again: the key belongs to one pairing.
    static func forget(_ mac: String) {
        secrets.delete(Macs.remoteAccount(mac))
        queue.async { if running?.mac == mac { stop() } }
    }

    /// The Mac on screen. Only that one gets a tunnel, so requests that still finish for another can't take it away.
    static func show(_ mac: String?) { shown.withLock { $0 = mac } }
    private static let shown = OSAllocatedUnfairLock<String?>(initialState: nil)

    // The Rust library keeps one tunnel, and hands out the running one whatever keys it gets. So a tunnel to another Mac ends
    // first. A message under way in it goes on to its end, for up to 20 s: then there is no tunnel yet, and nothing is sent.
    private static func port(for mac: String) async -> Int? {
        for _ in 0..<80 {
            let answer: (port: Int?, wait: Bool) = await withCheckedContinuation { done in
                queue.async {
                    if let running, running.mac == mac { return done.resume(returning: (running.port, false)) }
                    guard shown.withLock({ $0 }) == mac else { return done.resume(returning: (nil, false)) }
                    if let running {
                        if Route.to(running.mac).state.withLock({ $0.sending }) > 0 { return done.resume(returning: (nil, true)) }
                        stop()
                    }
                    done.resume(returning: (start(mac), false))
                }
            }
            if !answer.wait { return answer.port }
            do { try await Task.sleep(for: .seconds(0.25)) } catch { return nil }
        }
        return nil
    }

    /// At launch. The tunnel itself starts only when the Mac doesn't answer directly.
    static func prepare() {
        Tunnel.port = { await port(for: $0) }
        Tunnel.restart = { stuck in await withCheckedContinuation { done in queue.async { if stuck == running?.port { stop() }; done.resume() } } }
    }

    // iOS can close the app's sockets while it is suspended: start clean after more than a glance at another app.
    @MainActor private static var left: Date?
    @MainActor static func phase(_ phase: ScenePhase) {
        if phase == .background { left = .now }
        if phase == .active, let away = left {
            left = nil
            guard away.timeIntervalSinceNow < -5 else { return }
            queue.async { if let running, Route.to(running.mac).state.withLock({ $0.sending }) == 0 { stop() } }
        }
    }

    nonisolated(unsafe) private static var running: (mac: String, port: Int)?   // Only on the queue.
    #if !targetEnvironment(simulator) || TUNNEL
    private static func start(_ mac: String) -> Int? {
        guard let keys = keys(mac) else { return nil }
        let port = keys.phone.withUnsafeBytes { phone in keys.mac.withUnsafeBytes { mac in
            farside_tunnel_start(phone.bindMemory(to: UInt8.self).baseAddress, mac.bindMemory(to: UInt8.self).baseAddress)
        } }
        running = port == 0 ? nil : (mac, Int(port))
        return running?.port
    }
    private static func stop() { farside_tunnel_stop(); running = nil }
    #else // The Rust library is linked on devices only (README: how to try this in a simulator).
    private static func start(_ mac: String) -> Int? { nil }
    private static func stop() {}
    #endif
}

struct RemoteSection: View {
    let api: API
    @State private var on: Bool
    @State private var working = false
    @State private var error: String?

    init(api: API) {
        self.api = api
        _on = State(initialValue: Remote.isOn(api.pin))
    }

    var body: some View {
        Section {
            Toggle(isOn: Binding(get: { on }, set: change)) {
                HStack(spacing: 10) {
                    Text("Connect from Anywhere")
                    if working { ProgressView() }
                }
            }
            .tint(.signal).disabled(working)
            if let error { Text(error).font(.footnote).foregroundStyle(.secondary) }
        } header: { Text("Away from home") } footer: {
            Text("Use Farside on mobile data or any Wi-Fi, with no VPN. Turn it on while you’re on your Mac’s network. If your phone can’t connect directly, it goes through iroh’s free relay, which is slower. The relay sees your IP addresses and when you connect, never your chats.")
        }
    }

    private func change(_ value: Bool) {
        (on, working, error) = (value, true, nil)
        Task {
            do { try await value ? Remote.turnOn(api) : Remote.turnOff(api) } catch { self.error = error.localizedDescription }
            (on, working) = (Remote.isOn(api.pin), false)
        }
    }
}
