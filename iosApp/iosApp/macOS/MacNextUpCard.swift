#if os(macOS)
import SwiftUI

/// The Mac player's Up Next: a glass card in the bottom-trailing corner over
/// the credits, as on web, rather than the iPhone's screen that shrinks the
/// picture. It names what plays next and counts down to it, with Play Now
/// and either Keep Watching (before the end, or after a stop) or Close.
/// With nothing to play next it says the title is finished.
struct MacNextUpCard: View {
    let viewModel: PlayerViewModel
    let onClose: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 16) {
            if let episode = viewModel.nextUpEpisode, let still = episode.stillUrl {
                AsyncImageView(url: still, thumbhash: episode.stillThumbhash)
                    .scaledToFill()
                    .episodeSpoilerBlur(episode.isEpisode && EpisodeSpoilerPreferences.shared.settings.hidesImage(for: episode.watchState))
                    .frame(width: 176, height: 99)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .accessibilityHidden(true)
            }

            VStack(alignment: .leading, spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(viewModel.nextUpHeading)
                        .font(.system(size: 12, weight: .semibold))
                        .textCase(.uppercase)
                        .foregroundStyle(MacPlayerHUDStyle.ash)
                    if let episode = viewModel.nextUpEpisode {
                        if let label = episode.episodeLabel {
                            Text(verbatim: label)
                                .font(.system(size: 13))
                                .foregroundStyle(MacPlayerHUDStyle.ash)
                        }
                        if let title = episode.shownTitle {
                            Text(verbatim: title)
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(MacPlayerHUDStyle.paper)
                                .lineLimit(2)
                        }
                    } else if viewModel.isLoadingNextUpEpisode {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Text(viewModel.nextUpFinishedHeadline)
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(MacPlayerHUDStyle.paper)
                            .lineLimit(2)
                    }
                }

                HStack(spacing: 8) {
                    if viewModel.nextUpEpisode != nil {
                        Button {
                            viewModel.playNextEpisodeNow()
                        } label: {
                            Label {
                                if let seconds = viewModel.nextUpCountdownSeconds {
                                    Text(verbatim: "\(AppLanguage.string(.upNextPlayNow)) · \(LocaleFormat.integer(seconds))")
                                        .monospacedDigit()
                                } else {
                                    Text(.upNextPlayNow)
                                }
                            } icon: {
                                Image(systemName: "play.fill")
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(MacPlayerHUDStyle.paper)
                        .foregroundStyle(MacPlayerHUDStyle.ink)
                        .disabled(viewModel.isNextUpTransitioning)
                        .accessibilityValue(viewModel.nextUpCountdownSeconds.map {
                            Text(.upNextPlayingNextIn($0))
                        } ?? Text(verbatim: ""))
                    }

                    if viewModel.nextUpOffersKeepWatching {
                        Button {
                            if !viewModel.keepWatchingCurrentEpisode() { onClose() }
                        } label: {
                            Text(.upNextKeepWatching)
                        }
                        .buttonStyle(.bordered)
                        .disabled(viewModel.isNextUpTransitioning)
                    } else {
                        Button(action: onClose) {
                            Text(.upNextClose)
                        }
                        .buttonStyle(.bordered)
                    }
                }
                .controlSize(.large)
            }
            .frame(minWidth: 220, alignment: .leading)
        }
        .padding(16)
        .siloPlayerGlass(in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(Color.white.opacity(0.12), lineWidth: 1)
        }
        .shadow(color: .black.opacity(0.5), radius: 20, y: 10)
        .environment(\.colorScheme, .dark)
        // Leaves Space and Return to whichever card button holds keyboard
        // focus, matching `MacPlayerControls`.
        .focusedValue(\.macPlayerHUDHasFocus, true)
        .accessibilityElement(children: .contain)
    }
}
#endif
