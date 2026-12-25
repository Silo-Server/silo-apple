import SwiftUI

/// A room transition is already loading in the player underneath this view.
/// Only the command scheduled by the server may reveal and start that player.
struct WatchPartyCountdownView: View {
    let session: WatchPartySession
    let transition: WatchPartyUpNext
    @Environment(\.locale) private var locale
    #if os(tvOS)
    @FocusState private var playFocused: Bool
    private let inset: CGFloat = 88
    private let titleSize: CGFloat = 78
    private let bodySize: CGFloat = 31
    #else
    private let inset: CGFloat = 24
    private let titleSize: CGFloat = 36
    private let bodySize: CGFloat = 18
    #endif

    private var pending: Bool { session.room?.upNext?.transitionId == transition.transitionId }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let item = session.selectedItem,
               !item.hidesBackdrop(with: EpisodeSpoilerPreferences.shared.settings),
               let image = item.backdropUrl {
                GeometryReader { frame in
                    AsyncImageView(url: image, thumbhash: item.backdropThumbhash, contentMode: .fill, placeholderStyle: .clear,
                                   fallbackUrl: item.standInBackdropUrl)
                        .frame(width: frame.size.width, height: frame.size.height)
                        .clipped()
                }
                .ignoresSafeArea()
                .accessibilityHidden(true)
            }
            LinearGradient(colors: [.black.opacity(0.92), .black.opacity(0.38)], startPoint: .leading, endPoint: .trailing)
                .ignoresSafeArea()
            LinearGradient(colors: [.clear, .black.opacity(0.82)], startPoint: .center, endPoint: .bottom)
                .ignoresSafeArea()
            GeometryReader { space in
                ScrollView(.vertical) {
                    details.frame(minHeight: space.size.height, alignment: .leading)
                }
                .scrollBounceBehavior(.basedOnSize)
            }
        }
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: bodySize * 0.65) {
            Text(.watchPartyNextTitle)
                .font(.system(size: bodySize * 0.72, weight: .semibold))
                .textCase(.uppercase)
                .tracking(bodySize * 0.08)
                .foregroundStyle(.white.opacity(0.75))
            if let item = session.selectedItem {
                Text(item.title)
                    .font(.system(size: titleSize, weight: .bold))
                    .lineLimit(2).minimumScaleFactor(0.65)
                if let subtitle = item.subtitle {
                    Text(subtitle).foregroundStyle(.white.opacity(0.8)).lineLimit(1)
                }
            }
            TimelineView(.periodic(from: .now, by: 0.25)) { context in
                let seconds = session.secondsRemaining(transition, at: context.date)
                VStack(alignment: .leading, spacing: 6) {
                    Text(status(seconds))
                        .fontWeight(.semibold).monospacedDigit()
                    Text(.watchPartyNextReady(LocaleFormat.integer(transition.readyCount, locale: locale),
                                              LocaleFormat.integer(transition.participantCount, locale: locale)))
                        .foregroundStyle(.white.opacity(0.8))
                }
            }
            .padding(.vertical, bodySize * 0.4)
            controls
        }
        .font(.system(size: bodySize))
        .foregroundStyle(.white)
        .padding(inset)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func status(_ seconds: Int) -> LocalizedStringResource {
        if session.connection != .connected { return .watchPartyPlayerReconnecting }
        if !pending { return .watchPartyNextStarting }
        if seconds == 0 { return .watchPartyNextPreparing }
        return .watchPartyNextCountdown(LocaleFormat.integer(seconds, locale: locale))
    }

    @ViewBuilder
    private var controls: some View {
        #if os(tvOS)
        HStack(spacing: bodySize * 0.65) { actions }
            .focusSection()
            .defaultFocus($playFocused, true, priority: .userInitiated)
        #else
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) { actions }
            VStack(alignment: .leading, spacing: 8) { actions }
        }
        #endif
    }

    @ViewBuilder
    private var actions: some View {
        if session.room?.selfCanManageRoom == true, session.connection == .connected {
            if pending {
                Button { session.advance(transition, playNow: true) } label: {
                    Label(.watchPartyNextPlayNow, systemImage: "play.fill")
                }
                .accessibilityIdentifier("watchParty.next.playNow")
                #if os(tvOS)
                .focused($playFocused)
                .buttonStyle(WatchPartyButtonStyle(kind: .primary))
                #else
                .buttonStyle(.borderedProminent)
                #endif
                Button(.watchPartyNextCancel) { session.advance(transition, playNow: false) }
                    .accessibilityIdentifier("watchParty.next.cancel")
                    #if os(tvOS)
                    .buttonStyle(WatchPartyButtonStyle(kind: .secondary))
                    #else
                    .buttonStyle(.bordered)
                    #endif
                Button(.watchPartyButtonChangeTitle) {
                    session.advance(transition, playNow: false, changeTitle: true)
                }
                .accessibilityIdentifier("watchParty.next.changeTitle")
                #if os(tvOS)
                .buttonStyle(WatchPartyButtonStyle(kind: .secondary))
                #else
                .buttonStyle(.bordered)
                #endif
            } else {
                Button(.watchPartyOptionsReturnToLobby) { Task { await session.stopPlayback() } }
            }
        } else {
            Button(.watchPartyOptionsLeave) { session.leaveRoom() }
        }
    }
}

struct WatchPartyActivityView: View {
    let activity: WatchPartyActivity
    @Environment(\.locale) private var locale

    private var notice: (String, LocalizedStringResource)? {
        let name = AppLanguage.isolated(activity.actorName)
        switch activity.action {
        case "joined": return ("person.badge.plus", .watchPartyActivityJoined(name))
        case "left": return ("person.badge.minus", .watchPartyActivityLeft(name))
        case "play": return ("play.fill", .watchPartyActivityPlay(name))
        case "pause": return ("pause.fill", .watchPartyActivityPause(name))
        case "skip_intro": return ("forward.end.fill", .watchPartyActivitySkipIntro(name))
        case "skip_recap": return ("forward.end.fill", .watchPartyActivitySkipRecap(name))
        case "seek":
            guard let position = activity.positionSeconds, position.isFinite, position >= 0, position <= 604_800 else { return nil }
            return ("arrow.left.arrow.right", .watchPartyActivitySeek(name, PlayerTimeFormatter.formatHMS(position, locale: locale)))
        default: return nil
        }
    }

    var body: some View {
        if let (symbol, message) = notice {
            Label(message, systemImage: symbol)
                #if os(tvOS)
                .font(.system(size: 28, weight: .medium))
                .padding(.horizontal, 26).padding(.vertical, 16)
                #else
                .font(.callout.weight(.medium))
                .padding(.horizontal, 16).padding(.vertical, 10)
                #endif
                .lineLimit(2)
                .foregroundStyle(.white)
                .background(.black.opacity(0.8), in: Capsule())
                .accessibilityElement(children: .combine)
                .allowsHitTesting(false)
                .padding()
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }
}
