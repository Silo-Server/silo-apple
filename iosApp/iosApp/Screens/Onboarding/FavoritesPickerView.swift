import SwiftUI

#if !os(tvOS)
/// Pick favorites on iPhone, iPad and Mac, shown inside a navigation stack
/// (the introduction's, or a sheet from Settings → Getting started). See
/// ``FavoritesPickerModel``.
struct FavoritesPickerView: View {
    @State private var model: FavoritesPickerModel
    /// Done saved the picks; `added` says whether a favorite was created.
    let onFinish: (_ added: Bool) -> Void
    /// Continue on the empty screen: nothing to pick.
    let onSkip: () -> Void

    @MainActor
    init(model: FavoritesPickerModel? = nil,
         onFinish: @escaping (_ added: Bool) -> Void, onSkip: @escaping () -> Void) {
        _model = State(initialValue: model ?? FavoritesPickerModel())
        self.onFinish = onFinish
        self.onSkip = onSkip
    }

    var body: some View {
        content
            .background { SettingsBackdrop() }
            .navigationTitle(Text(.tasteSeedTitle))
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                if model.loadState == .ready, !model.isEmpty, !model.isLastRound {
                    ToolbarItem(placement: .confirmationAction) { doneButton(prominent: false) }
                }
            }
            .task { if model.loadState == .loading { await model.load() } }
            .interactiveDismissDisabled(model.isSaving)
            .preferredColorScheme(.dark)
    }

    @ViewBuilder
    private var content: some View {
        switch model.loadState {
        case .loading:
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        case .failed:
            VStack(spacing: 16) {
                Text(.tasteSeedLoadFailed).multilineTextAlignment(.center)
                Button(.commonRetry) { Task { await model.load() } }
                    .buttonStyle(.marquee(.glass, fullWidth: false))
            }
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .ready where model.isEmpty:
            VStack(spacing: 12) {
                Text(.tasteSeedEmptyTitle).font(.headline)
                Text(.tasteSeedEmptyBody).font(.callout).foregroundStyle(.secondary)
                Button(.tasteSeedContinue, action: onSkip)
                    .buttonStyle(.marquee(.glass, fullWidth: false))
                    .padding(.top, 8)
            }
            .multilineTextAlignment(.center)
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .ready:
            picker
        }
    }

    private var picker: some View {
        let picked = Set(model.selected.map(\.contentId))
        return ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                header
                if let round = model.currentRound { roundHeading(round) }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 104, maximum: 150), spacing: 12, alignment: .top)],
                          alignment: .leading, spacing: 18) {
                    ForEach(model.cards, id: \.contentId) { item in
                        FavoritesPickerCard(item: item, picked: picked.contains(item.contentId),
                                            locked: model.lockedIds.contains(item.contentId),
                                            disabled: model.isSaving) {
                            model.toggle(item)
                        }
                        .onAppear {
                            // The grid's last card scrolled into view: the next batch.
                            if model.currentRound == nil, item.contentId == model.cards.last?.contentId {
                                Task { await model.browseMore() }
                            }
                        }
                    }
                }
                .accessibilityElement(children: .contain)
                .accessibilityLabel(Text(model.currentRound == nil ? .tasteSeedGridLabel : .tasteSeedMoreLikeThis))
                if model.currentRound == nil { gridFooter }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .frame(maxWidth: 960)
            .frame(maxWidth: .infinity)
        }
        .animation(.snappy, value: model.rounds.count)
        .safeAreaInset(edge: .bottom) { bottomBar }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 12) {
                Text(status)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityAddTraits(.updatesFrequently)
                pickPreview
            }
            if let error = model.saveError { MarqueeErrorText(error) }
        }
    }

    private var status: LocalizedStringResource {
        let count = model.selected.count
        if count == 0 { return .tasteSeedPrompt(FavoritesPickerModel.minPicks) }
        if model.isReady { return .tasteSeedSelectedCount(count) }
        return .tasteSeedSelectedCountMore(FavoritesPickerModel.minPicks - count, LocaleFormat.integer(count))
    }

    /// The latest three picks; tapping one removes it.
    private var pickPreview: some View {
        let picks = Array(model.selected.suffix(FavoritesPickerModel.minPicks))
        return HStack(spacing: 6) {
            ForEach(0..<FavoritesPickerModel.minPicks, id: \.self) { index in
                if index < picks.count {
                    let item = picks[index]
                    Button { model.toggle(item) } label: {
                        ZStack {
                            AsyncImageView(url: item.posterUrl ?? "", thumbhash: item.posterThumbhash,
                                           targetSize: CGSize(width: 30, height: 45), contentMode: .fill)
                            if model.lockedIds.contains(item.contentId) {
                                Color.black.opacity(0.55)
                                Image(systemName: "lock.fill").font(.caption2).foregroundStyle(.white)
                            }
                        }
                        .frame(width: 30, height: 45)
                        .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .disabled(model.isSaving || model.lockedIds.contains(item.contentId))
                    .accessibilityLabel(Text(.tasteSeedDeselect(item.title)))
                    .transition(.scale.combined(with: .opacity))
                } else {
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.35), style: StrokeStyle(lineWidth: 1, dash: [3]))
                        .overlay { Image(systemName: "heart").font(.caption2).foregroundStyle(.secondary) }
                        .frame(width: 30, height: 45)
                        .accessibilityHidden(true)
                }
            }
        }
        .animation(.snappy, value: picks.map(\.contentId))
    }

    private func roundHeading(_ round: TasteSeedRanking.Round) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(.tasteSeedMoreLikeThis).font(.title3.weight(.bold)).accessibilityAddTraits(.isHeader)
                Spacer()
                Text(.tasteSeedRoundCount(model.rounds.count, model.totalRounds))
                    .font(.footnote.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            if !round.genres.isEmpty {
                HStack(spacing: 6) {
                    ForEach(round.genres, id: \.self) { genre in
                        Text(verbatim: genre)
                            .font(.caption.weight(.medium))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(Capsule().fill(Color.white.opacity(0.1)))
                    }
                }
            }
        }
    }

    /// Loads the next batch when it scrolls into view.
    @ViewBuilder
    private var gridFooter: some View {
        Group {
            if model.moreFailed {
                VStack(spacing: 10) {
                    Text(.tasteSeedLoadFailed).font(.footnote).foregroundStyle(.secondary)
                    Button(.commonRetry) { Task { await model.browseMore() } }
                        .buttonStyle(.marquee(.glass, fullWidth: false, compact: true))
                }
            } else if model.reachedEnd {
                Text(.tasteSeedEnd).font(.footnote).foregroundStyle(.secondary)
            } else if model.isLoadingMore {
                HStack(spacing: 8) {
                    ProgressView()
                    Text(.tasteSeedLoadingMore).font(.footnote).foregroundStyle(.secondary)
                }
            }
        }
        .frame(maxWidth: .infinity, minHeight: 48)
    }

    @ViewBuilder
    private var bottomBar: some View {
        if model.currentRound != nil || model.canRefine {
            HStack(spacing: 10) {
                if model.currentRound != nil {
                    Button(.tasteSeedBack) { model.backFromRound() }
                        .buttonStyle(.marquee(.plain, fullWidth: false))
                        .disabled(model.isSaving || model.isLoadingMore)
                }
                if model.isLastRound {
                    doneButton(prominent: true)
                } else if model.moreFailed, model.currentRound != nil || model.isReady {
                    Button(.commonRetry) { Task { await model.refine() } }
                        .buttonStyle(.marquee(.glass, fullWidth: false))
                } else if model.canRefine {
                    Button { Task { await model.refine() } } label: {
                        if model.currentRound == nil {
                            Label { Text(.tasteSeedRefine) } icon: { Image(systemName: "sparkles") }
                        } else {
                            Text(.firstRunTourNext)
                        }
                    }
                    .buttonStyle(.marquee(.primary, fullWidth: false, isLoading: model.isLoadingMore))
                    .disabled(model.isLoadingMore)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity)
            .background(.ultraThinMaterial)
        }
    }

    private func doneButton(prominent: Bool) -> some View {
        Button {
            Task { if await model.save() { onFinish(model.addedAny) } }
        } label: {
            Text(.tasteSeedDone)
        }
        .buttonStyle(.marquee(prominent ? .primary : .glass, fullWidth: false, isLoading: model.isSaving,
                              compact: !prominent))
        .disabled(!model.isReady || model.isSaving)
    }
}

