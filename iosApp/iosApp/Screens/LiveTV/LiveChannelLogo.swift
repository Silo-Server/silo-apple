import AetherEngine
import AVFoundation
import SwiftUI

/// The logo of the scheduled channel being watched, over its picture and
/// under the subtitles. It reads the playback clock, so clock ticks re-render
/// this layer rather than the player. Picture in Picture shows the video alone,
/// without it.
struct LiveChannelLogo: View {
    let viewModel: PlayerViewModel
    /// False while the player's controls show: they use the same corners.
    let isClear: Bool
    /// The one showing for coming to the channel is on.
    @State private var showsForTune = false
    /// The logo that has loaded: until then there is nothing to show.
    @State private var loadedURL: String?

    private struct TuneShowing: Equatable {
        let channelId: String
        let canBeSeen: Bool
    }

    var body: some View {
        // The session is not observed: channel playback, which begins with it, is.
        if viewModel.settings.showsChannelLogos, viewModel.isLiveChannelPlayback,
           let session = viewModel.liveChannelSession,
           let channel = LiveTVStore.shared.watchedChannel(session.channelId) ?? session.channel,
           let logo = channel.onScreenLogo, let url = channel.onScreenLogoUrl {
            let position = viewModel.currentTime
            let quiet = logo.avoidCredits ? viewModel.fileMarkers.occurrences.map(\.range) : []
            let canShow = isClear && viewModel.showsCurrentChannelPicture
                && !LiveTVOnScreenLogo.isQuiet(position, in: quiet)
            let canShowForTune = logo.showOnTune && canShow && viewModel.isPlaying && loadedURL == url
            GeometryReader { geometry in
                if let box = logo.box(
                    in: geometry.size, pictureAspect: viewModel.aetherEngine.pictureAspect,
                    fillsPlayer: viewModel.settings.videoGravity != .fit
                ) {
                    LiveChannelLogoImage(
                        logo: logo, url: url, box: box,
                        isUp: canShow && ((showsForTune && canShowForTune) || logo.isUp(at: position, quiet: quiet)),
                        leavesAtOnce: !canShow, brightnessPercent: viewModel.activeSubtitleBrightness,
                        loadedURL: $loadedURL
                    )
                }
            }
            // A corner is one of the screen, not of the language.
            .mediaLayoutDirection()
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .task(id: TuneShowing(channelId: session.channelId, canBeSeen: canShowForTune)) {
                showsForTune = false
                guard canShowForTune else { return }
                let left = session.beginTuneLogo(for: logo.showSeconds)
                guard left > 0 else { return }
                showsForTune = true
                try? await Task.sleep(for: .seconds(left))
                if !Task.isCancelled { showsForTune = false }
            }
        }
    }
}

/// The image stays mounted between showings, since its address is short-lived.
/// One that does not load draws nothing.
private struct LiveChannelLogoImage: View {
    let logo: LiveTVOnScreenLogo
    let url: String
    let box: CGRect
    let isUp: Bool
    /// Something else takes the corner now, so the logo does not fade slowly.
    let leavesAtOnce: Bool
    /// The viewer's subtitle brightness for this picture's dynamic range: white
    /// over HDR glares the same in both.
    let brightnessPercent: Int
    @Binding var loadedURL: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.periodic(
            from: Date(timeIntervalSince1970: 0), by: LiveTVOnScreenLogo.shiftSeconds
        )) { context in
            let shift = LiveTVOnScreenLogo.shift(at: context.date)
            // One percent of what the logo's own size is a percentage of.
            let percent = box.width / logo.widthPercent
            // Seen by the screen, not the viewer.
            let step = percent * 0.2
            styled
                .frame(width: box.width, height: box.height)
                .shadow(color: .black.opacity(0.45), radius: percent * 0.15)
                .compositingGroup()
                // Always applied, unlike `subtitleBrightnessDimming`, which would
                // load the image again on reaching or leaving 100%.
                .colorMultiply(Color(.sRGB, white: SubtitleBrightness.scale(forPercent: brightnessPercent)))
                .opacity(isUp ? logo.opacityPercent / 100 : 0)
                .animation(reduceMotion ? nil : .easeInOut(duration: leavesAtOnce ? 0.2 : 1), value: isUp)
                .position(x: box.midX + shift.dx * step, y: box.midY + shift.dy * step)
                .animation(reduceMotion ? nil : .easeInOut(duration: 1), value: shift)
        }
    }

    @ViewBuilder
    private var styled: some View {
        switch logo.style {
        case .color: image
        case .white: Color.white.mask { image }
        }
    }

    private var image: some View {
        AsyncImageView(
            url: url, contentMode: .fit, contentAlignment: alignment,
            placeholderStyle: .clear, placeholderSymbol: nil,
            onImageLoaded: { loadedURL = url }
        )
        // Two cached images can share one view, which then appears only once.
        .id(url)
    }

    private var alignment: Alignment {
        Alignment(
            horizontal: logo.corner.isLeft ? .leading : .trailing,
            vertical: logo.corner.isTop ? .top : .bottom
        )
    }
}

private extension AetherEngine {
    /// The video's width over its height as shown; nil until that is known.
    var pictureAspect: CGFloat? {
        let native = nativePlayerLayer?.player?.currentItem?.presentationSize
        return [native, softwareDisplaySize].lazy
            .compactMap { $0 }
            .first { $0.width > 0 && $0.height > 0 }
            .map { $0.width / $0.height }
    }
}
