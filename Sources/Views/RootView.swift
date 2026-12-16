import SwiftUI

struct RootView: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var store: LocalStore
    @EnvironmentObject var recovery: FirmwareRecovery
    @State private var tab: AppTab = {
        switch AppModel.demoArgument("-demoTab") {
        case "us": return .us
        case "touches": return .touches
        case "chat": return .chat
        case "map": return .map
        case "settings": return .settings
        default: return .home
        }
    }()
    /// The theme (Settings → Theme). Every screen reads its colours from `Theme`, so a change
    /// rebuilds the whole tree.
    @AppStorage("appStyle") private var appStyle = AppStyle.aero.rawValue
    @AppStorage("paperInk") private var paperInk = PaperInk.aqua.rawValue
    @AppStorage(ThemeTints.key) private var themeTints = ""
    /// Settings → Display size: scales every font and icon (see `Theme.scale`).
    @AppStorage("displayScale") private var displayScale = 0.92
    @State private var keyboardUp = false
    /// Regular width only happens on iPhone Duo's open screen (every iPhone is compact in
    /// portrait, and the app stays portrait elsewhere). The Duo-only fit below keys off it.
    @Environment(\.horizontalSizeClass) private var sizeClass
    /// Bumped to start a tab's navigation afresh, so a tapped notification's screen opens from
    /// that tab's root rather than on top of whatever was open.
    @State private var stackReset = 0
    /// The root has appeared, so the tour can open.
    @State private var launchChecked = false
    /// The feature tour has been seen (or skipped); until then it opens once the profile is set
    /// up.
    @AppStorage(FeatureTour.seenKey) private var walkthroughSeen = false
    /// The build What's new last opened for. It opens once after each update (never on top of
    /// the tour: finishing the tour counts as seen for that build).
    @AppStorage("whatsNewSeenBuild") private var whatsNewSeenBuild = ""
    private static let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? ""

    var body: some View {
        ZStack {
            AppBackground()
            content
        }
        .modifier(ThemeFonts())
        .id(appStyle + paperInk + themeTints + "\(displayScale)")
        // System text styles (captions, titles) follow the display size too.
        .dynamicTypeSize(...(displayScale < 0.9 ? DynamicTypeSize.small : displayScale < 0.97 ? .medium : .accessibility5))
        .overlay(alignment: .top) { RecoveryBanner().padding(.top, 60) }
        .overlay(alignment: .top) { BraceletPromptBanner().padding(.top, 60) }
        // A heartbeat arriving (or replayed): the live EKG, over whatever screen is open.
        .overlay(alignment: .top) {
            if let show = model.heartbeatShow {
                HeartbeatOverlay(show: show) { model.dismissHeartbeat() }
                    .padding(.top, 54)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.spring(response: 0.45, dampingFraction: 0.85), value: model.heartbeatShow)
        // A partner's kiss, with the app open: lips float up, Kiss back or Send a touch.
        .overlay {
            if let show = model.kissShow {
                KissOverlay(show: show).transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.spring(response: 0.5, dampingFraction: 0.8), value: model.kissShow)
        // A touch sent from Matrix mode: the screen goes Matrix while it plays, then back.
        .overlay {
            if let show = model.matrixShow { MatrixTakeover(show: show).transition(.opacity) }
        }
        .animation(.easeOut(duration: 0.4), value: model.matrixShow)
        .confirmationDialog("Which bracelet is this firmware for?",
                            isPresented: Binding(get: { recovery.pendingImport != nil },
                                                 set: { if !$0 { recovery.pendingImport = nil } }),
                            titleVisibility: .visible) {
            ForEach(BraceletModel.allCases) { m in
                Button(m.title) {
                    if let url = recovery.pendingImport {
                        do { try recovery.importFirmware(from: url, model: m) }
                        catch { recovery.importError = "That file isn't a bracelet firmware package." }
                    }
                    recovery.pendingImport = nil
                }
            }
        }
        .fullScreenCover(isPresented: Binding(get: { launchChecked && store.profile.isComplete && !walkthroughSeen && !AppModel.isDemo },
                                              set: { if !$0 { walkthroughSeen = true; whatsNewSeenBuild = Self.build } })) {
            FeatureTour { walkthroughSeen = true; whatsNewSeenBuild = Self.build }
        }
        .sheet(isPresented: Binding(get: { launchChecked && store.profile.isComplete && walkthroughSeen
                                           && !Self.build.isEmpty && whatsNewSeenBuild != Self.build && !AppModel.isDemo },
                                    set: { if !$0 { whatsNewSeenBuild = Self.build } })) {
            NavigationStack { WhatsNewView().screenBackground() }
        }
        .modifier(DuoScreen(isDuo: sizeClass == .regular))
        // Opening or closing the Duo changes the width class, and with it which orientations
        // AppDelegate allows. Other iPhones stay compact in portrait, so this never fires there.
        .onChange(of: sizeClass) { _ in Self.refreshOrientations() }
        .preferredColorScheme(Theme.colorScheme)
        .tint(Theme.accent)
        .onAppear { launchChecked = true }
    }

    @MainActor private static func refreshOrientations() {
        for case let scene as UIWindowScene in UIApplication.shared.connectedScenes {
            for window in scene.windows { window.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations() }
        }
    }

    @ViewBuilder private var content: some View {
        // The original app gates on a complete profile, not on having a partner — the
        // dashboard is shown either way (it offers "Add a partner" when there is none).
        if !store.profile.isComplete {
            OnboardingView()
        } else if Theme.style == .vfd && !AppModel.isDemo {
            // Amber VFD: the whole app on one pixel matrix, with its own header and tab bar.
            VFDRootView()
        } else {
            ZStack(alignment: .bottom) {
                Group {
                    if AppModel.isDemo, let screen = AppModel.demoArgument("-demoScreen") {
                        DemoScreen(name: screen)
                    } else {
                        switch tab {
                        case .home: HomeRouter()
                        case .us: NavigationStack { TogetherView().screenBackground() }.id(stackReset)
                        case .touches: MeaningsView()
                        case .map: MapTabView()
                        // Chat lives inside Private Space, behind its lock, as the original.
                        case .chat: NavigationStack { PrivateSpaceView() }.id(stackReset)
                        case .settings: NavigationStack { SettingsView() }.id(stackReset)
                        }
                    }
                }
                // Every scroll view, list and form below gets an empty gap at the end of
                // its content, so the last row always scrolls up clear of the bar.
                .tabBarScrollGap()
                if !keyboardUp {
                    FloatingTabBar(selection: $tab).padding(.bottom, 6)
                        .modifier(DuoBarWidth(isDuo: sizeClass == .regular))
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in
                keyboardUp = true
            }
            .onAppear { open(model.route) }
            .onChange(of: model.route) { open($0) }
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
                keyboardUp = false
            }
        }
    }

    /// A tapped notification: switch to its tab. The screen inside (a part of Us, the
    /// bracelet settings) is opened by that tab's root, which takes the route from there.
    private func open(_ route: AppRoute?) {
        guard let route, !AppModel.isDemo else { return }
        switch route {
        case .home:
            tab = .home
            model.route = nil
        case .chat:
            tab = .chat
            stackReset += 1
            model.route = nil
        case .us(let part):
            if Feature.us.isOn {
                tab = .us
                stackReset += 1
                if part == nil { model.route = nil }
            } else {
                // Without the Us tab, only Touch Language has a home of its own.
                tab = part == "language" ? .touches : .home
                model.route = nil
            }
        case .bracelet:
            tab = .settings
            stackReset += 1
        case .map:
            tab = .map
            model.route = nil
        }
    }
}

/// One screen opened straight away in demo mode (`-demoScreen <name>`), for screenshots.
private struct DemoScreen: View {
    let name: String
    @EnvironmentObject var model: AppModel

    var body: some View {
        NavigationStack {
            Group {
                switch name {
                case "chess": ChessView()
                case "battleship": BattleshipView()
                case "jar": AppreciationJarView()
                case "love": LoveLanguageView()
                case "roulette": DateRouletteView()
                case "question": QuestionOfDayView()
                case "agreements": AgreementsView()
                case "repair": RepairView()
                case "memories": MemoryLaneView()
                case "polycal": PolyCalendarView()
                case "metamours": MetamoursView()
                case "story": StoryTogetherView()
                case "wavelength": WavelengthView()
                case "chat": ChatView()
                case "games": GamesView()
                case "radar": RadarView()
                case "stand": WhereWeStandView()
                case "battery": BatteryView()
                case "pool": PoolView()
                case "checkers": CheckersView()
                case "backgammon": BackgammonView()
                case "whiteboard": WhiteboardView()
                case "todo": TodoListView()
                case "notes": SharedNotesView()
                case "likes": UsProfilesView()
                case "profile": MyProfileView()
                case "dates": SpecialDatesView()
                case "compose": ComposeTouchView()
                case "draw": PatternDrawer(initial: AppModel.demoSlide, colorRGB: 0xEC5A89, endColorRGB: 0xB173DF) { _ in }
                case "partner": if let p = model.selectedPartner { PartnerDetailView(partnerID: p.id) }
                case "weather": if let p = model.selectedPartner { ScrollView { WeatherCard(partner: p).padding(16) } }
                case "homeCards": HomeCardsEditor()
                case "private": PrivateSpaceView()
                case "people": PeopleView()
                default: Text("Unknown screen \(name)")
                }
            }
            .screenBackground()
        }
    }
}

/// iPhone Duo's open screen only: no clock or battery strip along the top (nothing in the app
/// needs it). Every other iPhone gets the view untouched.
private struct DuoScreen: ViewModifier {
    let isDuo: Bool
    func body(content: Content) -> some View {
        if isDuo { content.statusBarHidden(true) } else { content }
    }
}

/// iPhone Duo's open screen only: the same tab bar, kept to a phone-like width in the middle
/// instead of stretching edge to edge. Every other iPhone gets the bar untouched.
private struct DuoBarWidth: ViewModifier {
    let isDuo: Bool
    func body(content: Content) -> some View {
        if isDuo { content.frame(maxWidth: 520) } else { content }
    }
}
