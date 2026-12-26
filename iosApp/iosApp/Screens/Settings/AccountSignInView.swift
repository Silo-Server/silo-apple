#if !os(tvOS)
import SwiftUI

/// Settings → Sign-in: the provider identity linked to this account, and
/// connect / disconnect.
struct AccountSignInView: View {
    let model: AccountSignInModel
    @State private var connecting: AccountSignInModel.Connectable?
    @State private var disconnecting: APIv2AccountIdentity?
    @Environment(\.locale) private var locale

    var body: some View {
        List {
            if !model.identities.isEmpty {
                Section {
                    ForEach(model.identities) { identity in
                        identityRow(identity)
                    }
                } header: {
                    Text(.settingsSignInConnectedHeader)
                } footer: {
                    if model.canUnlink == false {
                        Text(AccountSignInModel.onlySignInMethodMessage)
                            .accessibilityIdentifier("accountSignIn.onlySignInMethod")
                    }
                }
            }

            if !model.connectable.isEmpty {
                Section {
                    ForEach(model.connectable) { item in
                        connectRow(item)
                    }
                } header: {
                    Text(.settingsSignInProvidersHeader)
                }
            }

            if model.hasLoaded, model.identities.isEmpty, model.connectable.isEmpty, model.errorMessage == nil {
                Section {
                    Text(.settingsSignInNoProviders)
                        .foregroundStyle(Color.siloSecondaryText)
                }
            }

            if let message = model.errorMessage {
                Section {
                    Label(message, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(Color.red)
                        .accessibilityIdentifier("accountSignIn.error")
                    if model.showsRetry {
                        Button(.commonRetry) { Task { await model.load() } }
                            .disabled(model.isLoading || model.isBusy)
                            .accessibilityIdentifier("accountSignIn.retry")
                    }
                }
            }

            if let message = model.resultMessage {
                Section {
                    Label(message, systemImage: "checkmark.circle.fill")
                        .foregroundStyle(Color.siloOnSurface)
                        .accessibilityIdentifier("accountSignIn.result")
                }
            }
        }
        .settingsListChrome()
        .settingsPage(title: .settingsSignInTitle)
        .siloNavigationTitleDisplayMode(.inline)
        .overlay {
            if model.isLoading && !model.hasLoaded { ProgressView() }
        }
        .task { await model.load() }
        .refreshable { await model.load() }
        .sheet(item: $connecting) { item in
            ConnectProviderSheet(item: item, model: model) { connecting = nil }
        }
        .confirmationDialog(
            disconnectTitle,
            isPresented: Binding(get: { disconnecting != nil }, set: { if !$0 { disconnecting = nil } }),
            titleVisibility: .visible,
            presenting: disconnecting
        ) { identity in
            Button(.settingsSignInDisconnect, role: .destructive) {
                Task { await model.disconnect(identity) }
            }
            Button(.commonCancel, role: .cancel) {}
        } message: { _ in
            Text(model.canUnlink == true ? Self.disconnectMessageWhenAllowed : Self.disconnectMessage)
        }
    }

    /// Says up front that the server keeps the account's only way to sign
    /// in: linking turns the local password off unless the account is
    /// break-glass. For servers that do not say which accounts can
    /// disconnect (`can_unlink` absent).
    static let disconnectMessage: LocalizedStringResource = .settingsSignInDisconnectMessage

    /// The same, once the server says this account can disconnect.
    static let disconnectMessageWhenAllowed: LocalizedStringResource = .settingsSignInDisconnectMessageAllowed

    private var disconnectTitle: Text {
        guard let identity = disconnecting, !identity.providerName.isEmpty else {
            return Text(.settingsSignInDisconnectTitleUnnamed)
        }
        return Text(.settingsSignInDisconnectConfirmTitle(identity.providerName))
    }

    private func identityRow(_ identity: APIv2AccountIdentity) -> some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(identity.providerName.isEmpty ? LocalizedStringResource.settingsSignInProviderTurnedOff : .verbatim(identity.providerName))
                    .foregroundStyle(Color.siloOnSurface)
                if !identity.accountLabel.isEmpty {
                    Text(identity.accountLabel)
                        .font(.subheadline)
                        .foregroundStyle(Color.siloSecondaryText)
                }
                Text(.settingsSignInIdentityConnected(identity.linkedAt.formatted(Date.FormatStyle(date: .abbreviated, time: .omitted).locale(locale))))
                    .font(.caption)
                    .foregroundStyle(Color.siloSecondaryText)
            }
            Spacer(minLength: 8)
            if model.busyID == identity.id {
                ProgressView()
            } else if model.canUnlink != false {
                Button(.settingsSignInDisconnect, role: .destructive) { disconnecting = identity }
                    .disabled(model.isBusy)
                    .accessibilityIdentifier("accountSignIn.disconnect.\(identity.id)")
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func connectRow(_ item: AccountSignInModel.Connectable) -> some View {
        Button {
            model.errorMessage = nil
            model.resultMessage = nil
            connecting = item
        } label: {
            HStack(spacing: 12) {
                ProviderIconView(url: SignInOptions.iconURL(for: item.provider, serverURL: AuthService.shared.serverUrl))
                Text(.settingsSignInConnect(item.name))
                    .foregroundStyle(Color.siloOnSurface)
                Spacer(minLength: 8)
                if model.busyID == item.id { ProgressView() }
            }
        }
        .disabled(model.isBusy)
        .accessibilityIdentifier("accountSignIn.connect.\(item.id)")
    }
}

/// Re-enters the Silo password, then either runs the provider sign-in that
/// links the account (OIDC), sends the directory username and password
/// (LDAP), or links who owns this device on the provider's network
/// (network identity, such as Tailscale).
private struct ConnectProviderSheet: View {
    let item: AccountSignInModel.Connectable
    let model: AccountSignInModel
    let dismiss: () -> Void
    @State private var password = ""
    @State private var directoryUsername = ""
    @State private var directoryPassword = ""
    @FocusState private var focused: Field?

