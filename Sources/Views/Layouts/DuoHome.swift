import SwiftUI

/// Home on iPhone Duo's big screen: your Home layout beside (or above) a touch pane, so your
/// partner's latest touch and the ring to answer it are always in view. The system lays the
/// two out: side by side when the screen is wide, one above the other when it's tall, and
/// split at the fold when it's propped up. On every other screen (all other iPhones, and the
/// Duo's cover screen) it's just your Home layout.
struct DuoHome: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.horizontalSizeClass) private var sizeClass
    /// Settings → Display size → Two screens on iPhone Duo.
    @AppStorage("duoSplitHome") private var splitOn = true

    var body: some View {
        #if DUO_SDK
        if #available(iOS 27.1, *) {
            if splitOn && sizeClass == .regular && model.selectedPartner != nil {
                DuoArrangement()
            } else {
                HomeRouter()
            }
        } else {
            HomeRouter()
        }
        #else
        HomeRouter()
        #endif
    }
}

#if DUO_SDK
@available(iOS 27.1, *)
private struct DuoArrangement: View {
    /// Taller than wide: the system stacks Home above the touch pane, so no tab bar runs
    /// under Home and its bottom gap for the bar can go.
    @State private var tall = true
    /// The tabs are already a rail on the side.
    @Environment(\.tabBarClear) private var railed

    var body: some View {
        ArrangementView {
            HomeRouter()
                .tabBarScrollGap()
                .environment(\.tabBarClear, tall || railed)
                .splitArrangementLayoutRatio(0.6)
        } secondary: {
            DuoTouchPane()
        }
        .arrangementViewStyle(.split)
        .onGeometryChange(for: Bool.self) { $0.size.height > $0.size.width } action: { tall = $0 }
    }
}
#endif

/// The touch pane: your partner's latest touch (it glows when one arrives; tap it to feel it
/// again), the ring to touch them back, one-tap meanings and your heartbeat. Propped up
/// half open, the pane keeps a soft glow in the colour of their last touch.
struct DuoTouchPane: View {
    @EnvironmentObject var model: AppModel
    @State private var history = false
    /// A new touch from them just arrived: the pane flares, then settles.
    @State private var flare = false
    /// The hinge is part open (propped up on a table or a nightstand).
    @State private var propped = false

    var body: some View {
        let partner = model.selectedPartner
        let received = model.recentTouches().first { !model.isMine($0) }
        VStack(spacing: 14) {
            if let partner {
                lastTouchCard(partner: partner, touch: received)
            }
            InlineTouchPad(shape: .ring, title: "Touch", hint: "tap · hold · slide around")
                .frame(maxWidth: 330, maxHeight: 330)
                .padding(.horizontal, 24)
                .layoutPriority(1)
            HStack(spacing: 10) {
                MeaningChipRow()
                HeartbeatButton()
            }
            .padding(.horizontal, 16)
            Spacer(minLength: 0)
        }
        .padding(.top, 12)
        .tabBarBottomPadding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background { glow(received) }
        .watchHingePropped($propped)
        .onChange(of: received) { touch in
            // Only a touch that just came in, not an older one shown after switching partner.
            guard let touch, touch.sentAt > Date().addingTimeInterval(-60) else { return }
            withAnimation(.easeOut(duration: 0.25)) { flare = true }
            withAnimation(.easeInOut(duration: 2.4).delay(0.4)) { flare = false }
        }
        .sheet(isPresented: $history) { TouchHistorySheet() }
    }

    private func lastTouchCard(partner: Partner, touch: TouchMessage?) -> some View {
        HStack(spacing: 12) {
            PartnerFace(partner: partner, size: 44)
            VStack(alignment: .leading, spacing: 4) {
                Text(touch == nil ? "No touches from \(partner.displayName) yet" : "From \(partner.displayName)")
                    .font(Theme.font(14, .heavy)).foregroundStyle(Theme.title).lineLimit(1)
                if let touch {
                    Text(touch.sentAt.formatted(.relative(presentation: .named)))
                        .font(Theme.font(11)).foregroundStyle(Theme.subtitle)
                }
            }
            if let touch {
                TouchGlyph(touch: touch, height: 34).frame(maxWidth: .infinity)
                Button { model.feel(touch) } label: {
                    Image(systemName: "hand.tap.fill")
                        .font(.system(size: Theme.s(16), weight: .semibold)).foregroundStyle(Theme.title)
                        .frame(width: 40, height: 40)
                        .background(GlassBackground(shape: Circle()))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Feel it again")
            } else {
                Spacer(minLength: 0)
            }
        }
        .padding(.horizontal, 14).frame(height: 62)
        .glass(cornerRadius: 22)
        .contentShape(Rectangle())
        .onTapGesture { history = true }
        .padding(.horizontal, 14)
        .accessibilityHint("Recent touches")
    }

    @ViewBuilder private func glow(_ touch: TouchMessage?) -> some View {
        if let touch, flare || propped {
            RadialGradient(colors: [Color(rgbInt: touch.colorRGB).opacity(flare ? 0.55 : 0.28),
                                    Color(rgbInt: touch.endColorRGB).opacity(flare ? 0.2 : 0.1), .clear],
                           center: .center, startRadius: 10, endRadius: 420)
                .ignoresSafeArea()
                .allowsHitTesting(false)
                .transition(.opacity)
        }
    }
}

extension View {
    /// Keeps `propped` true while iPhone Duo's hinge is part open (iOS 27.1 and later; always
    /// false elsewhere). For the glow only, never for layout, as Apple asks.
    @ViewBuilder func watchHingePropped(_ propped: Binding<Bool>) -> some View {
        #if DUO_SDK
        if #available(iOS 27.1, *) {
            onHingeChange { _, new in
                let partOpen = new.hinge?.status == DeviceHinge.Status.partiallyOpen
                if propped.wrappedValue != partOpen {
                    withAnimation(.easeInOut(duration: 0.6)) { propped.wrappedValue = partOpen }
                }
            }
        } else {
            self
        }
        #else
        self
        #endif
    }
}
