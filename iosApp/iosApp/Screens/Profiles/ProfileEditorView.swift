import SwiftUI
#if os(iOS)
import PhotosUI
import ImageIO
#endif

enum ProfileSaveResult: Equatable {
    case reload
    case unconfirmedAccess
    case updated(UserProfile)
    case deleted
}

/// On tvOS this is a full-screen two-column takeover (live preview on the
/// left, form on the right). On iOS the avatar chooser has its own page so the
/// editable fields stay within reach even in a short sheet.
struct ProfileEditorView: View {
    @Environment(\.locale) private var locale
    let edit: HouseholdProfileEdit?
    let onSaved: (ProfileSaveResult) -> Void
    @State private var draft: ProfileDraft
    @State private var confirmDeletion = false
    @State private var allowanceLoad: AllowanceLoad = .hidden
    @State private var allowanceAttempt = 0
    @State private var showsAllowances = false
    #if os(tvOS)
    @State private var openPicker: AccessPicker?
    #endif
    #if os(iOS)
    @State private var selectedPhoto: PhotosPickerItem?
    @State private var showsAvatars = false
    #endif

    init(edit: HouseholdProfileEdit? = nil, onSaved: @escaping (ProfileSaveResult) -> Void) {
        self.edit = edit
        self.onSaved = onSaved
        _draft = State(initialValue: ProfileDraft(profile: edit?.profile))
        _farmAvatarsSupported = State(initialValue: edit?.household.farmAvatarsSupported == true)
        _requestsAllowedSupported = State(initialValue: edit.map { $0.household.requestsAllowedSupported == true })
    }

    private var title: LocalizedStringResource { edit == nil ? .newProfileTitle : .profilesEditTitle }
    private var saveLabel: LocalizedStringResource { edit == nil ? .newProfileCreate : .commonSave }
    private var pinLabel: LocalizedStringResource {
        edit?.profile.hasPin == true ? .profilesEditPinLabel : .newProfilePin
    }
    private var valid: Bool {
        guard !draft.trimmedName.isEmpty, draft.trimmedName.unicodeScalars.count <= 64,
              ProfilePIN.isAcceptableForCreate(draft.pin), selectedPhotoReady else { return false }
        guard let edit else { return true }
        return draft.photo != nil || draft.patch(for: edit) != nil
    }

    @State private var farmAvatarsSupported = false
    @State private var categories: [ProfileAvatarCatalog.Category] = []
    @State private var selectedCategoryID: String?
    /// The server accepts `requests_allowed`; until it says so the switch is
    /// hidden and the member is never sent. Nil until the household list has
    /// been read.
    @State private var requestsAllowedSupported: Bool?
    @State private var libraries: [Library] = []
    @State private var libraryLoad: LibraryLoad = .loading
    /// A retry after a failed read runs with the failed state still shown,
    /// so the focused Try Again button stays mounted on tvOS.
    @State private var isRetryingLibraries: Bool = false
    @State private var isLoading: Bool = false
    @State private var formError: CreateProfileFailure?
    @Environment(\.dismiss) private var dismiss

    @FocusState private var focusedField: Field?

    private enum Field: Hashable { case name, pin }

    private enum AllowanceLoad: Equatable {
        case hidden
        case available(includesServerCollections: Bool)
        case failed(retrying: Bool)
    }

    /// The catalog text says 4, `ProfilePIN.length`.
    private static let incompletePINHint: LocalizedStringResource = .newProfilePinHint

    /// Whether the assignable libraries are known yet. A failed read is kept
    /// apart from an empty list so the form never claims there is nothing to
    /// assign when it simply could not ask.
    private enum LibraryLoad: Equatable {
        case loading
        case loaded
        case failed(String)
    }

    private var avatarLanguage: String? {
        farmAvatarsSupported ? AppLanguage.language(of: locale) : nil
    }

    var body: some View {
        Group {
            #if os(tvOS)
            tvOSLayout
            #elseif os(macOS)
            macOSLayout
            #else
            iOSLayout
            #endif
        }
        .interactiveDismissDisabled(isLoading)
        .allowsHitTesting(!isLoading)
        .alert(.profilesDeleteConfirmTitle(edit?.profile.name ?? ""), isPresented: $confirmDeletion) {
            Button(.profilesDeleteOption, role: .destructive) {
                Task { await submit(deleting: true) }
            }
            Button(.commonCancel, role: .cancel) {}
        } message: {
            Text(.profilesDeleteBody)
        }
        .alert(
            formError?.title ?? "",
            isPresented: Binding(
                get: { formError != nil },
                set: { if !$0 { formError = nil } }
            ),
            presenting: formError
        ) { err in
            Button(.newProfileOk, role: .cancel) {
                formError = nil
                // The server may already have the profile: close the form so
                // the refreshed list shows whether it exists before any retry.
                if let result = err.resultOnDismiss { onSaved(result) }
            }
        } message: { err in
            Text(err.message)
        }
        .task {
            if edit?.profile.isPrimary != true { await loadLibraries() }
        }
        .task(id: allowanceAttempt) { await loadAllowances() }
        .sheet(isPresented: $showsAllowances) {
            if let edit, case .available(let includesServerCollections) = allowanceLoad {
                ProfileAllowances(edit: edit, includesServerCollections: includesServerCollections)
            }
        }
        .task {
            if edit == nil { await loadProfileSupport() }
        }
        .task(id: avatarLanguage) {
            guard let avatarLanguage else { return }
            let catalog = await SiloAPI.shared.profileAvatarCatalog(locale: avatarLanguage)
            guard !Task.isCancelled else { return }
            categories = catalog
            if selectedCategoryID == nil {
                selectedCategoryID = catalog.first { $0.presets.contains { $0.ref == draft.avatar } }?.id
            }
        }
    }

    // MARK: - tvOS

