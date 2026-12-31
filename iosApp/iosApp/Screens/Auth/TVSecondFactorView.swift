#if os(tvOS)
import SwiftUI
import UIKit

/// The code step on Apple TV, after the password of an account with two-step
/// sign-in. The system keyboard shows digits for an authenticator code, and a
/// nearby iPhone can type it. Menu goes back to the password.
struct TVSecondFactorView: View {
    let step: SecondFactorStep
    @State private var text = ""
    @State private var wrongCodes = 0
    @State private var focusAfterKeyboard: Field?
    @FocusState private var focused: Field?

    private enum Field: Hashable { case code, submit, alternative, back }

    var body: some View {
        MarqueeTVScreen {
            TVSecondFactorHeadline()
            MarqueeTVBody(AppLanguage.string(step.method == .totp ? .signInTwoStepTotpHint : .signInTwoStepRecoveryHint))
                .padding(.top, 22)

            MarqueeTVField(
                systemImage: step.method == .totp ? "lock.shield" : "key",
                placeholder: AppLanguage.string(step.method == .totp ? .signInTwoStepTotpLabel : .signInTwoStepRecoveryLabel),
                text: $text,
                focus: $focused,
                equals: .code,
                content: step.method == .totp ? .oneTimeCode : nil,
                isError: step.error != nil
            )
            // A new field per method, so the keyboard changes with it.
            .id(step.method)
            .submitLabel(.done)
            .onSubmit { focusAfterKeyboard = .submit }
            .frame(width: 760)
            .padding(.top, 40)
            .modifier(MarqueeShake(trigger: wrongCodes))
            .focusSection()

            if let error = step.error {
                MarqueeErrorText(error.message)
                    .frame(width: 760, alignment: .leading)
                    .padding(.top, 16)
                    .transition(.opacity)
            }

            // One row when it fits, else one button per line, as on the code
            // screen: the labels never truncate.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 22) { actions }
                VStack(alignment: .leading, spacing: 22) { actions }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 40)
            .focusSection()
            .defaultFocus($focused, .submit, priority: .userInitiated)
        } card: {
            TVTypeOnPhoneCard()
        }
        .defaultFocus($focused, .code, priority: .userInitiated)
        .marqueeTVSeedFocus($focused, .code)
        .marqueeTVFocusAfterKeyboard($focused, pending: $focusAfterKeyboard)
        .onExitCommand { step.leave() }
        .onChange(of: text) { _, entered in
            step.enter(entered)
            if text != step.code { text = step.code }
        }
        .onChange(of: step.code) { _, code in
            if text != code { text = code }
        }
        .onChange(of: step.error) { _, error in
            guard let error else { return }
            wrongCodes += 1
            focused = .code
            AccessibilityNotification.Announcement(error.message).post()
        }
        .animation(.easeInOut(duration: 0.2), value: step.error)
    }

    /// Never disabled while a code is checked: on TV a disabled button loses
    /// focus. The step ignores a second press.
    @ViewBuilder
    private var actions: some View {
        Button(action: step.submit) {
            Text(step.isChecking ? LocalizedStringResource.signInTwoStepChecking : .signInTwoStepSubmit)
        }
        .buttonStyle(.marquee(.primary, fullWidth: false, isLoading: step.isChecking))
        .focused($focused, equals: .submit)

        if let alternative = step.alternative {
            Button(alternative == .totp ? LocalizedStringResource.signInTwoStepTotpUse : .signInTwoStepRecoveryUse) {
                step.switchMethod()
                focused = .code
            }
            .buttonStyle(.marquee(.glass, fullWidth: false))
            .focused($focused, equals: .alternative)
        }

        Button(.signInTwoStepBack) { step.leave() }
            .buttonStyle(.marquee(.plain, fullWidth: false))
            .focused($focused, equals: .back)
    }
}

/// Signed in with a recovery code: says once that it is used up.
struct TVRecoveryCodeUsedView: View {
    let onContinue: () -> Void
    @FocusState private var focused: Bool?

    var body: some View {
        MarqueeTVScreen {
            TVSecondFactorHeadline()
            MarqueeTVBody(AppLanguage.string(.signInTwoStepRecoveryUsed))
                .padding(.top, 22)
            Button(.signInTwoStepSubmit, action: onContinue)
                .buttonStyle(.marquee(.primary, fullWidth: false))
                .focused($focused, equals: true)
                .padding(.top, 40)
        } card: {
            MarqueeTVCard { MarqueeTVCardSymbol(systemImage: "key") }
        }
        .defaultFocus($focused, true, priority: .userInitiated)
        .marqueeTVSeedFocus($focused, true)
        .onExitCommand(perform: onContinue)
    }
}

private struct TVSecondFactorHeadline: View {
    var body: some View {
        Text(.signInTwoStepTitle)
            .font(.system(size: MarqueeMetrics.heroFont, weight: .heavy))
            .kerning(-2)
            .foregroundStyle(Color.siloOnSurface)
            .lineLimit(3)
            .minimumScaleFactor(0.6)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityAddTraits(.isHeader)
    }
}
#endif
