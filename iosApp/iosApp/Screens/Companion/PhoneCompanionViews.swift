#if os(iOS)
import SwiftUI

/// A recap's state in place of its text.
struct PhoneRecapNotice: View {
    let notice: RecapNotice
    /// The first read usually answers at once, so its notice waits a moment.
    var isDelayed = false
    var alignment: HorizontalAlignment = .center
    var onRetry: () -> Void = {}

    @State private var isShown = false

    var body: some View {
        VStack(alignment: alignment, spacing: 8) {
            if let symbol = notice.symbol, alignment == .center {
                Image(systemName: symbol)
                    .font(.title3)
                    .accessibilityHidden(true)
                    .padding(.bottom, 2)
            }
            Text(notice.title)
                .font(.subheadline.weight(.semibold))
            if let help = notice.help {
                Text(help)
                    .font(.footnote)
                    .foregroundStyle(.white.opacity(0.62))
            }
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
        .opacity(isShown || !isDelayed ? 1 : 0)
        .task(id: isDelayed) {
            isShown = !isDelayed
            guard isDelayed else { return }
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.2)) { isShown = true }
        }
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
                    Text(.watchCompanionTranslationTranslating)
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
