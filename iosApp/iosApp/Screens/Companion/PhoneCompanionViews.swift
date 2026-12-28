#if os(iOS)
import SwiftUI

/// Why a recap has no text to read.
struct PhoneRecapNotice: View {
    let notice: RecapNotice
    var alignment: HorizontalAlignment = .center
    var onRetry: () -> Void = {}

    var body: some View {
        VStack(alignment: alignment, spacing: 8) {
            Text(notice.title)
                .font(.subheadline.weight(.semibold))
            if notice.canRetry {
                Button(.shellErrorViewTryAgain, action: onRetry)
                    .buttonStyle(PhoneCompanionPillStyle())
                    .padding(.top, 4)
            }
        }
        .foregroundStyle(.white)
        .multilineTextAlignment(alignment == .center ? .center : .leading)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: alignment == .center ? .center : .leading)
    }
}

struct PhoneCompanionPillStyle: ButtonStyle {
    var isProminent = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(isProminent ? .black : .white)
            .padding(.horizontal, 16)
            .frame(minHeight: 36)
            .background(Capsule().fill(isProminent ? .white : .white.opacity(0.14)))
            .opacity(configuration.isPressed ? 0.75 : 1)
            // The pill is short; its touch target isn't.
            .padding(.vertical, 4)
            .contentShape(Rectangle())
    }
}

/// The subtitle line a sentence rests on.
struct PhoneCitedLine: View {
    let line: WatchRecapLine
    let caption: String?
    var onJump: (() -> Void)?

    @Environment(\.locale) private var locale

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let caption {
                Text(caption)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.white.opacity(0.6))
                    .monospacedDigit()
            }
            Text(CompanionText.quote(line.text, locale))
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.92))
            if let onJump {
                Button(action: onJump) {
                    Label(.watchCompanionSoFarJump(CompanionText.time(line.startSeconds, locale)), systemImage: "play.fill")
                        .monospacedDigit()
                }
                .buttonStyle(PhoneCompanionPillStyle(isProminent: true))
                .padding(.top, 4)
                .accessibilityIdentifier("companion.jump")
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.leading, 10)
        .overlay(alignment: .leading) {
            Rectangle().fill(.white.opacity(0.3)).frame(width: 2)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// How a recap stands in the app's language, with the way back to the original.
struct PhoneTranslationRow: View {
    let recap: RecapModel
    let kind: RecapModel.Kind

    @Environment(\.locale) private var locale

    var body: some View {
        if let note = recap.translationNote(kind) {
            VStack(alignment: .leading, spacing: 2) {
                switch note {
                case .translating:
                    Text(.watchCompanionTranslationTranslating).waitSweep()
                case .failed:
                    Text(.watchCompanionTranslationFailed)
                case .translated(let language):
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 12) { translated(from: language) }
                        VStack(alignment: .leading, spacing: 0) { translated(from: language) }
                    }
                    if recap.originalFailed {
                        Text(.watchCompanionTranslationOriginalFailed)
                    }
                case .original:
                    toggle(.watchCompanionTranslationShowTranslation, original: false)
                }
            }
            .font(.footnote)
            .foregroundStyle(.white.opacity(0.62))
            .frame(maxWidth: .infinity, alignment: .leading)
            .arrives(5)
        }
    }

    @ViewBuilder
    private func translated(from language: String) -> some View {
        Text(.watchCompanionTranslationFrom(CompanionText.language(language, locale)))
        toggle(.watchCompanionTranslationShowOriginal, original: true)
    }

    private func toggle(_ title: LocalizedStringResource, original: Bool) -> some View {
        Button(title) { recap.showOriginal(original) }
            .buttonStyle(.plain)
            .font(.footnote.weight(.semibold))
            .foregroundStyle(.white)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
    }
}
#endif
