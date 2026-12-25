import Combine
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

    @ObservationIgnored private var subscriptions: [AnyCancellable] = []
    /// Counts the changes heard, so a search that began before one runs again.
    private var changes = 0

    /// Listens here and not in the view: on iPhone and iPad the shell keeps
    /// this model, and its cards, while Search is closed.
    init(api: SiloAPI = .shared) {
        self.api = api
        subscriptions = [
            RequestsEventBus.shared.recordChanges.sink { [weak self] in self?.apply($0.record, removed: $0.removed) },
            RequestsEventBus.shared.titleChanges.sink { [weak self] update in
                self?.changes += 1
                self?.results.applyTitleState(update)
            },
        ]
    }

    /// The search the cards came from.
    private var found: RequestSearchInput?
    /// The last search was answered or refused, so nothing resumes it.
    private var settled = false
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
            found = nil
            return
        }
        let input = RequestSearchInput(query: trimmed, granted: true, generation: access.generation)
        // Search opened again on a finished query. Its cards stay while the
        // server says what changed since, such as an approval on the web.
        if input != found {
            results = []
            found = nil
        }
        settled = false
        searchTask = Task {
            // A recheck can interrupt dispatch or discard a reply. Only resume
            // unfinished work, never a settled result or a refused query.
            defer {
                if !Task.isCancelled, input.generation == access.generation, !settled {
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
        do {
            var page: RequestMediaPage
            var heard: Int
            repeat {
                heard = changes
                page = try await api.requestsSearch(query: input.query)
            } while heard != changes && !Task.isCancelled
            guard !Task.isCancelled, RequestsFeatureStore.shared.generation == input.generation,
                  RequestsFeatureStore.shared.canSend else { return }
            settled = true
            found = input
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
                settled = true
                results = []
                found = nil
            }
        }
    }

    /// Flips ribbons in place after a create or cancel. A removal says nothing
    /// about the title's state, so the search runs again.
    private func apply(_ record: MediaRequest, removed: Bool) {
        changes += 1
        if !removed {
            results.applyRequestUpdate(record)
        } else if let found {
            onQueryChanged(found.query)
        }
    }
}
