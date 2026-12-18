#if os(tvOS)
import SwiftUI

/// Legacy wrapper kept for source compatibility; tvOS diagnostics now live
/// inside the unified Support & About category (`TVSupportAboutSettingsPane`).
struct TVDiagnosticsSettingsPane: View {
    @Bindable var model: DiagnosticsViewModel
    let detailFocus: FocusState<TVSettingsDetailFocus?>.Binding

    var body: some View {
        TVSupportAboutSettingsPane(
            diagnosticsModel: model,
            detailFocus: detailFocus,
            presentPrivacyPolicy: {},
            presentAcknowledgements: {},
            presentSourceCode: {}
        )
    }
}
#endif