    private enum Field: Hashable { case directoryUsername, directoryPassword, password }

    private var isDirectory: Bool { item.method == .directory }
    /// Directory and network links finish in this sheet; only OIDC goes on
    /// to the browser.
    private var linksWithoutBrowser: Bool { item.method != .browser }

    private var canSubmit: Bool {
        !password.isEmpty && (!isDirectory
            || (!directoryUsername.trimmingCharacters(in: .whitespaces).isEmpty && !directoryPassword.isEmpty))
    }

    var body: some View {
        NavigationStack {
            Form {
                if isDirectory {
                    Section {
                        TextField(text: $directoryUsername) { Text(.settingsSignInUsernameField) }
                            .textContentType(.username)
                            .autocorrectionDisabled()
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            #endif
                            .focused($focused, equals: .directoryUsername)
                            .onSubmit { focused = .directoryPassword }
                            .accessibilityIdentifier("accountSignIn.directoryUsername")
                        SecureField(text: $directoryPassword) { Text(.settingsSignInDirectoryPasswordField) }
                            .textContentType(.password)
                            .focused($focused, equals: .directoryPassword)
                            .onSubmit { focused = .password }
                            .accessibilityIdentifier("accountSignIn.directoryPassword")
                    } header: {
                        Text(.settingsSignInDirectoryAccountHeader(item.name))
                    }
                }
                Section {
                    SecureField(text: $password) { Text(.settingsSignInSiloPassword) }
                        .textContentType(.password)
                        .focused($focused, equals: .password)
                        .onSubmit(connect)
                        .accessibilityIdentifier("accountSignIn.password")
                } header: {
                    if isDirectory { Text(.settingsSignInConfirmHeader) }
                } footer: {
                    Text(footer)
                }
                if let message = model.errorMessage {
                    Section {
                        Text(verbatim: message).foregroundStyle(Color.red)
                    }
                }
            }
            .navigationTitle(Text(.settingsSignInConnect(item.name)))
            .siloNavigationTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(.commonCancel, action: dismiss).disabled(model.isBusy)
                }
                ToolbarItem(placement: .confirmationAction) {
                    if model.isBusy {
                        ProgressView()
                    } else {
                        Button(linksWithoutBrowser ? LocalizedStringResource.settingsSignInConnectButton : .settingsSignInContinue, action: connect)
                            .disabled(!canSubmit)
                            .accessibilityIdentifier("accountSignIn.continue")
                    }
                }
            }
            .onAppear { focused = isDirectory ? .directoryUsername : .password }
        }
        #if os(macOS)
        .frame(minWidth: 420, minHeight: isDirectory ? 360 : 260)
        #endif
    }

    private var footer: LocalizedStringResource {
        AccountSignInModel.connectFooter(for: item, networkLinkKeepsPassword: model.networkLinkKeepsPassword)
    }

    private func connect() {
        guard canSubmit, !model.isBusy else { return }
        let entered = password
        let directory = isDirectory
            ? AccountSignInModel.DirectoryCredentials(username: directoryUsername, password: directoryPassword)
            : nil
        Task {
            if await model.connect(item.provider, password: entered, directory: directory) {
                dismiss()
            }
        }
    }
}
#endif
