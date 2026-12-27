#if os(tvOS)
import SwiftUI

/// Type and sizes the player's reader and the Catch Me Up panel share.
enum TVCompanionMetrics {
    static let body = Font.system(size: 26)
    /// 35 px lines at 26 px.
    static let bodyLineSpacing: CGFloat = 4
    static let label = Font.system(size: 22, weight: .medium)
    static let footnote = Font.system(size: 22)
    static let cornerRadius: CGFloat = 12
}

/// A row of a recap. The label reads `\.isFocused` for its own colors.
struct TVRecapRowStyle: ButtonStyle {
    var fill: Color = .clear

    func makeBody(configuration: Configuration) -> some View {
        TVRecapRowBody(configuration: configuration, fill: fill)
    }
}

private struct TVRecapRowBody: View {
    let configuration: ButtonStyleConfiguration
    let fill: Color
    @Environment(\.isFocused) private var isFocused

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: TVCompanionMetrics.cornerRadius, style: .continuous)
        configuration.label
            .foregroundStyle(isFocused ? Color.black : Color.white)
            .background(shape.fill(isFocused ? Color.white : fill))
            .contentShape(shape)
            .focusEffectDisabled()
            .animation(.easeOut(duration: SiloTheme.fastDuration), value: isFocused)
    }
}

/// A section pill: white with focus, a wash while its section shows.
struct TVCompanionPillStyle: ButtonStyle {
    var isSelected = false
    var height: CGFloat = 56

    func makeBody(configuration: Configuration) -> some View {
        TVCompanionPillBody(configuration: configuration, isSelected: isSelected, height: height)
    }
}

private struct TVCompanionPillBody: View {
    let configuration: ButtonStyleConfiguration
    let isSelected: Bool
    let height: CGFloat
    @Environment(\.isFocused) private var isFocused

    var body: some View {
        configuration.label
            .font(.system(size: 24, weight: .semibold))
            .lineLimit(1)
            .foregroundStyle(isFocused ? Color.black : .white.opacity(isSelected ? 1 : 0.78))
            .padding(.horizontal, 21)
            .frame(height: height)
            .background(Capsule().fill(isFocused ? Color.white : .white.opacity(isSelected ? 0.22 : 0.08)))
            .overlay(Capsule().stroke(.white.opacity(isFocused ? 0 : 0.18), lineWidth: 1))
            .contentShape(Capsule())
            .scaleEffect(configuration.isPressed ? 0.98 : 1)
            .focusEffectDisabled()
            .animation(.easeOut(duration: SiloTheme.fastDuration), value: isFocused)
    }
}

/// The subtitle line a sentence rests on, with a rule down its side.
struct TVCitedLine: View {
    let line: WatchRecapLine
    let caption: String?
    var isOnWhite = false

    @Environment(\.locale) private var locale

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let caption {
                Text(caption)
                    .font(.system(size: 20, weight: .medium))
                    .monospacedDigit()
                    .opacity(0.68)
            }
            Text(CompanionText.quote(line.text, locale))
                .font(.system(size: 24))
                .lineSpacing(3)
        }
        .foregroundStyle(isOnWhite ? Color.black : Color.white)
        .fixedSize(horizontal: false, vertical: true)
        .multilineTextAlignment(.leading)
        .padding(.leading, 18)
        .overlay(alignment: .leading) {
            Rectangle().fill((isOnWhite ? Color.black : Color.white).opacity(0.32)).frame(width: 3)
        }
    }
}

/// A recap's state in place of its text.
struct TVRecapNotice: View {
    let notice: RecapNotice
    var isDelayed = false
    var alignment: HorizontalAlignment = .center

    @State private var isShown = false

    var body: some View {
        VStack(alignment: alignment, spacing: 10) {
            if alignment == .center, let symbol = notice.symbol {
                Image(systemName: symbol)
                    .font(.system(size: 32, weight: .medium))
                    .padding(.bottom, 8)
                    .accessibilityHidden(true)
            }
            Text(notice.title)
                .font(.system(size: 26, weight: .semibold))
            if let help = notice.help {
                Text(help)
                    .font(TVCompanionMetrics.body)
                    .lineSpacing(TVCompanionMetrics.bodyLineSpacing)
                    .opacity(0.68)
                    .frame(maxWidth: 560, alignment: alignment == .center ? .center : .leading)
            }
        }
        .multilineTextAlignment(alignment == .center ? .center : .leading)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: alignment == .center ? .center : .leading)
        .opacity(isShown || !isDelayed ? 1 : 0)
        .accessibilityElement(children: .combine)
        .task(id: isDelayed) {
            isShown = !isDelayed
            guard isDelayed else { return }
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.2)) { isShown = true }
        }
    }
}

/// How a recap stands in the app's language. With a translation it is one
/// button that switches to the original and back, so focus stays on it.
struct TVTranslationRow: View {
    let recap: RecapModel
    let kind: RecapModel.Kind

    @Environment(\.locale) private var locale

    var body: some View {
        if let note = recap.translationNote(kind) {
            VStack(alignment: .leading, spacing: 8) {
                switch note {
                case .translating: Text(.watchCompanionTranslationTranslating).modifier(Note())
                case .failed: Text(.watchCompanionTranslationFailed).modifier(Note())
                case .translated, .original:
                    toggle(note)
                    if recap.originalFailed {
                        Text(.watchCompanionTranslationOriginalFailed).modifier(Note())
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 8)
        }
    }

    private func toggle(_ note: RecapModel.TranslationNote) -> some View {
        Button {
            recap.showOriginal(note != .original)
        } label: {
            HStack(spacing: 20) {
                if case .translated(let language) = note {
                    Text(.watchCompanionTranslationFrom(CompanionText.language(language, locale))).opacity(0.68)
                }
                Text(note == .original
                    ? LocalizedStringResource.watchCompanionTranslationShowTranslation : .watchCompanionTranslationShowOriginal)
                    .fontWeight(.semibold)
                Spacer(minLength: 0)
            }
            .font(TVCompanionMetrics.footnote)
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
        }
        .buttonStyle(TVRecapRowStyle())
        .accessibilityIdentifier("companion.original")
    }

    private struct Note: ViewModifier {
        func body(content: Content) -> some View {
            content.font(TVCompanionMetrics.footnote).foregroundStyle(.white.opacity(0.68)).padding(.horizontal, 16)
        }
    }
}
#endif
