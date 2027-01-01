// Editor state and save behaviour for the profile-scoped preferences, shared
// by the iOS and tvOS settings screens so scope and wire-value rules live in
// one place.

import Foundation

/// Profile-scoped preferences as the settings screens edit them.
///
/// Fields are the picker-facing spellings (the `__none__` sentinel, "on"/"off")
/// because that is what SwiftUI's `Picker` and `Toggle` bind to. Translation to
/// the contract's wire values happens on the way out, in one place.
@Observable
final class ProfilePrefsEditor {

    /// How the last write went. The screens show a transient message.
    enum PrefSaveState: Equatable {
        case saving
        case saved
        case failed(LocalizedStringResource)
        /// The server predates the canonical settings API. Distinct from a
        /// failure because retrying cannot help and the user needs to be told
        /// something actionable rather than shown an error they can't act on.
        case serverUpgradeRequired
        /// A change ran out of automatic retries and is held on this device
        /// until the user retries or discards it (``hasHeldChanges``).
        case held
    }

    // MARK: - Editor fields

    // Read-only outside the editor: a screen changes them through the `set…`
    // methods, which are the only way a write starts. Reads repaint them
    // without sending anything.

    /// `PlaybackPrefSentinel.none` or a concrete language code.
    private(set) var subtitleLanguage: String = PlaybackPrefSentinel.none
    private(set) var subtitleFallbackLanguage: String = PlaybackPrefSentinel.none
    /// Whether the server defines the fallback language; false until a read
    /// says so, and the screens hide the control.
    private(set) var offersSubtitleFallbackLanguage = false
    /// With subtitles off, no language chooses a track, and without a preferred
    /// one the fallback does nothing. The screens disable what isn't used; it
    /// still shows the stored value. The profile's own Off doesn't count until a
    /// read has said which behavior applies.
    var usesSubtitleLanguage: Bool {
        subtitleMode != SubtitleMode.off.rawValue || resolvedSources[ProfileSettingKeys.subtitleMode] == nil
    }
    var usesSubtitleFallbackLanguage: Bool {
        usesSubtitleLanguage && subtitleLanguage != PlaybackPrefSentinel.none
    }
    /// Whether every value here was read for the bound profile.
    @ObservationIgnored private var isLoaded = false
    @ObservationIgnored private var runningLoad: Task<Void, Never>?
    /// Counts the profiles opened in this editor, the same one again included.
    @ObservationIgnored private var bindings = 0
    private(set) var subtitleMode: String = SubtitleMode.auto.rawValue
    /// Stored as "on" / "off" so it can share the picker plumbing on tvOS.
    private(set) var showForcedSubtitles: String = "on"
    /// `PlaybackPrefSentinel.none` means "inherit the library default".
    /// Gated on `AICapabilities.shared.metadataEnabled` at the row.
    private(set) var preferredMetadataLanguage: String = PlaybackPrefSentinel.none

    /// Deployment-observed advisory values from the effective settings API.
    /// Picker helpers add the generated floor and exact current value.
    private(set) var subtitleLanguageSuggestions: [String] = []
    private(set) var subtitleFallbackLanguageSuggestions: [String] = []
    private(set) var metadataLanguageSuggestions: [String] = []

    var saveState: PrefSaveState?
    private(set) var metadataError: LocalizedStringResource?

    /// True when the connected server has no canonical settings API. The
    /// screens render an explanation in place of controls that cannot work.
    var serverUpgradeRequired = false

    /// The scope each preference actually resolved from, so a screen can say
    /// "a series override is winning over this" rather than showing a control
    /// whose value the user cannot explain.
    private(set) var resolvedSources: [SettingKey: SettingSource] = [:]

    /// Whether a read has said which values apply to this profile, inherited
    /// ones included.
    private var hasEffectiveValues = false

    /// No language to choose subtitles by, so only forced ones can appear. A
    /// language not saved yet doesn't count: nothing plays by it.
    var lacksSubtitleLanguage: Bool {
        hasEffectiveValues && serverValues.subtitleLanguage == PlaybackPrefSentinel.none
    }

    /// User-facing explanation when a narrower subtitle scope wins over the
    /// profile row edited by this screen.
    var subtitleProfileOverrideMessage: LocalizedStringResource? {
        let scopes = Set(Self.subtitleKeys.compactMap { key -> SettingScope? in
            guard case .scope(let scope) = resolvedSources[key],
                  Self.profileWriteMayBeShadowed(by: .scope(scope)) else {
                return nil
            }
            return scope
        })
        guard let scope = scopes.first else { return nil }
        guard scopes.count == 1 else {
            return .settingsProfilePrefsOverrideSeveral
        }
        switch scope {
        case .profileClient:
            return .settingsProfilePrefsOverrideFamily
        case .profileDevice:
            return .settingsProfilePrefsOverrideDevice
        case .profileLibrary:
            return .settingsProfilePrefsOverrideLibrary
        case .profileSeries:
            return .settingsProfilePrefsOverrideSeries
        case .other:
            return .settingsProfilePrefsOverrideOther
        case .account, .profile:
            return nil
        }
    }

    /// The value the server last confirmed for each field: read by
    /// ``seed(from:)`` or ``load()``, or landed by a write this editor made.
    /// It puts a control back when the server refuses its value or the user
    /// discards a held change, and tells whether a subtitle language is missing.
    /// It does not decide what is sent: only the `set…` methods send, and each
    /// sends the one key it changed. ``setAlwaysOn(language:)`` sends two.
    ///
    /// Reads must never send. `load()` reads through the effective endpoint,
    /// which resolves `profile_series → profile_library → profile_device →
    /// profile → default`, while every write here goes to `profile`, so
    /// sending a value that was read would promote a narrower scope's value
    /// (for example a per-device override set from the web admin) into the
    /// household profile row.
    private var serverValues = ServerValues()
    /// The keys saved here for the bound profile. ``seed(from:)`` leaves them
    /// alone, because the profile it gets can be older.
    @ObservationIgnored private var savedKeys: Set<SettingKey> = []

    private struct ServerValues: Equatable {
        var subtitleLanguage: String?
        /// Nil while unknown. Painting nil keeps the control and the value
        /// the server last confirmed.
        var subtitleFallbackLanguage: String?
        var subtitleMode: String?
        var showForcedSubtitles: String?
        var metadataLanguage: String?

