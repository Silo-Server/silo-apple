import SwiftUI

/// A book the apps can't open, reached through a link: none of its editions
/// is an audiobook the profile may play. Lists leave such books out.
struct BookWithoutAudiobookView: View {
    let title: String

    @Environment(\.locale) private var locale

    var body: some View {
        EmptyStateView(
            icon: LibraryIcon.books,
            title: AppLanguage.string(.detailBookNoAudiobookTitle, locale: locale),
            subtitle: AppLanguage.string(.detailBookNoAudiobookBody(title), locale: locale)
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        #if os(tvOS)
        // Something must hold focus, or Back would leave the app.
        .focusable()
        #endif
    }
}
