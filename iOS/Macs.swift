import Foundation
import Observation
import Security

/// One Mac this app is paired with. Its certificate says which Mac it is, so everything kept for it is under that
/// fingerprint: the Keychain items, the saved session list, how to reach it (Route) and its sessions in memory. Nothing in
/// the app looks up "the current Mac" to send something: a screen and its store hold the API of their own Mac.
struct PairedMac: Codable, Identifiable, Hashable, Sendable {
    var api: API
    var name: String
    var renamed = false   // you chose the name: the Mac's own no longer replaces it
    var routes: RouteRules?   // nil: the default
    var push: PushChoice?     // nil: never turned on
    var added = Date.now
    var id: String { api.pin }
}

/// Where the pairings are kept. The app uses the Keychain; the tests use memory.
protocol Secrets {
    func read(_ account: String) throws -> Data?
    func write(_ account: String, _ data: Data) throws
    @discardableResult func delete(_ account: String) -> Bool   // false: it may still be there
    func accounts() throws -> [String]
}

struct PairingKeychain: Secrets {
    private func query(_ account: String?) -> [String: Any] {
        var q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "local.sidecar.chat.phone"]
        q[kSecAttrAccount as String] = account
        return q
    }
    // Anything but "not there" is an error: a locked Keychain must never look like an app without pairings.
    private static let locked = ConnectionError("Couldn’t read your pairings. Unlock this device and try again.")

    func read(_ account: String) throws -> Data? {
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query(account).merging([kSecReturnData as String: true]) { $1 } as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = item as? Data else { throw Self.locked }
        return data
    }
    func write(_ account: String, _ data: Data) throws {
        // Changed in place, so there is no moment without it.
        var status = SecItemUpdate(query(account) as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query(account).merging([kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
                                                        kSecValueData as String: data]) { $1 } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw ConnectionError("Couldn’t save this pairing. Restart pairing on the Mac.") }
    }
    func delete(_ account: String) -> Bool { [errSecSuccess, errSecItemNotFound].contains(SecItemDelete(query(account) as CFDictionary)) }
    func accounts() throws -> [String] {
        var items: CFTypeRef?
        let status = SecItemCopyMatching(query(nil).merging([kSecReturnAttributes as String: true, kSecMatchLimit as String: kSecMatchLimitAll]) { $1 } as CFDictionary, &items)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess, let list = items as? [[String: Any]] else { throw Self.locked }
        return list.compactMap { $0[kSecAttrAccount as String] as? String }
    }
}

/// A notification you tapped: which session, on which Mac. Two Macs can use the same session ID, so it is never without one.
struct Tap: Equatable, Sendable {
    let mac: String
    var session: String?
    var alert: String?   // from a push: only its Mac knows which session it means
}

@MainActor @Observable final class Macs {
    /// Waits until its Mac is on screen, and only that Mac's screen takes it.
    private(set) var tap: Tap?
    /// A tapped notification came from a Mac that isn't paired any more.
    var tapLost = false

    func follow(_ tap: Tap) {
        self.tap = tap
        settleTap()
    }
    private func settleTap() {
        guard let tap, problem == nil else { return } // a locked Keychain: once it can be read
        if all.contains(where: { $0.id == tap.mac }) { select(tap.mac) } else { self.tap = nil; tapLost = true }
    }
    func takeTap(for mac: String) -> Tap? {
        guard let tap, tap.mac == mac else { return nil }
        self.tap = nil
        return tap
    }

    private(set) var all: [PairedMac] = []
    private(set) var selected: String?
    /// The Keychain couldn't be read. The pairings are still there.
    private(set) var problem: String?
    /// A change that holds until Farside closes, but couldn't be kept. It must not look saved: a rule you set would be gone.
    var unsaved: String?
    var current: PairedMac? { all.first { $0.id == selected } }

    @ObservationIgnored private let secrets: Secrets
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let caches: URL
    private static let choice = "mac.selected"
    /// The Mac whose update channel this app uses (AppUpdate).
    nonisolated static let updates = "mac.updates"

