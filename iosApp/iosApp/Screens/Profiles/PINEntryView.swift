import SwiftUI

/// Full-screen PIN prompt over the brand light: the person's avatar,
/// four dots, and a keypad laid out like the system passcode screen. A wrong
/// PIN keeps the prompt open, turns the dots red, and clears for another try.
struct PINEntryView: View {
    @Environment(\.locale) private var locale
    let profile: UserProfile
    let onComplete: (String) -> Void
    let onCancel: (() -> Void)?
    /// Set by the caller after the server rejects a PIN.
    var errorMessage: String?
    /// Bumped on each rejection so the dots shake and the entry clears.
    var errorCount: Int = 0
    var isVerifying: Bool = false
    /// Replace the profile's name and "Enter your PIN" on the screen that
    /// enters a PIN for a TV.
    var title: LocalizedStringResource?
    var prompt: LocalizedStringResource?
    /// Too many tries: the keypad waits.
    var isKeypadDisabled = false
    #if os(tvOS)
    /// Opens the profile with the token a phone's PIN earned, or answers
    /// false while a typed PIN is being checked. Nil: no code beside the keypad.
    var onPhoneApproval: ((String) -> Bool)?
    @State private var phonePIN = TVPhonePINModel()
    @Environment(\.scenePhase) private var scenePhase
    #endif

    @State private var pin: String = ""
    @FocusState private var focusedPadKey: String?
    #if os(macOS)
    @FocusState private var isMacKeySinkFocused: Bool
    #endif
    @Environment(\.dismiss) private var dismiss

    private let maxDigits = ProfilePIN.length

    init(
        profile: UserProfile,
        errorMessage: String? = nil,
        errorCount: Int = 0,
        isVerifying: Bool = false,
        onCancel: (() -> Void)? = nil,
        onComplete: @escaping (String) -> Void
    ) {
        self.profile = profile
        self.errorMessage = errorMessage
        self.errorCount = errorCount
        self.isVerifying = isVerifying
        self.onCancel = onCancel
        self.onComplete = onComplete
    }

    var body: some View {
        ZStack {
            MarqueeScrim(style: .ambient)
            Color.black.opacity(0.35).ignoresSafeArea()
            #if os(tvOS)
            tvOSBody
            #else
            // A small phone or a short iPad window can't fit the full layout
            // (about 690 points); the compact one keeps the keypad whole, and
            // scrolling is the last resort.
            ViewThatFits(in: .vertical) {
                phoneBody(compact: false)
                phoneBody(compact: true)
                ScrollView { phoneBody(compact: true) }
            }
                #if os(iOS)
                .marqueeDisplayCentered(maxContentWidth: 440, horizontalPadding: 24)
                .marqueeSwipeBack(isVerifying ? nil : cancel)
                #endif
            #endif
        }
        #if os(macOS)
        .focusable()
        .focusEffectDisabled()
        .focused($isMacKeySinkFocused)
        .task {
            await Task.yield()
            isMacKeySinkFocused = true
        }
        .onKeyPress(phases: .down) { press in
            if press.key == .escape {
                cancel()
                return .handled
            }
            if press.key == .delete {
                deleteDigit()
                return .handled
            }
            if press.characters.count == 1, let ch = press.characters.first, ch.isASCII, ch.isNumber {
                appendDigit(String(ch))
                return .handled
            }
            return .ignored
        }
        #endif
        .onChange(of: errorCount) { _, _ in
            pin = ""
            #if os(macOS)
            isMacKeySinkFocused = true
            #endif
        }
    }

    #if !os(tvOS)
    private func phoneBody(compact: Bool) -> some View {
        VStack(spacing: 0) {
            // On iPhone and iPad the host's toolbar has the Back button.
            #if os(macOS)
            HStack {
                MarqueeIconButton(systemImage: "chevron.backward", accessibilityLabel: AppLanguage.string(.commonBack), action: cancel)
                    .disabled(isVerifying)
                Spacer()
            }
            .padding(.horizontal, 24)
            .padding(.top, 6)
            #endif

            Spacer(minLength: compact ? 8 : 12)

            header(avatarSize: compact ? 64 : 88)
            pinDots(dotSize: 14, spacing: 16)
                .padding(.top, compact ? 14 : 22)
            statusLine
                .frame(minHeight: 22)
                .padding(.top, compact ? 10 : 14)

            numberPad(verticalSpacing: compact ? 10 : padVSpacing)
                .padding(.top, compact ? 18 : 28)

            Spacer(minLength: compact ? 8 : 12)

            if !compact {
                Text(.pinForgot)
                    .siloScaledFont(size: 13, relativeTo: .footnote)
                    .foregroundStyle(Color.siloOnSurface.opacity(0.4))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
                    .padding(.bottom, 16)
            }
        }
        .frame(maxWidth: 440)
    }
    #endif

