// SidecarPush: keeps the APNs signing key in the login Keychain and hands it to the watcher (Mac/watch.mjs). macOS 14+.
//
//   SidecarPush store  < AuthKey.p8                    (a private key PEM, max 2048 bytes)
//   SidecarPush remove
//   SidecarPush run /abs/node /abs/watch.mjs           (run by launchd; execs node with the key on a pipe)
//
// The key never goes to stdout, stderr, logs, arguments or disk. Errors name the step only. Apart from SidecarHost, so a Mac
// without alerts has none of this.

import Darwin
import Foundation
import Security

func fail(_ message: String, _ code: Int32 = 1) -> Never {
    FileHandle.standardError.write(Data("SidecarPush: \(message)\n".utf8))
    exit(code)
}

let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                            kSecAttrService as String: "local.sidecar.chat.push", kSecAttrAccount as String: "apns-key"]

func store() -> Never {
    if isatty(STDIN_FILENO) != 0 { fail("pipe the key on stdin; refusing to read a terminal", 2) }
    var key = FileHandle.standardInput.readData(ofLength: 2049)
    let text = String(decoding: key, as: UTF8.self)
    guard key.count <= 2048, text.contains("-----BEGIN PRIVATE KEY-----"), text.contains("-----END PRIVATE KEY-----") else { fail("stdin must be an unencrypted private key PEM", 2) }
    var status = SecItemAdd(query.merging([kSecValueData as String: key, kSecAttrLabel as String: "Farside APNs key"]) { $1 } as CFDictionary, nil)
    if status == errSecDuplicateItem { status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: key] as CFDictionary) }
    key.resetBytes(in: 0..<key.count)
    guard status == errSecSuccess else { fail("keychain write failed (OSStatus \(status))") }
    print("stored")
    exit(0)
}

func remove() -> Never {
    let status = SecItemDelete(query as CFDictionary)
    guard status == errSecSuccess || status == errSecItemNotFound else { fail("keychain delete failed (OSStatus \(status))") }
    print(status == errSecSuccess ? "removed" : "nothing to remove")
    exit(0)
}

func run(node: String, script: String) -> Never {
    guard node.hasPrefix("/"), script.hasPrefix("/") else { fail("node and script paths must be absolute", 2) }
    guard access(node, X_OK) == 0 else { fail("node is not executable", 2) }
    guard access(script, R_OK) == 0 else { fail("script is not readable", 2) }
    // launchd only: from a terminal this would need the key to pass through a session of yours.
    guard getppid() == 1 else { fail("run this under launchd") }
    var item: CFTypeRef?
    let status = SecItemCopyMatching(query.merging([kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]) { $1 } as CFDictionary, &item)
    guard status == errSecSuccess, var key = item as? Data else { fail("keychain read failed (OSStatus \(status))") }
    var ends: [Int32] = [0, 0]
    guard pipe(&ends) == 0 else { fail("pipe errno \(errno)") }
    let written = key.withUnsafeBytes { write(ends[1], $0.baseAddress, $0.count) } // fits in the pipe's buffer
    key.resetBytes(in: 0..<key.count)
    guard written == key.count else { fail("pipe write failed") }
    close(ends[1])
    let argv = [node, "--no-warnings", script, String(ends[0])].map { strdup($0) } + [nil]
    execv(node, argv)
    fail("execv node errno \(errno)")
}

let argv = CommandLine.arguments
switch (argv.count > 1 ? argv[1] : "", argv.count) {
case ("store", 2): store()
case ("remove", 2): remove()
case ("run", 4): run(node: argv[2], script: argv[3])
default: fail("usage: SidecarPush store | remove | run /abs/node /abs/watch.mjs", 2)
}
