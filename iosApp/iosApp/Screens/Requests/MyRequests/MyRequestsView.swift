import SwiftUI

/// Request management. On iOS/macOS: the signed-in user's requests as an
/// inset-grouped list in the Downloads manager's shape — a stage track on
/// every row, swipe to cancel (or to remove a failed request), Open once a
/// title lands, and a filter menu in the navigation bar. Request
/// administration (approve, decline, retry) stays in the web admin. tvOS
/// renders the same data as a Skyline page (`TVRequestsPage`).
struct MyRequestsView: View {
    var body: some View {
        #if os(tvOS)
        TVRequestsPage(mode: .mine)
        #else
        RequestsAccessGate { PhoneMyRequestsView() }
        #endif
    }
}

#if !os(tvOS)
private struct PhoneMyRequestsView: View {
    @Environment(\.locale) private var locale
    @State private var viewModel = MyRequestsViewModel()
    @State private var filter: MyRequestsBucket?
    /// The failed request waiting on the remove confirmation.
    @State private var pendingRemoval: MediaRequest?
    @Environment(AppRouter.self) private var router

    var body: some View {
        List {
            mineContent
        }
        #if os(iOS)
        .listStyle(.insetGrouped)
        #else
        .listStyle(.inset)
        #endif
        .scrollContentBackground(.hidden)
        .siloPageBackground()
        .navigationTitle(.requestsMyRequests)
        .siloNavigationTitleDisplayMode(.large)
        .siloToolbarColorSchemeDark()
        .toolbar {
            if viewModel.buckets.count > 1 {
                ToolbarItem(placement: .primaryAction) { filterMenu }
            }
        }
        .task {
            await viewModel.load()
        }
        .refreshable {
            await viewModel.load()
        }
        .onChange(of: RequestsEventBus.shared.lastUpdate) { _, update in
            if let update { viewModel.applyRequestUpdate(update.record) }
        }
        // A removal in another window drops the row here too.
        .onChange(of: RequestsEventBus.shared.lastRemoval) { _, removed in
            if let removed { viewModel.applyRemoval(removed) }
        }
        .onChange(of: viewModel.buckets.map(\.bucket)) { _, buckets in
            // A filter whose last request moved on would leave a blank list.
            if let filter, !buckets.contains(filter) { self.filter = nil }
        }
        .requestRemoveConfirmation($pendingRemoval) { record in
            Task { await viewModel.remove(record) }
        }
        // Outside the list, so it stays when the last row goes.
        .overlay(alignment: .bottom) {
            if let notice = viewModel.notice {
                Text(notice)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Color.siloOnSurface)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 10)
                    .background(Capsule().fill(Color.siloChromeSelectedFill))
                    .padding(.bottom, 24)
                    .transition(.opacity)
                    .allowsHitTesting(false)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: viewModel.notice)
        .onChange(of: viewModel.notice) { _, notice in
            if let notice { AccessibilityNotification.Announcement(notice).post() }
        }
    }

    // MARK: - Filter

    /// One control in the navigation bar instead of a chip row that repeats
    /// the section headers. The icon fills while a filter is on.
    private var filterMenu: some View {
        Menu {
            Picker(.requestsFilterShow, selection: $filter) {
                Label(.requestsFilterAll, systemImage: "tray.full")
                    .tag(MyRequestsBucket?.none)
                ForEach(viewModel.buckets, id: \.bucket) { entry in
                    Label(
                        .requestsFilterOption(AppLanguage.string(entry.bucket.title), LocaleFormat.integer(entry.requests.count)),
                        systemImage: entry.bucket.systemImage
                    )
                        .tag(Optional(entry.bucket))
                }
            }
        } label: {
            Image(systemName: filter == nil
                ? "line.3.horizontal.decrease.circle"
                : "line.3.horizontal.decrease.circle.fill")
        }
        .accessibilityLabel(filter.map { LocalizedStringResource.requestsFilterActive(AppLanguage.string($0.title)) } ?? .requestsFilterButton)
        .sensoryFeedback(.selection, trigger: filter)
    }

    // MARK: - Mine

    @ViewBuilder
    private var mineContent: some View {
        if let error = viewModel.error, viewModel.buckets.isEmpty {
            fullRow { ErrorView(state: error, onRetry: { Task { await viewModel.load() } }).padding(.top, 60) }
        } else if viewModel.isLoading && viewModel.buckets.isEmpty {
            fullRow { MyRequestsSkeleton().padding(.horizontal, -16) }
        } else if viewModel.isEmpty {
            fullRow {
                EmptyStateView(
                    icon: "tray",
                    title: AppLanguage.string(.requestsMineEmptyTitle),
                    subtitle: AppLanguage.string(.requestsMineEmptyBody)
                )
                .padding(.top, 80)
            }
        } else {

            if let message = viewModel.actionErrorMessage {
                fullRow {
                    Text(message)
                        .font(.siloCaption)
                        .foregroundColor(.siloSecondaryText)
                        .frame(maxWidth: .infinity, alignment: .center)
                }
            }

            ForEach(visibleBuckets, id: \.bucket) { entry in
                Section {
                    ForEach(entry.requests) { record in
                        MyRequestRow(
                            record: record,
                            isBusy: viewModel.isBusy(record),
                            isDimmed: viewModel.isBusy(record),
                            onOpen: { router.openRequestRecord(record) },
                            onOpenInLibrary: record.libraryContentId.map { id in
                                { router.navigate(to: .itemDetail(contentId: id)) }
                            }
                        )
                        .listRowBackground(Color.siloGroupedCell)
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            if viewModel.canCancel(record) {
                                Button(role: .destructive) {
                                    Task { await viewModel.cancel(record) }
                                } label: {
                                    Label(.requestsRowSwipeCancel, systemImage: "xmark")
                                }
                                .accessibilityLabel(RequestRowCopy.action(.requestsActionCancel, on: record))
                            }
                            if viewModel.canRemove(record) {
                                Button(role: .destructive) {
                                    pendingRemoval = record
                                } label: {
                                    Label(.requestsRowRemove, systemImage: "trash")
                                }
                                .accessibilityLabel(RequestRowCopy.action(.requestsRowRemoveRequest, on: record))
                            }
                        }
                        .contextMenu {
                            if viewModel.canCancel(record) {
                                Button(role: .destructive) {
                                    Task { await viewModel.cancel(record) }
                                } label: {
                                    Label(RequestRowCopy.action(.requestsActionCancel, on: record), systemImage: "xmark.circle")
                                }
                            }
                            if viewModel.canRemove(record) {
                                Button(role: .destructive) {
                                    pendingRemoval = record
                                } label: {
                                    Label(RequestRowCopy.action(.requestsRowRemoveRequest, on: record), systemImage: "trash")
                                }
                            }
                        }
                    }
                } header: {
                    sectionHeader(entry.bucket.title, count: entry.requests.count)
                }
            }
        }
    }

    private var visibleBuckets: [(bucket: MyRequestsBucket, requests: [MediaRequest])] {
        guard let filter else { return viewModel.buckets }
        return viewModel.buckets.filter { $0.bucket == filter }
    }

    // MARK: - Helpers

    private func fullRow<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        content()
            .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
    }

    private func sectionHeader(_ title: LocalizedStringResource, count: Int) -> some View {
        HStack {
            Text(title)
            Spacer()
            Text("\(count)")
        }
        .font(.subheadline.weight(.medium))
        .foregroundColor(.siloSecondaryText)
        .textCase(nil)
    }
}