        func value(for key: SettingKey) -> String? {
            if key == ProfileSettingKeys.subtitleLanguage { return subtitleLanguage }
            if key == ProfileSettingKeys.subtitleFallbackLanguage { return subtitleFallbackLanguage }
            if key == ProfileSettingKeys.subtitleMode { return subtitleMode }
            if key == ProfileSettingKeys.showForcedSubtitles { return showForcedSubtitles }
            if key == ProfileSettingKeys.metadataLanguage { return metadataLanguage }
            return nil
        }
    }

    /// Bumped for a key whenever the user edits it or one of this editor's
    /// writes lands for it. `load()` captures these before its read suspends
    /// and leaves alone any key whose counter moved: the response may predate
    /// that edit, and the edit's write can settle before the read returns, so
    /// "no write unsettled" alone cannot tell a stale read from a fresh one.
    private var editGenerations: [SettingKey: Int] = [:]

    private struct SubtitleWrite {
        let identity: SubtitleWriteIdentity
        var key: SettingKey { identity.key }
        let value: SettingJSONValue
        /// Picker-facing value captured before the network suspension. A
        /// successful older PUT records only this value as the server's,
        /// never a newer edit currently visible in the field.
        let editorValue: String
        let language: String?
        var profileId: String? { identity.profileId }
    }

    private struct SubtitleWriteIdentity: Hashable {
        let key: SettingKey
        let profileId: String?
        let owner: HTTPRequestIdentity?
    }

    private func subtitleIdentity(_ key: SettingKey) -> SubtitleWriteIdentity {
        SubtitleWriteIdentity(key: key, profileId: boundProfileId, owner: boundOwner)
    }

    // When the profile write landed, retry only the unfinished device cleanup.
    private var heldDeviceClears: Set<SubtitleWriteIdentity> = []
    private var pendingDeviceClears: Set<SubtitleWriteIdentity> = []
    private var boundOwner: HTTPRequestIdentity?

    private struct MetadataWrite: Equatable {
        let language: String?
        let profileId: String?
        let owner: HTTPRequestIdentity?
    }

    /// Whether `write` belongs to the account and profile this editor shows.
    /// Profile IDs repeat across accounts, so the ID alone can't tell.
    private func isOwn(_ write: MetadataWrite?) -> Bool {
        write.map { $0.profileId == boundProfileId && $0.owner == boundOwner } ?? false
    }

    /// What the screens show in place of server-backed controls when the
    /// server predates the canonical settings API. Playback is unaffected —
    /// it falls back to this device's local defaults — so the message says
    /// that rather than implying nothing works.
    static let serverUpgradeMessage: LocalizedStringResource = .settingsProfilePrefsServerUpgrade

    private let writer: ProfileSettingsWriter
    private let requestIdentity: @MainActor () -> HTTPRequestIdentity?

    /// The profile whose values this editor currently represents. Every write
    /// captures this before its first suspension so a later session switch
    /// cannot redirect the request through a newly active X-Profile-Id.
    private var boundProfileId: String?

    /// The user can make another edit while a PUT is suspended. That edit
    /// queues its value, marks another pass owed and returns; the running
    /// drain sends it, preserving call order for every profile key.
    private var isSavingSubtitlePrefs = false
    private var subtitleSaveRequested = false
    /// Per-profile, per-key values waiting to be sent: the newest edit of
    /// each control, and values owed after an ambiguous failure (a request can
    /// reach the server even when its response is lost). Different profiles
    /// own independent rows, so a queued edit for one must not displace an
    /// ambiguous failure still owed by another.
    private var pendingSubtitleEditorValues: [SubtitleWriteIdentity: String] = [:]
    /// Always on and the language chosen for it, waiting to be sent together.
    private var pendingAlwaysOn: (language: String, profileId: String?, owner: HTTPRequestIdentity?)?
    /// The mode's identity while the pair is on its way.
    private var sendingAlwaysOn: SubtitleWriteIdentity?
    /// The mode's identity when neither the pair's answer nor the read after it
    /// arrived. The pair may have been saved, so the next save reads again.
    private var unconfirmedAlwaysOn: SubtitleWriteIdentity?
    /// Only a read that starts while this is true can settle it: an older one
    /// may predate the pair, and another profile's says nothing about it.
    private var hasUnconfirmedAlwaysOn: Bool {
        unconfirmedAlwaysOn == subtitleIdentity(ProfileSettingKeys.subtitleMode)
    }
    /// The pair can wait behind another save, so ``setAlwaysOn(language:)``
    /// may return before it is sent.
    var isSavingAlwaysOn: Bool { pendingAlwaysOn != nil || sendingAlwaysOn != nil }
    /// Counts the modes the user chose. Unlike ``editGenerations``, a write
    /// that lands doesn't count.
    private var modeChoices = 0
    /// Writes taken from the queue whose request has not settled yet.
    private var inFlightSubtitleWrites: Set<SubtitleWriteIdentity> = []

    /// Subtitle values that ran out of automatic retries.
    /// A held value is not sent again until the user retries it, edits that
    /// control, or discards it.
    private var heldSubtitleEditorValues: [SubtitleWriteIdentity: String] = [:]
    /// The metadata language write that ran out of automatic retries.
    private var heldMetadataWrite: MetadataWrite?

    /// True while any change is held for the profile this editor shows.
    var hasHeldChanges: Bool {
        heldDeviceClears.contains { $0 == subtitleIdentity($0.key) }
            || heldSubtitleEditorValues.keys.contains { $0 == subtitleIdentity($0.key) }
            || isOwn(heldMetadataWrite)
    }

    /// Coalescing for the metadata language: it has a side effect the others
    /// don't (flushing cached translations), so overlapping writes are folded
    /// into one rather than each invalidating the cache.
    private var isSavingMetadataLanguage = false
    private var pendingMetadataWrite: MetadataWrite?
    private var inFlightMetadataWrite: MetadataWrite?

    private static let subtitleKeys: [SettingKey] = [
        ProfileSettingKeys.subtitleLanguage,
        ProfileSettingKeys.subtitleFallbackLanguage,
        ProfileSettingKeys.subtitleMode,
        ProfileSettingKeys.showForcedSubtitles,
    ]
    /// What `setAlwaysOn` saves together.
    private static let alwaysOnKeys = [ProfileSettingKeys.subtitleLanguage, ProfileSettingKeys.subtitleMode]

    init(
        writer: ProfileSettingsWriter = ProfileSettingsWriter(),
        requestIdentity: @escaping @MainActor () -> HTTPRequestIdentity? = HTTPRequestIdentity.activeProfile
    ) {
        self.writer = writer
        self.requestIdentity = requestIdentity
    }

