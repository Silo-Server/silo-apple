import SwiftUI

struct SearchMediaTypeMenu: View {
    @Binding var selectedMediaType: SearchMediaType
    var availableTypes: [SearchMediaType] = SearchMediaType.allCases

    var body: some View {
        Menu {
            ForEach(availableTypes) { mediaType in
                Button {
                    selectedMediaType = mediaType
                } label: {
                    if selectedMediaType == mediaType {
                        Label(mediaType.title, systemImage: "checkmark")
                    } else {
                        Text(mediaType.title)
                    }
                }
                .accessibilityAddTraits(selectedMediaType == mediaType ? .isSelected : [])
            }
        } label: {
            HStack(spacing: 6) {
                Text(selectedMediaType.title)
                    .font(.siloBody)
                    .lineLimit(1)

                Image(systemName: "chevron.down")
                    .font(.caption)
                    .bold()
                    .imageScale(.small)
            }
            .foregroundStyle(Color.siloOnSurface)
            .padding(.horizontal, 14)
            .frame(minHeight: 44)
            .background(
                Capsule().fill(Color.siloChromeRestingFill)
            )
            .overlay(
                Capsule().strokeBorder(Color.siloChromeRestingBorder, lineWidth: 1)
            )
            .contentShape(Capsule())
        }
        .menuOrder(.fixed)
        .accessibilityLabel(Text(.searchMediaType))
        .accessibilityValue(Text(selectedMediaType.title))
    }
}

#if os(iOS)
/// The media-type filters side by side, one tap each, for the iPhone Duo,
/// whose screens have room for every filter. Scrolls sideways at large text
/// sizes rather than wrapping.
struct SearchMediaTypeChips: View {
    @Binding var selectedMediaType: SearchMediaType
    var availableTypes: [SearchMediaType] = SearchMediaType.allCases

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(availableTypes) { mediaType in
                    chip(mediaType)
                }
            }
        }
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(.searchMediaType))
    }

    private func chip(_ mediaType: SearchMediaType) -> some View {
        let isSelected = selectedMediaType == mediaType
        return Button {
            selectedMediaType = mediaType
        } label: {
            Text(mediaType.title)
                .font(.siloBody.weight(isSelected ? .semibold : .regular))
                .lineLimit(1)
                .foregroundStyle(isSelected ? Color.black : Color.siloOnSurface)
                .padding(.horizontal, 16)
                .frame(minHeight: 40)
                .background(
                    Capsule().fill(isSelected ? Color.white : Color.siloChromeRestingFill)
                )
                .overlay(
                    Capsule().strokeBorder(isSelected ? Color.clear : Color.siloChromeRestingBorder, lineWidth: 1)
                )
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}
#endif
