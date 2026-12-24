import SwiftUI

/// App settings screen.
///
/// iOS: a searchable, inset-grouped overview in the system Settings idiom.
/// macOS: uses the native SwiftUI `Settings` scene (`MacSettingsSceneView`).
/// tvOS: delegates to ``TVSettingsView``, tuned for the 10-foot experience.
struct SettingsView: View {
    #if os(tvOS)
    var body: some View {
        TVSettingsView()
    }
    #elseif os(macOS)
    var body: some View {
        MacSettingsSceneView()
    }
    #else
    @State private var viewModel = SettingsViewModel()
    @State private var uiCustomization = UICustomizationPreferences.shared
    @State private var diagnosticsModel = DiagnosticsViewModel()
    @Environment(\.locale) private var locale

    var body: some View {
        let _ = locale
        IOSSettingsOverview(
            viewModel: viewModel,
            diagnosticsModel: diagnosticsModel,
            uiCustomization: uiCustomization
        )
        .task { await viewModel.loadNotInterestedOffer() }
        .task {
            await viewModel.loadSettings()
            await diagnosticsModel.load(profile: viewModel.activeProfile)
        }
    }
    #endif
}

#if os(iOS)
struct SettingsRowChevron: View {
    var body: some View {
        Image(systemName: "chevron.forward")
            .font(.footnote.weight(.semibold))
            .foregroundStyle(Color.siloSecondaryText.opacity(0.6))
            .accessibilityHidden(true)
    }
}
#endif
