#if os(tvOS)
import SwiftUI

/// Right-edge A–Z jump rail for tvOS. Holding the remote's direction pad
/// through 100k items is not a real navigation strategy — this rail lets the
/// user jump directly to a title prefix.
///
/// The server supports `name_prefix` as a LIKE-pattern match on `sort_title`
/// (see `Silo/internal/catalog/browse.go`). "#" jumps to titles whose
/// sort-title begins with a non-alpha character (numeric titles, punctuation).
/// On a server with a letter index, the rail shows the letters with titles.
/// Older servers keep the full alphabet.
struct TVAlphabetRail: View {
    /// Currently-selected prefix, or nil when no filter is applied.
    let selected: String?
    let availableLetters: [String]?
    let onSelect: (String?) -> Void

    /// Tracks which letter (if any) currently has focus. `nil` means
    /// focus is outside the rail — in that state the rail collapses to
    /// a slim edge peek so the grid can breathe. Focus moving into any
    /// letter flips this non-nil and the rail expands.
    @FocusState private var focusedLetter: String?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var isExpanded: Bool { focusedLetter != nil }

    private static let fallbackLetters: [String] = {
        var result: [String] = [TVAlphabetRail.allEntry, "#"]
        result.append(contentsOf: (UnicodeScalar("A").value...UnicodeScalar("Z").value)
            .compactMap { UnicodeScalar($0).map { String($0) } })
        return result
    }()

    var body: some View {
        // `GeometryReader` hands the ScrollView's full height down to
        // the inner VStack, which forces `minHeight` to the container
        // size so the `alignment: .center` actually has room to push
        // the letters to the vertical middle. When expanded the
        // letters overflow this minimum and the ScrollView takes over
        // naturally; when collapsed everything fits and centers cleanly.
        GeometryReader { proxy in
            ScrollView(showsIndicators: false) {
                VStack(spacing: 4) {
                    ForEach(letters, id: \.self) { letter in
                        LetterButton(
                            letter: letter,
                            isSelected: isSelected(letter),
                            isExpanded: isExpanded,
                            action: {
                                onSelect(Self.prefix(for: letter))
                            }
                        )
                        .focused($focusedLetter, equals: letter)
                    }
                }
                .frame(
                    minWidth: 0,
                    maxWidth: .infinity,
                    minHeight: proxy.size.height,
                    alignment: .center
                )
            }
        }
        .frame(width: isExpanded ? 96 : 18)
        .frame(maxHeight: .infinity)
        // Reduce Motion snaps the collapse/expand instead of sliding the
        // rail width (§4.2 acceptance: no drift animations).
        .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: isExpanded)
        .focusSection()
    }

    private var letters: [String] {
        guard let availableLetters else { return Self.fallbackLetters }
        let available = Set(availableLetters)
        // Keep a selected prefix and the current focus target mounted across
        // a refresh so the next native move still has a starting point.
        // Skip `#` from `catalogLetters`: the letter index buckets digits and
        // non-Latin titles under `#`, whereas `name_prefix` matches literal
        // prefixes, so advertising `#` would land on an empty grid.
        return Self.fallbackLetters.filter {
            $0 == Self.allEntry
                || $0 == selected
                || $0 == focusedLetter
                || ($0 != "#" && available.contains($0))
        }
    }

    private func isSelected(_ letter: String) -> Bool {
        selected == Self.prefix(for: letter)
    }

    /// "All" clears the prefix; every other entry, "#" included, is one.
    private static func prefix(for letter: String) -> String? {
        letter == allEntry ? nil : letter
    }

    /// Identity of the rail's first entry, which clears the prefix. Shown as
    /// `catalog.letters.all`; never sent to the server.
    fileprivate static let allEntry = "All" // i18n-ignore: rail entry identity, label comes from the catalog
}

private struct LetterButton: View {
    let letter: String
    let isSelected: Bool
    let isExpanded: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            label
                // Monospaced per §6.4 ("mono 15"): SF Mono at the spec size
                // when expanded, a slim mono peek when collapsed. Mono keeps
                // every letter the same advance width so the column reads as
                // an even rail rather than a ragged proportional list.
                .font(.system(
                    size: isExpanded ? SiloTheme.Skyline.alphabetRailLetterSize : 10,
                    weight: .semibold,
                    design: .monospaced
                ))
                .frame(
                    width: isExpanded ? 38 : 10,
                    height: isExpanded ? 38 : 10
                )
                .opacity(isExpanded ? 1 : 0.35)
        }
        .buttonStyle(LetterButtonStyle(isSelected: isSelected))
    }

    /// "#" and A–Z are the server's `name_prefix` values, shown as is.
    private var label: Text {
        letter == TVAlphabetRail.allEntry ? Text(.catalogLettersAll) : Text(verbatim: letter)
    }
}

private struct LetterButtonStyle: ButtonStyle {
    let isSelected: Bool

    func makeBody(configuration: Configuration) -> some View {
        LetterButtonBody(configuration: configuration, isSelected: isSelected)
    }
}

private struct LetterButtonBody: View {
    let configuration: ButtonStyleConfiguration
    let isSelected: Bool

    @Environment(\.isFocused) private var isFocused
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        configuration.label
            .foregroundColor(foreground)
            .background(
                // §6.4: the current/selected letter is a white rounded chip,
                // and the focused letter inverts the same way. A rounded
                // rectangle (not a capsule) gives the "chip" read; both
                // states fill white so each reads clearly.
                RoundedRectangle(cornerRadius: SiloTheme.smallCornerRadius, style: .continuous)
                    .fill(background)
            )
            .scaleEffect(configuration.isPressed ? 0.96 : 1.0)
            // Reduce Motion snaps the focus/press treatment (§4.2 acceptance).
            .animation(reduceMotion ? nil : .easeOut(duration: SiloTheme.fastDuration), value: isFocused)
            .animation(reduceMotion ? nil : .easeOut(duration: SiloTheme.fastDuration), value: configuration.isPressed)
    }

    private var foreground: Color {
        // White-chip states (focused or current) take a dark label so the
        // letter stays legible on the inverted fill.
        if isFocused || isSelected { return .siloBackground }
        return .siloSecondaryText
    }

    private var background: Color {
        // Current letter inverts to a solid white chip (§6.4); the focused
        // letter inverts identically. Everything else is bare.
        if isFocused || isSelected { return .siloOnSurface }
        return .clear
    }
}
#endif