    #if os(tvOS)
    private var tvOSLayout: some View {
        ZStack {
            Color.siloBackground.ignoresSafeArea()
            RadialGradient(
                colors: [Color.white.opacity(0.06), Color.black.opacity(0)],
                center: .center,
                startRadius: 0,
                endRadius: 900
            )
            .ignoresSafeArea()

            VStack(spacing: 0) {
                tvOSHeader
                    .padding(.top, 60)
                    .padding(.horizontal, 80)

                HStack(alignment: .top, spacing: 80) {
                    previewColumn

                    // Keep scrolling rows below Cancel. Extend the viewport
                    // sideways so the focused button can grow past the column.
                    let focusMargin: CGFloat = 64
                    ScrollView(.vertical, showsIndicators: false) {
                        pickerColumn
                            .padding(.horizontal, focusMargin)
                            .padding(.top, 16)
                            .padding(.bottom, 40)
                    }
                    .padding(.horizontal, -focusMargin)
                }
                .frame(maxHeight: .infinity)
                .padding(.horizontal, 80)
                .padding(.top, 32)
            }
        }
        .onExitCommand { if !isLoading { dismiss() } }
        .tvFocusCover(item: openPicker) { picker in
            TVSettingsPickerSheet(
                title: picker.title,
                options: pickerOptions(picker),
                selection: pickerSelection(picker),
                onDismiss: { openPicker = nil }
            )
        }
    }

