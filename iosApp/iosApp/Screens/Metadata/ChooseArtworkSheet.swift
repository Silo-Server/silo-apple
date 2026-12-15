#if os(iOS)
import SwiftUI
import PhotosUI
import CoreTransferable

/// The picker owns the temporary URL only during the import callback.
private struct PhotoUpload: Transferable {
    let image: ValidatedUploadImage

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .image) { file in
            try await Task.detached(priority: .userInitiated) {
                PhotoUpload(image: try ImageUploadValidator.read(file.file))
            }.value
        }
    }
}

extension MetadataImageSlot {
    var title: LocalizedStringResource {
        switch self {
        case .poster: .curationPoster
        case .backdrop: .curationBackdrop
        case .logo: .curationLogo
        case .still: .curationStill
        }
    }
}

struct ChooseArtworkSheet: View {
    @State private var model: ChooseArtworkViewModel
    @State private var photo: PhotosPickerItem?
    @State private var showingFiles = false
    @State private var showingPhotos = false
    @State private var uploadSlot: MetadataImageSlot = .poster
    @Environment(\.dismiss) private var dismiss

    init(target: MetadataCurationTarget, access: MetadataAccess) {
        _model = State(initialValue: ChooseArtworkViewModel(target: target, access: access))
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    if model.availableSlots.count > 1 {
                        Picker(selection: $model.activeSlot) {
                            ForEach(model.availableSlots) { Text($0.title).tag($0) }
                        } label: { Text(.curationChooseArtworkTitle) }
                        .pickerStyle(.segmented)
                        .onChange(of: model.activeSlot) { model.resetFiltersForSlotChange() }
                    }
                    preview
                    Text(model.access.capabilities?.imageSlotLocks == true
                         ? LocalizedStringResource.curationArtworkNotice : .curationArtworkLegacy)
                        .font(.footnote).foregroundStyle(.secondary)
                    upload
                    if let error = model.errorMessage {
                        Text(error).foregroundStyle(Color.siloErrorInk)
                    }
                    if !model.providerErrors.isEmpty {
                        Text(.curationProvidersFailed(model.providerErrors.keys.sorted().joined(separator: ", ")))
                            .foregroundStyle(.secondary)
                    }
                    grid
                }
                .padding()
            }
            .navigationTitle(Text(.curationChooseArtworkTitle))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(.commonDone) { dismiss() } }
                ToolbarItem(placement: .primaryAction) { filters }
                ToolbarItem(placement: .confirmationAction) {
                    Button(.curationApply) {
                        guard let image = model.selectedImage else { return }
                        Task { if await model.applyImage(image) { applied() } }
                    }.disabled(!model.canApplySelection)
                }
            }
            .disabled(model.isBusy)
            .overlay { if model.isBusy { ProgressView() } }
        }
        .interactiveDismissDisabled(model.isBusy)
        .task { await model.loadImages() }
        .photosPicker(isPresented: $showingPhotos, selection: $photo, matching: .images)
        .onChange(of: photo) { _, item in
            guard let item else { return }
            photo = nil
            submit {
                guard let result = try await item.loadTransferable(type: PhotoUpload.self) else {
                    throw ImageUploadValidationError.unsupportedFormat
                }
                return result.image
            }
        }
        .fileImporter(isPresented: $showingFiles, allowedContentTypes: [.image]) { result in
            switch result {
            case .success(let url): submit { try ImageUploadValidator.read(url) }
            case .failure(let error):
                if (error as NSError).code != NSUserCancelledError {
                    model.errorMessage = AppLanguage.string(.curationFileReadFailedError)
                }
            }
        }
    }

    private var preview: some View {
        VStack {
            if let url = model.previewImage?.url ?? fallback {
                AsyncImageView(url: url, contentMode: .fit)
                    .frame(maxWidth: .infinity).frame(height: model.activeSlot == .poster ? 230 : 160)
                    .clipShape(.rect(cornerRadius: 8))
            }
            Text(model.target.displayTitle).font(.headline)
            if let image = model.previewImage {
                Text([image.displayProvider, image.resolutionText, image.isTextless
                      ? AppLanguage.string(.curationTextless) : image.language.uppercased()]
                    .compactMap { $0 }.joined(separator: " · ")).font(.caption)
            }
        }
    }

    private var fallback: String? {
        switch model.activeSlot {
        case .poster, .still: model.target.posterUrl
        case .backdrop: model.target.backdropUrl
        case .logo: model.target.logoUrl
        }
    }

    private var filters: some View {
        Menu {
            Picker(selection: $model.activeProvider) {
                Text(.curationAllProvidersLabel).tag(String?.none)
                ForEach(model.providerBuckets) { bucket in
                    Text(verbatim: "\(bucket.id.uppercased()) (\(LocaleFormat.integer(bucket.count)))").tag(Optional(bucket.id))
                }
            } label: { Text(.curationProviderKeyPlaceholder) }
            Picker(selection: $model.language) {
                Text(.curationAnyLanguage).tag(String?.none)
                ForEach(Set(model.slotImages.filter { !$0.isTextless }.map(\.language)).sorted(), id: \.self) { language in
                    Text(LocaleFormat.languageName(language) ?? language).tag(Optional(language))
                }
            } label: { Text(.curationLanguage) }
            .disabled(model.textlessOnly)
            if model.activeSlot != .logo {
                Toggle(isOn: $model.textlessOnly) { Text(.curationTextlessOnlyLabel) }
            }
        } label: {
            Label(.curationFilterMenuLabel, systemImage: "line.3.horizontal.decrease.circle")
        }
        .onChange(of: model.language) { model.selectedImage = nil }
        .onChange(of: model.activeProvider) { model.selectedImage = nil }
        .onChange(of: model.textlessOnly) { model.selectedImage = nil }
    }

    private var upload: some View {
        VStack {
            Menu {
                Button(.curationUploadFromPhotos, systemImage: "photo") {
                    uploadSlot = model.activeSlot
                    showingPhotos = true
                }
                Button(.curationUploadFromFiles, systemImage: "folder") {
                    uploadSlot = model.activeSlot
                    showingFiles = true
                }
            } label: { Label(.curationUploadMenuLabel, systemImage: "arrow.up.doc") }
            .siloSecondaryButton()
            Text(.curationDropArtworkHint).font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .dropDestination(for: URL.self) { urls, _ in
            guard !model.isBusy, let url = urls.first, url.isFileURL else { return false }
            uploadSlot = model.activeSlot
            submit { try ImageUploadValidator.read(url) }
            return true
        }
    }

    @ViewBuilder private var grid: some View {
        if model.isLoading {
            ProgressView { Text(.curationLoadingArtwork) }
        } else if model.filteredImages.isEmpty {
            EmptyStateView(icon: "photo", title: AppLanguage.string(.curationNoArtworkTitle),
                           subtitle: AppLanguage.string(model.slotImages.isEmpty ? .curationNoArtworkMessage : .curationEmptyFilter))
        } else {
            let minimum: CGFloat = model.activeSlot == .poster ? 105 : 158
            LazyVGrid(columns: [GridItem(.adaptive(minimum: minimum), spacing: 10)], spacing: 12) {
                ForEach(model.filteredImages) { image in
                    Button { model.selectedImage = image } label: {
                        VStack(spacing: 4) {
                            Color.siloSurfaceElevated.aspectRatio(model.activeSlot.aspectRatio, contentMode: .fit)
                                .overlay {
                                    if let url = image.url {
                                        AsyncImageView(url: url, contentMode: model.activeSlot == .logo ? .fit : .fill)
                                    }
                                }
                                .clipShape(.rect(cornerRadius: 8))
                                .overlay {
                                    if image == model.selectedImage {
                                        RoundedRectangle(cornerRadius: 8).strokeBorder(.primary, lineWidth: 3)
                                    }
                                }
                            if model.isCurrent(image) { Text(.curationCurrentBadge) }
                            Text(image.displayProvider)
                            if let resolution = image.resolutionText { Text(resolution) }
                        }.font(.caption)
                    }.buttonStyle(.plain).accessibilityAddTraits(image == model.selectedImage ? .isSelected : [])
                }
            }
        }
    }

    private func submit(_ load: @escaping @Sendable () async throws -> ValidatedUploadImage) {
        let slot = uploadSlot
        Task { if await model.upload(slot: slot, load: load) { applied() } }
    }

    private func applied() {
        SessionConfiguration.shared.metadataJobs.show(AppLanguage.string(.curationArtworkUpdatedToast))
        dismiss()
    }
}
#endif
