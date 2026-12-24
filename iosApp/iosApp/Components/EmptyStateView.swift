import SwiftUI

/// Displays a placeholder when a list or grid has no content, backed by
/// SwiftUI's native `ContentUnavailableView`.
struct EmptyStateView<Action: View>: View {
    let icon: String
    let title: String
    var subtitle: String? = nil
    @ViewBuilder let action: () -> Action

    init(
        icon: String,
        title: String,
        subtitle: String? = nil,
        @ViewBuilder action: @escaping () -> Action
    ) {
        self.icon = icon
        self.title = title
        self.subtitle = subtitle
        self.action = action
    }

    init(icon: String, title: String, subtitle: String? = nil) where Action == EmptyView {
        self.init(icon: icon, title: title, subtitle: subtitle) { EmptyView() }
    }

    var body: some View {
        ContentUnavailableView {
            Label {
                Text(title)
                    .foregroundStyle(Color.siloOnSurface)
            } icon: {
                Image(systemName: icon)
                    .foregroundStyle(Color.siloOnSurface.opacity(0.35))
            }
        } description: {
            if let subtitle {
                Text(subtitle)
                    .foregroundStyle(Color.siloSecondaryText)
            }
        } actions: {
            action()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
