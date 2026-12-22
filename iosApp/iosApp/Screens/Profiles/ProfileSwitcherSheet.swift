#if !os(tvOS)
import SwiftUI

/// Presents the profile and account switcher over the screen the profile
/// menu was opened from. Applied once at the root, like Add Profile.
struct ProfileSwitcherModifier: ViewModifier {
    @Bindable var router: AppRouter
    /// Add Profile is a sheet too, so it waits for this one to close.
    @State private var addsProfileOnDismiss = false

    func body(content: Content) -> some View {
        content.sheet(isPresented: $router.isProfileSwitcherPresented, onDismiss: dismissed) {
            ProfileSwitcherSheet(router: router) {
                addsProfileOnDismiss = true
                router.isProfileSwitcherPresented = false
            }
        }
    }

    private func dismissed() {
        guard addsProfileOnDismiss else { return }
        addsProfileOnDismiss = false
        router.beginAddProfile(allowsSeveral: true)
    }
}

/// The open account's profiles, then every saved account. The open profile
/// stays open until another choice is made and its PIN, when it has one, is
/// accepted. The picker makes the switch itself (`AppRouter.showPicker`), and
/// Change Account's model opens the accounts.
private struct ProfileSwitcherSheet: View {
    let router: AppRouter
    let onAddProfile: () -> Void

    @State private var viewModel = ProfileSelectionViewModel()
    @State private var accounts = ChangeAccountModel.shared
    @State private var directory = AccountDirectory.shared
    @State private var openingProfileID: String?
    /// Another choice is on its way to the screen that replaces this one.
    @State private var isLeaving = false
    @State private var pinProfile: UserProfile?
    @State private var pinError: String?
    @State private var wrongPINCount = 0
    @State private var isVerifyingPIN = false
    @ScaledMetric(relativeTo: .body) private var columnWidth: CGFloat = 76

    private static let avatarSize: CGFloat = 60

    private var isBusy: Bool { isLeaving || openingProfileID != nil || accounts.isBusy }