    private var tvOSHeader: some View {
        HStack(alignment: .center) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.system(size: 48, weight: .semibold))
                    .tracking(-0.4)
                    .foregroundStyle(.white)
                Text(edit == nil ? LocalizedStringResource.newProfilePickLook : .profilesEditSubtitle)
                    .font(.system(size: 23))
                    .foregroundStyle(.white.opacity(0.55))
            }
            Spacer()
            Button { if !isLoading { dismiss() } } label: {
                HStack(spacing: 6) {
                    Image(systemName: "xmark")
                        .font(.system(size: 18, weight: .semibold))
                    Text(.commonCancel)
                        .font(.system(size: 23, weight: .medium))
                }
            }
            .buttonStyle(GhostChipButtonStyle())
        }
    }

    private var previewColumn: some View {
        VStack(spacing: 24) {
            preview

            if draft.name.trimmingCharacters(in: .whitespaces).isEmpty {
                Text(.newProfilePreview)
                    .font(.system(size: 21))
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.white.opacity(0.45))
                    .padding(.top, 8)
            }
        }
        .frame(width: 360)
        .padding(.top, 8)
    }

    private var pickerColumn: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !categories.isEmpty {
                TVSettingsSectionHeader(.profilesFormAvatar)
                categoryPicker
                presetGrid
                    .padding(.vertical, 14)
            }
            if edit != nil { initialsRow }

            TVSettingsSectionHeader(.newProfileName)
            MarqueeTVField(
                systemImage: "person",
                placeholder: AppLanguage.string(.newProfileNamePlaceholder, locale: locale),
                text: $draft.name,
                focus: $focusedField,
                equals: .name,
                isError: nameIsTooLong,
                capitalization: .words,
                focusScale: 1.012
            )
            .submitLabel(.next)
            if nameIsTooLong { TVSettingsWarningFooter(.profilesEditNameLength) }

            TVSettingsSectionHeader(pinLabel)
            if !draft.removePin {
                MarqueeTVField(
                    systemImage: "lock",
                    placeholder: AppLanguage.string(.newProfilePinPlaceholder, locale: locale),
                    text: $draft.pin,
                    focus: $focusedField,
                    equals: .pin,
                    content: .number,
                    isSecure: true,
                    focusScale: 1.012
                )
                .onChange(of: draft.pin) { _, newValue in sanitizePIN(newValue) }
                // Plain text only: it must not join the focus graph.
                if !ProfilePIN.isAcceptableForCreate(draft.pin) {
                    TVSettingsFooter(edit == nil ? Self.incompletePINHint : .profilesErrorPinLength)
                }
            }
            if edit?.profile.hasPin == true {
                TVSettingsToggleRow(title: .profilesEditRemovePin, isOn: draft.removePin) {
                    draft.removePin.toggle()
                    if draft.removePin { draft.pin = "" }
                }
            }

            accessRows
                .padding(.top, 28)

            Button(saveLabel) {
                guard !isLoading else { return }
                Task { await submit() }
            }
            .buttonStyle(SiloPrimaryButtonStyle(isLoading: isLoading))
            // Gate validity via .disabled, but not the in-flight state: disabling
            // the focused button mid-create bounces focus to a neighbour. The
            // spinner label signals progress and re-entry is guarded above.
            .disabled(!valid)
            .opacity(valid ? 1 : 0.4)
            .padding(.top, 28)

            if edit?.canDelete == true {
                Button { if !isLoading { confirmDeletion = true } } label: {
                    Text(.profilesDeleteOption)
                        .font(.system(size: 25, weight: .medium))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(TVSettingsPaneRowStyle(isDestructive: true))
                .padding(.top, 14)
            }
        }
    }

    /// Always present, so choosing it doesn't remove the button with focus.
    private var initialsRow: some View {
        let isSelected = draft.avatar.isEmpty && draft.avatarURL == nil && draft.photo == nil
        return Button { chooseAvatar(nil) } label: {
            HStack(spacing: 14) {
                Text(.profilesEditInitials)
                    .font(.system(size: 25, weight: .medium))
                Spacer(minLength: 16)
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 24, weight: .semibold))
                    .foregroundStyle(isSelected ? Color.siloSwitchOn : .clear)
            }
        }
        .buttonStyle(TVSettingsPaneRowStyle(isSelected: isSelected))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    /// The same rows as Settings, one per limit.
    private var accessRows: some View {
        VStack(alignment: .leading, spacing: 10) {
            TVSettingsToggleRow(
                title: .newProfileChild,
                detail: .newProfileChildDetail,
                isOn: draft.isChild
            ) { draft.isChild.toggle() }

            if draft.isChild || edit != nil {
                pickerRow(.rating)
                if let edit {
                    if edit.household.maxAdvisoryAgeSupported == true {
                        pickerRow(.age)
                        if draft.access.maxAdvisoryAge != nil && edit.household.requireAdvisoryAgeSupported == true {
                            TVSettingsToggleRow(
                                title: .profilesEditRequireAge,
                                isOn: draft.access.requireAdvisoryAge
                            ) { draft.access.requireAdvisoryAge.toggle() }
                        }
                    }
                    pickerRow(.quality)
                }
                allowancesRow
            }

            if requestsAllowedSupported == true {
                TVSettingsToggleRow(
                    title: .newProfileRequestsAllowed,
                    detail: .newProfileRequestsAllowedHelp,
                    isOn: draft.access.requestsAllowed
                ) { requestsAllowedBinding.wrappedValue.toggle() }
            }

            if draft.isChild || edit != nil, edit?.profile.isPrimary != true {
                TVSettingsToggleRow(
                    title: .newProfileRestrict,
                    isOn: draft.access.libraryRestrictionsEnabled
                ) { draft.access.libraryRestrictionsEnabled.toggle() }
                if draft.access.libraryRestrictionsEnabled { libraryRows }
            }
        }
    }

    @ViewBuilder
    private var libraryRows: some View {
        switch libraryLoad {
        case .loading:
            TVSettingsFooter(.newProfileLibrariesLoading)
        case .failed(let message):
            TVSettingsFooter(.newProfileLibrariesFailedDetail(message))
            // Not `.disabled` while retrying: that would move focus off the
            // button, which is what keeping it mounted avoids.
            pageRow(.profilesAccessRetry, isRetrying: isRetryingLibraries) {
                guard !isRetryingLibraries else { return }
                Task { await loadLibraries() }
            }
        case .loaded where libraries.isEmpty:
            TVSettingsFooter(.newProfileLibrariesEmpty)
        case .loaded:
            TVSettingsSectionHeader(.newProfileAllowed)
            ForEach(libraries) { library in
                let isAllowed = libraryAllowed(library)
                TVSettingsToggleRow(title: .verbatim(library.name), isOn: isAllowed.wrappedValue) {
                    isAllowed.wrappedValue.toggle()
                }
            }
        }
    }

    @ViewBuilder
    private var allowancesRow: some View {
        if allowanceLoad != .hidden {
            if case .failed = allowanceLoad { TVSettingsFooter(.profilesEditAllowancesError) }
            // One button for both states, so it keeps focus when a retry succeeds.
            pageRow(
                allowancesAvailable ? .webProfilesAllowedTitlesHeading : .profilesAccessRetry,
                isRetrying: allowanceLoad == .failed(retrying: true),
                opensPage: allowancesAvailable,
                action: openAllowances
            )
        }
    }

    private func pageRow(
        _ title: LocalizedStringResource,
        isRetrying: Bool,
        opensPage: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 14) {
                Text(title)
                    .font(.system(size: 25, weight: .medium))
                Spacer(minLength: 16)
                if isRetrying { ProgressView().controlSize(.small) }
                if opensPage {
                    Image(systemName: "chevron.forward")
                        .font(.system(size: 17, weight: .semibold))
                        .opacity(0.5)
                }
            }
        }
        .buttonStyle(TVSettingsPaneRowStyle())
        .accessibilityValue(isRetrying ? AppLanguage.string(.commonLoading) : "")
    }

    // MARK: tvOS pickers

    private enum AccessPicker: String, Identifiable {
        case rating, age, quality
        var id: String { rawValue }

        var title: LocalizedStringResource {
            switch self {
            case .rating: .newProfileRating
            case .age: .profilesEditAge
            case .quality: .profilesEditQuality
            }
        }
    }

    private func pickerRow(_ picker: AccessPicker) -> some View {
        let selected = pickerSelection(picker).wrappedValue
        return TVSettingsPickerRow(
            title: picker.title,
            value: pickerOptions(picker).first { $0.id == selected }?.label
        ) { openPicker = picker }
    }

    private func pickerOptions(_ picker: AccessPicker) -> [TVSettingsOption] {
        switch picker {
        case .rating:
            ratingOptions.map { TVSettingsOption(id: $0.value, label: $0.label) }
        case .age:
            [TVSettingsOption(id: "", label: .profilesEditNoLimit)] + (1...21).map {
                TVSettingsOption(id: String($0), label: .verbatim($0.formatted(.number.locale(locale))))
            }
        case .quality:
            qualityOptions.map { TVSettingsOption(id: $0.value, label: $0.label) }
        }
    }

    private func pickerSelection(_ picker: AccessPicker) -> Binding<String> {
        switch picker {
        case .rating: $draft.access.maxContentRating
        case .quality: $draft.access.maxPlaybackQuality
        case .age: Binding(
            get: { draft.access.maxAdvisoryAge.map { String($0) } ?? "" },
            set: { draft.access.maxAdvisoryAge = Int($0) }
        )
        }
    }
    #endif

    // MARK: - iOS

    #if os(iOS)
    private var iOSLayout: some View {
        NavigationStack {
            Form {
                Section {
                    avatarPreview
                        .frame(maxWidth: .infinity)
                        .listRowBackground(Color.clear)
                        .listRowInsets(EdgeInsets())
                }

                Section {
                    LabeledContent {
                        nameField
                            .multilineTextAlignment(.trailing)
                            .submitLabel(.next)
                            .onSubmit { focusedField = .pin }
                    } label: {
                        Text(.newProfileName)
                    }
                    pinField
                } footer: {
                    if nameIsTooLong {
                        Text(.profilesEditNameLength).foregroundStyle(.red)
                    }
                    if !ProfilePIN.isAcceptableForCreate(draft.pin) {
                        Text(edit == nil ? Self.incompletePINHint : .profilesErrorPinLength)
                    } else if edit?.profile.hasPin == true && !draft.removePin {
                        Text(pinLabel)
                    }
                }

                Section {
                    Toggle(.newProfileChild, isOn: $draft.isChild)
                        .siloSettingsSwitchStyle()
                } footer: {
                    Text(.newProfileChildDetail)
                }

                if draft.isChild || edit != nil {
                    Section { ratingControls }
                    if edit?.profile.isPrimary != true {
                        Section { libraryControls }
                    }
                }

                if requestsAllowedSupported == true {
                    Section {
                        Toggle(.newProfileRequestsAllowed, isOn: requestsAllowedBinding)
                            .siloSettingsSwitchStyle()
                    } footer: {
                        Text(.newProfileRequestsAllowedHelp)
                    }
                }

                if edit?.canDelete == true {
                    Section { deleteButton }
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .siloScrollContentBackgroundHidden()
            .siloSheetBackground(legacyColor: .siloBackground)
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .navigationDestination(isPresented: $showsAvatars) { avatarChooser }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: {
                        Label(.commonCancel, systemImage: "xmark")
                    }
                    .disabled(isLoading)
                }
                ToolbarItem(placement: .confirmationAction) {
                    if isLoading {
                        ProgressView()
                    } else {
                        Button { Task { await submit() } } label: {
                            Label(saveLabel, systemImage: "checkmark")
                        }
                        .disabled(!valid)
                    }
                }
            }
        }
        .tint(.siloPrimary)
        .task(id: selectedPhoto) { await loadPhoto() }
    }

    private var canUseInitials: Bool {
        !draft.avatar.isEmpty || draft.avatarURL != nil || draft.photo != nil
    }

    @ViewBuilder
    private var avatarPreview: some View {
        if !categories.isEmpty || edit?.household.avatarUploadEnabled == true || canUseInitials {
            Button {
                focusedField = nil
                showsAvatars = true
            } label: {
                avatarImage
                    .overlay(alignment: .bottomTrailing) {
                        Image(systemName: "pencil.circle.fill")
                            .font(.title)
                            .symbolRenderingMode(.palette)
                            .foregroundStyle(.black, .white)
                            .background(.black, in: Circle())
                    }
                    .padding(4)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(.profilesFormAvatar))
        } else {
            avatarImage.accessibilityHidden(true)
        }
    }

    @ViewBuilder
    private var avatarImage: some View {
        let size: CGFloat = 84
        if selectedPhoto != nil {
            ProgressView().frame(width: size, height: size)
        } else if let data = draft.photo, let image = UIImage(data: data) {
            Image(uiImage: image).resizable().scaledToFill()
                .frame(width: size, height: size)
                .clipShape(Circle())
        } else {
            ProfileAvatarView(avatar: draft.avatar, imageUrl: draft.avatarURL, name: draft.name,
                              size: size, backgroundColor: ProfileTilePalette.tint(for: edit?.profile.id ?? "preview"))
        }
    }

    private var avatarChooser: some View {
        Form {
            Section {
                if edit?.household.avatarUploadEnabled == true {
                    PhotosPicker(selection: $selectedPhoto, matching: .images) {
                        HStack {
                            Label(.profilesEditPhoto, systemImage: "photo")
                            if selectedPhoto != nil { ProgressView() }
                        }
                    }
                }
                if canUseInitials {
                    Button {
                        chooseAvatar(nil)
                        showsAvatars = false
                    } label: {
                        Label(.profilesEditInitials, systemImage: "person.crop.circle")
                    }
                }
                if let category, categories.count > 1 {
                    Picker(.profilesFormStyle, selection: Binding(
                        get: { category.id },
                        set: { selectedCategoryID = $0 }
                    )) {
                        ForEach(categories) { item in
                            Text(verbatim: item.label).tag(item.id)
                        }
                    }
                    .pickerStyle(.menu)
                }
            }
            if let category {
                Section {
                    avatarGrid(category)
                }
            }
        }
        .navigationTitle(Text(.profilesFormAvatar))
        .navigationBarTitleDisplayMode(.inline)
        .siloScrollContentBackgroundHidden()
        .siloSheetBackground(legacyColor: .siloBackground)
    }

    private func avatarGrid(_ category: ProfileAvatarCatalog.Category) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 64), spacing: 14)], spacing: 16) {
            ForEach(category.presets) { preset in
                PresetCell(
                    preset: preset,
                    isSelected: preset.ref == draft.avatar && draft.photo == nil,
                    onSelect: {
                        chooseAvatar(preset)
                        showsAvatars = false
                    }
                )
            }
        }
        .listRowInsets(EdgeInsets(top: 4, leading: 4, bottom: 4, trailing: 4))
        .listRowBackground(Color.clear)
    }

    // Keep the transfer alive if the user returns to the editor during a download.
    private func loadPhoto() async {
        guard let item = selectedPhoto else { return }
        let data = try? await item.loadTransferable(type: Data.self)
        guard !Task.isCancelled, item == selectedPhoto else { return }
        selectedPhoto = nil
        guard let data, let jpeg = Self.avatarJPEG(data) else {
            formError = CreateProfileFailure(title: AppLanguage.string(.profilesEditTitle),
                                             message: AppLanguage.string(.profilesEditPhotoError))
            return
        }
        draft.photo = jpeg
        showsAvatars = false
    }
    #elseif os(macOS)
    // MARK: - macOS

    private var macOSLayout: some View {
        NavigationStack {
            ZStack {
                SiloPageBackdrop()

                ScrollView {
                    VStack(spacing: SiloTheme.largePadding) {
                        preview

                        if !categories.isEmpty {
                            VStack(alignment: .leading, spacing: 10) {
                                Text(.profilesFormAvatar)
                                    .font(.siloCaption)
                                    .foregroundColor(.siloSecondaryText)
                                categoryPicker
                                presetGrid
                            }
                        }

                        avatarActions

                        VStack(alignment: .leading, spacing: 6) {
                            Text(.newProfileName)
                                .font(.siloCaption)
                                .foregroundColor(.siloSecondaryText)
                            nameField
                        }

                        VStack(alignment: .leading, spacing: 6) {
                            Text(pinLabel)
                                .font(.siloCaption)
                                .foregroundColor(.siloSecondaryText)
                            pinField
                            if !ProfilePIN.isAcceptableForCreate(draft.pin) {
                                Text(edit == nil ? Self.incompletePINHint : .profilesErrorPinLength)
                                    .font(.siloCaption)
                                    .foregroundColor(.siloSecondaryText)
                            }
                        }

                        Toggle(isOn: $draft.isChild) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(.newProfileChild)
                                    .font(.siloBody)
                                    .foregroundColor(.siloOnSurface)
                                Text(.newProfileChildDetail)
                                    .font(.siloCaption)
                                    .foregroundColor(.siloSecondaryText)
                            }
                        }
                        .tint(.siloSwitchOn)

                        if draft.isChild || edit != nil {
                            accessControls
                        }

                        if requestsAllowedSupported == true {
                            Toggle(isOn: requestsAllowedBinding) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(.newProfileRequestsAllowed)
                                        .font(.siloBody)
                                        .foregroundColor(.siloOnSurface)
                                    Text(.newProfileRequestsAllowedHelp)
                                        .font(.siloCaption)
                                        .foregroundColor(.siloSecondaryText)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                            .tint(.siloSwitchOn)
                        }

                        Button(saveLabel) {
                            Task { await submit() }
                        }
                        .siloPrimaryButton(isLoading: isLoading)
                        .disabled(isLoading || !valid)
                        deleteButton
                    }
                    .padding(.horizontal, SiloTheme.largePadding)
                    .padding(.vertical, SiloTheme.largePadding)
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button {
                        if !isLoading { dismiss() }
                    } label: {
                        Label(.commonCancel, systemImage: "xmark")
                    }
                    .foregroundColor(.siloPrimary)
                }
            }
            .navigationTitle(title)
            .siloNavigationTitleDisplayMode(.inline)
            .siloToolbarColorSchemeDark()
        }
    }

    #endif

    #if !os(iOS)
    private var preview: some View {
        ProfileTile(profile: previewProfile, action: {})
            .allowsHitTesting(false)
            .disabled(true)
    }
    #endif

    #if os(macOS)
    @ViewBuilder
    private var avatarActions: some View {
        if edit != nil && (!draft.avatar.isEmpty || draft.avatarURL != nil || draft.photo != nil) {
            Button(.profilesEditInitials) { chooseAvatar(nil) }
                .buttonStyle(GhostChipButtonStyle())
        }
    }
    #endif

    private var selectedPhotoReady: Bool {
        #if os(iOS)
        selectedPhoto == nil
        #else
        true
        #endif
    }

    private func chooseAvatar(_ preset: ProfileAvatarCatalog.Preset?) {
        #if os(iOS)
        selectedPhoto = nil
        #endif
        draft.chooseAvatar(preset)
    }

    #if os(iOS)
    /// Downsample before decoding the full image, apply its orientation and
    /// re-encode just the pixels so camera metadata stays on the device.
    static func avatarJPEG(_ data: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 1024
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return UIImage(cgImage: cg).jpegData(compressionQuality: 0.9)
    }
    #endif

    #if !os(tvOS)
    @ViewBuilder
    private func limits(_ edit: HouseholdProfileEdit) -> some View {
        if edit.household.maxAdvisoryAgeSupported == true {
            #if !os(iOS)
            Text(.profilesEditAge)
                .font(.siloCaption)
                .foregroundStyle(Color.siloSecondaryText)
            #endif
            Picker(.profilesEditAge, selection: $draft.access.maxAdvisoryAge) {
                Text(.profilesEditNoLimit).tag(nil as Int?)
                ForEach(1...21, id: \.self) { age in
                    Text(age, format: .number).tag(Optional(age))
                }
            }
            .pickerStyle(.menu)
            if draft.access.maxAdvisoryAge != nil && edit.household.requireAdvisoryAgeSupported == true {
                Toggle(.profilesEditRequireAge, isOn: $draft.access.requireAdvisoryAge)
                    .tint(.siloSwitchOn)
            }
        }
        #if !os(iOS)
        Text(.profilesEditQuality)
            .font(.siloCaption)
            .foregroundStyle(Color.siloSecondaryText)
        #endif
        Picker(.profilesEditQuality, selection: $draft.access.maxPlaybackQuality) {
            ForEach(qualityOptions, id: \.value) { option in
                Text(option.label).tag(option.value)
            }
        }
        .pickerStyle(.menu)
    }

    @ViewBuilder
    private var deleteButton: some View {
        if edit?.canDelete == true {
            Button(.profilesDeleteOption, role: .destructive) { confirmDeletion = true }
                .disabled(isLoading)
        }
    }
    #endif

    private func save(_ edit: HouseholdProfileEdit, deleting: Bool) async {
        let api = SiloAPI.shared.apiV2Client
        var saved: APIv2Profile?
        var uploaded = false
        var changingAccess = deleting
        do {
            if deleting {
                try await api.deleteHouseholdProfile(edit)
            } else {
                guard valid else { return }
                let patch = draft.patch(for: edit)
                if patch?.libraryRestrictionsEnabled == true && draft.access.allowedLibraryIds.isEmpty {
                    formError = CreateProfileFailure(title: AppLanguage.string(.newProfileErrorLibraryTitle),
                                                     message: AppLanguage.string(.newProfileErrorLibrary))
                    return
                }
                // Replacing the primary PIN can invalidate the acting proof.
                // Send it last and never repeat a successful photo upload.
                if let jpeg = draft.photo {
                    saved = try await api.uploadHouseholdAvatar(edit, jpeg: jpeg)
                    uploaded = true
                }
                if let patch {
                    changingAccess = patch.pin != .unchanged
                    saved = try await api.saveHouseholdProfile(edit, patch: patch)
                }
            }
            if deleting {
                onSaved(.deleted)
            } else if let saved {
                onSaved(.updated(saved.asUserProfile))
            } else {
                dismiss()
            }
        } catch {
            let title = AppLanguage.string(deleting ? .profilesErrorDeleteFailed : .profilesErrorUpdateFailed)
            switch MutationDelivery(error) {
            case .unconfirmed, .ownerChanged:
                let message: LocalizedStringResource = uploaded ? .profilesEditPhotoUnconfirmed : .profilesEditUnconfirmed
                formError = CreateProfileFailure(title: AppLanguage.string(.profilesEditTitle),
                                                 message: AppLanguage.string(message),
                                                 resultOnDismiss: changingAccess ? .unconfirmedAccess : .reload)
            case .definite where uploaded:
                formError = CreateProfileFailure(title: title, message: AppLanguage.string(.profilesEditPhotoOnly),
                                                 resultOnDismiss: .reload)
            case .definite:
                formError = CreateProfileFailure(title: title, message: CreateProfileFailure(error).message)
            }
        }
    }

    private var category: ProfileAvatarCatalog.Category? {
        categories.first { $0.id == selectedCategoryID } ?? categories.first
    }

    #if !os(iOS)
    private var categoryPicker: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 10) {
                ForEach(categories) { item in
                    CategoryChip(
                        category: item,
                        isSelected: item.id == category?.id,
                        onSelect: { selectedCategoryID = item.id }
                    )
                }
            }
            .padding(.vertical, 4)
            #if !os(tvOS)
            .mouseDragScrolling()
            #endif
        }
        .scrollClipDisabled()
    }

    private var presetGrid: some View {
        #if os(tvOS)
        let columns = 8, spacing: CGFloat = 24
        #else
        let columns = 6, spacing: CGFloat = 10
        #endif
        return LazyVGrid(
            columns: Array(repeating: GridItem(.flexible(), spacing: spacing), count: columns),
            spacing: spacing
        ) {
            ForEach(category?.presets ?? []) { preset in
                let selected = preset.ref == draft.avatar && draft.photo == nil
                PresetCell(
                    preset: preset,
                    isSelected: selected,
                    onSelect: { chooseAvatar(selected ? nil : preset) }
                )
            }
        }
    }

    #endif

    // MARK: - Shared bits

    private var nameIsTooLong: Bool { draft.trimmedName.unicodeScalars.count > 64 }

    private func sanitizePIN(_ pin: String) {
        let filtered = ProfilePIN.sanitized(pin)
        if filtered != pin { draft.pin = filtered }
    }

    #if !os(tvOS)
    @ViewBuilder
    private var nameField: some View {
        TextField(text: $draft.name, prompt: Text(.newProfileNamePlaceholder)) { Text(.newProfileNamePlaceholder) }
            #if !os(iOS)
            .textFieldStyle(SiloTextFieldStyle())
            #endif
            .focused($focusedField, equals: .name)
            .autocorrectionDisabled()
            #if !os(macOS)
            .textInputAutocapitalization(.words)
            #endif
        #if !os(iOS)
        if nameIsTooLong {
            Text(.profilesEditNameLength).foregroundStyle(.red)
        }
        #endif
    }

    @ViewBuilder
    private var pinField: some View {
        if edit?.profile.hasPin == true {
            Toggle(.profilesEditRemovePin, isOn: $draft.removePin)
                .tint(.siloSwitchOn)
                .onChange(of: draft.removePin) { _, remove in
                    if remove { draft.pin = "" }
                }
        }
        #if os(iOS)
        if !draft.removePin {
            LabeledContent {
                securePINInput.multilineTextAlignment(.trailing)
            } label: {
                Text(.newProfilePin)
            }
        }
        #else
        securePINInput
        #endif
    }

    private var securePINInput: some View {
        SecureField(text: $draft.pin, prompt: Text(.newProfilePinPlaceholder)) { Text(.newProfilePinPlaceholder) }
            .disabled(draft.removePin)
            #if !os(iOS)
            .textFieldStyle(SiloTextFieldStyle())
            #endif
            .focused($focusedField, equals: .pin)
            #if os(iOS)
            .keyboardType(.numberPad)
            #endif
            .onChange(of: draft.pin) { _, newValue in sanitizePIN(newValue) }
    }
    #endif

    /// Interleave the national age thresholds with the equivalent US tiers.
    private static let contentRatings: [(value: String, label: LocalizedStringResource)] = [
        ("", .profilesAccessAnyRating),
        ("G", .newProfileRatingG),
        ("6", .verbatim("6 / FSK 6")),
        ("PG", .newProfileRatingPg),
        ("12", .verbatim("12 / 12A / FSK 12")),
        ("PG-13", .newProfileRatingPg13),
        ("15", .verbatim("15 / MA 15+")),
        ("16", .verbatim("16")),
        ("R", .newProfileRatingR)
    ]

    private var ratingOptions: [(value: String, label: LocalizedStringResource)] {
        Self.adding(draft.access.maxContentRating, to: Self.contentRatings)
    }

    private var qualityOptions: [(value: String, label: LocalizedStringResource)] {
        Self.adding(draft.access.maxPlaybackQuality, to: [
            ("", .profilesEditNoLimit), ("1080p", .verbatim("1080p")), ("2160p", .verbatim("4K (2160p)"))
        ])
    }

    /// Keeps a saved value this version doesn't list.
    private static func adding(
        _ value: String, to options: [(value: String, label: LocalizedStringResource)]
    ) -> [(value: String, label: LocalizedStringResource)] {
        options.contains { $0.value == value } ? options : options + [(value, .verbatim(value))]
    }

    #if os(macOS)
    private var accessControls: some View {
        VStack(alignment: .leading, spacing: 14) {
            ratingControls
            libraryControls
        }
        .padding(14)
        .background(Color.siloSurfaceElevated, in: RoundedRectangle(cornerRadius: 12))
    }
    #endif

    #if !os(tvOS)
    @ViewBuilder
    private var ratingControls: some View {
        #if os(iOS)
        ratingPicker
        #else
        VStack(alignment: .leading, spacing: 7) {
            Text(.newProfileRating)
                .font(.siloCaption)
                .foregroundStyle(Color.siloSecondaryText)
            ratingPicker
        }
        #endif
        if let edit { limits(edit) }
        if allowanceLoad != .hidden {
            let retrying = allowanceLoad == .failed(retrying: true)
            if case .failed = allowanceLoad {
                Text(.profilesEditAllowancesError)
                    .font(.siloCaption)
                    .foregroundStyle(Color.siloSecondaryText)
            }
            Button(action: openAllowances) {
                if allowancesAvailable {
                    Text(.webProfilesAllowedTitlesHeading)
                } else {
                    HStack {
                        if retrying { ProgressView().controlSize(.small) }
                        Text(.profilesAccessRetry)
                    }
                }
            }
            .accessibilityValue(retrying ? AppLanguage.string(.commonLoading) : "")
        }
    }
    #endif

    private var allowancesAvailable: Bool {
        if case .available = allowanceLoad { true } else { false }
    }

    private func openAllowances() {
        if allowancesAvailable {
            showsAllowances = true
        } else if allowanceLoad != .failed(retrying: true) {
            allowanceLoad = .failed(retrying: true)
            allowanceAttempt += 1
        }
    }

    private func loadAllowances() async {
        guard let edit, edit.hasMaturityLimit else { return }
        do {
            let capability = try await SiloAPI.shared.apiV2Client.allowanceCapability(edit)
            guard !Task.isCancelled else { return }
            allowanceLoad = capability.state == "available"
                ? .available(includesServerCollections: capability.serverCollections == true)
                : .hidden
        } catch {
            if !Task.isCancelled { allowanceLoad = .failed(retrying: false) }
        }
    }

    #if !os(tvOS)
    private var ratingPicker: some View {
        Picker(.newProfileRating, selection: $draft.access.maxContentRating) {
            ForEach(ratingOptions, id: \.value) { option in
                Text(option.label).tag(option.value)
            }
        }
        .pickerStyle(.menu)
    }

    @ViewBuilder
    private var libraryControls: some View {
        if edit?.profile.isPrimary != true {
            Toggle(.newProfileRestrict, isOn: $draft.access.libraryRestrictionsEnabled)
                .tint(.siloSwitchOn)
        }

        if draft.access.libraryRestrictionsEnabled && edit?.profile.isPrimary != true {
            if case .loading = libraryLoad {
                ProgressView(.newProfileLibrariesLoading)
                    .font(.siloCaption)
            } else if case .failed(let message) = libraryLoad {
                VStack(alignment: .leading, spacing: 8) {
                    Text(.newProfileLibrariesFailedDetail(message))
                        .font(.siloCaption)
                        .foregroundStyle(Color.siloSecondaryText)
                    Button {
                        guard !isRetryingLibraries else { return }
                        Task { await loadLibraries() }
                    } label: {
                        HStack(spacing: 6) {
                            if isRetryingLibraries {
                                ProgressView()
                                    .controlSize(.small)
                            }
                            Text(.profilesAccessRetry)
                        }
                    }
                    .buttonStyle(GhostChipButtonStyle())
                    .accessibilityValue(isRetryingLibraries ? AppLanguage.string(.commonLoading) : "")
                }
            } else if libraries.isEmpty {
                Text(.newProfileLibrariesEmpty)
                    .font(.siloCaption)
                    .foregroundStyle(Color.siloSecondaryText)
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    Text(.newProfileAllowed)
                        .font(.siloCaption)
                        .foregroundStyle(Color.siloSecondaryText)
                    ForEach(libraries) { library in
                        Toggle(library.name, isOn: libraryAllowed(library))
                            .tint(.siloSwitchOn)
                    }
                }
            }
        }
    }

    #endif

    private func libraryAllowed(_ library: Library) -> Binding<Bool> {
        Binding(
            get: { draft.access.allowedLibraryIds.contains(library.id) },
            set: { allowed in
                if allowed {
                    draft.access.allowedLibraryIds.insert(library.id)
                } else {
                    draft.access.allowedLibraryIds.remove(library.id)
                }
            }
        )
    }

    /// Records a hand-made change so the Child Profile preset keeps it.
    private var requestsAllowedBinding: Binding<Bool> {
        Binding(
            get: { draft.access.requestsAllowed },
            set: { allowed in
                draft.access.requestsTouched = true
                draft.access.requestsAllowed = allowed
            }
        )
    }

    private var previewProfile: UserProfile {
        UserProfile(
            id: edit?.profile.id ?? "preview",
            name: draft.name.isEmpty ? AppLanguage.string(.newProfilePreviewName) : draft.name,
            avatarEmoji: draft.avatar.isEmpty ? nil : draft.avatar,
            avatarImageUrl: draft.avatarURL,
            hasPin: !draft.pin.isEmpty || (edit?.profile.hasPin == true && !draft.removePin),
            isChild: draft.isChild
        )
    }

    // MARK: - Libraries

    /// The first read shows a progress row. A retry leaves the failed state
    /// (and its focused button) in place until the new result arrives.
    private func loadLibraries() async {
        if case .failed = libraryLoad {
            isRetryingLibraries = true
        } else {
            libraryLoad = .loading
        }
        defer { isRetryingLibraries = false }
        do {
            if let edit {
                libraries = try await SiloAPI.shared.apiV2Client.assignableLibraries(manager: edit.manager).map(Library.init(v2:))
            } else {
                libraries = try await SiloAPI.shared.libraries().libraries
            }
            libraryLoad = .loaded
        } catch {
            libraryLoad = .failed(ErrorState(error).message)
        }
    }

    /// A failed read leaves the switch hidden and the support unknown, so
    /// submit reads it again before creating the profile.
    private func loadProfileSupport() async {
        if let list = try? await SiloAPI.shared.householdProfileList() {
            requestsAllowedSupported = list.requestsAllowedSupported
            farmAvatarsSupported = list.farmAvatarsSupported
            if !farmAvatarsSupported {
                categories = []
                draft.chooseAvatar(nil)
            }
        }
    }

    // MARK: - Submit

    private func submit(deleting: Bool = false) async {
        guard !isLoading else { return }
        isLoading = true
        formError = nil
        defer { isLoading = false }

        if let edit {
            await save(edit, deleting: deleting)
            return
        }

        // Without the support answer a Kids profile would be created with
        // requests allowed, the server's default. The form stays editable
        // during this read, so the checks below run after it, on the values
        // that are sent.
        if requestsAllowedSupported == nil {
            await loadProfileSupport()
        }
        guard let requestsAllowedSupported else {
            formError = CreateProfileFailure(
                message: AppLanguage.string(.newProfileErrorRequestsSupport)
            )
            return
        }

        guard !draft.name.trimmingCharacters(in: .whitespaces).isEmpty else {
            formError = CreateProfileFailure(
                title: AppLanguage.string(.newProfileErrorNameTitle),
                message: AppLanguage.string(.newProfileErrorName)
            )
            return
        }
        guard ProfilePIN.isAcceptableForCreate(draft.pin) else {
            formError = CreateProfileFailure(
                // The catalog text says 4, `ProfilePIN.length`.
                title: AppLanguage.string(.newProfileErrorPinTitle),
                message: AppLanguage.string(.newProfileErrorPin)
            )
            return
        }
        guard !draft.access.libraryRestrictionsEnabled || !draft.access.allowedLibraryIds.isEmpty else {
            formError = CreateProfileFailure(
                title: AppLanguage.string(.newProfileErrorLibraryTitle),
                message: AppLanguage.string(.newProfileErrorLibrary)
            )
            return
        }

        do {
            _ = try await SiloAPI.shared.createProfile(
                name: draft.name,
                avatarEmoji: draft.avatar.isEmpty ? nil : draft.avatar,
                pin: draft.pin.isEmpty ? nil : draft.pin,
                isChild: draft.isChild,
                maxContentRating: draft.isChild && !draft.access.maxContentRating.isEmpty ? draft.access.maxContentRating : nil,
                libraryRestrictionsEnabled: draft.isChild && draft.access.libraryRestrictionsEnabled,
                allowedLibraryIds: draft.isChild && draft.access.libraryRestrictionsEnabled
                    ? draft.access.allowedLibraryIds.sorted()
                    : [],
                // Omitted means allowed, so only a blocked profile sends it.
                requestsAllowed: requestsAllowedSupported && !draft.access.requestsAllowed ? false : nil
            )
            onSaved(.reload)
        } catch {
            formError = CreateProfileFailure(error)
        }
    }
}