/// One title: its poster with a heart, picked or not, and its year.
private struct FavoritesPickerCard: View {
    let item: BrowseItem
    let picked: Bool
    let locked: Bool
    let disabled: Bool
    let toggle: () -> Void

    var body: some View {
        Button(action: toggle) {
            VStack(alignment: .leading, spacing: 6) {
                AsyncImageView(url: item.posterUrl ?? "", thumbhash: item.posterThumbhash, contentMode: .fill)
                    .aspectRatio(2 / 3, contentMode: .fit)
                    .frame(maxWidth: .infinity)
                    .clipShape(RoundedRectangle(cornerRadius: SiloTheme.posterCornerRadius, style: .continuous))
                    .overlay(alignment: .topTrailing) {
                        Image(systemName: locked ? "lock.fill" : (picked ? "heart.fill" : "heart"))
                            .font(.footnote.weight(.bold))
                            .foregroundStyle(.white)
                            .frame(width: 28, height: 28)
                            .background(Circle().fill(picked ? Color.red : Color.black.opacity(0.55)))
                            .scaleEffect(picked ? 1.08 : 1)
                            .padding(6)
                    }
                    .overlay {
                        RoundedRectangle(cornerRadius: SiloTheme.posterCornerRadius, style: .continuous)
                            .strokeBorder(picked ? Color.red.opacity(0.85) : SiloTheme.cardBorderColor,
                                          lineWidth: picked ? 2.5 : SiloTheme.cardBorderWidth)
                    }
                Text(verbatim: item.title)
                    .font(.siloCardTitle)
                    .foregroundStyle(Color.siloOnSurface)
                    .lineLimit(1)
                if let year = item.year {
                    Text(verbatim: LocaleFormat.integer(year))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled || locked)
        .animation(.snappy(duration: 0.2), value: picked)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: item.year.map { "\(item.title), \(LocaleFormat.integer($0))" } ?? item.title))
        .accessibilityValue(picked ? Text(.tasteSeedPicked) : Text(verbatim: ""))
        .accessibilityAddTraits(picked ? [.isButton, .isSelected] : .isButton)
    }
}
#endif
