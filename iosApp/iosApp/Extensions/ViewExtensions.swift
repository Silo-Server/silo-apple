import SwiftUI

// MARK: - Common View Modifiers

/// The shared signed-in page canvas. On iOS it is a fixed, fully opaque
/// charcoal wash with static GPU tonal depth; it never samples page artwork.
/// Other platforms retain their existing canvas.
struct SiloPageBackdrop: View {
    #if os(iOS)
    @Environment(\.displayScale) private var displayScale
    #endif

    var body: some View {
        #if os(iOS)
        let scale = Float(displayScale)
        Color.siloPageCanvas
            .visualEffect { content, proxy in
                content.colorEffect(ShaderLibrary.siloPageWash(.float2(proxy.size), .float(scale)))
            }
            .ignoresSafeArea()
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        #elseif os(macOS)
        Color.siloPageCanvas
            .ignoresSafeArea()
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        #else
        Color.siloBackground
            .ignoresSafeArea()
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        #endif
    }
}

enum SiloNavigationTitleDisplayMode {
    case automatic
    case inline
    case large
}

extension View {
    /// Apply the original pure-black Silo canvas.
    func siloBackground() -> some View {
        self.background(Color.siloBackground.ignoresSafeArea())
    }

    /// Apply the fixed charcoal page canvas without changing semantic black
    /// ink used by controls, artwork masks, Settings, or media surfaces.
    func siloPageBackground() -> some View {
        self.background {
            SiloPageBackdrop()
        }
    }

