#if !os(tvOS)
import SwiftUI

/// Guide or On Now, as the system's segmented control. A SwiftUI picker says
/// nothing when the viewer picks the segment that is selected already, and
/// Guide starts the guide over then.
struct LiveTVViewSwitch {
    static let choices: [LiveTVGuideViewChoice] = [.fullGuide, .onNow]

    /// One for each of `choices`.
    let titles: [String]
    let label: String
    let selection: LiveTVGuideViewChoice
    let pick: (LiveTVGuideViewChoice) -> Void

    private var selectedIndex: Int { Self.choices.firstIndex(of: selection) ?? 0 }

    @MainActor
    final class Coordinator: NSObject {
        var pick: (LiveTVGuideViewChoice) -> Void = { _ in }

        func pick(index: Int) {
            if LiveTVViewSwitch.choices.indices.contains(index) { pick(LiveTVViewSwitch.choices[index]) }
        }
    }

    @MainActor func makeCoordinator() -> Coordinator { Coordinator() }
}

#if os(iOS)
import UIKit

extension LiveTVViewSwitch: UIViewRepresentable {
    final class Control: UISegmentedControl {
        var onPick: (Int) -> Void = { _ in }
        private var indexBefore = UISegmentedControl.noSegment

        /// The segments are all as wide as each other.
        private func index(at point: CGPoint) -> Int? {
            guard bounds.contains(point), numberOfSegments > 0 else { return nil }
            let index = min(numberOfSegments - 1, Int(point.x / bounds.width * CGFloat(numberOfSegments)))
            return effectiveUserInterfaceLayoutDirection == .rightToLeft ? numberOfSegments - 1 - index : index
        }

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
            indexBefore = selectedSegmentIndex
            super.touchesBegan(touches, with: event)
        }

        /// A change of segment is sent as `valueChanged`. A tap on the
        /// selected one is not sent at all.
        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
            super.touchesEnded(touches, with: event)
            guard let touch = touches.first, let index = index(at: touch.location(in: self)),
                  index == indexBefore, index == selectedSegmentIndex else { return }
            onPick(index)
        }
    }

    func makeUIView(context: Context) -> Control {
        let control = Control(items: titles)
        control.addAction(UIAction { [weak control] _ in
            if let control { control.onPick(control.selectedSegmentIndex) }
        }, for: .valueChanged)
        return control
    }

    func updateUIView(_ control: Control, context: Context) {
        let coordinator = context.coordinator
        coordinator.pick = pick
        control.onPick = { coordinator.pick(index: $0) }
        control.accessibilityLabel = label
        for (index, title) in titles.enumerated() where control.titleForSegment(at: index) != title {
            control.setTitle(title, forSegmentAt: index)
        }
        if control.selectedSegmentIndex != selectedIndex { control.selectedSegmentIndex = selectedIndex }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: Control, context: Context) -> CGSize? {
        let size = uiView.intrinsicContentSize
        return CGSize(width: proposal.width ?? size.width, height: size.height)
    }
}
#else
import AppKit

extension LiveTVViewSwitch: NSViewRepresentable {
    func makeNSView(context: Context) -> NSSegmentedControl {
        // It sends its action for a click on the selected segment too.
        let control = NSSegmentedControl(
            labels: titles, trackingMode: .selectOne, target: context.coordinator, action: #selector(Coordinator.clicked)
        )
        control.segmentDistribution = .fillEqually
        return control
    }

    func updateNSView(_ control: NSSegmentedControl, context: Context) {
        context.coordinator.pick = pick
        control.setAccessibilityLabel(label)
        for (index, title) in titles.enumerated() where control.label(forSegment: index) != title {
            control.setLabel(title, forSegment: index)
        }
        if control.selectedSegment != selectedIndex { control.selectedSegment = selectedIndex }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSSegmentedControl, context: Context) -> CGSize? {
        nsView.intrinsicContentSize
    }
}

extension LiveTVViewSwitch.Coordinator {
    @objc func clicked(_ sender: NSSegmentedControl) { pick(index: sender.selectedSegment) }
}
#endif
#endif
