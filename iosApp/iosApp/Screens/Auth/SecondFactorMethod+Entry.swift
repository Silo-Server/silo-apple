import SwiftUI

/// How the code step of each platform asks for a method.
extension SecondFactorMethod {
    var hint: LocalizedStringResource {
        self == .totp ? .signInTwoStepTotpHint : .signInTwoStepRecoveryHint
    }

    var fieldLabel: LocalizedStringResource {
        self == .totp ? .signInTwoStepTotpLabel : .signInTwoStepRecoveryLabel
    }

    /// The button that switches to this method.
    var switchLabel: LocalizedStringResource {
        self == .totp ? .signInTwoStepTotpUse : .signInTwoStepRecoveryUse
    }

    var symbol: String { self == .totp ? "lock.shield" : "key" }

    var fieldContent: MarqueeFieldContent? { self == .totp ? .oneTimeCode : nil }
}