/// What the new-profile form tells the user after a submit fails.
///
/// `POST /api/v2/profiles` is `non_retryable`, so nothing here re-sends it:
/// - a server answer or a request that never left the device is a definite
///   failure; the form stays open with the server's reason;
/// - a request that was sent without an answer, or whose answer was
///   discarded because the server, account or profile changed, may have
///   created the profile, so the form closes and the refreshed profile list
///   shows the result instead of inviting a duplicate.
struct CreateProfileFailure: Equatable {
    let title: String
    let message: String
    let resultOnDismiss: ProfileSaveResult?

    init(title: String = AppLanguage.string(.newProfileErrorTitle), message: String, resultOnDismiss: ProfileSaveResult? = nil) {
        self.title = title
        self.message = message
        self.resultOnDismiss = resultOnDismiss
    }

    init(_ error: Error) {
        switch MutationDelivery(error) {
        case .unconfirmed:
            self.init(
                title: AppLanguage.string(.newProfileUnconfirmedTitle),
                message: AppLanguage.string(.newProfileUnconfirmedBody),
                resultOnDismiss: .reload
            )
            return
        case .ownerChanged:
            // The fence can fire after the server already answered 201, so
            // the profile may exist. Closing is safe either way.
            self.init(
                title: AppLanguage.string(.newProfileUnconfirmedTitle),
                message: AppLanguage.string(.newProfileUnconfirmedOwnerChanged),
                resultOnDismiss: .reload
            )
            return
        case .definite:
            break
        }
        // v2 reports a taken name and a full household as 409 `conflict`, a
        // rejected member as 422 `validation_failed`, and a refusal (such as
        // a demo-mode server) as 403 `permission_denied`; the detail names
        // which, and none of them is worth an immediate retry.
        if case APIv2Error.problem(let problem) = error,
           UpdateRequirement(error) == nil,
           [403, 409, 422].contains(problem.status) {
            let field = problem.errors?.first(where: { !$0.detail.isEmpty })
            let reason = field?.detail ?? problem.detail
            self.init(title: AppLanguage.string(.newProfileRefusedTitle),
                      message: reason.isEmpty ? ErrorState(error).message : problem.localized(reason, field: field))
            return
        }
        self.init(message: ErrorState(error).message)
    }
}