    /// Bind subsequent edits to the profile painted into this editor.
    @MainActor
    func bindProfile(id: String?) {
        let trimmed = id?.trimmingCharacters(in: .whitespacesAndNewlines)
        let next = trimmed.flatMap { $0.isEmpty ? nil : $0 }
        let owner = requestIdentity()
        if boundProfileId != next || boundOwner != owner {
            metadataError = nil
            resolvedSources = [:]
            savedKeys = []
            hasEffectiveValues = false
            // `seed(from:)` can't replace it: the profile doesn't carry it.
            subtitleFallbackLanguage = PlaybackPrefSentinel.none
            serverValues.subtitleFallbackLanguage = nil
            offersSubtitleFallbackLanguage = false
            isLoaded = false
            // Its answer is for the other profile. Nothing here waits for it, and
            // it stays out even if that profile is opened again first.
            bindings += 1
            runningLoad = nil
        }
        boundProfileId = next
        boundOwner = owner
    }

    // MARK: - Load

    /// Opening Subtitles on iPhone cancels the overview's `load()`, which
    /// would leave its controls unread. On iPad and Mac that one keeps running.
    @MainActor
    func loadIfNeeded() async {
        await waitForRunningLoad()
        if !isLoaded { await load() }
    }

    /// Two reads at once could finish out of order and show the older answer.
    @MainActor
    private func waitForRunningLoad() async {
        while let running = runningLoad {
            await running.value
            if runningLoad == running { runningLoad = nil }
        }
    }

    /// Read the profile preferences from the effective endpoint.
    @MainActor
    func load() async {
        await waitForRunningLoad()
        guard !Task.isCancelled else { return }
        let binding = bindings
        let generations = editGenerations
        let settlesPair = hasUnconfirmedAlwaysOn
        let read = Task {
            do {
                let (preferences, byKey) = try await writer.load()
                // Another profile opened meanwhile, with a read of its own.
                guard bindings == binding else { return }
                serverUpgradeRequired = false
                adoptSubtitleFallbackOffer(preferences)
                isLoaded = preferences.offersSubtitleFallbackLanguage != nil
                apply(preferences, editedSince: generations)
                showHeldValues()
                resolvedSources = byKey.compactMapValues { $0.source }
                hasEffectiveValues = true
                if settlesPair { unconfirmedAlwaysOn = nil }
                adoptLanguageSuggestions(from: byKey)
            } catch SettingsAPIError.serverUpgradeRequired where bindings == binding {
                serverUpgradeRequired = true
            } catch {
                // Offline or transient: leave whatever is on screen rather than
                // snapping every control back to a default the profile never chose.
            }
        }
        runningLoad = read
        await withTaskCancellationHandler {
            await read.value
        } onCancel: {
            read.cancel()
        }
        if runningLoad == read { runningLoad = nil }
    }

    @MainActor
    private func apply(_ preferences: ProfilePreferences, editedSince generations: [SettingKey: Int]) {
        paintServerValues(ServerValues(
            subtitleLanguage: preferences.subtitleLanguage ?? PlaybackPrefSentinel.none,
            subtitleFallbackLanguage: preferences.offersSubtitleFallbackLanguage == true
                ? preferences.subtitleFallbackLanguage ?? PlaybackPrefSentinel.none : nil,
            subtitleMode: preferences.subtitleMode,
            showForcedSubtitles: preferences.showForcedSubtitles ? "on" : "off",
            metadataLanguage: preferences.metadataLanguage ?? PlaybackPrefSentinel.none
        ), editedSince: generations)
    }

    /// Record what the server holds, and show it in every control whose
    /// user edit has settled. A control with an edit still queued or in
    /// flight keeps showing the edit: the read may predate it, and replacing
    /// it would make a retry of that write look superseded.
    ///
    /// With `editedSince`, a key edited or written after those generations
    /// were captured keeps both its control and its recorded server value:
    /// the read may predate the edit even if the edit's write has settled.
    @MainActor
    private func paintServerValues(_ values: ServerValues, editedSince generations: [SettingKey: Int]? = nil) {
        for key in Self.subtitleKeys + [ProfileSettingKeys.metadataLanguage] {
            if let generations, editGenerations[key] != generations[key] { continue }
            guard let value = values.value(for: key) else { continue }
            recordServerValue(for: key, value: value)
            guard !hasUnsettledEdit(for: key) else { continue }
            setEditorValue(value, for: key)
        }
    }

    @MainActor
    private func noteEdit(for key: SettingKey) {
        editGenerations[key, default: 0] += 1
    }

    /// Whether the control for `key` shows a user edit, or an owed value, that
    /// the current profile's writes have not finished sending.
    @MainActor
    private func hasUnsettledEdit(for key: SettingKey) -> Bool {
        if key == ProfileSettingKeys.metadataLanguage {
            return isOwn(pendingMetadataWrite) || isOwn(inFlightMetadataWrite)
        }
        let identity = subtitleIdentity(key)
        return pendingSubtitleEditorValues[identity] != nil || inFlightSubtitleWrites.contains(identity)
    }

    /// Keep showing the user's held choices over the server's answer, which
    /// does not have them. The server values stay as read, so a discard can
    /// put the controls back; the held record keeps the choices from being
    /// sent again on their own.
    ///
    /// A control with a newer edit still unsettled keeps showing that edit.
    /// The writer records a hold only after the final attempt fails, which
    /// can be after the user has already queued a newer value; the next pass
    /// drops the stale hold, and until then a read must not paint it.
    @MainActor
    private func showHeldValues() {
        for (identity, value) in heldSubtitleEditorValues
        where identity == subtitleIdentity(identity.key) && !hasUnsettledEdit(for: identity.key) {
            setEditorValue(value, for: identity.key)
        }
        if let held = heldMetadataWrite,
           isOwn(held),
           !hasUnsettledEdit(for: ProfileSettingKeys.metadataLanguage) {
            preferredMetadataLanguage = held.language ?? PlaybackPrefSentinel.none
        }
    }

    @MainActor
    private func setEditorValue(_ value: String, for key: SettingKey) {
        if key == ProfileSettingKeys.subtitleLanguage {
            subtitleLanguage = value
        } else if key == ProfileSettingKeys.subtitleFallbackLanguage {
            subtitleFallbackLanguage = value
        } else if key == ProfileSettingKeys.subtitleMode {
            subtitleMode = value
        } else if key == ProfileSettingKeys.showForcedSubtitles {
            showForcedSubtitles = value
        } else if key == ProfileSettingKeys.metadataLanguage {
            preferredMetadataLanguage = value
        }
    }

