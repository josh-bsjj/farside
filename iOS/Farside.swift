import SwiftUI
import VisionKit
import AVFoundation
import UserNotifications

@main struct Farside: App {
    @State private var macs: Macs
    @State private var reach: Reach
    @State private var push: Push
    @State private var navigation: Navigation
    @State private var sayLost = false
    @UIApplicationDelegateAdaptor(PushDelegate.self) private var delegate
    private let taps: Taps
    @Environment(\.scenePhase) private var phase
    init() {
        Remote.prepare()
        (ThisDevice.id, ThisDevice.name) = (DeviceID.load(), UIDevice.current.name)
        let macs = Macs(), reach = Reach(), push = Push(macs: macs, ways: .system), navigation = Navigation(), taps = Taps(macs, navigation)
        (_macs, _reach, _push, _navigation, self.taps) = (State(initialValue: macs), State(initialValue: reach), State(initialValue: push), State(initialValue: navigation), taps)
        PushDelegate.push = push
        reach.returned = { mac in Chats.returned(mac); Task { await push.sync(mac) } } // what it doesn't know yet
        UNUserNotificationCenter.current().delegate = taps // before the launch ends, or a tap that starts the app is lost
    }

    var body: some Scene {
        WindowGroup {
            Group {
                if let mac = macs.current {
                    // A new identity for each Mac, and for new access to the same one: no screen of one ever shows another's.
                    Chats(mac: mac, macs: macs).id(mac.api)
                } else if let problem = macs.problem {
                    ContentUnavailableView {
                        Label("Can’t Open Your Pairings", systemImage: "lock")
                    } description: { Text(problem) } actions: { Button("Try Again") { macs.load() } }
                } else {
                    Welcome { try macs.add($0) } sample: { try? macs.add($0, keep: false) }
                }
            }.tint(Color.ink)
                .modifier(ResignQuestions())
                .environment(reach).environment(push).environment(navigation)
                .task { await push.readAccess(); push.start() } // each launch: Apple may have a new token
                .alert("Not Saved", isPresented: Binding(get: { macs.unsaved != nil }, set: { if !$0 { macs.unsaved = nil } }), presenting: macs.unsaved) { _ in
                    Button("OK", role: .cancel) {}
                } message: { Text($0) }
                .task(id: macs.tapLost) {
                    sayLost = false
                    if macs.tapLost { navigation.closeSheets(); await navigation.uncovered(); sayLost = !Task.isCancelled }
                }
                .alert("This Mac Isn’t Paired", isPresented: Binding(get: { sayLost && macs.tapLost }, set: { macs.tapLost = $0 })) {
                    Button("OK", role: .cancel) {}
                } message: { Text("The notification came from a Mac you removed. Pair with it again to open its sessions.") }
                .onChange(of: macs.selected, initial: true) { Remote.show(macs.selected); navigation.settings = [] } // Settings shows the new Mac's
                .onChange(of: phase, initial: true) { // also at launch: iOS can start the app already active
                    cover(phase == .background); Remote.phase(phase)
                    if phase == .active, macs.problem != nil { macs.load() }
                    // Back on screen: every Mac at once, each on its own. The one on screen first, for its tunnel.
                    if phase == .active {
                        reach.watch { macs.all.map(\.api) }
                        for mac in macs.all { reach.check(mac.api, quietly: true) }
                        Task { await push.readAccess(); if push.token == nil { push.start() }; for mac in macs.all { Task { await push.sync(mac.id) } } }
                    } else if phase == .background { reach.pause() }
                }
        }
    }
}

