import SwiftUI

/// New-profile flow. Matches the web app's "Profile Editor" UX: pick a
/// DiceBear avatar style, then pick a seed from a grid of 18 previews
/// (re-shuffleable), then set name / PIN / child flag. The chosen preset
/// is serialised as `preset:dicebear:<style>:<seed>` on the wire so the
/// same avatar renders identically on web, Android, and iOS.
///
/// On tvOS this is a full-screen two-column takeover (live preview on the
/// left, form on the right). On iOS it renders as a sheet-friendly
/// single-column scroll view.
struct CreateProfileView: View {
    @Environment(\.locale) private var locale
    let onCreated: () -> Void

    @State private var name: String = ""
    @State private var selectedStyleId: String = ProfileAvatarPresets.defaultStyleId
    @State private var selectedSeed: String?
    @State private var presetBatch: Int = 0
    @State private var pin: String = ""
    @State private var isChild: Bool = false
    @State private var maxContentRating: String = "PG"
    @State private var libraryRestrictionsEnabled: Bool = false
    @State private var allowedLibraryIds: Set<Int> = []
    /// The server accepts `requests_allowed`; until it says so the switch is
    /// hidden and the member is never sent. Nil until the household list has
    /// been read.
    @State private var requestsAllowedSupported: Bool?
    @State private var requestsAllowed: Bool = true
    /// The manager changed the requests switch by hand, so the Child Profile
    /// preset leaves it alone.
    @State private var requestsTouched: Bool = false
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

    /// Shown under the PIN field while it holds a partial PIN, which also
    /// keeps Create Profile disabled.
    private static let requestsAllowedTitle: LocalizedStringResource = .newProfileRequestsAllowed
    private static let requestsAllowedHelp: LocalizedStringResource = .newProfileRequestsAllowedHelp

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

    private var presets: [ProfileAvatarPresets.Preset] {
        ProfileAvatarPresets.batch(styleId: selectedStyleId, batch: presetBatch)
    }

    /// Initials draw their display text from the `seed`, so a random word-pair
    /// seed like "cosmic-otter" produces avatars reading "CO" — useless. For
    /// this style we skip the preset grid and derive the seed from the name
    /// the user is typing, so the preview updates live as they type.
    private var isInitialsStyle: Bool { selectedStyleId == "initials" }

