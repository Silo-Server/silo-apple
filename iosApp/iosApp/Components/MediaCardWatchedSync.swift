import Foundation

/// Catalog cards have no page-specific watched coordinator. The server
/// resolves movie/series targets; invalidate every derived list that can
/// depend on watched membership before the next visit.
@MainActor
enum MediaCardWatchedSync {
    /// Dispatches once through `PersonalStateSync` under the owner current at
    /// the tap. Caches are invalidated only for an applied change.
    static func setWatched(_ target: FinishedTarget, played: Bool, seriesId: String? = nil) async -> PersonalStateOutcome {
        let outcome = await PersonalStateSync.outcome {
            try await PersonalStateSync.set(
                .watched, contentId: target.contentId, to: played, bookLibraryId: target.bookLibraryId
            )
        }
        if outcome == .applied {
            PersonalStateSync.invalidateItemState(contentId: target.contentId, seriesId: seriesId)
        }
        return outcome
    }
}