    // MARK: - Held changes

    /// "Try Again": send every held change once more with a fresh retry
    /// budget.
    @MainActor
    func retryHeldChanges() async {
        for identity in heldDeviceClears where identity == subtitleIdentity(identity.key) {
            pendingDeviceClears.insert(identity)
            heldDeviceClears.remove(identity)
        }
        // A language or mode held from before stays held while a newer pair is
        // on its way: sent after it, the old value would undo the pair.
        let sendsPair = isSavingAlwaysOn
        for (identity, value) in heldSubtitleEditorValues
        where !sendsPair || !Self.alwaysOnKeys.contains(identity.key) {
            heldSubtitleEditorValues.removeValue(forKey: identity)
            if pendingSubtitleEditorValues[identity] == nil { pendingSubtitleEditorValues[identity] = value }
        }
        if isOwn(heldMetadataWrite), pendingMetadataWrite == nil {
            // Queued like an edit while the subtitles are sent, so a newer
            // choice replaces it and a read doesn't paint over it.
            pendingMetadataWrite = heldMetadataWrite
            heldMetadataWrite = nil
        }
        saveState = nil
        await drainSubtitleWrites()
        if !isSavingMetadataLanguage, let owed = pendingMetadataWrite {
            await drainMetadataWrites(startingWith: owed)
        }
    }

    /// "Discard Held Change": stop trying to send the held changes and repaint
    /// what the server holds. Nothing is sent.
    ///
    /// Each control still showing a discarded value is put back to the server
    /// value first. A change is usually held because the server is
    /// unreachable, and then `load()` fails and leaves the fields alone, so
    /// the discarded value would otherwise stay on screen. A control the user
    /// has since moved shows a newer edit, which is not discarded.
    @MainActor
    func discardHeldChanges() async {
        heldDeviceClears = heldDeviceClears.filter { $0 != subtitleIdentity($0.key) }
        // Always on may be waiting to take the discarded language along.
        let language = subtitleIdentity(ProfileSettingKeys.subtitleLanguage)
        if let waiting = pendingAlwaysOn, waiting.profileId == language.profileId, waiting.owner == language.owner,
           heldSubtitleEditorValues[language] == waiting.language {
            pendingAlwaysOn = nil
        }
        for (identity, held) in heldSubtitleEditorValues
        where identity == subtitleIdentity(identity.key) && currentEditorValue(for: identity.key) == held {
            if pendingSubtitleEditorValues[identity] == held {
                pendingSubtitleEditorValues.removeValue(forKey: identity)
            }
            if let confirmed = serverValue(for: identity.key) {
                setEditorValue(confirmed, for: identity.key)
            }
        }
        if let held = heldMetadataWrite,
           isOwn(held),
           Self.outboundLanguage(preferredMetadataLanguage) == held.language {
            if pendingMetadataWrite == held { pendingMetadataWrite = nil }
            preferredMetadataLanguage = serverValues.metadataLanguage ?? PlaybackPrefSentinel.none
        }
        heldSubtitleEditorValues.removeAll()
        heldMetadataWrite = nil
        saveState = nil
        await load()
    }

    @MainActor
    private func adoptSubtitleFallbackOffer(_ preferences: ProfilePreferences) {
        if let offered = preferences.offersSubtitleFallbackLanguage { offersSubtitleFallbackLanguage = offered }
    }

    @MainActor
    private func adoptLanguageSuggestions(from byKey: [SettingKey: EffectiveSettingValue]) {
        subtitleLanguageSuggestions = byKey[ProfileSettingKeys.subtitleLanguage]?.suggestedValues ?? []
        subtitleFallbackLanguageSuggestions = byKey[ProfileSettingKeys.subtitleFallbackLanguage]?.suggestedValues ?? []
        metadataLanguageSuggestions = byKey[ProfileSettingKeys.metadataLanguage]?.suggestedValues ?? []
    }

    /// A value the server has just accepted from this editor.
    @MainActor
    private func recordSavedValue(for key: SettingKey, value: String?) {
        savedKeys.insert(key)
        recordServerValue(for: key, value: value)
    }

    /// Record the exact captured value that landed as the server's for one key.
    @MainActor
    private func recordServerValue(for key: SettingKey, value: String?) {
        if key == ProfileSettingKeys.subtitleLanguage {
            serverValues.subtitleLanguage = value
        } else if key == ProfileSettingKeys.subtitleFallbackLanguage {
            serverValues.subtitleFallbackLanguage = value
        } else if key == ProfileSettingKeys.subtitleMode {
            serverValues.subtitleMode = value
        } else if key == ProfileSettingKeys.showForcedSubtitles {
            serverValues.showForcedSubtitles = value
        } else if key == ProfileSettingKeys.metadataLanguage {
            serverValues.metadataLanguage = value
        }
    }

    /// Seed the editor from an already-fetched profile.
    ///
    /// Used for first paint while the effective read is still in flight, so the
    /// screen opens on the profile's own values rather than on contract
    /// defaults that visibly correct themselves a moment later. The effective
    /// read overwrites this, and is the authority — it is the only source that
    /// accounts for library, series and device overrides. Once one has
    /// answered for this profile, the profile's own values would only hide it.
    /// A value saved here is newer than the profile, so it stays too.
    /// Like a read, this only paints; it never sends.
    @MainActor
    func seed(from profile: UserProfile?) {
        guard !hasEffectiveValues else { return }
        let language = profile?.subtitleLanguage ?? ""
        let mode = profile?.subtitleMode ?? ""
        let metadata = profile?.preferredMetadataLanguage ?? ""
        func unlessSaved(_ value: String, for key: SettingKey) -> String? {
            savedKeys.contains(key) ? nil : value
        }
        paintServerValues(ServerValues(
            subtitleLanguage: unlessSaved(
                language.isEmpty ? PlaybackPrefSentinel.none : language, for: ProfileSettingKeys.subtitleLanguage
            ),
            subtitleMode: unlessSaved(mode.isEmpty ? SubtitleMode.auto.rawValue : mode, for: ProfileSettingKeys.subtitleMode),
            showForcedSubtitles: unlessSaved(
                (profile?.showForcedSubtitles ?? true) ? "on" : "off", for: ProfileSettingKeys.showForcedSubtitles
            ),
            metadataLanguage: unlessSaved(
                metadata.isEmpty ? PlaybackPrefSentinel.none : metadata, for: ProfileSettingKeys.metadataLanguage
            )
        ))
        showHeldValues()
    }