    private var initialsSeed: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "You" : trimmed
    }

    /// The preset that drives both the live preview tile and the submit
    /// payload. Falls back to the first preset in the current batch when
    /// the user hasn't explicitly picked one yet, so the preview never
    /// shows an empty avatar.
    private var activePreset: ProfileAvatarPresets.Preset? {
        if isInitialsStyle {
            return ProfileAvatarPresets.Preset(styleId: "initials", seed: initialsSeed)
        }
        if let seed = selectedSeed {
            return ProfileAvatarPresets.Preset(styleId: selectedStyleId, seed: seed)
        }
        return presets.first
    }

    var body: some View {
        Group {
            #if os(tvOS)
            tvOSLayout
            #else
            iOSLayout
            #endif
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
                if err.closesForm { onCreated() }
            }
        } message: { err in
            Text(err.message)
        }
        .task {
            await loadLibraries()
        }
        .task {
            await loadRequestsSupport()
        }
        .onChange(of: isChild) { _, child in
            // Matches the web Kids preset: request discovery browses titles
            // outside the library, which parental controls only partly reach.
            if child {
                if maxContentRating.isEmpty { maxContentRating = "PG" }
                libraryRestrictionsEnabled = true
                if !requestsTouched { requestsAllowed = false }
            } else {
                maxContentRating = ""
                libraryRestrictionsEnabled = false
                allowedLibraryIds.removeAll()
                requestsAllowed = true
                requestsTouched = false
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

                    // Scroll the control column so focus can reach the PIN field,
                    // Child toggle, and Create button when they extend past the
                    // safe area — the focus engine auto-scrolls focusable rows
                    // into view inside a ScrollView.
                    ScrollView(.vertical, showsIndicators: false) {
                        pickerColumn
                            .padding(.bottom, 40)
                    }
                    .scrollClipDisabled()
                }
                .frame(maxHeight: .infinity)
                .padding(.horizontal, 80)
                .padding(.top, 32)
            }
        }
        .onExitCommand { dismiss() }
    }

    private var tvOSHeader: some View {
        HStack(alignment: .center) {
            VStack(alignment: .leading, spacing: 4) {
                Text(.newProfileTitle)
                    .font(.system(size: 48, weight: .semibold))
                    .tracking(-0.4)
                    .foregroundStyle(.white)
                Text(.newProfilePickLook)
                    .font(.system(size: 20))
                    .foregroundStyle(.white.opacity(0.55))
            }
            Spacer()
            Button { dismiss() } label: {
                HStack(spacing: 6) {
                    Image(systemName: "xmark")
                        .font(.system(size: 15, weight: .semibold))
                    Text(.commonCancel)
                        .font(.system(size: 18, weight: .medium))
                }
            }
            .buttonStyle(GhostChipButtonStyle())
        }
    }

    private var previewColumn: some View {
        VStack(spacing: 24) {
            ProfileTile(profile: previewProfile, action: {})
                .allowsHitTesting(false)
                .disabled(true)

            if name.trimmingCharacters(in: .whitespaces).isEmpty {
                Text(.newProfilePreview)
                    .font(.system(size: 17))
                    .foregroundStyle(.white.opacity(0.45))
                    .padding(.top, 8)
            }
        }
        .frame(width: 360)
        .padding(.top, 8)
    }

    private var pickerColumn: some View {
        VStack(alignment: .leading, spacing: 32) {
            section(title: .profilesFormStyle) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 14) {
                        ForEach(ProfileAvatarPresets.styles) { style in
                            StyleChip(
                                style: style,
                                isSelected: style.id == selectedStyleId,
                                onSelect: { pickStyle(style.id) }
                            )
                        }
                    }
                    // Buffer so the chip's rounded corners don't sit flush
                    // against the ScrollView's clip boundary.
                    .padding(.vertical, 4)
                }
                .scrollClipDisabled()
            }

            if isInitialsStyle {
                section(title: .profilesFormAvatar) {
                    initialsHint
                }
            } else {
                // Built once per grid: each access rebuilds the batch.
                let batch = presets
                let activeSeed = activePreset?.seed
                section(title: .profilesFormAvatar, trailing: { shuffleButton }) {
                    LazyVGrid(
                        columns: Array(repeating: GridItem(.flexible(), spacing: 14), count: 6),
                        spacing: 14
                    ) {
                        ForEach(batch) { preset in
                            PresetCell(
                                preset: preset,
                                isSelected: preset.seed == activeSeed,
                                onSelect: { selectedSeed = preset.seed }
                            )
                        }
                    }
                }
            }

            section(title: .newProfileName) {
                TextField(text: $name, prompt: Text(.newProfileNamePlaceholder)) { Text(.newProfileNamePlaceholder) }
                    .textFieldStyle(SiloTextFieldStyle())
                    .focused($focusedField, equals: .name)
                    .autocorrectionDisabled()
                    #if !os(macOS)
                    .textInputAutocapitalization(.words)
                    #endif
                    .submitLabel(.next)
            }

            section(title: .newProfilePin) {
                TextField(text: $pin, prompt: Text(.newProfilePinPlaceholder)) { Text(.newProfilePinPlaceholder) }
                    .textFieldStyle(SiloTextFieldStyle())
                    .focused($focusedField, equals: .pin)
                    .autocorrectionDisabled()
                    .onChange(of: pin) { _, newValue in
                        let filtered = ProfilePIN.sanitized(newValue)
                        if filtered != newValue { pin = filtered }
                    }
                // Plain text only: it must not join the focus graph.
                if !ProfilePIN.isAcceptableForCreate(pin) {
                    Text(Self.incompletePINHint)
                        .font(.system(size: 16))
                        .foregroundStyle(.white.opacity(0.55))
                }
            }

            ProfileSwitchRow(
                title: .newProfileChild,
                subtitle: .newProfileChildDetail,
                isOn: $isChild
            )

            if isChild {
                childAccessControls
            }

            if requestsAllowedSupported == true {
                ProfileSwitchRow(
                    title: Self.requestsAllowedTitle,
                    subtitle: Self.requestsAllowedHelp,
                    isOn: requestsAllowedBinding
                )
            }

            Button(.newProfileCreate) {
                guard !isLoading else { return }
                Task { await createProfile() }
            }
            .buttonStyle(SiloPrimaryButtonStyle(isLoading: isLoading))
            // Gate validity via .disabled, but not the in-flight state: disabling
            // the focused button mid-create bounces focus to a neighbour. The
            // spinner label signals progress and re-entry is guarded above.
            .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty || !ProfilePIN.isAcceptableForCreate(pin))
            .padding(.top, 8)
        }
    }

    private func section<Trailing: View, Content: View>(
        title: LocalizedStringResource,
        @ViewBuilder trailing: () -> Trailing = { EmptyView() },
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center) {
                Text(title)
                    .textCase(.uppercase)
                    .font(.system(size: 13, weight: .semibold))
                    .tracking(1.6)
                    .foregroundStyle(.white.opacity(0.5))
                Spacer()
                trailing()
            }
            content()
        }
    }
    #endif

    // MARK: - iOS

    #if !os(tvOS)
    private var iOSLayout: some View {
        NavigationStack {
            ZStack {
                SiloPageBackdrop()

                ScrollView {
                    VStack(spacing: SiloTheme.largePadding) {
                        ProfileTile(profile: previewProfile, action: {})
                            .allowsHitTesting(false)
                            .disabled(true)

                        stylePickerRow

                        if isInitialsStyle {
                            initialsHint
                        } else {
                            VStack(alignment: .leading, spacing: 10) {
                                HStack {
                                    Text(.profilesFormAvatar)
                                        .font(.siloCaption)
                                        .foregroundColor(.siloSecondaryText)
                                    Spacer()
                                    shuffleButton
                                }
                                presetGrid
                            }
                        }

                        VStack(alignment: .leading, spacing: 6) {
                            Text(.newProfileName)
                                .font(.siloCaption)
                                .foregroundColor(.siloSecondaryText)
                            TextField(text: $name, prompt: Text(.newProfileNamePlaceholder)) { Text(.newProfileNamePlaceholder) }
                                .textFieldStyle(SiloTextFieldStyle())
                                .focused($focusedField, equals: .name)
                                .autocorrectionDisabled()
                                #if !os(macOS)
                                .textInputAutocapitalization(.words)
                                #endif
                        }

                        VStack(alignment: .leading, spacing: 6) {
                            Text(.newProfilePin)
                                .font(.siloCaption)
                                .foregroundColor(.siloSecondaryText)
                            TextField(text: $pin, prompt: Text(.newProfilePinPlaceholder)) { Text(.newProfilePinPlaceholder) }
                                .textFieldStyle(SiloTextFieldStyle())
                                .focused($focusedField, equals: .pin)
                                #if !os(macOS)
                                .keyboardType(.numberPad)
                                #endif
                                .onChange(of: pin) { _, newValue in
                                    let filtered = ProfilePIN.sanitized(newValue)
                                    if filtered != newValue { pin = filtered }
                                }
                            if !ProfilePIN.isAcceptableForCreate(pin) {
                                Text(Self.incompletePINHint)
                                    .font(.siloCaption)
                                    .foregroundColor(.siloSecondaryText)
                            }
                        }

                        Toggle(isOn: $isChild) {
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

                        if isChild {
                            childAccessControls
                        }

                        if requestsAllowedSupported == true {
                            Toggle(isOn: requestsAllowedBinding) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(Self.requestsAllowedTitle)
                                        .font(.siloBody)
                                        .foregroundColor(.siloOnSurface)
                                    Text(Self.requestsAllowedHelp)
                                        .font(.siloCaption)
                                        .foregroundColor(.siloSecondaryText)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                            .tint(.siloSwitchOn)
                        }

                        Button(.newProfileCreate) {
                            Task { await createProfile() }
                        }
                        .siloPrimaryButton(isLoading: isLoading)
                        .disabled(
                            isLoading
                                || name.trimmingCharacters(in: .whitespaces).isEmpty
                                || !ProfilePIN.isAcceptableForCreate(pin)
                        )
                    }
                    .padding(.horizontal, SiloTheme.largePadding)
                    .padding(.vertical, SiloTheme.largePadding)
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button {
                        dismiss()
                    } label: {
                        Label(.commonCancel, systemImage: "xmark")
                    }
                    .foregroundColor(.siloPrimary)
                }
            }
            .navigationTitle(.newProfileTitle)
            .siloNavigationTitleDisplayMode(.inline)
            .siloToolbarColorSchemeDark()
        }
    }

    private var stylePickerRow: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(.profilesFormStyle)
                .font(.siloCaption)
                .foregroundColor(.siloSecondaryText)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(ProfileAvatarPresets.styles) { style in
                        StyleChip(
                            style: style,
                            isSelected: style.id == selectedStyleId,
                            onSelect: { pickStyle(style.id) }
                        )
                    }
                }
                // Buffer so the chip's rounded corners don't sit flush
                // against the ScrollView's clip boundary.
                .padding(.vertical, 4)
                .mouseDragScrolling()
            }
            .scrollClipDisabled()
        }
    }

    private var presetGrid: some View {
        // Read once per grid: `activePreset` may rebuild the batch.
        let activeSeed = activePreset?.seed
        return LazyVGrid(
            columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 6),
            spacing: 10
        ) {
            ForEach(presets) { preset in
                PresetCell(
                    preset: preset,
                    isSelected: preset.seed == activeSeed,
                    onSelect: { selectedSeed = preset.seed }
                )
            }
        }
    }
    #endif

    // MARK: - Shared bits

    /// `value` is sent to the server; only `label` is shown.
    private static let contentRatings: [(value: String, label: LocalizedStringResource)] = [
        ("G", .newProfileRatingG),
        ("PG", .newProfileRatingPg),
        ("PG-13", .newProfileRatingPg13),
        ("R", .newProfileRatingR),
    ]

    private var childAccessControls: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 7) {
                Text(.newProfileRating)
                    .font(.siloCaption)
                    .foregroundStyle(Color.siloSecondaryText)
                Picker(.newProfileRating, selection: $maxContentRating) {
                    ForEach(Self.contentRatings, id: \.value) { option in
                        Text(option.label).tag(option.value)
                    }
                }
                .pickerStyle(.menu)
            }

            Toggle(.newProfileRestrict, isOn: $libraryRestrictionsEnabled)
                .tint(.siloSwitchOn)

            if libraryRestrictionsEnabled {
                if case .loading = libraryLoad {
                    ProgressView(.newProfileLibrariesLoading)
                        .font(.siloCaption)
                } else if case .failed(let message) = libraryLoad {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(.newProfileLibrariesFailedDetail(message))
                            .font(.siloCaption)
                            .foregroundStyle(Color.siloSecondaryText)
                        // Not `.disabled` while retrying: that would move focus
                        // off the button, which is what keeping it mounted avoids.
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
                            Toggle(
                                library.name,
                                isOn: Binding(
                                    get: { allowedLibraryIds.contains(library.id) },
                                    set: { allowed in
                                        if allowed {
                                            allowedLibraryIds.insert(library.id)
                                        } else {
                                            allowedLibraryIds.remove(library.id)
                                        }
                                    }
                                )
                            )
                            .tint(.siloSwitchOn)
                        }
                    }
                }
            }
        }
        .padding(14)
        .background(Color.siloSurfaceElevated, in: RoundedRectangle(cornerRadius: 12))
    }

    /// Records a hand-made change so the Child Profile preset keeps it.
    private var requestsAllowedBinding: Binding<Bool> {
        Binding(
            get: { requestsAllowed },
            set: { allowed in
                requestsTouched = true
                requestsAllowed = allowed
            }
        )
    }

    /// Drive the preview tile from a synthetic `UserProfile`. The avatar
    /// carries the DiceBear preset ref (same wire format the server stores),
    /// so `ProfileTile` renders it via the shared `ProfileAvatarResolver`
    /// without any bespoke preview logic.
    private var previewProfile: UserProfile {
        UserProfile(
            id: "preview-\(selectedStyleId)",
            name: name.isEmpty ? AppLanguage.string(.newProfilePreviewName) : name,
            avatarEmoji: activePreset?.ref,
            hasPin: !pin.isEmpty,
            isChild: isChild
        )
    }

    /// Shown in place of the preset grid when the user picks the "Initials"
    /// style. The preview tile already shows the derived initials live as
    /// they type, so this only needs to explain the connection to the name
    /// field.
    private var initialsHint: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "textformat")
                .font(.system(size: 18, weight: .medium))
                .foregroundStyle(.white.opacity(0.5))
            VStack(alignment: .leading, spacing: 4) {
                Text(.profilesFormInitialsTitle)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(.white.opacity(0.85))
                Text(.profilesFormInitialsDetail)
                    .font(.system(size: 13))
                    .foregroundStyle(.white.opacity(0.5))
            }
            Spacer(minLength: 0)
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.white.opacity(0.04))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(Color.white.opacity(0.08), lineWidth: 1)
        )
    }

    private var shuffleButton: some View {
        Button {
            presetBatch += 1
            selectedSeed = nil
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "arrow.triangle.2.circlepath")
                Text(.profilesFormShuffle)
            }
            #if os(tvOS)
            .font(.system(size: 18, weight: .medium))
            #else
            .font(.siloCaption)
            #endif
        }
        .buttonStyle(GhostChipButtonStyle())
        .accessibilityLabel(.profilesFormShuffleAvatars)
    }

    /// Selecting a new style resets the seed so the preview jumps to the
    /// first option of the new style — otherwise the user keeps seeing a
    /// seed that doesn't belong to the freshly-picked style.
    private func pickStyle(_ styleId: String) {
        guard selectedStyleId != styleId else { return }
        selectedStyleId = styleId
        selectedSeed = nil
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
            libraries = try await SiloAPI.shared.libraries().libraries
            libraryLoad = .loaded
        } catch {
            libraryLoad = .failed(ErrorState(error).message)
        }
    }

    /// A failed read leaves the switch hidden and the support unknown, so
    /// submit reads it again before creating the profile.
    private func loadRequestsSupport() async {
        if let list = try? await SiloAPI.shared.householdProfileList() {
            requestsAllowedSupported = list.requestsAllowedSupported
        }
    }

    // MARK: - Submit

    private func createProfile() async {
        isLoading = true
        formError = nil
        defer { isLoading = false }

        // Without the support answer a Kids profile would be created with
        // requests allowed, the server's default. The form stays editable
        // during this read, so the checks below run after it, on the values
        // that are sent.
        if requestsAllowedSupported == nil {
            await loadRequestsSupport()
        }
        guard let requestsAllowedSupported else {
            formError = CreateProfileFailure(
                message: AppLanguage.string(.newProfileErrorRequestsSupport)
            )
            return
        }

        guard !name.trimmingCharacters(in: .whitespaces).isEmpty else {
            formError = CreateProfileFailure(
                title: AppLanguage.string(.newProfileErrorNameTitle),
                message: AppLanguage.string(.newProfileErrorName)
            )
            return
        }
        guard ProfilePIN.isAcceptableForCreate(pin) else {
            formError = CreateProfileFailure(
                // The catalog text says 4, `ProfilePIN.length`.
                title: AppLanguage.string(.newProfileErrorPinTitle),
                message: AppLanguage.string(.newProfileErrorPin)
            )
            return
        }
        guard !libraryRestrictionsEnabled || !allowedLibraryIds.isEmpty else {
            formError = CreateProfileFailure(
                title: AppLanguage.string(.newProfileErrorLibraryTitle),
                message: AppLanguage.string(.newProfileErrorLibrary)
            )
            return
        }

        do {
            _ = try await AuthService.shared.createProfile(
                name: name,
                avatarEmoji: activePreset?.ref,
                pin: pin.isEmpty ? nil : pin,
                isChild: isChild,
                maxContentRating: isChild ? maxContentRating : nil,
                libraryRestrictionsEnabled: isChild && libraryRestrictionsEnabled,
                allowedLibraryIds: isChild && libraryRestrictionsEnabled
                    ? allowedLibraryIds.sorted()
                    : [],
                // Omitted means allowed, so only a blocked profile sends it.
                requestsAllowed: requestsAllowedSupported && !requestsAllowed ? false : nil
            )
            onCreated()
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
    /// Close the form and reload the profile list when the alert is dismissed.
    let closesForm: Bool

    init(title: String = AppLanguage.string(.newProfileErrorTitle), message: String, closesForm: Bool = false) {
        self.title = title
        self.message = message
        self.closesForm = closesForm
    }

    init(_ error: Error) {
        switch MutationDelivery(error) {
        case .unconfirmed:
            self.init(
                title: AppLanguage.string(.newProfileUnconfirmedTitle),
                message: AppLanguage.string(.newProfileUnconfirmedBody),
                closesForm: true
            )
            return
        case .ownerChanged:
            // The fence can fire after the server already answered 201, so
            // the profile may exist. Closing is safe either way.
            self.init(
                title: AppLanguage.string(.newProfileUnconfirmedTitle),
                message: AppLanguage.string(.newProfileUnconfirmedOwnerChanged),
                closesForm: true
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

// MARK: - Style chip

/// Horizontal chip that represents a DiceBear style. The chip itself shows
/// the style's label and a small icon — we don't render a preview avatar
/// inside the chip because the style's "look" is already communicated by
/// the grid of 18 avatars below it.
private struct StyleChip: View {
    let style: ProfileAvatarPresets.Style
    let isSelected: Bool
    let onSelect: () -> Void

    @FocusState private var isFocused: Bool

    #if os(tvOS)
    private let verticalPadding: CGFloat = 12
    private let horizontalPadding: CGFloat = 18
    private let fontSize: CGFloat = 18
    private let cornerRadius: CGFloat = 14
    #else
    private let verticalPadding: CGFloat = 9
    private let horizontalPadding: CGFloat = 14
    private let fontSize: CGFloat = 14
    private let cornerRadius: CGFloat = 12
    #endif

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)

        Text(style.label)
            .font(.system(size: fontSize, weight: .medium))
            .foregroundStyle(foreground)
            .padding(.horizontal, horizontalPadding)
            .padding(.vertical, verticalPadding)
            .background(shape.fill(background))
            .overlay(
                shape.stroke(
                    isSelected ? Color.white : Color.white.opacity(0.18),
                    lineWidth: isSelected ? 1.5 : 1
                )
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
            .accessibilityLabel(style.label)
            .accessibilityHint(style.summary)
            .accessibilityAddTraits(.isButton)
    }

    private var foreground: Color {
        if isSelected { return Color.siloBackground }
        return Color.white.opacity(isFocused ? 1.0 : 0.75)
    }

    private var background: Color {
        if isSelected { return Color.white }
        return Color.white.opacity(isFocused ? 0.12 : 0.06)
    }
}

// MARK: - Preset cell

/// A square DiceBear preview tile. Loads the avatar PNG from DiceBear —
/// cheap to cache (same URL for the same seed) and reasonably fast over
/// Wi-Fi. Selection draws a white ring; focus adds a subtle scale + halo.
private struct PresetCell: View {
    let preset: ProfileAvatarPresets.Preset
    let isSelected: Bool
    let onSelect: () -> Void

    @FocusState private var isFocused: Bool

    #if os(tvOS)
    private let cellSize: CGFloat = 96
    private let radius: CGFloat = 18
    #else
    private let cellSize: CGFloat = 48
    private let radius: CGFloat = 12
    #endif

    var body: some View {
        RoundedRectangle(cornerRadius: radius, style: .continuous)
            .fill(Color.white.opacity(0.04))
            .frame(height: cellSize)
            .overlay(
                DiceBearAvatarImage(url: preset.previewURL)
                    .padding(4)
            )
            .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .stroke(
                        isSelected ? Color.white : Color.white.opacity(isFocused ? 0.5 : 0.12),
                        lineWidth: isSelected ? 2 : 1
                    )
            )
            .scaleEffect(isFocused ? 1.08 : 1.0)
            .shadow(color: Color.white.opacity(isFocused ? 0.18 : 0),
                    radius: isFocused ? 16 : 0)
            .contentShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
            .focusable(true)
            .focused($isFocused)
            .onTapGesture(perform: onSelect)
            #if os(tvOS)
            .focusEffectDisabled()
            #endif
            .animation(.easeOut(duration: SiloTheme.fastDuration), value: isFocused)
            .animation(.easeOut(duration: SiloTheme.fastDuration), value: isSelected)
            .accessibilityLabel(.profilesAvatarPreset(preset.seed))
            .accessibilityAddTraits(.isButton)
    }
}

// MARK: - Switch row

#if os(tvOS)
/// A labelled on/off row (Child Profile, Allow requests). Replaces SwiftUI's
/// `Toggle` because on tvOS the default toggle inverts
/// its entire surface to white on focus — which buries the label text on
/// our dark background and looks nothing like the rest of the form's
/// focus treatment (subtle background + white outline). This version
/// keeps the row readable at all times, with focus signalled by a soft
/// highlight + a prominent switch puck.
private struct ProfileSwitchRow: View {
    let title: LocalizedStringResource
    let subtitle: LocalizedStringResource
    @Binding var isOn: Bool

    @FocusState private var isFocused: Bool

    private let titleSize: CGFloat = 20
    private let subtitleSize: CGFloat = 16
    private let switchWidth: CGFloat = 58
    private let switchHeight: CGFloat = 34
    private let puckSize: CGFloat = 26

    var body: some View {
        HStack(alignment: .center, spacing: 16) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: titleSize, weight: .medium))
                    .foregroundStyle(.white)
                Text(subtitle)
                    .font(.system(size: subtitleSize))
                    .foregroundStyle(.white.opacity(0.55))
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 16)
            switchView
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(isFocused ? Color.white.opacity(0.08) : Color.clear)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(
                    isFocused ? Color.white.opacity(0.35) : Color.clear,
                    lineWidth: 1
                )
        )
        .contentShape(Rectangle())
        .focusable(true)
        .focused($isFocused)
        .onTapGesture { isOn.toggle() }
        .focusEffectDisabled()
        .animation(.easeOut(duration: SiloTheme.fastDuration), value: isFocused)
        .animation(.spring(response: 0.28, dampingFraction: 0.75), value: isOn)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel(title)
        .accessibilityHint(subtitle)
        .accessibilityValue(isOn ? LocalizedStringResource.newProfileOn : .newProfileOff)
    }

    private var switchView: some View {
        ZStack(alignment: isOn ? .trailing : .leading) {
            Capsule()
                .fill(isOn ? Color.white : Color.white.opacity(0.2))
                .frame(width: switchWidth, height: switchHeight)
            Circle()
                .fill(isOn ? Color.siloBackground : Color.white)
                .frame(width: puckSize, height: puckSize)
                .padding(4)
        }
    }
}
#endif
