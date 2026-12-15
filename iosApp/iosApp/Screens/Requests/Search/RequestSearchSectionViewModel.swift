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

    func cancelPendingSearch() {
        searchTask?.cancel()
        searchTask = nil
    }

    func onQueryChanged(_ query: String) {
        cancelPendingSearch()
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        guard RequestsFeatureStore.shared.isEnabled, trimmed.count > 1 else {
            results = []
            settled = nil
            return
        }
        let access = RequestsFeatureStore.shared
        let generation = access.generation
        let input = RequestSearchInput(query: trimmed, granted: true, generation: generation)
        guard input != settled else { return }
        settled = nil
        results = []
        searchTask = Task {
            // Same 300ms debounce as `SearchViewModel` for a single feel.
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled, generation == access.generation else { return }
            if access.needsCheck { await access.ensureAccess() }
            guard !Task.isCancelled, generation == access.generation, access.canSend else { return }
            await performSearch(trimmed, generation: generation)
        }
    }

    private func performSearch(_ trimmed: String, generation: Int) async {
        do {
            let page = try await api.requestsSearch(query: trimmed)
            guard !Task.isCancelled, RequestsFeatureStore.shared.generation == generation,
                  RequestsFeatureStore.shared.canSend else { return }
            settled = RequestSearchInput(query: trimmed, granted: true, generation: generation)
            // Only titles the library can't already answer — in-library
            // matches are what the catalog grid above is for.
            results = Array(page.results.lazy
                .filter { $0.availability != .available && $0.mediaType != .unknown }
                .prefix(maxResults))
        } catch {
            guard !Task.isCancelled else { return }
            // A refusal triggers a status recheck. Replaying this same
            // query on every affirmative recheck would loop indefinitely.
            if RequestsFeatureStore.shouldReprobe(after: error) {
                settled = RequestSearchInput(query: trimmed, granted: true, generation: generation)
            }
            results = []
        }
    }

    /// Bus consumer: flip ribbons in place after a create elsewhere.
    func applyRequestUpdate(_ record: MediaRequest) {
        results.applyRequestUpdate(record)
    }

    func applyTitleState(_ update: RequestTitleStateUpdate) {
        results.applyTitleState(update)
    }
}
