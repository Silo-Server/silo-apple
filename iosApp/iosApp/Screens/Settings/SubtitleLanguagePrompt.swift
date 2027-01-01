#if !os(tvOS)
import SwiftUI

extension View {
    /// The subtitle language list, opened when Always on is chosen while no
    /// language applies. Closing it without a choice changes nothing.
    func subtitleLanguagePrompt(
        isPresented: Binding<Bool>,
        languages: [PlaybackLanguageOption],
        onChoose: @escaping (String) -> Void
    ) -> some View {
        sheet(isPresented: isPresented) {
            NavigationStack {
                TheatreGlassChoiceList(
                    title: .settingsSubtitlesChooseLanguageTitle,
                    options: languages.map { SettingsChoice(id: $0.code, label: .verbatim($0.label)) },
                    selection: Binding(get: { "" }, set: onChoose)
                )
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(.commonCancel) { isPresented.wrappedValue = false }
                    }
                }
            }
            .preferredColorScheme(.dark)
            #if os(macOS)
            .frame(width: 440, height: 560)
            #endif
        }
    }
}
#endif
