#if os(tvOS)
import SwiftUI

/// Horizontal cast rail used on the tvOS item detail screen. Each card is
/// a focus-liftable portrait with the actor's name and character label.
struct TVDetailCastRail: View {
    let cast: [CastMember]
    let onTap: (String) -> Void
    /// Non-zero changes explicitly hand focus into the first cast card from
    /// the composite Series episode carousel.
    var focusRequest = 0
    var onFocusChange: ((Bool) -> Void)? = nil

    /// Also the decode size `PosterImageCache.prefetchVisibleMovieCast` warms.
    static let photoSize = CGSize(width: 200, height: 200)
    private let cardSpacing: CGFloat = 60
    private let maxEntries = 24
    @FocusState private var focusedCastId: String?
    @State private var cardInputs = TVFocusInputs()
    @State private var tap = TVLatestAction()

    var body: some View {
        let _ = tap.perform = onTap
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(spacing: cardSpacing) {
                // By position: one person can hold several credits under one
                // person ID, and duplicate IDs break the lazy stack and focus.
                ForEach(Array(cast.prefix(maxEntries).enumerated()), id: \.offset) { index, member in
                    TVFocusContent(inputs: cardInputs, context: member) {
                        TVCastCard(
                            member: member,
                            photoSize: Self.photoSize,
                            onTap: { [tap] in tap.perform($0) }
                        )
                    }
                    .equatable()
                    .focused($focusedCastId, equals: String(index))
                }
            }
            .padding(.vertical, 12)
        }
        .focusSection()
        // Land on the first person rather than the geometrically nearest card.
        .tvDefaultFocus(defaultFocusId, in: $focusedCastId)
        .scrollClipDisabled()
        .onChange(of: focusedCastId != nil) { _, focused in
            onFocusChange?(focused)
        }
        .onChange(of: focusRequest) { _, request in
            guard request > 0, let defaultFocusId else { return }
            focusedCastId = defaultFocusId
        }
    }

    private var defaultFocusId: String? {
        cast.isEmpty ? nil : "0"
    }
}

private struct TVCastCard: View {
    let member: CastMember
    let photoSize: CGSize
    let onTap: (String) -> Void

    var body: some View {
        Button {
            if let personId = member.personId { onTap(personId) }
        } label: {
            CastCardLabel(member: member, photoSize: photoSize)
        }
        .buttonStyle(
            TVCardFocusButtonStyle(
                scale: 1.05,
                focusedShadowOpacity: 0.35,
                focusedShadowRadius: 14,
                focusedShadowY: 6,
                unfocusedShadowOpacity: 0,
                unfocusedShadowRadius: 0,
                unfocusedShadowY: 0
            )
        )
    }
}

/// Card body rendered per-focus-state via `@Environment(\.isFocused)`
/// from the button style's makeBody context.
private struct CastCardLabel: View {
    let member: CastMember
    let photoSize: CGSize

    @Environment(\.isFocused) private var isFocused

    var body: some View {
        VStack(spacing: 12) {
            photo
            VStack(spacing: 4) {
                Text(member.name)
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundColor(isFocused ? .siloOnSurface : Color.siloOnSurface.opacity(0.88))
                    .lineLimit(2, reservesSpace: true)
                    .multilineTextAlignment(.center)
                if let character = member.character, !character.isEmpty {
                    Text(character)
                        .font(.system(size: 17, weight: .regular))
                        .foregroundColor(.siloSecondaryText)
                        .lineLimit(1)
                        .multilineTextAlignment(.center)
                }
            }
            .animation(.easeOut(duration: SiloTheme.fastDuration), value: isFocused)
        }
        .frame(width: photoSize.width)
    }

    @ViewBuilder
    private var photo: some View {
        ZStack {
            Color.siloSurfaceElevated
            if let url = member.photoUrl, !url.isEmpty {
                AsyncImageView(
                    url: url,
                    thumbhash: member.photoThumbhash,
                    targetSize: photoSize,
                    contentMode: .fill
                )
            } else {
                Image(systemName: "person.fill")
                    .font(.system(size: photoSize.width * 0.4))
                    .foregroundColor(.siloSecondaryText)
            }
        }
        .frame(width: photoSize.width, height: photoSize.height)
        .clipShape(Circle())
        .overlay(
            Circle()
                .stroke(
                    Color.white.opacity(isFocused ? TVCardOutline.opacity : 0.08),
                    lineWidth: isFocused ? TVCardOutline.lineWidth : 1
                )
        )
    }
}

#endif
