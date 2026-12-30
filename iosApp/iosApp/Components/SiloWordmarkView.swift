import SwiftUI

struct SiloWordmarkView: View {
    var width: CGFloat = 150

    var body: some View {
        Image("SiloWordmark")
            .resizable()
            .scaledToFit()
            .frame(width: width)
            .accessibilityLabel("Auger") // i18n-ignore: brand name
    }
}