// Farside's own notices (Alerts in Chats.swift) name their Mac and session. An alert from a Mac names both in a way only this
// app and that Mac can tell (Push.swift).
private final class Taps: NSObject, UNUserNotificationCenterDelegate {
    private let macs: Macs
    private let navigation: Navigation
    init(_ macs: Macs, _ navigation: Navigation) { (self.macs, self.navigation) = (macs, navigation) }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let info = response.notification.request.content.userInfo
        guard response.actionIdentifier == UNNotificationDefaultActionIdentifier else { return }
        if let alert = PushAlert(info) {
            // Unknown: a Mac you removed. "" is never a Mac's ID, so nothing else opens.
            let mac = await alert.mac(in: macs.all)?.id ?? ""
            return await macs.follow(Tap(mac: mac, alert: alert.conversation))
        }
        guard let mac = info["mac"] as? String, let session = info["session"] as? String else { return }
        await macs.follow(Tap(mac: mac, session: session))
    }

    // While Farside is on screen: an alert shows unless you are looking at that very session, on the Sessions tab. Its own notices never did.
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        guard let alert = PushAlert(notification.request.content.userInfo) else { return [] }
        return await MainActor.run {
            let shown = macs.selected
            let inView = UIApplication.shared.applicationState == .active && alert.isInView(macs: macs.all, shown: shown, session: shown.flatMap(Chats.openSession), onSessions: navigation.tab == .sessions)
            return inView ? [] : [.banner, .list, .sound]
        }
    }
}

// Hides the app in the app switcher. On the window itself: sheets and full-screen views sit above the root view.
@MainActor private func cover(_ hidden: Bool) {
    for window in UIApplication.shared.connectedScenes.flatMap({ ($0 as? UIWindowScene)?.windows ?? [] }) {
        window.viewWithTag(47518)?.removeFromSuperview()
        guard hidden else { continue }
        let cover = UIView(frame: window.bounds)
        (cover.tag, cover.backgroundColor) = (47518, .systemBackground)
        window.addSubview(cover)
    }
}

// This app's own random ID, on this device only. It stays when you disconnect, so pairing again replaces the old entry.
private enum DeviceID {
    static func load() -> String? {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: "local.sidecar.chat.phone", kSecAttrAccount as String: "device-id"]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query.merging([kSecReturnData as String: true]) { $1 } as CFDictionary, &item)
        if status == errSecSuccess, let data = item as? Data { return String(data: data, encoding: .utf8) }
        guard status == errSecItemNotFound else { return nil } // locked, say: no ID this time, rather than a second one
        let id = UUID().uuidString.lowercased()
        let saved = SecItemAdd(query.merging([kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
                                              kSecValueData as String: Data(id.utf8)]) { $1 } as CFDictionary, nil)
        return saved == errSecSuccess ? id : nil
    }
}

