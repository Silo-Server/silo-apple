import Foundation

struct RequestSearchInput: Equatable {
    let query: String
    let granted: Bool
    let generation: Int
}

/// Backs the "Available to request" section embedded in the library
/// `SearchView`. Driven by the same query string the catalog search owns
/// (one text field, one debounce feel, two independent result sets and
/// failure domains — a requests-API error just hides this supplementary
/// section without touching the primary search).
@Observable
@MainActor
final class RequestSearchSectionViewModel {
    private(set) var results: [RequestMediaResult] = []

    private var searchTask: Task<Void, Never>?
    private let api: SiloAPI

    /// Cap the inline strip — it supplements library results, it doesn't
    /// replace the hub's full search.
    private let maxResults = 12

    init(api: SiloAPI = .shared) {
        self.api = api
    }

    private var settled: RequestSearchInput?
    private(set) var waitingForGrant = false

    func cancelPendingSearch() {
        searchTask?.cancel()
        searchTask = nil
        waitingForGrant = false
    }

    func onQueryChanged(_ query: String) {
        cancelPendingSearch()
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        let access = RequestsFeatureStore.shared
        guard access.isEnabled, trimmed.count > 1 else {
            results = []
            settled = nil
            return
        }
        let input = RequestSearchInput(query: trimmed, granted: true, generation: access.generation)
        guard input != settled else { return }
        settled = nil
        results = []
        searchTask = Task {
            // A recheck can interrupt dispatch or discard a reply. Only resume
            // unfinished work, never a settled result or a refused query.
            defer {
                if !Task.isCancelled, input.generation == access.generation, settled == nil {
                    waitingForGrant = access.needsCheck
                }
            }
            // Same 300ms debounce as `SearchViewModel` for a single feel.
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled, input.generation == access.generation else { return }
            if access.needsCheck { await access.ensureAccess() }
            guard !Task.isCancelled, input.generation == access.generation, access.canSend else { return }
            await performSearch(input)
        }
    }

    private func performSearch(_ input: RequestSearchInput) async {
        let startedAt = ContinuousClock.now
        do {
            let page = try await api.requestsSearch(query: input.query)
            guard !Task.isCancelled, RequestsFeatureStore.shared.generation == input.generation,
                  RequestsFeatureStore.shared.canSend else { return }
            settled = input
            // Only titles the library can't already answer — in-library
            // matches are what the catalog grid above is for.
            var cards = Array(page.results.lazy
                .filter { $0.availability != .available && $0.mediaType != .unknown }
                .prefix(maxResults))
            RequestsEventBus.shared.reconcile(&cards, readStartedAt: startedAt)
            results = cards
        } catch {
            guard !Task.isCancelled else { return }
            // A refusal triggers a status recheck. Replaying this same
            // query on every affirmative recheck would loop indefinitely.
            if RequestsFeatureStore.shouldReprobe(after: error) { settled = input }
            results = []
        }
    }

    /// Bus consumer: flip ribbons in place after a create elsewhere.
    func applyRequestUpdate(_ update: RequestRecordUpdate) {
        results.applyRequestUpdate(update)
    }

    func applyTitleState(_ update: RequestTitleStateUpdate) {
        results.applyTitleState(update)
    }

    func withholdTitleState(_ key: RequestDetailCache.Key) {
        results.withholdTitleState(key)
    }
}