private struct CategoryChip: View {
    let category: ProfileAvatarCatalog.Category
    let isSelected: Bool
    let onSelect: () -> Void

    @FocusState private var isFocused: Bool

    #if os(tvOS)
    private let verticalPadding: CGFloat = 12
    private let horizontalPadding: CGFloat = 22
    private let fontSize: CGFloat = 23
    private let cornerRadius: CGFloat = 14
    #else
    private let verticalPadding: CGFloat = 9
    private let horizontalPadding: CGFloat = 14
    private let fontSize: CGFloat = 14
    private let cornerRadius: CGFloat = 12
    #endif

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)

        Text(category.label)
            .font(.system(size: fontSize, weight: .medium))
            .foregroundStyle(foreground)
            .padding(.horizontal, horizontalPadding)
            .padding(.vertical, verticalPadding)
            .background(shape.fill(background))
            .overlay(
                shape.stroke(border, lineWidth: isSelected ? 1.5 : 1)
            )
            .scaleEffect(isFocused ? 1.06 : 1.0)
            .contentShape(shape)
            .focusable(true)
            .focused($isFocused)
            .onTapGesture(perform: onSelect)
            #if os(tvOS)
            .focusEffectDisabled()
            #endif
            .animation(.easeOut(duration: SiloTheme.fastDuration), value: isFocused)
            .animation(.easeOut(duration: SiloTheme.fastDuration), value: isSelected)
            .accessibilityLabel(category.label)
            .accessibilityAddTraits(isSelected ? .isSelected : [])
            .accessibilityAddTraits(.isButton)
    }

    #if os(tvOS)
    // White is focus, as on every other row, so the selected chip rests as
    // brighter glass.
    private var foreground: Color {
        isFocused ? .siloBackground : .white.opacity(isSelected ? 1 : 0.75)
    }

    private var background: Color {
        isFocused ? .white : .white.opacity(isSelected ? 0.22 : 0.06)
    }

    private var border: Color {
        isFocused ? .clear : .white.opacity(isSelected ? 0.6 : 0.18)
    }
    #else
    private var foreground: Color {
        if isSelected { return Color.siloBackground }
        return Color.white.opacity(isFocused ? 1.0 : 0.75)
    }

    private var background: Color {
        if isSelected { return Color.white }
        return Color.white.opacity(isFocused ? 0.12 : 0.06)
    }

    private var border: Color {
        isSelected ? .white : .white.opacity(0.18)
    }
    #endif
}