struct Welcome: View {
    let paired: (API) throws -> Void
    var sample: (API) -> Void = { _ in }   // the simulator's
    var cancel: (() -> Void)?              // when you add another Mac
    @State private var scan = false
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        GeometryReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    Horizon(height: min(365, max(225, proxy.size.height * 0.40)), fades: true)
                        .padding(.horizontal, -26 - max(0, (proxy.size.width - 620) / 2)) // edge to edge on an iPad too
                    VStack(alignment: .leading, spacing: -2) {
                        Text("Aside on your Mac.")
                            .font(.largeTitle.weight(.medium)).tracking(-1.6)
                        Text(UIDevice.current.userInterfaceIdiom == .pad ? "In your hands." : "In your pocket.")
                            .font(.custom("Baskerville-Italic", size: 41, relativeTo: .largeTitle)).tracking(-1.6)
                            .foregroundStyle(Color.glint)
                    }
                    .padding(.bottom, 26).accessibilityElement(children: .combine)
                    step("01", "Keep your Mac awake with Aside open.")
                    step("02", "Connect both devices to the same Wi-Fi or private VPN, such as Tailscale.")
                    step("03", "Run Pair.command on your Mac. Scan the code within three minutes.")
                    Spacer(minLength: 22)
                    if let error {
                        Text(error)
                            .font(.callout)
                            .foregroundStyle(Color(red: 1, green: 0.615, blue: 0.54))
                            .fixedSize(horizontal: false, vertical: true).padding(.bottom, 12)
                    }
                    Button {
                        error = nil
                        Task {
                            guard DataScannerViewController.isSupported,
                                  await AVCaptureDevice.requestAccess(for: .video),
                                  DataScannerViewController.isAvailable else {
                                error = "Scanning requires camera access in Settings and a supported iPhone or iPad."
                                return
                            }
                            scan = true
                        }
                    } label: {
                        if busy { ProgressView().tint(.black).frame(maxWidth: .infinity) }
                        else { Label("Scan Mac code", systemImage: "qrcode.viewfinder").frame(maxWidth: .infinity) }
                    }
                    .buttonStyle(.plain).font(.body.weight(.semibold)).frame(minHeight: 56).contentShape(Capsule())
                    .foregroundStyle(.black).glass(Capsule(), tint: .white, interactive: true, fill: .white).disabled(busy)
                    if let cancel {
                        Button("Cancel", action: cancel).frame(maxWidth: .infinity, minHeight: 44).foregroundStyle(Color.glint).disabled(busy)
                    }
                    #if targetEnvironment(simulator) && DEBUG
                    Button("Preview sample chats") {
                        sample(API(hosts: [], port: 0, pin: "sample-\(UUID().uuidString)", code: ""))
                    }.frame(maxWidth: .infinity, minHeight: 42).foregroundStyle(Color.glint)
                    #endif
                    Label("Only pair with your own Mac.", systemImage: "lock.fill")
                        .font(.footnote).foregroundStyle(.secondary).frame(maxWidth: .infinity).padding(.vertical, 12)
                }
                .padding(.horizontal, 26)
                .frame(maxWidth: 620, minHeight: proxy.size.height, alignment: .topLeading)
                .frame(maxWidth: .infinity)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .ignoresSafeArea(edges: .top)
        .background(Color.night.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .sheet(isPresented: $scan) {
            NavigationStack {
                Scanner { code in
                    scan = false
                    guard let code else { error = "Couldn’t start the camera."; return }
                    busy = true
                    Task {
                        defer { busy = false }
                        do {
                            let api = try await API.pair(code)
                            Remote.forget(api.pin)
                            try paired(api)
                        } catch { self.error = error.localizedDescription }
                    }
                }
                .navigationTitle("Scan Mac code").navigationBarTitleDisplayMode(.inline)
                .toolbar { Button("Cancel") { scan = false } }
            }
        }
    }

    private func step(_ number: String, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 14) {
            Text(number).font(.footnote.monospacedDigit()).foregroundStyle(Color.glint)
                .accessibilityHidden(true)
            Text(text).font(.callout).lineSpacing(2).fixedSize(horizontal: false, vertical: true)
        }.frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 12).overlay(alignment: .top) { Divider().overlay(.white.opacity(0.14)) }
    }
}

private struct Scanner: UIViewControllerRepresentable {
    let done: (String?) -> Void
    func makeUIViewController(context: Context) -> ScannerHostController {
        ScannerHostController(done: done)
    }
    func updateUIViewController(_ controller: ScannerHostController, context: Context) {}
}

@MainActor
private final class ScannerHostController: UIViewController, DataScannerViewControllerDelegate {
    private let scanner = DataScannerViewController(
        recognizedDataTypes: [.barcode(symbologies: [.qr])],
        isHighlightingEnabled: true
    )
    private var done: ((String?) -> Void)?