    #if os(tvOS)
    private var tvOSBody: some View {
        HStack(spacing: 150) {
            keypadColumn
            if phonePIN.isOffered {
                TVPhonePINCodeView(link: phonePIN.link)
                    // After the keypad has made room.
                    .transition(.opacity.animation(.easeInOut(duration: 0.2).delay(0.25)))
            }
        }
        .animation(.easeInOut(duration: 0.25), value: phonePIN.isOffered)
        .onChange(of: focusedPadKey) { phonePIN.keyPressed() }
        .onChange(of: pin) { phonePIN.keyPressed() }
        .task(id: scenePhase == .background) {
            guard scenePhase != .background, let onPhoneApproval else { return }
            await phonePIN.run(profileId: profile.id, onApproved: onPhoneApproval)
        }
    }

    private var keypadColumn: some View {
        VStack(spacing: 0) {
            header(avatarSize: 160)
            pinDots(dotSize: 26, spacing: 28)
                .padding(.top, 34)
            statusLine
                .frame(minHeight: 34)
                .padding(.top, 18)
            numberPad(verticalSpacing: padVSpacing)
                .padding(.top, 30)
                .focusSection()
            // Not disabled while the PIN is checked: on TV a disabled control
            // loses focus. `cancel` waits for the answer by itself.
            Button(.commonCancel, action: cancel)
                .buttonStyle(.marquee(.plain, fullWidth: false, compact: true))
                .padding(.top, 30)
        }
        .onExitCommand(perform: handleExit)
        .task {
            // The profile grid is disabled in the same update that inserts
            // this overlay. Wait for it to relinquish focus, then hand the
            // single native keypad graph to its center key.
            await Task.yield()
            focusedPadKey = "5"
        }
    }
    #endif

    private func header(avatarSize: CGFloat) -> some View {
        VStack(spacing: 6) {
            ProfileAvatarView(
                avatar: profile.avatarEmoji,
                imageUrl: profile.avatarImageUrl,
                name: profile.name,
                size: avatarSize
            )
            .padding(.bottom, 8)

            Text(title ?? .verbatim(profile.name))
                .siloScaledFont(size: nameFont, weight: .bold, relativeTo: .title2)
                .foregroundStyle(Color.siloOnSurface)
                .multilineTextAlignment(.center)
                .lineLimit(title == nil ? 1 : 2)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(title ?? .pinAudio(profile.name))
    }

    @ViewBuilder
    private var statusLine: some View {
        if let errorMessage {
            Text(errorMessage)
                .siloScaledFont(size: statusFont, relativeTo: .subheadline)
                .foregroundStyle(Color.siloErrorInk)
                .multilineTextAlignment(.center)
                // The lockout message can wrap; the status line grows for it.
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 24)
                .transition(.opacity)
        } else if isVerifying {
            ProgressView()
        } else {
            Text(prompt ?? .pinPrompt)
                .siloScaledFont(size: statusFont, relativeTo: .subheadline)
                .foregroundStyle(Color.siloOnSurface.opacity(0.62))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, prompt == nil ? 0 : 24)
        }
    }

    private func pinDots(dotSize: CGFloat, spacing: CGFloat) -> some View {
        HStack(spacing: spacing) {
            ForEach(0..<maxDigits, id: \.self) { index in
                let filled = index < pin.count || (errorMessage != nil && pin.isEmpty)
                Circle()
                    .fill(filled ? dotColor : Color.clear)
                    .overlay(Circle().strokeBorder(dotColor.opacity(filled ? 1 : 0.7), lineWidth: dotSize * 0.11))
                    .frame(width: dotSize, height: dotSize)
            }
        }
        .modifier(MarqueeShake(trigger: errorCount))
        .accessibilityLabel(.pinProgressDigits(LocaleFormat.integer(pin.count), maxDigits))
    }

    private var dotColor: Color {
        errorMessage != nil && pin.isEmpty ? Color.siloErrorInk : Color.siloOnSurface
    }

    private func numberPad(verticalSpacing: CGFloat) -> some View {
        Grid(horizontalSpacing: padHSpacing, verticalSpacing: verticalSpacing) {
            ForEach(0..<3, id: \.self) { row in
                GridRow {
                    ForEach(1...3, id: \.self) { column in
                        let digit = row * 3 + column
                        NumberPadButton(
                            label: "\(digit)",
                            letters: Self.letters[digit],
                            focus: $focusedPadKey,
                            focusValue: "\(digit)"
                        ) {
                            appendDigit("\(digit)")
                        }
                    }
                }
            }
            GridRow {
                Color.clear.frame(width: NumberPadButton.size, height: NumberPadButton.size)
                NumberPadButton(label: "0", focus: $focusedPadKey, focusValue: "0") {
                    appendDigit("0")
                }
                NumberPadButton(
                    label: "delete.backward",
                    isSystemImage: true,
                    focus: $focusedPadKey,
                    focusValue: "delete"
                ) {
                    deleteDigit()
                }
            }
        }
        // On TV the keypad stays enabled: disabling it drops focus off the
        // key, and after a wrong PIN nothing would be focused. The keys
        // ignore presses while the PIN is checked.
        #if !os(tvOS)
        .disabled(isVerifying || isKeypadDisabled)
        .opacity(isKeypadDisabled ? 0.4 : 1)
        #endif
    }

    private static let letters: [Int: String] = [
        2: "ABC", 3: "DEF", 4: "GHI", 5: "JKL", 6: "MNO", 7: "PQRS", 8: "TUV", 9: "WXYZ",
    ]

    #if os(tvOS)
    private let nameFont: CGFloat = 38
    private let statusFont: CGFloat = 26
    private let padHSpacing: CGFloat = 24
    private let padVSpacing: CGFloat = 20
    #else
    private let nameFont: CGFloat = 22
    private let statusFont: CGFloat = 15
    private let padHSpacing: CGFloat = 26
    private let padVSpacing: CGFloat = 16
    #endif

    /// Leaving while the server checks the PIN would let the answer act on a
    /// prompt that's gone (open Home or Create Profile), so it waits.
    private func cancel() {
        guard !isVerifying else { return }
        if let onCancel {
            onCancel()
        } else {
            dismiss()
        }
    }

    private func handleExit() {
        if pin.isEmpty {
            cancel()
        } else {
            deleteDigit()
        }
    }

    private func appendDigit(_ digit: String) {
        guard pin.count < maxDigits, !isVerifying else { return }
        pin += digit

        if pin.count == maxDigits {
            onComplete(pin)
        }
    }

    private func deleteDigit() {
        guard !pin.isEmpty, !isVerifying else { return }
        pin.removeLast()
    }
}

