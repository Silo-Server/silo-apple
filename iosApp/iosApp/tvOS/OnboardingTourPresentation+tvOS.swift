import SwiftUI
import os

#if os(tvOS)
/// The TV welcome (onboarding v2, contract C2): one remote-friendly screen
/// the first time a profile opens on this Apple TV before it has finished
/// the introduction anywhere. Quality and subtitles aren't asked here: the
/// TV defers `playback_preferences`, and the profile's next phone or web
/// visit asks once. Start watching, or Back, finishes the introduction;
/// there is nothing to skip. Servers without the compact introduction show
/// nothing, as before.
@MainActor
@Observable
final class TVWelcomeModel {
    private static let logger = Logger(subsystem: "org.siloserver.silo", category: "onboarding")

    private(set) var showsWelcome = false
    private(set) var favoritesHint = false
    private var checkedScope: String?
    private var session: APIv2OnboardingSession?
    private var tasksAvailable = false
    private let api: any OnboardingV2API
    private let store: OnboardingFinishSetupStore
    private let activeProfileId: @MainActor () -> String?

    init(api: any OnboardingV2API = SiloAPI.shared,
         store: OnboardingFinishSetupStore = .shared,
         activeProfileId: @escaping @MainActor () -> String? = { AuthService.shared.profileId }) {
        self.api = api
        self.store = store
        self.activeProfileId = activeProfileId
    }

    func check(profileId: String?, scope: String) async {
        guard let profileId else {
            checkedScope = nil
            showsWelcome = false
            store.clear()
            return
        }
        guard checkedScope != scope else { return }
        checkedScope = scope
        showsWelcome = false
        session = nil
        store.clear()

        guard let capabilities = try? await api.onboardingCapabilities(), capabilities.hasCompactFlow,
              activeProfileId() == profileId else { return }
        store.isAvailable = true
        tasksAvailable = capabilities.hasTasks
        do {
            let read = try await api.onboardingRead(surface: OnboardingSurface.tv, compact: true)
            guard read.auth.profileId == profileId, activeProfileId() == profileId, !Task.isCancelled else { return }
            favoritesHint = read.flow?.steps.first { $0.kind == "sheet" }?.favoritesHint == true
            guard !read.state.done else { return }
            session = read
            showsWelcome = true
        } catch {
            Self.logger.error("TV welcome read failed: \(String(describing: error), privacy: .public)")
        }
    }

    /// Reopened from Settings: refreshes the favorites line, writes nothing.
    func loadForReplay() async {
        if let read = try? await api.onboardingRead(surface: OnboardingSurface.tv, compact: true) {
            favoritesHint = read.flow?.steps.first { $0.kind == "sheet" }?.favoritesHint == true
        }
    }

    /// Start watching or Back on the first welcome: defer the playback
    /// preferences to the phone, then finish the introduction. The welcome
    /// closes either way; a failed write shows it again on the next check.
    func finish() async {
        showsWelcome = false
        if tasksAvailable {
            do {
                try await api.onboardingWriteTask(id: OnboardingTaskID.playbackPreferences, state: .deferred,
                                                  surface: OnboardingSurface.tv)
            } catch {
                Self.logger.error("TV welcome deferral failed: \(String(describing: error), privacy: .public)")
            }
        }
        do {
            let current: APIv2OnboardingSession
            if let held = session {
                current = held
            } else {
                current = try await api.onboardingRead(surface: nil, compact: false)
            }
            session = nil
            guard !current.state.done else { return }
            _ = try await api.onboardingWrite(
                OnboardingProgressRequest(tourId: current.state.tourId, lastStep: nil, completed: true, skipped: false),
                session: current)
        } catch {
            Self.logger.error("TV welcome completion failed: \(String(describing: error), privacy: .public)")
            checkedScope = nil
        }
    }
}

private struct TVWelcomeGateModifier: ViewModifier {
    @State private var model = TVWelcomeModel()
    @State private var store = OnboardingFinishSetupStore.shared
    @Environment(\.isStartupSplashVisible) private var isStartupSplashVisible

    func body(content: Content) -> some View {
        let scope = "\(AccountScope.current?.localAccountId ?? "")|\(AuthService.shared.profileId ?? "")"
        content
            // Profile IDs repeat across accounts, so the account is part of the id.
            .task(id: scope) {
                await model.check(profileId: AuthService.shared.profileId, scope: scope)
            }
            .fullScreenCover(isPresented: Binding(
                get: { (model.showsWelcome || store.requestsIntroduction) && !isStartupSplashVisible },
                set: { if !$0 { close() } }
            )) {
                TVWelcomeView(favoritesHint: model.favoritesHint,
                              showsPhoneLine: !model.showsWelcome,
                              onStart: close)
                    .task { if !model.showsWelcome { await model.loadForReplay() } }
            }
    }

    private func close() {
        if model.showsWelcome {
            Task { await model.finish() }
        }
        store.requestsIntroduction = false
    }
}

/// "Welcome to Sam's Cinema, Alex", a line on favorites and where quality
/// and subtitles live, and Start watching. Back counts as Start watching.
struct TVWelcomeView: View {
    let favoritesHint: Bool
    /// Reopened from Settings: say what to finish on a phone.
    let showsPhoneLine: Bool
    let onStart: () -> Void
    @FocusState private var startFocused: Bool

    private var serverName: String {
        ServerRegistry.shared.activeServer?.displayName ?? ""
    }

    private var title: LocalizedStringResource {
        if let name = CurrentProfileStore.shared.profile?.name, !name.isEmpty {
            return .onboardingTvWelcomeTitle(serverName, name)
        }
        return .onboardingTvWelcomeTitleNoName(serverName)
    }

    var body: some View {
        ZStack {
            LinearGradient(colors: [Color(red: 0.04, green: 0.05, blue: 0.18), .black],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
                .ignoresSafeArea()
            VStack(alignment: .leading, spacing: 28) {
                SiloWordmarkView(width: 180)
                    .padding(.bottom, 40)
                Text(title)
                    .font(.system(size: 76, weight: .heavy))
                    .foregroundStyle(.white)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                Text(favoritesHint ? LocalizedStringResource.onboardingTvWelcomeBodyFavorites : .onboardingTvWelcomeBody)
                    .font(.system(size: 34))
                    .foregroundStyle(.white.opacity(0.7))
                    .fixedSize(horizontal: false, vertical: true)
                if showsPhoneLine {
                    Text(.onboardingTvWelcomePhone)
                        .font(.system(size: 28))
                        .foregroundStyle(.white.opacity(0.6))
                        .fixedSize(horizontal: false, vertical: true)
                }
                Button(action: onStart) {
                    Text(.onboardingTvWelcomeStart)
                }
                .buttonStyle(.marquee(.primary, fullWidth: false))
                .focused($startFocused)
                .padding(.top, 30)
            }
            .frame(maxWidth: 1300, alignment: .leading)
            .padding(.horizontal, 120)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        }
        .defaultFocus($startFocused, true)
        .onExitCommand(perform: onStart)
    }
}

extension View {
    func onboardingTourGate(router: AppRouter) -> some View {
        modifier(TVWelcomeGateModifier())
    }
}
#endif
