import SwiftUI

extension View {
    /// The font of a root page's title (Home, a library, For You, Calendar).
    func rootPageTitleFont(_ font: Font = .siloTitle) -> some View {
        self.font(font)
    }
}