    init(done: @escaping (String?) -> Void) {
        self.done = done
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        scanner.delegate = self
        addChild(scanner)
        scanner.view.frame = view.bounds
        scanner.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(scanner.view)
        scanner.didMove(toParent: self)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard done != nil, !scanner.isScanning, view.window != nil else { return }
        do {
            try scanner.startScanning()
        } catch {
            let finish = done
            done = nil
            finish?(nil)
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        if scanner.isScanning { scanner.stopScanning() }
    }

    func dataScanner(_ camera: DataScannerViewController, didAdd items: [RecognizedItem],
                     allItems: [RecognizedItem]) {
        for case .barcode(let barcode) in items {
            guard let value = barcode.payloadStringValue else { continue }
            camera.stopScanning()
            let finish = done
            done = nil
            finish?(value)
            break
        }
    }
}

extension Color {
    static let ink = Color(uiColor: UIColor { traits in
        UIColor(white: traits.userInterfaceStyle == .dark ? 0.96 : 0.055, alpha: 1)
    })
    static let paper = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark ? UIColor(white: 0.065, alpha: 1) : .white
    })
    static let night = Color(white: 8 / 255)
    static let glint = Color(red: 196 / 255, green: 215 / 255, blue: 1)
    static let signal = Color(red: 44 / 255, green: 92 / 255, blue: 254 / 255)
    static let activity = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark ? UIColor(red: 0.57, green: 0.72, blue: 1, alpha: 1)
            : UIColor(red: 44 / 255, green: 92 / 255, blue: 254 / 255, alpha: 1)
    })
    static let selectedMode = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark ? UIColor(white: 0.28, alpha: 1) : .white
    })
}

// Liquid Glass is for controls and cards that float over content, never for rows, bubbles or text blocks: a screen then
// has a handful of glass shapes, not one per row, and scrolling stays cheap. iOS 18 gets the flat fill.
extension View {
    @ViewBuilder func glass<S: Shape>(_ shape: S, tint: Color? = nil, interactive: Bool = false,
                                      fill: Color = .ink.opacity(0.05)) -> some View {
        if #available(iOS 26, *) { glassEffect(.regular.tint(tint).interactive(interactive), in: shape) }
        else { background(fill, in: shape) }
    }

    // Draws the glass shapes inside in one pass.
    @ViewBuilder func glassGroup() -> some View {
        if #available(iOS 26, *) { GlassEffectContainer(spacing: 0) { self } } else { self }
    }

    // The controls under a feed.
    func floatingBar<Bar: View>(@ViewBuilder _ bar: () -> Bar) -> some View {
        safeAreaInset(edge: .bottom) { bar().glassGroup().background { ComposerGlow() } }
    }

    // Fade under the navigation bar, not a hard line. With a second bar below it (Find), only the hard edge keeps the
    // title readable.
    @ViewBuilder func softTopEdge(_ soft: Bool) -> some View {
        if #available(iOS 26, *) { scrollEdgeEffectStyle(soft ? .soft : .hard, for: .top) } else { self }
    }

    // iOS 26 fogs the top edge of a scroll view, which greys out the header art.
    @ViewBuilder func clearTopEdge(_ clear: Bool) -> some View {
        if #available(iOS 26, *) { scrollEdgeEffectHidden(clear, for: .top) } else { self }
    }
}

struct Horizon: View {
    let height: CGFloat
    var fades = false

    var body: some View {
        Color.night.frame(height: height)
            .overlay {
                Image("Afterglow").resizable().scaledToFill()
                    .accessibilityHidden(true)
            }
            .clipped()
            .overlay {
                LinearGradient(stops: [.init(color: .clear, location: fades ? 0.64 : 0.79),
                                       .init(color: fades ? .night : .paper, location: 1)],
                               startPoint: .top, endPoint: .bottom)
            }
            .overlay {
                RadialGradient(colors: [.black.opacity(0.46), .black.opacity(0.34), .clear],
                               center: .center, startRadius: 0, endRadius: 146)
                    .scaleEffect(x: 1.12, y: 0.73).allowsHitTesting(false)
                Image("Signature").resizable().scaledToFit()
                    .frame(maxWidth: fades ? 195 : 164)
                    .foregroundStyle(.white)
                    .shadow(color: .black.opacity(0.22), radius: 7, y: 1)
                    .padding(.horizontal, 24)
                    .offset(y: fades ? 12 : 14)
                    .accessibilityLabel("Farside")
            }
    }
}