    init(secrets: Secrets = PairingKeychain(), defaults: UserDefaults = .standard, caches: URL = .cachesDirectory) {
        (self.secrets, self.defaults, self.caches) = (secrets, defaults, caches)
        load()
    }

    private nonisolated static func account(_ id: String) -> String { "mac:" + id }
    /// The keys of Connect from Anywhere (Remote.swift).
    nonisolated static func remoteAccount(_ id: String) -> String { "anywhere:" + id }
    /// The last session list and your drafts.
    nonisolated static func cache(_ id: String, in folder: URL = .cachesDirectory) -> URL { folder.appending(path: "farside-saved-\(id.prefix(32)).json") }

    func load() {
        do {
            try migrate()
            all = try secrets.accounts().filter { $0.hasPrefix("mac:") }
                .compactMap { try secrets.read($0).flatMap { try? JSONDecoder().decode(PairedMac.self, from: $0) } }
                .sorted { ($0.added, $0.id) < ($1.added, $1.id) }
            problem = nil
            let ids = Set(all.map(\.id))
            Route.paired.withLock { $0 = ids }
            for mac in all { apply(mac) }
            let last = defaults.string(forKey: Self.choice)
            selected = all.first { $0.id == last }?.id ?? all.first?.id
            settleTap()
        } catch { problem = error.localizedDescription }
    }

    /// A Farside for one Mac kept its pairing under "paired-mac", its keys for Connect from Anywhere under "anywhere", and one
    /// cache file. They move under that Mac's own names. Each old item goes only after its new one reads back the same, so
    /// a crash in between just starts this again.
    private func migrate() throws {
        guard let data = try secrets.read("paired-mac"), let api = try? JSONDecoder().decode(API.self, from: data) else { return }
        // Already there: an older Farside was installed again in between and paired anew. Its access is the newer one.
        var mac = try secrets.read(Self.account(api.pin)).flatMap { try? JSONDecoder().decode(PairedMac.self, from: $0) }
            ?? PairedMac(api: api, name: "My Mac")
        mac.api = api
        try save(mac)
        if let keys = try secrets.read("anywhere") {
            try secrets.write(Self.remoteAccount(mac.id), keys)
            guard try secrets.read(Self.remoteAccount(mac.id)) == keys else { throw ConnectionError("Couldn’t move your pairing. Try again.") }
        }
        let old = caches.appending(path: "farside-saved.json"), new = Self.cache(mac.id, in: caches)
        if FileManager.default.fileExists(atPath: old.path) {
            try? FileManager.default.removeItem(at: new)
            try? FileManager.default.moveItem(at: old, to: new)
        }
        if defaults.string(forKey: Self.choice) == nil { defaults.set(mac.id, forKey: Self.choice) }
        if defaults.string(forKey: Self.updates) == nil { defaults.set(mac.id, forKey: Self.updates) }
        // Left behind, they would come back over a newer access, or over a Mac you removed. Both ends below also clear them.
        if !dropOld() { unsaved = "Your old pairing couldn’t be cleared away completely. Farside will try again the next time you open it." }
    }

    /// Deletes the old items, the pairing last so a failed delete is found and tried again. Only if they are of this Mac (or `any`).
    private func dropOld(of id: String? = nil) -> Bool {
        if let id {
            guard let data = try? secrets.read("paired-mac"), let api = try? JSONDecoder().decode(API.self, from: data), api.pin == id else { return true }
        }
        return secrets.delete("anywhere") && secrets.delete("paired-mac")
    }

    /// Saves a change to a Mac that is saved already. The samples are only in memory. `what`: for telling you when it fails.
    private func keep(_ mac: PairedMac, _ what: String?) {
        do { if try secrets.read(Self.account(mac.id)) != nil { try save(mac) } }
        catch { if let what { unsaved = "\(what) counts until Farside closes, but couldn’t be saved. Unlock this device and set it again." } }
    }

    private func save(_ mac: PairedMac) throws {
        try secrets.write(Self.account(mac.id), try JSONEncoder().encode(mac))
        guard let data = try secrets.read(Self.account(mac.id)), let saved = try? JSONDecoder().decode(PairedMac.self, from: data),
              saved.api == mac.api else { throw ConnectionError("Couldn’t save this pairing. Restart pairing on the Mac.") }
    }