    /// Let modern iOS sheets supply their adaptive material; retain the
    /// existing page canvas on older systems and other platforms.
    @ViewBuilder
    func siloSheetBackground(legacyColor: Color? = nil) -> some View {
        let legacyBackdrop = Group {
            if let legacyColor {
                legacyColor.ignoresSafeArea()
            } else {
                SiloPageBackdrop()
            }
        }
        #if os(iOS)
        if #available(iOS 26.0, *) {
            self
        } else {
            background(legacyBackdrop)
        }
        #else
        background(legacyBackdrop)
        #endif
    }

    @ViewBuilder
    func siloNavigationTitleDisplayMode(_ mode: SiloNavigationTitleDisplayMode) -> some View {
        #if os(tvOS) || os(macOS)
        self
        #else
        switch mode {
        case .automatic:
            self.navigationBarTitleDisplayMode(.automatic)
        case .inline:
            self.navigationBarTitleDisplayMode(.inline)
        case .large:
            self.navigationBarTitleDisplayMode(.large)
        }
        #endif
    }

    @ViewBuilder
    func siloScrollContentBackgroundHidden() -> some View {
        #if os(tvOS)
        self
        #else
        self.scrollContentBackground(.hidden)
        #endif
    }

    /// Soft native scroll-edge blur at the top, where content passes under a
    /// floating bar. iOS 18 keeps its legacy edge treatment; tvOS remains a
    /// no-op because it has no floating bars in the 10-foot UI.
    @ViewBuilder
    func siloScrollEdgeEffect() -> some View {
        #if os(tvOS)
        self
        #elseif os(iOS)
        if #available(iOS 26.0, *) {
            self.scrollEdgeEffectStyle(.soft, for: .top)
        } else {
            self
        }
        #else
        self.scrollEdgeEffectStyle(.soft, for: .top)
        #endif
    }

    /// Keeps the native minimizing tab bar on iOS 26 while leaving the fixed
    /// iOS 18 tab bar unchanged. `isEnabled` false keeps it expanded.
    @ViewBuilder
    func siloTabBarMinimizeOnScroll(isEnabled: Bool = true) -> some View {
        #if os(iOS)
        if #available(iOS 26.0, *) {
            self.tabBarMinimizeBehavior(isEnabled ? .onScrollDown : .never)
        } else {
            self
        }
        #else
        self
        #endif
    }

    /// Minimizes the native navigation bar when scrolling down on iOS 27+,
    /// keeping root pages unobstructed alongside the minimizing tab bar.
    @ViewBuilder
    func siloNavigationBarMinimizeOnScroll(isEnabled: Bool = true) -> some View {
        #if os(iOS)
        #if canImport(SwiftUICore, _version: 8.0.85)
        if #available(iOS 27.0, *) {
            self.toolbarMinimizationBehavior(
                isEnabled ? .onScrollDown : .never,
                for: .navigationBar
            )
        } else {
            self
        }
        #else
        self
        #endif
        #else
        self
        #endif
    }

    @ViewBuilder
    func siloStatusBarHidden() -> some View {
        #if os(tvOS) || os(macOS)
        self
        #else
        self.statusBarHidden()
        #endif
    }

    @ViewBuilder
    func siloToolbarColorSchemeDark() -> some View {
        #if os(tvOS) || os(macOS)
        self
        #else
        self.toolbarColorScheme(.dark, for: .navigationBar)
        #endif
    }

    @ViewBuilder
    func siloNavigationBarSurfaceBackground() -> some View {
        #if os(tvOS) || os(macOS)
        self
        #else
        if #available(iOS 26.0, *) {
            self
        } else {
            self
                .toolbarBackground(Color.siloSurface, for: .navigationBar)
                .toolbarBackground(.visible, for: .navigationBar)
        }
        #endif
    }

    @ViewBuilder
    func siloNavigationBarBackgroundHidden() -> some View {
        #if os(tvOS) || os(macOS)
        self
        #else
        self.toolbarBackground(.hidden, for: .navigationBar)
        #endif
    }

    @ViewBuilder
    func siloSearchable(text: Binding<String>, prompt: String) -> some View {
        #if os(iOS)
        // Keep the navigation bar's back button and title visible while the
        // field is focused, and drop the search bar's Cancel button so the
        // field's own clear button is the only way to empty the query.
        self.searchable(
            text: text,
            placement: .navigationBarDrawer(displayMode: .always),
            prompt: prompt
        )
        .searchPresentationToolbarBehavior(.avoidHidingContent)
        .background(SearchCancelButtonSuppressor().frame(width: 0, height: 0))
        #else
        self.searchable(text: text, prompt: prompt)
        #endif
    }

    @ViewBuilder
    func siloGroupedListStyle() -> some View {
        #if os(tvOS)
        self.listStyle(.plain)
        #elseif os(macOS)
        self.listStyle(.inset)
        #else
        self.listStyle(.insetGrouped)
        #endif
    }

    /// Shared centered playback prompt for touch devices.
    ///
    /// `confirmationDialog` can anchor away from the user's thumb on phones,
    /// while a standard alert keeps the decision in the middle of the screen.
    func siloResumePlaybackAlert(
        isPresented: Binding<Bool>,
        stoppedAt timestamp: String,
        onResume: @escaping () -> Void,
        onRestart: @escaping () -> Void
    ) -> some View {
        alert(Text(.detailResumeDialogTitle), isPresented: isPresented) {
            Button(.detailResume, action: onResume)
            Button(.detailResumeDialogPlayFromBeginning, action: onRestart)
            Button(.commonCancel, role: .cancel) {}
        } message: {
            Text(.detailResumeDialogStoppedAt(timestamp))
        }
    }
}

#if os(tvOS)
extension View {
    /// Applies `prefersDefaultFocus` only when a focus namespace is supplied,
    /// so a single element (the first profile tile, the PIN pad's "1", a
    /// rail's first card, the hero Play pill) can claim a scope's initial
    /// focus while callers that don't manage focus pass `nil` and are
    /// untouched. Shared by every tvOS component that takes an optional
    /// `defaultFocusNamespace`.
    @ViewBuilder
    func applyDefaultFocusIfNeeded(_ prefersDefaultFocus: Bool, namespace: Namespace.ID?) -> some View {
        if let namespace {
            self.prefersDefaultFocus(prefersDefaultFocus, in: namespace)
        } else {
            self
        }
    }
}
#endif

extension View {
    /// `disabled(isBusy)` for a control that is busy with its own action.
    ///
    /// On Apple TV it only dims. Disabling the focused control throws focus
    /// to a neighbour, and it doesn't come back when the work finishes. The
    /// action must ignore a repeat press itself.
    @ViewBuilder
    func disabledWhileBusy(_ isBusy: Bool) -> some View {
        #if os(tvOS)
        opacity(isBusy ? 0.6 : 1)
        #else
        disabled(isBusy)
        #endif
    }
}