// MARK: - Rows

/// One request in the grouped list: poster, title, meta line, the stage
/// track, and a status line. The trailing slot is Open (in the library) or
/// a disclosure chevron.
struct MyRequestRow: View {
    let record: MediaRequest
    /// Takes no taps while another action is in flight.
    var isBusy = false
    /// Fades the row's content, e.g. while it's being cancelled.
    var isDimmed = false
    let onOpen: () -> Void
    var onOpenInLibrary: (() -> Void)? = nil

    var body: some View {
        let progress = RequestProgress(record: record)
        HStack(spacing: 12) {
            Button(action: onOpen) {
                HStack(spacing: 12) {
                    RequestRowPoster(path: record.posterPath)

                    VStack(alignment: .leading, spacing: 0) {
                        Text(record.title)
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundColor(.siloOnSurface)
                            .lineLimit(1)
                        Text(RequestRowCopy.meta(record, progress: progress))
                            .font(.caption)
                            .foregroundColor(.siloSecondaryText)
                            .lineLimit(3)
                            .padding(.top, 2)
                        RequestStageTrack(progress: progress)
                            .padding(.top, 9)
                        RequestStatusLabel(
                            progress: progress,
                            text: RequestRowCopy.status(record, progress: progress),
                            font: .caption.weight(.semibold),
                            color: .siloOnSurface,
                            lineLimit: 2
                        )
                        .padding(.top, 6)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .opacity(isDimmed ? 0.45 : 1)

            trailing(progress: progress)
        }
        .padding(.vertical, 4)
        .disabled(isBusy)
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder
    private func trailing(progress: RequestProgress) -> some View {
        if let onOpenInLibrary, progress.display == .inLibrary {
            RequestRowCapsuleButton(title: .requestsRowOpen, systemImage: "arrow.up.forward", action: onOpenInLibrary)
        } else {
            Image(systemName: "chevron.forward")
                .font(.footnote.weight(.semibold))
                .foregroundColor(.siloSecondaryText.opacity(0.7))
        }
    }
}

private struct RequestRowPoster: View {
    let path: String?

    var body: some View {
        Group {
            if let url = RequestImageURL.build(path, size: .poster) {
                AsyncImageView(url: url, targetSize: CGSize(width: 46, height: 69), contentMode: .fill)
            } else {
                Color.siloSurfaceElevated
            }
        }
        .frame(width: 46, height: 69)
        .clipShape(RoundedRectangle(cornerRadius: SiloTheme.smallCornerRadius, style: .continuous))
    }
}

private struct RequestRowCapsuleButton: View {
    let title: LocalizedStringResource
    let systemImage: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label(title, systemImage: systemImage)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(Color.siloOnSurface)
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(Capsule().fill(Color.siloChromeSelectedFill))
        }
        .buttonStyle(.borderless)
    }
}

#endif

extension View {
    /// Asks before removing a failed request, naming its title. Shared by the
    /// phone list and the tvOS page; the copy matches the web app.
    func requestRemoveConfirmation(
        _ pending: Binding<MediaRequest?>,
        onConfirm: @escaping (MediaRequest) -> Void
    ) -> some View {
        alert(
            Text(.requestsRemoveTitle),
            isPresented: Binding(
                get: { pending.wrappedValue != nil },
                set: { if !$0 { pending.wrappedValue = nil } }
            ),
            presenting: pending.wrappedValue
        ) { record in
            Button(.requestsRemoveConfirm, role: .destructive) { onConfirm(record) }
            Button(.requestsRemoveKeep, role: .cancel) {}
        } message: { record in
            Text(.requestsRemoveBody(record.title))
        }
    }
}

/// Row copy shared by the phone list and the tvOS marquee.
enum RequestRowCopy {
    /// The version and seasons that tell a title's requests apart, such as
    /// "4K · Season 2". Nil on servers that take one request per title, when
    /// the record names neither.
    @MainActor static func copy(_ record: MediaRequest) -> String? {
        let namesVersion = record.requestedVersion != nil || record.resultLabels?.isEmpty == false
            || RequestsFeatureStore.shared.selectionsSupported
        let parts = [
            namesVersion ? RequestVersionLabel.text(record.requestedVersion, includes: record.includedVersions,
                                                    results: record.resultLabels) : nil,
            RequestSeasonSummary.text(for: record.seasons, locale: AppLanguage.formattingLocale),
        ].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// "Cancel Request · 4K · Season 2".
    @MainActor static func action(_ title: LocalizedStringResource, on record: MediaRequest) -> String {
        [AppLanguage.string(title), copy(record)].compactMap { $0 }.joined(separator: " · ")
    }

    /// "Movie · Requested Sep 24 · 4K", or "Movie · Added Sep 13 · 4K" once
    /// it landed.
    @MainActor static func meta(_ record: MediaRequest, progress: RequestProgress) -> String {
        let kind = record.mediaType.displayName
        if progress.display == .inLibrary, let completed = record.completedAt {
            let added = AppLanguage.string(.requestsAddedOn(completed.formatted(.dateTime.month(.abbreviated).day().locale(AppLanguage.formattingLocale))))
            return [kind, added, copy(record)].compactMap { $0 }.joined(separator: " · ")
        }
        let requested = AppLanguage.string(.requestsRequestedOn(record.createdAt.formatted(.dateTime.month(.abbreviated).day().locale(AppLanguage.formattingLocale))))
        return [kind, requested, copy(record)].compactMap { $0 }.joined(separator: " · ")
    }

    /// The status line under the stage track: the long label, plus the
    /// per-quality summary while in flight or the reason when stuck.
    static func status(_ record: MediaRequest, progress: RequestProgress) -> String {
        if case .needsAttention(_, let reason) = progress.display,
           let copy = RequestErrorCopy.message(forToken: reason) {
            return "\(progress.longLabel) · \(copy)"
        }
        if progress.display == .onTheWay, let targets = RequestTargetSummary.text(for: record.targets) {
            return "\(progress.longLabel) · \(targets)"
        }
        return progress.longLabel
    }
}