    /// Adds a Mac you just paired with, and shows it. The same Mac again keeps its name and takes the new access.
    func add(_ api: API, keep: Bool = true) throws {
        var mac = all.first { $0.id == api.pin } ?? PairedMac(api: api, name: all.isEmpty ? "My Mac" : "Mac \(all.count + 1)")
        mac.api = api
        mac.push?.synced = nil // the Mac dropped the old pairing's alerts too
        if keep {
            try save(mac)
            secrets.delete(Self.remoteAccount(mac.id)) // the Mac dropped the old pairing's way in
            _ = dropOld(of: mac.id) // an old item that was left would replace this access at the next start
        }
        if let index = all.firstIndex(where: { $0.id == mac.id }) { all[index] = mac } else { all.append(mac) }
        let id = api.pin
        Route.paired.withLock { _ = $0.insert(id) }
        apply(mac)
        select(id)
    }

    func select(_ id: String) {
        guard all.contains(where: { $0.id == id }) else { return }
        selected = id
        defaults.set(id, forKey: Self.choice)
    }

    private func apply(_ mac: PairedMac) { let rules = mac.routes ?? RouteRules(); mac.api.route.state.withLock { $0.rules = rules } }

    /// Your choice of alerts from one Mac. The first change makes its random values.
    func choose(_ id: String, yours: Bool = false, _ edit: (inout PushChoice) -> Void) {
        guard let index = all.firstIndex(where: { $0.id == id }) else { return }
        var mac = all[index], choice = mac.push ?? PushChoice()
        edit(&choice)
        guard mac.push != choice else { return }
        mac.push = choice
        all[index] = mac
        keep(mac, yours ? "Your choice of alerts from \(mac.name)" : nil)
    }

    /// Which ways to this Mac you allow. It never turns Connect from Anywhere on.
    func allow(_ id: String, _ rules: RouteRules) {
        guard let index = all.firstIndex(where: { $0.id == id }) else { return }
        var mac = all[index]
        mac.routes = rules.isDefault ? nil : rules
        all[index] = mac
        apply(mac) // at once, also when it can't be saved
        keep(mac, "Your choice of ways to \(mac.name)")
    }

    /// `chosen`: by you. The name the Mac gives itself never replaces that one.
    func rename(_ id: String, _ name: String, chosen: Bool = true) {
        let clean = String(name.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }.prefix(40).map(Character.init))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, let index = all.firstIndex(where: { $0.id == id }), chosen || !all[index].renamed, all[index].name != clean else { return }
        var mac = all[index]
        (mac.name, mac.renamed) = (clean, chosen)
        all[index] = mac
        keep(mac, chosen ? "The new name" : nil)
    }

    /// Which delivered notices came from this Mac: they hold session titles and replies, so they go with it.
    nonisolated static func notices(of mac: String, in delivered: [(id: String, mac: String?)]) -> [String] { delivered.filter { $0.mac == mac }.map(\.id) }

    /// Forgets one Mac and everything kept for it. The others aren't touched.
    func remove(_ id: String) {
        var gone = [Self.account(id), Self.remoteAccount(id)].map(secrets.delete) // both, whatever the first one says
        gone.append(dropOld(of: id)) // a left old item would bring it back
        if gone.contains(false) { unsaved = "This Mac’s pairing couldn’t be deleted completely, so it can be back the next time you open Farside. Unlock this device and remove it again then." }
        try? FileManager.default.removeItem(at: Self.cache(id, in: caches))
        all.removeAll { $0.id == id }
        Route.paired.withLock { _ = $0.remove(id) }
        API.forget(id)
        if defaults.string(forKey: Self.updates) == id { defaults.removeObject(forKey: Self.updates) }
        guard selected == id else { return }
        selected = all.first?.id
        if let selected { defaults.set(selected, forKey: Self.choice) } else { defaults.removeObject(forKey: Self.choice) }
    }
}
