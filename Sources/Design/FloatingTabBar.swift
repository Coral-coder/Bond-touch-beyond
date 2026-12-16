import SwiftUI

enum AppTab: CaseIterable {
    case home, us, touches, chat, map, settings

    var icon: String {
        switch self {
        case .home: return "house.fill"
        case .us: return "heart.circle.fill"
        case .touches: return "hand.tap.fill"
        case .chat: return "bubble.left.and.bubble.right.fill"
        case .map: return "map.fill"
        case .settings: return "gearshape.fill"
        }
    }

    var title: String {
        switch self {
        case .home: return "Home"
        case .us: return "Us"
        case .touches: return "Language"
        case .chat: return "Chat"
        case .map: return "Map"
        case .settings: return "Settings"
        }
    }
}

/// The floating glass tab bar: along the bottom, or as a rail down one side where the system
/// puts its own bars on a side edge (iPhone Duo's cover screen and some poses of the big one).
struct FloatingTabBar: View {
    @Binding var selection: AppTab
    /// A rail down the side instead of a bar along the bottom.
    var vertical = false
    @AppStorage("feature.us") private var usOn = true

    var body: some View {
        // Touch Language lives on the Us screen; it's its own tab only when Us is off.
        let tabs = AppTab.allCases.filter { usOn ? $0 != .touches : $0 != .us }
        if vertical {
            VStack(spacing: 2) { buttons(tabs) }
                .padding(.horizontal, 6).padding(.vertical, 6)
                .glass(Capsule())
                .padding(.vertical, 12).padding(.horizontal, 6)
        } else {
            HStack(spacing: 2) { buttons(tabs) }
                .padding(.horizontal, 6).padding(.vertical, 6)
                .glass(Capsule())
                .padding(.horizontal, 16)
        }
    }

    private func buttons(_ tabs: [AppTab]) -> some View {
        ForEach(tabs, id: \.self) { tab in
            Button {
                selection = tab
            } label: {
                if vertical {
                    // iPhone Duo's side rail only.
                    VStack(spacing: 2) {
                        Image(systemName: tab.icon).font(.system(size: Theme.s(19), weight: .semibold))
                        Text(tab.title).font(Theme.font(10, .bold)).lineLimit(1).minimumScaleFactor(0.7)
                    }
                    .foregroundStyle(selection == tab ? Theme.title : Theme.subtitle.opacity(0.8))
                    .frame(width: 60, height: 54)
                    .background(Capsule().fill(selection == tab ? Theme.ink.opacity(0.16) : .clear))
                    .contentShape(Rectangle())
                } else {
                    // The bottom bar every other iPhone has, unchanged.
                    VStack(spacing: 2) {
                        Image(systemName: tab.icon).font(.system(size: Theme.s(19), weight: .semibold))
                        Text(tab.title).font(Theme.font(10, .bold))
                    }
                    .foregroundStyle(selection == tab ? Theme.title : Theme.subtitle.opacity(0.8))
                    .frame(maxWidth: .infinity).frame(height: 52)
                    .background(Capsule().fill(selection == tab ? Theme.ink.opacity(0.16) : .clear))
                    // The whole slot takes the tap, not just the icon and its label (a plain
                    // button only hits what's drawn, so a smaller display size shrank the target).
                    .contentShape(Rectangle())
                }
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(selection == tab ? .isSelected : [])
        }
    }
}

/// Room for the floating tab bar.
enum TabBarSpace {
    /// The bar's height plus its margin and a little breathing room.
    static let scrollGap: CGFloat = 110
    /// For screens that don't scroll: keep their bottom edge above the bar.
    static let fixed: CGFloat = 92
    /// Where no bar runs along the bottom (it's a rail on the side, or this view sits above
    /// another pane): just a little breathing room.
    static let clear: CGFloat = 16
}

private struct TabBarClearKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// No tab bar runs along the bottom under this view: it's a rail on the side, or this view
    /// is the top pane of a split. Bottom gaps for the bar shrink to breathing room.
    var tabBarClear: Bool {
        get { self[TabBarClearKey.self] }
        set { self[TabBarClearKey.self] = newValue }
    }
}

private struct TabBarScrollGap: ViewModifier {
    @Environment(\.tabBarClear) private var clear

    @ViewBuilder func body(content: Content) -> some View {
        if #available(iOS 17.0, *) {
            let gap = clear ? TabBarSpace.clear : TabBarSpace.scrollGap
            content.contentMargins(.bottom, gap, for: .scrollContent)
                .contentMargins(.bottom, clear ? 0 : gap - 30, for: .scrollIndicators)
        } else {
            // iOS 16 has no content margins: make the bar's space part of the safe area.
            content.safeAreaInset(edge: .bottom, spacing: 0) {
                Color.clear.frame(height: clear ? TabBarSpace.clear : TabBarSpace.fixed)
            }
        }
    }
}

private struct TabBarBottomPadding: ViewModifier {
    let extra: CGFloat
    let keyboardUp: Bool
    @Environment(\.tabBarClear) private var clear

    func body(content: Content) -> some View {
        content.padding(.bottom, keyboardUp ? 8 : (clear ? TabBarSpace.clear : TabBarSpace.fixed) + extra)
    }
}

/// An empty strip at the end of a scroll view's content, tall enough to scroll the last rows
/// clear of the tab bar (short when the bar isn't along the bottom).
struct TabBarScrollSpacer: View {
    @Environment(\.tabBarClear) private var clear
    var body: some View { Color.clear.frame(height: clear ? TabBarSpace.clear : TabBarSpace.scrollGap) }
}

extension View {
    /// An empty gap at the bottom of every scroll view, list and form inside this view.
    func tabBarScrollGap() -> some View { modifier(TabBarScrollGap()) }

    /// For screens that don't scroll: keep their bottom edge above the tab bar (or, with the
    /// keyboard up, just above the keyboard).
    func tabBarBottomPadding(_ extra: CGFloat = 0, keyboardUp: Bool = false) -> some View {
        modifier(TabBarBottomPadding(extra: extra, keyboardUp: keyboardUp))
    }

    /// For a sideways scroller inside a screen: no bottom gap.
    @ViewBuilder func noTabBarGap() -> some View {
        if #available(iOS 17.0, *) {
            contentMargins(.bottom, 0, for: .scrollContent).contentMargins(.bottom, 0, for: .scrollIndicators)
        } else {
            self
        }
    }
}
