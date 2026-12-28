import SwiftUI

/// The tabs of a wide window: a column at the left that slides away. The system's own turns into a bar over the art when you
/// close it, and pushes what is under it down. A narrow window and an iPhone keep the system's bar at the bottom.
struct SidebarLayout<Content: View>: View {
    @Bindable var navigation: Navigation
    /// The left edge is free: nothing is open there that a swipe goes back from.
    let edgeIsFree: Bool
    @ViewBuilder let content: Content

    @Environment(\.horizontalSizeClass) private var width
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.displayScale) private var scale
    @AppStorage("sidebar") private var isOpen = true   // next to the content; kept
    @State private var isOver = false                  // over the content, where there isn't room for both
    @State private var room: CGFloat = 0
    private let size: CGFloat = 260

    private var isWide: Bool { width == .regular }
    // Enough for the session list and a conversation as well. So opening it never takes a column away.
    private var fits: Bool { room == 0 || room - size >= 780 }
    private var isShown: Bool { isWide && (fits ? isOpen : isOver) }
    private var covers: Bool { isShown && !fits }

    var body: some View {
        ZStack(alignment: .leading) {
            content
                .environment(\.openSidebar, isWide && !isShown ? { show(true) } : nil)
                .padding(.leading, isShown && fits ? size : 0)
                .accessibilityHidden(covers)
            if isWide {
                Color.black.opacity(covers ? 0.4 : 0).ignoresSafeArea()
                    .allowsHitTesting(covers).onTapGesture { show(false) }.accessibilityHidden(true)
                column
            }
        }
        .animation(reduceMotion ? nil : .snappy(duration: 0.3), value: isShown)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { room = $0 }
        .onChange(of: fits) { isOver = false }
        .gesture(EdgeSwipe(isOn: isWide && !isShown && edgeIsFree) { show(true) })
    }

    private func show(_ shown: Bool) { if fits { isOpen = shown } else { isOver = shown } }

    private var column: some View {
        VStack(spacing: 8) {
            Button("Hide Sidebar", systemImage: "sidebar.leading") { show(false) }
                .labelStyle(.iconOnly).font(.title3).foregroundStyle(Color.ink)
                .frame(width: 44, height: 44).contentShape(Rectangle())
                .keyboardShortcut("s", modifiers: [.control, .command])
                .frame(maxWidth: .infinity, alignment: .trailing)
            ScrollView {
                VStack(spacing: 4) { ForEach(Navigation.Tab.allCases, id: \.self, content: row) }
            }.scrollBounceBehavior(.basedOnSize)
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 12)
        .frame(width: size)
        .background { Color.paper.overlay(Color.ink.opacity(0.04)).ignoresSafeArea() }
        .overlay(alignment: .trailing) { Color.ink.opacity(0.12).frame(width: 1 / max(scale, 1)).ignoresSafeArea() }
        .offset(x: isShown ? 0 : -size - 1)
        .disabled(!isShown).accessibilityHidden(!isShown)
        .accessibilityAddTraits(covers ? .isModal : [])
        .accessibilityAction(.escape) { show(false) }
        .gesture(DragGesture(minimumDistance: 20).onEnded { if $0.translation.width < -40 { show(false) } })
    }

    private func row(_ tab: Navigation.Tab) -> some View {
        let isSelected = navigation.tab == tab
        return Button {
            navigation.tab = tab
            isOver = false
        } label: {
            HStack(spacing: 12) {
                Image(systemName: tab.symbol).frame(width: 28)
                Text(tab.title).frame(maxWidth: .infinity, alignment: .leading)
            }
            .font(.body.weight(isSelected ? .semibold : .regular)).foregroundStyle(Color.ink)
            .padding(.horizontal, 12).frame(minHeight: 44)
            .background(Color.ink.opacity(isSelected ? 0.1 : 0), in: Capsule())
            .contentShape(Capsule())
        }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

extension EnvironmentValues {
    /// Opens the sidebar. nil: it is open, or this window has none.
    @Entry var openSidebar: (() -> Void)?
}

/// First in the toolbar of each tab, while the sidebar is closed.
struct SidebarButton: ToolbarContent {
    @Environment(\.openSidebar) private var open
    var body: some ToolbarContent {
        if let open {
            ToolbarItem(placement: .topBarLeading) {
                Button("Show Sidebar", systemImage: "sidebar.leading", action: open).keyboardShortcut("s", modifiers: [.control, .command])
            }
            if #available(iOS 26, *) { ToolbarSpacer(.fixed, placement: .topBarLeading) }
        }
    }
}

private struct EdgeSwipe: UIGestureRecognizerRepresentable {
    let isOn: Bool
    let action: () -> Void
    func makeUIGestureRecognizer(context: Context) -> UIScreenEdgePanGestureRecognizer {
        let swipe = UIScreenEdgePanGestureRecognizer()
        swipe.edges = .left
        swipe.isEnabled = isOn
        return swipe
    }
    func updateUIGestureRecognizer(_ swipe: UIScreenEdgePanGestureRecognizer, context: Context) { swipe.isEnabled = isOn }
    func handleUIGestureRecognizerAction(_ swipe: UIScreenEdgePanGestureRecognizer, context: Context) { if swipe.state == .began { action() } }
}
