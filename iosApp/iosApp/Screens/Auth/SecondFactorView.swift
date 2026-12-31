#if !os(tvOS)
import SwiftUI

/// The code entry of a `SecondFactorStep` on iPhone, iPad and Mac: what to
/// enter, the field, the error and the buttons. `LoginView` and
/// `SecondFactorSheet` put a headline above it.
struct SecondFactorForm: View {
    let step: SecondFactorStep
    @State private var text = ""
    @State private var wrongCodes = 0
    @FocusState private var focused: SecondFactorMethod?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(step.method == .totp ? LocalizedStringResource.signInTwoStepTotpHint : .signInTwoStepRecoveryHint)
                .siloScaledFont(size: 15, relativeTo: .subheadline)
                .foregroundStyle(Color.siloOnSurface.opacity(0.62))
                .fixedSize(horizontal: false, vertical: true)
                .padding(.bottom, 14)

            MarqueeTextField(
                systemImage: step.method == .totp ? "lock.shield" : "key",
                placeholder: AppLanguage.string(step.method == .totp ? .signInTwoStepTotpLabel : .signInTwoStepRecoveryLabel),
                text: $text,
                focus: $focused,
                equals: step.method,
                content: step.method == .totp ? .oneTimeCode : nil,
                isError: step.error != nil,
                isDisabled: step.isChecking,
                submitLabel: .go,
                onSubmit: step.submit
            )
            // A new field per method, so the keyboard changes with it.
            .id(step.method)
            .modifier(MarqueeShake(trigger: wrongCodes))
            .accessibilityIdentifier("secondFactor.code")

            if let error = step.error {
                MarqueeErrorText(error.message)
                    .padding(.top, 10)
                    .padding(.leading, 4)
                    .accessibilityIdentifier("secondFactor.error")
            }

            Button(action: step.submit) {
                Text(step.isChecking ? LocalizedStringResource.signInTwoStepChecking : .signInTwoStepSubmit)
            }
            .buttonStyle(.marquee(.primary, isLoading: step.isChecking))
            .keyboardShortcut(.defaultAction)
            .disabled(step.isChecking)
            .padding(.top, 14)
            .accessibilityIdentifier("secondFactor.submit")

            if let alternative = step.alternative {
                Button(action: step.switchMethod) {
                    // Whole at large text sizes, where one line would cut it off.
                    Text(alternative == .totp ? LocalizedStringResource.signInTwoStepTotpUse : .signInTwoStepRecoveryUse)
                        .lineLimit(nil)
                        .multilineTextAlignment(.center)
                }
                .buttonStyle(.marqueePlain)
                .disabled(step.isChecking)
                .padding(.top, 6)
                .accessibilityIdentifier("secondFactor.switch")
            }
        }
        .onAppear { focused = step.method }
        .onChange(of: text) { _, entered in
            step.enter(entered)
            if text != step.code { text = step.code }
        }
        .onChange(of: step.code) { _, code in
            if text != code { text = code }
        }
        .onChange(of: step.method) { _, method in focused = method }
        .onChange(of: step.error) { _, error in
            guard let error else { return }
            wrongCodes += 1
            focused = step.method
            AccessibilityNotification.Announcement(error.message).post()
        }
        .animation(.easeInOut(duration: 0.2), value: step.error)
        .sensoryFeedback(.error, trigger: step.error) { _, error in error != nil }
    }
}

/// "Confirm it's you": the step before an action that needs a recent code.
struct SecondFactorSheet: View {
    let step: SecondFactorStep
    @State private var preferences = AppLanguagePreferences.shared

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                MarqueeHeadline(title: AppLanguage.string(.signInTwoStepFreshTitle))
                if let subject = step.subject {
                    Text(verbatim: subject)
                        .siloScaledFont(size: 15, weight: .semibold, relativeTo: .subheadline)
                        .foregroundStyle(Color.siloOnSurface)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 8)
                        .accessibilityIdentifier("secondFactor.subject")
                }
                Text(.signInTwoStepFreshDescription)
                    .siloScaledFont(size: MarqueeMetrics.leadFont, relativeTo: .callout)
                    .foregroundStyle(Color.siloOnSurface.opacity(0.62))
                    .lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 8)
                SecondFactorForm(step: step)
                    .padding(.top, 24)
                Button(.commonCancel, role: .cancel) { step.leave() }
                    .buttonStyle(.marqueePlain)
                    .keyboardShortcut(.cancelAction)
                    .padding(.top, 6)
                    .accessibilityIdentifier("secondFactor.cancel")
            }
            .padding(24)
        }
        .scrollBounceBehavior(.basedOnSize)
        .background(Color.siloBackground)
        // Shown outside the app's view tree, which carries the language.
        .environment(\.locale, preferences.locale)
        .environment(\.layoutDirection, preferences.isRightToLeft ? .rightToLeft : .leftToRight)
        #if os(macOS)
        .frame(width: 440)
        .frame(minHeight: 420)
        #endif
    }
}

/// "Nothing was changed": a neutral note where the person came from.
struct SecondFactorNote: View {
    let text: String

    var body: some View {
        Label(text, systemImage: "info.circle")
            .font(.siloCaption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("secondFactor.canceled")
            .onAppear { AccessibilityNotification.Announcement(text).post() }
    }
}
#endif