    // MARK: - Edits

    // The only entry points that send. Each shows the new value at once,
    // before its first suspension, and sends exactly the key it changed at
    // `profile` scope. Choosing the value a control already shows sends
    // nothing. `setAlwaysOn` is the exception: it sends two keys together and
    // shows them once the server has both.

    @MainActor
    func setSubtitleLanguage(_ value: String) async {
        await editSubtitle(ProfileSettingKeys.subtitleLanguage, to: value)
    }

    @MainActor
    func setSubtitleFallbackLanguage(_ value: String) async {
        await editSubtitle(ProfileSettingKeys.subtitleFallbackLanguage, to: value)
    }

    @MainActor
    func setSubtitleMode(_ value: String) async {
        await editSubtitle(ProfileSettingKeys.subtitleMode, to: value)
    }

    /// Chooses the mode, or answers true when the screen must ask for a
    /// language first: Always on has nothing to choose by without one. Nothing is saved
    /// while the language that applies can't be read.
    @MainActor
    func chooseSubtitleMode(_ mode: SubtitleMode) async -> Bool {
        guard mode == .always, !serverUpgradeRequired else {
            await setSubtitleMode(mode.rawValue)
            return false
        }
        if !hasEffectiveValues {
            let choices = modeChoices
            let identity = subtitleIdentity(ProfileSettingKeys.subtitleMode)
            // The read already running answers this too.
            await waitForRunningLoad()
            if !hasEffectiveValues { await load() }
            // A mode chosen during the read is newer than this one, and another
            // profile's settings may be open by now.
            guard modeChoices == choices, identity == subtitleIdentity(identity.key) else { return false }
            guard hasEffectiveValues else {
                if !serverUpgradeRequired { saveState = Self.saveState(for: SettingsAPIError.transport(description: "")) }
                return false
            }
        }
        guard subtitleLanguage != PlaybackPrefSentinel.none else { return true }
        let language = ProfileSettingKeys.subtitleLanguage
        if subtitleLanguage == serverValues.subtitleLanguage, !hasUnsettledEdit(for: language),
           heldSubtitleEditorValues[subtitleIdentity(language)] == nil {
            await setSubtitleMode(mode.rawValue)
        } else {
            // A chosen language not saved yet goes along with the mode, which
            // would otherwise be saved alone if the language then fails.
            await setAlwaysOn(language: subtitleLanguage)
        }
        return false
    }

    /// Always on in `language`, saved together: a failure changes neither.
    /// The controls change once the server has both.
    @MainActor
    func setAlwaysOn(language: String) async {
        guard !serverUpgradeRequired else {
            saveState = .serverUpgradeRequired
            return
        }
        pendingAlwaysOn = (language, boundProfileId, boundOwner)
        await drainSubtitleWrites()
    }

    @MainActor
    func setShowForcedSubtitles(_ enabled: Bool) async {
        await editSubtitle(ProfileSettingKeys.showForcedSubtitles, to: enabled ? "on" : "off")
    }

    /// Separate from the subtitle trio because it has a side effect they don't:
    /// when it actually changes, the cached overviews and taglines have to be
    /// dropped so the next fetch picks up the server-side translation.
    @MainActor
    func setPreferredMetadataLanguage(_ value: String) async {
        guard value != preferredMetadataLanguage else { return }
        metadataError = nil
        preferredMetadataLanguage = value
        noteEdit(for: ProfileSettingKeys.metadataLanguage)
        guard !serverUpgradeRequired else {
            saveState = .serverUpgradeRequired
            return
        }
        let write = MetadataWrite(
            language: Self.outboundLanguage(value), profileId: boundProfileId, owner: boundOwner
        )
        // A new edit replaces a held one. It is sent even when it matches the
        // server value, because the held one may have reached the server.
        if isOwn(heldMetadataWrite) { heldMetadataWrite = nil }
        if isSavingMetadataLanguage {
            pendingMetadataWrite = write
            return
        }
        await drainMetadataWrites(startingWith: write)
    }

    @MainActor
    private func editSubtitle(_ key: SettingKey, to value: String) async {
        // Before the check below: while the pair waits, the language list may still
        // show None, and choosing that cancels the pair.
        if let waiting = pendingAlwaysOn, waiting.profileId == boundProfileId, waiting.owner == boundOwner {
            if key == ProfileSettingKeys.subtitleMode {
                pendingAlwaysOn = nil
            } else if key == ProfileSettingKeys.subtitleLanguage {
                if value == PlaybackPrefSentinel.none {
                    pendingAlwaysOn = nil
                } else {
                    pendingAlwaysOn?.language = value
                }
            }
        }
        // While the pair is being sent, the value shown isn't the one the server
        // will have, so choosing it is an edit to send after the pair.
        let replacesPair = Self.alwaysOnKeys.contains(key)
            && sendingAlwaysOn == subtitleIdentity(ProfileSettingKeys.subtitleMode)
        guard currentEditorValue(for: key) != value || replacesPair else { return }
        setEditorValue(value, for: key)
        noteEdit(for: key)
        if key == ProfileSettingKeys.subtitleMode { modeChoices += 1 }
        guard !serverUpgradeRequired else {
            saveState = .serverUpgradeRequired
            return
        }
        let identity = subtitleIdentity(key)
        // A new edit replaces a held one. It is sent even when it matches the
        // server value, because the held one may have reached the server.
        heldDeviceClears.remove(identity)
        pendingDeviceClears.remove(identity)
        heldSubtitleEditorValues.removeValue(forKey: identity)
        pendingSubtitleEditorValues[identity] = value
        await drainSubtitleWrites()
    }

    // MARK: - Save