// MARK: - Number Pad Button

private struct NumberPadButton: View {
    let label: String
    var letters: String? = nil
    var isSystemImage: Bool = false
    let focus: FocusState<String?>.Binding
    let focusValue: String
    let action: () -> Void
    static var size: CGFloat {
        #if os(tvOS)
        100
        #else
        76
        #endif
    }

    var body: some View {
        Button(action: action) {
            if isSystemImage {
                Image(systemName: label)
                    .font(.system(size: symbolSize, weight: .semibold))
            } else {
                VStack(spacing: 1) {
                    Text(label)
                        .font(.system(size: digitSize, weight: .regular))
                    if let letters {
                        Text(letters)
                            .font(.system(size: digitSize * 0.28, weight: .bold))
                            .kerning(1.5)
                            .opacity(0.62)
                    }
                }
            }
        }
        .buttonStyle(NumberPadButtonStyle(isFocused: isFocused))
        .focused(focus, equals: focusValue)
    }

    private var isFocused: Bool {
        focus.wrappedValue == focusValue
    }

    private var symbolSize: CGFloat {
        #if os(tvOS)
        34
        #else
        22
        #endif
    }

    private var digitSize: CGFloat {
        #if os(tvOS)
        44
        #else
        34
        #endif
    }
}

private struct NumberPadButtonStyle: ButtonStyle {
    let isFocused: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(isFocused ? Color.siloBackground : Color.siloOnSurface)
            .frame(width: NumberPadButton.size, height: NumberPadButton.size)
            .background(background)
            .overlay(border)
            .scaleEffect(isFocused ? 1.08 : 1.0)
            .opacity(configuration.isPressed ? 0.75 : 1.0)
            .marqueePressHaptic(configuration.isPressed, .impact(flexibility: .rigid, intensity: 0.7))
            #if os(tvOS)
            .focusEffectDisabled()
            #endif
            .animation(.easeOut(duration: SiloTheme.fastDuration), value: isFocused)
    }

    @ViewBuilder
    private var background: some View {
        Circle()
            .fill(isFocused ? Color.siloOnSurface : Color.white.opacity(0.13))
    }

    @ViewBuilder
    private var border: some View {
        Circle()
            .strokeBorder(isFocused ? Color.clear : Color.white.opacity(0.10), lineWidth: 1)
    }
}