// MARK: - Preset cell

private struct PresetCell: View {
    let preset: ProfileAvatarCatalog.Preset
    let isSelected: Bool
    let onSelect: () -> Void

    @FocusState private var isFocused: Bool

    #if os(tvOS)
    private let cellSize: CGFloat = 104
    #elseif os(iOS)
    private let cellSize: CGFloat = 84
    #else
    private let cellSize: CGFloat = 48
    #endif

    var body: some View {
        Circle()
            .fill(Color.white.opacity(0.04))
            .frame(maxWidth: cellSize, maxHeight: cellSize)
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                if let url = ProfileAvatarResolver.serverResolvedImageURL(preset.pictureURL) {
                    AsyncImageView(url: url, contentMode: .fill, placeholderSymbol: nil)
                        .clipShape(Circle())
                }
            }
            #if os(tvOS)
            // The ring is focus, like on the profile tiles. A badge marks the choice.
            .overlay { Circle().stroke(Color.white.opacity(0.12), lineWidth: 1) }
            .overlay(alignment: .bottomTrailing) {
                if isSelected {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 32, weight: .semibold))
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(Color.white, Color.siloSwitchOn)
                        .background(Circle().fill(Color.siloBackground).padding(-3))
                }
            }
            .background {
                Circle()
                    .strokeBorder(Color.siloOnSurface, lineWidth: 4)
                    .padding(-8)
                    .opacity(isFocused ? 1 : 0)
            }
            #else
            .overlay(
                Circle().stroke(
                    isSelected ? Color.white : Color.white.opacity(isFocused ? 0.5 : 0.12),
                    lineWidth: isSelected ? 3 : 1
                )
            )
            #endif
            .scaleEffect(isFocused ? 1.08 : 1.0)
            .shadow(color: Color.white.opacity(isFocused ? 0.18 : 0),
                    radius: isFocused ? 16 : 0)
            .contentShape(Circle())
            .focusable(true)
            .focused($isFocused)
            .onTapGesture(perform: onSelect)
            #if os(tvOS)
            .focusEffectDisabled()
            #endif
            .animation(.easeOut(duration: SiloTheme.fastDuration), value: isFocused)
            .animation(.easeOut(duration: SiloTheme.fastDuration), value: isSelected)
            .accessibilityLabel(preset.label)
            .accessibilityAddTraits(isSelected ? .isSelected : [])
            .accessibilityAddTraits(.isButton)
    }
}