    /// Send the queued subtitle values at `profile` scope, one serialized
    /// drain at a time.
    ///
    /// The queue holds only what the `set…` methods, "Try Again" and owed
    /// ambiguous failures put there, so every write is a key the user chose
    /// to change. Keys are tracked per profile and per key: one edited
    /// control must not drag its siblings along with it.
    @MainActor
    private func drainSubtitleWrites() async {
        guard !serverUpgradeRequired else {
            saveState = .serverUpgradeRequired
            return
        }
        // Set before the ownership check: a caller that queued values while
        // another drain runs relies on that drain taking one more pass.
        subtitleSaveRequested = true
        guard !isSavingSubtitlePrefs else { return }

        isSavingSubtitlePrefs = true
        defer { isSavingSubtitlePrefs = false }

        var failures: [SubtitleWriteIdentity: Error] = [:]
        var needsEffectiveRefresh = false
        var failedAlwaysOn: SubtitleWriteIdentity?

        while true {
            while subtitleSaveRequested {
                subtitleSaveRequested = false
                let clears = pendingDeviceClears
                pendingDeviceClears.removeAll()
                for identity in clears {
                    guard identity == subtitleIdentity(identity.key) else {
                        heldDeviceClears.insert(identity)
                        continue
                    }
                    let cleared = await writer.clearDeviceOverride(
                        identity.key, profileId: identity.profileId, requestIdentity: identity.owner
                    )
                    guard pendingSubtitleEditorValues[identity] == nil else { continue }
                    if !cleared { heldDeviceClears.insert(identity) }
                    if identity == subtitleIdentity(identity.key) { needsEffectiveRefresh = true }
                }
                let writes = takePendingSubtitleWrites()
                guard !writes.isEmpty || pendingAlwaysOn != nil else { continue }
                saveState = .saving

                // Every key is attempted even when an earlier one fails. They
                // are independent rows; failure state is tracked per profile
                // and key so one profile cannot clear another profile's failed
                // attempt.
                for write in writes {
                    let identity = write.identity
                    defer { inFlightSubtitleWrites.remove(identity) }
                    do {
                        try await writer.write(
                            write.key,
                            value: write.value,
                            profileId: write.profileId,
                            requestIdentity: identity.owner,
                            isLatest: { [weak self] in
                                self?.isLatestSubtitleWrite(write, identity: identity) ?? false
                            }
                        )
                        failures.removeValue(forKey: identity)
                        let stillEditingWrittenProfile = identity == subtitleIdentity(write.key)
                        if stillEditingWrittenProfile {
                            recordSavedValue(for: write.key, value: write.editorValue)
                            // A read already in flight may predate this row.
                            noteEdit(for: write.key)
                        }

                        if stillEditingWrittenProfile,
                           write.key == ProfileSettingKeys.subtitleLanguage {
                            // This row landed even if a sibling later fails.
                            ProfilePrefsStore.shared.setPreferredSubtitleLanguage(write.language)
                        }

                        // Automatically clear any stale per-device override on
                        // subtitle track keys so profile edits take effect here.
                        let clearedDeviceOverride = await writer.clearDeviceOverride(
                            write.key,
                            profileId: write.profileId,
                            requestIdentity: identity.owner
                        )

                        // The cleanup belongs to the original profile even if the editor
                        // switched profiles while the delete was in flight.
                        if !clearedDeviceOverride, pendingSubtitleEditorValues[identity] == nil {
                            heldDeviceClears.insert(identity)
                        }
                        if identity == subtitleIdentity(write.key), pendingSubtitleEditorValues[identity] == nil {
                            if !clearedDeviceOverride {
                                needsEffectiveRefresh = true
                            } else if resolvedSources[write.key] == .scope(.profileDevice) {
                                resolvedSources[write.key] = .scope(.profile)
                            } else if Self.profileWriteMayBeShadowed(by: resolvedSources[write.key]) {
                                needsEffectiveRefresh = true
                            } else {
                                resolvedSources[write.key] = .scope(.profile)
                            }
                        }
                    } catch is ProfileSettingsWriter.Superseded {
                        // A newer edit of this control replaced the value
                        // while it waited for a retry; that edit is queued
                        // and its own write reports.
                        failures.removeValue(forKey: identity)
                    } catch is ProfileSettingsWriter.HeldChange {
                        failures.removeValue(forKey: identity)
                        heldSubtitleEditorValues[identity] = write.editorValue
                    } catch {
                        if Self.isServerUpgradeRequired(error) {
                            serverUpgradeRequired = true
                            // Route absence is definitive, not an ambiguous
                            // response that might have applied. Stop this
                            // already-owned drain and discard edits queued
                            // while its request was suspended.
                            subtitleSaveRequested = false
                            pendingSubtitleEditorValues.removeAll()
                            pendingAlwaysOn = nil
                            inFlightSubtitleWrites.removeAll()
                            saveState = .serverUpgradeRequired
                            return
                        }
                        failures[identity] = error
                        let stillEditingWrittenProfile = identity == subtitleIdentity(write.key)
                        if SettingsAPIError.from(error).writeFailure == .release {
                            // The server answered and refused this value;
                            // sending it again gets the same answer. Release
                            // it: nothing is owed, and a control still showing
                            // it goes back to the server value.
                            if stillEditingWrittenProfile,
                               currentEditorValue(for: write.key) == write.editorValue,
                               let confirmed = serverValue(for: write.key) {
                                setEditorValue(confirmed, for: write.key)
                            }
                        } else if pendingSubtitleEditorValues[identity] == nil,
                           (!stillEditingWrittenProfile
                            || currentEditorValue(for: write.key) == write.editorValue) {
                            // The server may have applied this request even
                            // though its response was lost. Keep it as an
                            // explicit owed value, sent with the next edit or
                            // "Try Again", even when it matches the server
                            // value.
                            pendingSubtitleEditorValues[identity] = write.editorValue
                        }
                    }
                }

                // Taken only now: a mode chosen during the writes above cancels
                // it, and a language chosen then replaces its language.
                if let alwaysOn = pendingAlwaysOn {
                    pendingAlwaysOn = nil
                    let language = SubtitleWriteIdentity(
                        key: ProfileSettingKeys.subtitleLanguage, profileId: alwaysOn.profileId, owner: alwaysOn.owner
                    )
                    let mode = SubtitleWriteIdentity(
                        key: ProfileSettingKeys.subtitleMode, profileId: alwaysOn.profileId, owner: alwaysOn.owner
                    )
                    // What is still owed here is older than the pair. Sent
                    // after it, it would undo the pair, so it is owed again
                    // only when the pair fails and nothing newer was chosen.
                    let owed = [language, mode].compactMap { identity in
                        pendingSubtitleEditorValues.removeValue(forKey: identity).map { (identity, $0) }
                    }
                    sendingAlwaysOn = mode
                    defer { sendingAlwaysOn = nil }
                    var failure: Error?
                    do {
                        try await writer.writeAlwaysOnSubtitles(
                            language: alwaysOn.language, profileId: alwaysOn.profileId, requestIdentity: alwaysOn.owner
                        )
                    } catch {
                        failure = error
                        if mode == subtitleIdentity(mode.key) {
                            // Its answer may have been lost after it applied. Only
                            // the profile's own values say so, not an override's.
                            let read = await refreshSubtitleResolutionAfterWrite()
                            if read.isEmpty { unconfirmedAlwaysOn = mode }
                            func hasSaved(_ value: String, for key: SettingKey) -> Bool {
                                read[key]?.source == .scope(.profile) && read[key]?.value.stringValue == value
                            }
                            if hasSaved(alwaysOn.language, for: language.key),
                               hasSaved(SubtitleMode.always.rawValue, for: mode.key) {
                                failure = nil
                            }
                        }
                    }
                    if let failure {
                        failures[mode] = failure
                        failedAlwaysOn = mode
                        for (identity, value) in owed where pendingSubtitleEditorValues[identity] == nil {
                            pendingSubtitleEditorValues[identity] = value
                            if identity == subtitleIdentity(identity.key) { setEditorValue(value, for: identity.key) }
                        }
                    } else {
                        for identity in [language, mode] {
                            failures.removeValue(forKey: identity)
                        }
                        adoptAlwaysOn([(language, alwaysOn.language), (mode, SubtitleMode.always.rawValue)])
                    }
                }
            }

            if failures.isEmpty, needsEffectiveRefresh || hasUnconfirmedAlwaysOn {
                needsEffectiveRefresh = false
                await refreshSubtitleResolutionAfterWrite()
                // An edit made while the effective read was suspended queued
                // its value and returned because this drain still owns
                // serialization. Send it before releasing that ownership.
                if subtitleSaveRequested { continue }
            }
            break
        }

        let firstFailure = Self.subtitleKeys.lazy.compactMap { key in
            failures.first(where: { $0.key.key == key })?.value
        }.first
        if let failedAlwaysOn, let error = failures[failedAlwaysOn] {
            // Shown even with changes held: Try Again doesn't send the pair.
            saveState = Self.saveState(for: error)
        } else if hasHeldChanges {
            saveState = .held
        } else if let firstFailure {
            saveState = Self.saveState(for: firstFailure)
        } else {
            saveState = .saved
        }
    }

