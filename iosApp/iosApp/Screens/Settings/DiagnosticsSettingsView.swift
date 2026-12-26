#if os(iOS)
import SwiftUI

/// Legacy entry point kept for source compatibility; delegates to the unified
/// Support & About screen where Diagnostics now lives.
struct DiagnosticsSettingsView: View {
    @Bindable var model: DiagnosticsViewModel
    let profile: UserProfile?

    var body: some View {
        SupportAndAboutSettingsView(diagnosticsModel: model, profile: profile)
    }
}
#endif