    var body: some View {
        NavigationStack {
            Group {
                if let pinProfile {
                    pinEntry(pinProfile)
                } else {
                    choices
                }
            }
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { leaveButton }
            }
        }
        .tint(.siloOnSurface)
        .interactiveDismissDisabled(isBusy || isVerifyingPIN)
        .sensoryFeedback(.error, trigger: wrongPINCount)
        .onChange(of: viewModel.requiresPasswordChange) { _, required in
            if required { leaveForPasswordChange() }
        }
        #if os(macOS)
        .frame(width: 440, height: 520)
        #else
        .presentationDetents(pinProfile == nil ? [.medium, .large] : [.large])
        #endif
    }

    @ViewBuilder
    private var leaveButton: some View {
        if pinProfile != nil {
            #if os(iOS)
            // The Mac's PIN screen draws its own.
            Button(action: closePINEntry) {
                Label(.commonBack, systemImage: "chevron.backward")
            }
            .disabled(isVerifyingPIN || isBusy)
            #endif
        } else {
            Button(action: close) {
                Label(.commonCancel, systemImage: "xmark")
            }
            .disabled(isBusy)
        }
    }

    /// For sign-in, which another account action already running refuses
    /// without a word: the sheet must not wait on it then.
    private func leave(_ action: () -> Void) {
        guard !router.isSigningOut else { return }
        isLeaving = true
        action()
    }

    /// The picker hands over to the password change, with no profile open.
    private func leaveForPasswordChange() {
        close()
        router.switchProfile()
    }

    private func close() {
        router.isProfileSwitcherPresented = false
    }

    // MARK: - Choices

    private var choices: some View {
        List {
            Section {
                profileGrid
                if !viewModel.profiles.isEmpty {
                    Button {
                        isLeaving = true
                        router.showPicker(starting: .manage)
                    } label: {
                        actionLabel(.profilesEditManage, systemImage: "pencil")
                    }
                }
            }

            Section {
                ForEach(accountRows, id: \.row.id) { entry in
                    accountButton(entry.row, serverName: entry.serverName)
                }
                addAccountMenu
            } header: {
                Text(.accountsTitle)
            }
        }
        .siloGroupedListStyle()
        .contentMargins(.top, 8, for: .scrollContent)
        .siloScrollContentBackgroundHidden()
        .siloSheetBackground(legacyColor: .siloBackground)
        .disabled(isBusy)
        .navigationTitle(Text(.profilesHeadline))
        .task {
            accounts.reload()
            await viewModel.loadProfiles()
        }
        .onChange(of: directory.accounts) { _, _ in
            accounts.reload(refreshingDirectory: false)
        }
    }

    @ViewBuilder
    private var profileGrid: some View {
        if viewModel.profiles.isEmpty, let error = viewModel.error {
            VStack(alignment: .leading, spacing: 8) {
                Text(error.message).foregroundStyle(Color.siloSecondaryText)
                Button(.profilesAccessRetry) { Task { await viewModel.loadProfiles() } }
            }
        } else if viewModel.profiles.isEmpty {
            ProgressView().frame(maxWidth: .infinity)
        } else {
            LazyVGrid(
                columns: [GridItem(.adaptive(minimum: columnWidth), alignment: .top)],
                spacing: 16
            ) {
                ForEach(viewModel.profiles) { profile in
                    ProfileTile(
                        profile: profile,
                        isCurrent: profile.id == AccountScope.current?.profileId,
                        isOpening: profile.id == openingProfileID,
                        size: Self.avatarSize
                    ) {
                        choose(profile)
                    }
                }
                if canAddProfile {
                    AddProfileTile(size: Self.avatarSize, title: .profilesAdd, action: onAddProfile)
                }
            }
            .padding(.vertical, 8)
        }
    }

    private var canAddProfile: Bool {
        guard let limit = directory.openAccount?.maxProfiles else { return true }
        return viewModel.profiles.count < limit
    }

    private func choose(_ profile: UserProfile) {
        guard !isBusy else { return }
        if profile.id == AccountScope.current?.profileId {
            close()
        } else if profile.hasPin {
            pinProfile = profile
        } else {
            open(profile, pin: nil)
        }
    }

    /// The route change closes this sheet, and so does an error.
    private func open(_ profile: UserProfile, pin: String?) {
        openingProfileID = profile.id
        router.showPicker(starting: .open(profileID: profile.id, pin: pin))
    }

    // MARK: - Accounts

    private var accountRows: [(row: ChangeAccountRow, serverName: String)] {
        let rows = accounts.servers.flatMap { server in server.rows.map { (row: $0, serverName: server.name) } }
        return rows.filter(\.row.isCurrent) + rows.filter { !$0.row.isCurrent }
    }

    private func accountButton(_ row: ChangeAccountRow, serverName: String) -> some View {
        Button {
            if row.isCurrent {
                close()
            } else if row.needsSignIn {
                leave { accounts.choose(row, router: router) }
            } else {
                accounts.choose(row, router: router)
            }
        } label: {
            HStack(spacing: 12) {
                Text(row.initial)
                    .font(.subheadline.weight(.semibold))
                    .frame(width: 32, height: 32)
                    .background(Circle().fill(Color.siloOnSurface.opacity(0.16)))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 1) {
                    Text(row.username)
                    detail(row, serverName: serverName)
                        .font(.subheadline)
                        .foregroundStyle(Color.siloSecondaryText)
                }
                .lineLimit(2)
                Spacer(minLength: 8)
                if accounts.openingAccountId == row.id {
                    ProgressView()
                } else if row.isCurrent {
                    Image(systemName: "checkmark")
                        .font(.body.weight(.semibold))
                        .accessibilityHidden(true)
                }
            }
            .foregroundStyle(Color.siloOnSurface)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(row.isCurrent ? .isSelected : [])
    }

    private func detail(_ row: ChangeAccountRow, serverName: String) -> Text {
        if row.needsSignIn {
            return Text(verbatim: "\(serverName) · ")
                + Text(ChangeAccountBadge.signInAgain.title).foregroundStyle(Color.siloWarning)
        }
        guard let count = row.profileCount else { return Text(verbatim: serverName) }
        return Text(verbatim: "\(serverName) · ") + Text(count)
    }

    private var addAccountMenu: some View {
        Menu {
            ForEach(accounts.servers) { server in
                Button(.accountsAddAccountOnServer(server.name), systemImage: "person.badge.plus") {
                    leave { accounts.addAccount(on: server, router: router) }
                }
            }
            Button(.accountsAddAServer, systemImage: "plus") {
                accounts.addServer(router: router)
            }
        } label: {
            actionLabel(.accountsChangeAccountAddAccountShort, systemImage: "plus")
        }
    }

    /// Lines up with the account rows: the symbol in the avatar's column.
    private func actionLabel(_ title: LocalizedStringResource, systemImage: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: systemImage)
                .font(.body.weight(.semibold))
                .frame(width: 32)
                .accessibilityHidden(true)
            Text(title)
        }
        .foregroundStyle(Color.siloOnSurface)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }

    // MARK: - PIN

    private func pinEntry(_ profile: UserProfile) -> some View {
        PINEntryView(
            profile: profile,
            errorMessage: pinError,
            errorCount: wrongPINCount,
            isVerifying: isVerifyingPIN || isBusy,
            usesNativeToolbarBack: true,
            onCancel: closePINEntry
        ) { pin in
            verify(pin, for: profile)
        }
    }

    private func closePINEntry() {
        pinProfile = nil
        pinError = nil
    }

    /// Checks the PIN while the open profile stays open, so a wrong one, or
    /// changing one's mind, leaves everything as it was. The picker checks it
    /// again when it opens the profile, which is what authorizes the switch.
    private func verify(_ pin: String, for profile: UserProfile) {
        isVerifyingPIN = true
        pinError = nil
        Task {
            defer { isVerifyingPIN = false }
            do {
                _ = try await SiloAPI.shared.verifyProfileSelection(profileId: profile.id, pin: pin)
                guard router.isProfileSwitcherPresented, pinProfile?.id == profile.id else { return }
                MarqueeHaptics.success()
                open(profile, pin: pin)
            } catch {
                guard router.isProfileSwitcherPresented, pinProfile?.id == profile.id else { return }
                if case ProfileTransitionError.incorrectPIN = error {
                    wrongPINCount += 1
                    pinError = AppLanguage.string(.pinWrong)
                } else if case ProfileTransitionError.pinLockedOut = error {
                    // Clears the entry; the lockout is not another wrong PIN.
                    wrongPINCount += 1
                    pinError = error.localizedDescription
                } else if ProfileSelectionViewModel.handsOffToPasswordChange(error) {
                    leaveForPasswordChange()
                } else {
                    router.accountActionError = ErrorState(error).message
                }
            }
        }
    }
}
#endif