    /// Shows Always on and its language once the server has both, except where
    /// a newer edit is waiting, and queues the cleanup a profile write needs.
    @MainActor
    private func adoptAlwaysOn(_ pair: [(identity: SubtitleWriteIdentity, value: String)]) {
        for (identity, value) in pair {
            heldSubtitleEditorValues.removeValue(forKey: identity)
            heldDeviceClears.remove(identity)
            pendingDeviceClears.insert(identity)
            guard identity == subtitleIdentity(identity.key) else { continue }
            recordSavedValue(for: identity.key, value: value)
            noteEdit(for: identity.key)
            if !hasUnsettledEdit(for: identity.key) { setEditorValue(value, for: identity.key) }
            if identity.key == ProfileSettingKeys.subtitleLanguage {
                ProfilePrefsStore.shared.setPreferredSubtitleLanguage(value)
            }
        }
        subtitleSaveRequested = true
    }

    /// Whether `write` is still the value to retry: no newer value is queued
    /// for its key and profile, and the control still shows it when its
    /// profile is the one on screen.
    @MainActor
    private func isLatestSubtitleWrite(_ write: SubtitleWrite, identity: SubtitleWriteIdentity) -> Bool {
        guard pendingSubtitleEditorValues[identity] == nil else { return false }
        return boundProfileId != write.profileId || currentEditorValue(for: write.key) == write.editorValue
    }

    @MainActor
    private func takePendingSubtitleWrites() -> [SubtitleWrite] {
        var queued = pendingSubtitleEditorValues
        pendingSubtitleEditorValues.removeAll()

        // A held value is only sent again on request. Any other queued value
        // replaces the hold; that includes an edit queued while the final
        // attempt was still in flight, because the writer records that hold
        // only after the edit was queued.
        for (identity, value) in queued {
            if heldSubtitleEditorValues[identity] == value {
                queued.removeValue(forKey: identity)
            } else {
                heldSubtitleEditorValues.removeValue(forKey: identity)
            }
        }

        let keyOrder = Dictionary(
            uniqueKeysWithValues: Self.subtitleKeys.enumerated().map { ($1, $0) }
        )
        let ordered = queued.sorted { lhs, rhs in
            let lhsOrder = keyOrder[lhs.key.key] ?? Int.max
            let rhsOrder = keyOrder[rhs.key.key] ?? Int.max
            if lhsOrder != rhsOrder { return lhsOrder < rhsOrder }
            return (lhs.key.profileId ?? "") < (rhs.key.profileId ?? "")
        }
        let writes = ordered.compactMap { identity, editorValue -> SubtitleWrite? in
            if [ProfileSettingKeys.subtitleLanguage, ProfileSettingKeys.subtitleFallbackLanguage].contains(identity.key) {
                let language = Self.outboundLanguage(editorValue)
                return SubtitleWrite(
                    identity: identity,
                    value: ProfileSettingsWriter.languageValue(language),
                    editorValue: editorValue,
                    language: language
                )
            }
            if identity.key == ProfileSettingKeys.subtitleMode {
                return SubtitleWrite(
                    identity: identity,
                    value: .string(editorValue),
                    editorValue: editorValue,
                    language: nil
                )
            }
            if identity.key == ProfileSettingKeys.showForcedSubtitles {
                return SubtitleWrite(
                    identity: identity,
                    value: .bool(editorValue == "on"),
                    editorValue: editorValue,
                    language: nil
                )
            }
            return nil
        }
        inFlightSubtitleWrites.formUnion(writes.map(\.identity))
        return writes
    }

    @MainActor
    private func serverValue(for key: SettingKey) -> String? {
        serverValues.value(for: key)
    }

    @MainActor
    private func currentEditorValue(for key: SettingKey) -> String? {
        if key == ProfileSettingKeys.subtitleLanguage { return subtitleLanguage }
        if key == ProfileSettingKeys.subtitleFallbackLanguage { return subtitleFallbackLanguage }
        if key == ProfileSettingKeys.subtitleMode { return subtitleMode }
        if key == ProfileSettingKeys.showForcedSubtitles { return showForcedSubtitles }
        if key == ProfileSettingKeys.metadataLanguage { return preferredMetadataLanguage }
        return nil
    }

