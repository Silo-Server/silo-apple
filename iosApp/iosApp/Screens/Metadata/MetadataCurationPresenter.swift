#if os(iOS)
import SwiftUI

private struct MetadataPresentation: Identifiable {
    enum Action { case edit, artwork, match, refresh }
    let id = UUID()
    let action: Action
    let target: MetadataCurationTarget
    let access: MetadataAccess
}

extension EnvironmentValues {
    @Entry var metadataSeries: ItemDetail?
}

@Observable @MainActor
private final class MetadataPresenter {
    var sheet: MetadataPresentation?
    var refresh: MetadataPresentation?

    func present(_ choice: MetadataPresentation) {
        guard choice.access.isCurrent else { return }
        if choice.action == .refresh { refresh = choice } else { sheet = choice }
    }
}

struct MetadataManageMenu: View {
    let target: MetadataCurationTarget
    var card = false
    var season: Season?
    var episode: EpisodeListItem?
    var detail: ItemDetail?

    @Environment(MetadataPresenter.self) private var presenter: MetadataPresenter?
    @Environment(\.locale) private var locale

    static func available(_ target: MetadataCurationTarget, card: Bool, access: MetadataAccess) -> Bool {
        (access.canCurate && (card ? target.supportsFixMatch : target.supportsEditMetadata))
            || artworkAvailable(target, access)
    }

    private static func artworkAvailable(_ target: MetadataCurationTarget, _ access: MetadataAccess) -> Bool {
        access.canEditArtwork && target.supportsArtwork
            && (target.mediaType != "episode" || access.capabilities?.episodeStills == true)
    }

    var body: some View {
        if presenter != nil, let access = SessionConfiguration.shared.metadataAccess,
           Self.available(target, card: card, access: access) {
            Divider()
            Menu {
                actions(for: target, access: access)
                if let detail, let season {
                    let child = MetadataCurationTarget.from(season: season, seriesDetail: detail,
                                                            libraryId: target.libraryId, locale: locale)
                    Menu(child.displayTitle) { actions(for: child, access: access) }
                }
                if let detail, let episode {
                    let child = MetadataCurationTarget.from(episode: episode, seriesDetail: detail,
                                                            libraryId: target.libraryId, locale: locale)
                    Menu(child.displayTitle) { actions(for: child, access: access) }
                }
            } label: {
                Label(.curationManageMenuTitle, systemImage: "wrench.and.screwdriver")
            }
        }
    }

    @ViewBuilder
    private func actions(for item: MetadataCurationTarget, access: MetadataAccess) -> some View {
        if access.canCurate && !card && item.supportsEditMetadata {
            Button(.curationEditMetadataTitle, systemImage: "square.and.pencil") {
                presenter?.present(MetadataPresentation(action: .edit, target: item, access: access))
            }
        }
        if Self.artworkAvailable(item, access) {
            Button(.curationChooseArtworkTitle, systemImage: "photo.on.rectangle.angled") {
                presenter?.present(MetadataPresentation(action: .artwork, target: item, access: access))
            }
        }
        if access.canCurate && item.supportsFixMatch {
            Button(.curationFixMatchTitle, systemImage: "magnifyingglass") {
                presenter?.present(MetadataPresentation(action: .match, target: item, access: access))
            }
        }
        if access.canCurate && !card && item.supportsRefresh {
            Button(.curationRefreshMetadataTitle, systemImage: "arrow.clockwise") {
                presenter?.present(MetadataPresentation(action: .refresh, target: item, access: access))
            }
        }
    }
}

struct MetadataCurationHost: ViewModifier {
    let router: AppRouter
    let inDetail: Bool
    @State private var presenter = MetadataPresenter()
    @State private var reserved = false
    private var jobs: MetadataRefreshCenter { SessionConfiguration.shared.metadataJobs }

    func body(content: Content) -> some View {
        content
            .environment(presenter)
            .sheet(item: $presenter.sheet, onDismiss: release) { selection in
                switch selection.action {
                case .edit: EditMetadataSheet(target: selection.target, access: selection.access)
                case .artwork: ChooseArtworkSheet(target: selection.target, access: selection.access)
                case .match: FixMatchSheet(target: selection.target, access: selection.access)
                case .refresh: EmptyView()
                }
            }
            .confirmationDialog(Text(.curationRefresh(presenter.refresh?.target.displayTitle ?? "")),
                                isPresented: Binding(get: { presenter.refresh != nil }, set: { if !$0 { presenter.refresh = nil } }),
                                titleVisibility: .visible, presenting: presenter.refresh) { selection in
                Button(.curationQuickRefresh) { jobs.refresh(selection.target, mode: .quick, access: selection.access) }
                Button(.curationCompleteRefresh) { jobs.refresh(selection.target, mode: .complete, access: selection.access) }
                Button(.commonCancel, role: .cancel) {}
            }
            .overlay(alignment: .bottom) {
                if inDetail == (router.presentedItemDetail != nil), presenter.sheet == nil, let notice = jobs.notice {
                    MetadataNoticeView(notice: notice)
                }
            }
            .onChange(of: SessionConfiguration.shared.generation) {
                presenter.sheet = nil
                presenter.refresh = nil
            }
            .onChange(of: presenter.sheet?.id) { _, id in
                if id != nil && inDetail && !reserved {
                    router.itemDetailDeferredRefitCount += 1
                    reserved = true
                }
            }
            .onDisappear { if presenter.sheet == nil { release() } }
    }

    private func release() {
        guard reserved else { return }
        reserved = false
        router.itemDetailDeferredRefitCount = max(0, router.itemDetailDeferredRefitCount - 1)
        router.refitItemDetail()
    }
}
#endif