    private static func profileWriteMayBeShadowed(by source: SettingSource?) -> Bool {
        guard case .scope(let scope) = source else { return false }
        switch scope {
        case .profileClient, .profileDevice, .profileLibrary, .profileSeries, .other:
            return true
        case .account, .profile:
            return false
        }
    }

    /// Re-resolve after writing a profile row that was known to be shadowed by
    /// a narrower scope. A key edited or written during the read is left alone.
    /// Returns what the read answered for this profile, those keys included.
    @MainActor
    @discardableResult
    private func refreshSubtitleResolutionAfterWrite() async -> [SettingKey: EffectiveSettingValue] {
        let owner = boundOwner
        let profileId = boundProfileId
        let generations = editGenerations
        let settlesPair = hasUnconfirmedAlwaysOn
        do {
            let (preferences, byKey) = try await writer.load()
            guard boundOwner == owner, boundProfileId == profileId else { return [:] }

            adoptSubtitleFallbackOffer(preferences)
            apply(preferences, editedSince: generations)
            for key in Self.subtitleKeys where editGenerations[key] == generations[key] {
                resolvedSources[key] = byKey[key]?.source
            }
            hasEffectiveValues = true
            if settlesPair { unconfirmedAlwaysOn = nil }
            showHeldValues()
            adoptLanguageSuggestions(from: byKey)
            return byKey
        } catch {
            // Keep the captured values and retry effective resolution on the
            // next ordinary load.
            return [:]
        }
    }

    @MainActor
    private func drainMetadataWrites(startingWith write: MetadataWrite) async {
        pendingMetadataWrite = write

        isSavingMetadataLanguage = true
        defer { isSavingMetadataLanguage = false }

        while let next = pendingMetadataWrite {
            pendingMetadataWrite = nil
            inFlightMetadataWrite = next
            await writeMetadataLanguage(next)
            inFlightMetadataWrite = nil
        }
    }

    @MainActor
    private func writeMetadataLanguage(_ write: MetadataWrite) async {
        saveState = .saving
        do {
            try await writer.write(
                ProfileSettingKeys.metadataLanguage,
                value: ProfileSettingsWriter.languageValue(write.language),
                profileId: write.profileId,
                requestIdentity: write.owner,
                isLatest: { [weak self] in
                    guard let self else { return false }
                    return self.pendingMetadataWrite == nil
                        && self.isOwn(write)
                        && Self.outboundLanguage(self.preferredMetadataLanguage) == write.language
                }
            )
            ResponseCache.shared.invalidateAllItemMetadata()
            #if os(tvOS)
            ItemDetailCache.shared.clearAll()
            #endif
            // Section cards, library and collection grids carry localized
            // titles and descriptions too: drop their caches and have a
            // mounted Home re-read its rows, so no screen keeps the previous
            // language's text. Hero translations landed for that language
            // no longer apply either.
            PersonalStateSync.invalidateDerivedLists()
            CardDescriptionTranslation.shared.reset()
            // A newer edit landed while this was in flight; let its own pass
            // report, or this one would announce a value already superseded.
            guard Self.outboundLanguage(preferredMetadataLanguage) == write.language,
                  isOwn(write) else {
                if pendingMetadataWrite == nil { saveState = nil }
                return
            }
            recordSavedValue(
                for: ProfileSettingKeys.metadataLanguage,
                value: preferredMetadataLanguage
            )
            // A read already in flight may predate this row.
            noteEdit(for: ProfileSettingKeys.metadataLanguage)
            saveState = .saved
        } catch is ProfileSettingsWriter.Superseded {
            // The newer value queued in `pendingMetadataWrite` reports.
            if pendingMetadataWrite == nil { saveState = nil }
        } catch is ProfileSettingsWriter.HeldChange {
            // A newer choice queued during the last attempt replaces it.
            if let newer = pendingMetadataWrite, newer.profileId == write.profileId, newer.owner == write.owner { return }
            heldMetadataWrite = write
            if isOwn(write) {
                saveState = .held
            } else if pendingMetadataWrite == nil {
                saveState = nil
            }
        } catch {
            if Self.isServerUpgradeRequired(error) {
                serverUpgradeRequired = true
                pendingMetadataWrite = nil
                saveState = .serverUpgradeRequired
                return
            }
            guard Self.outboundLanguage(preferredMetadataLanguage) == write.language,
                  isOwn(write) else {
                if pendingMetadataWrite == nil { saveState = nil }
                return
            }
            if SettingsAPIError.from(error).writeFailure == .release {
                preferredMetadataLanguage = serverValues.metadataLanguage ?? PlaybackPrefSentinel.none
            }
            saveState = Self.saveState(for: error)
            if case .failed(let message) = saveState { metadataError = message }
        }
    }

    // MARK: - Helpers

    /// The `__none__` sentinel is the picker's spelling of "no preference";
    /// the contract's is null, which ``ProfileSettingsWriter/languageValue(_:)``
    /// produces from nil.
    private static func outboundLanguage(_ value: String) -> String? {
        value == PlaybackPrefSentinel.none ? nil : value
    }

    private static func isServerUpgradeRequired(_ error: Error) -> Bool {
        guard let settingsError = error as? SettingsAPIError else { return false }
        if case .serverUpgradeRequired = settingsError { return true }
        return false
    }

    private static func saveState(for error: Error) -> PrefSaveState {
        guard let settingsError = error as? SettingsAPIError else {
            return .failed(.verbatim((error as? LocalizedError)?.errorDescription ?? String(describing: error)))
        }
        switch settingsError {
        case .serverUpgradeRequired:
            return .serverUpgradeRequired
        case .profileRequired:
            return .failed(.settingsProfilePrefsChooseProfile)
        case .invalidValue(let message):
            return .failed(message.isEmpty ? .settingsProfilePrefsValueNotAllowed : .verbatim(message))
        case .unknownSetting, .scopeNotAllowed:
            return .failed(.settingsProfilePrefsUnsupported)
        case .ownerChanged:
            return .failed(.settingsProfilePrefsProfileChanged)
        case .server(let status, _, _) where settingsError.writeFailure == .release:
            return .failed(.settingsProfilePrefsServerRejected(String(status)))
        case .noValueAtScope, .server, .transport:
            return .failed(.settingsProfilePrefsUnreachable)
        }
    }
}
