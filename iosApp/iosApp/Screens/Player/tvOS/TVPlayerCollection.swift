#if os(tvOS)
import SwiftUI
import UIKit

/// One card of a row under the player's buttons, or one row of the channel list.
/// It holds all that is drawn, so an equal item is never drawn again.
struct TVPlayerItem: Equatable {
    enum Content: Equatable {
        case channelCard(TVPlayerChannelFace)
        case channelRow(TVPlayerChannelFace)
        case allChannels(scope: String)
        case picture(TVPlayerPictureFace)
        case episode(TVPlayerEpisodeFace)
        case text(title: String, time: String, caption: String?)
    }

    let id: String
    let content: Content

    /// The cards that open the list have nothing more to say.
    var hasPanel: Bool { if case .allChannels = content { false } else { true } }
}

struct TVPlayerChannelFace: Equatable {
    let item: LiveTVOnNowItem
    var isWatching = false
    /// To the half minute, see `Date.halfMinute`.
    let now: Date
    let format: LiveTVFormat
}

struct TVPlayerPictureFace: Equatable {
    enum Artwork: Equatable {
        /// A spoiler stays a blur, without a URL.
        case image(url: String?, thumbhash: String?)
        case chapter(PlayerChapterInfo, TVPlayerChapterPreviews?)
    }

    let title: String
    var caption: String?
    var badge: String?
    var isCurrent = false
    let artwork: Artwork
}

/// A card that leaves what plays for something else.
struct TVPlayerEpisodeFace: Equatable {
    let name: TVPlayerEpisodeName
    var runtime: String?
    let artwork: TVPlayerPictureFace.Artwork
}

/// The timeline previews of a film, which chapters without a picture use.
struct TVPlayerChapterPreviews: Equatable {
    let sheets: ServerTrickplaySheets
    static func == (old: Self, new: Self) -> Bool { old.sheets === new.sheets }
}

/// The cards of a row side by side, or channels one under the other. A
/// collection view, because focus and scrolling stay inside it: in SwiftUI every
/// card took part in each move. SwiftUI knows it as one thing that has focus.
struct TVPlayerCollection: UIViewRepresentable {
    enum Shape: Equatable {
        case row(card: CGSize)
        case column(rowHeight: CGFloat)
    }

    let shape: Shape
    let items: [TVPlayerItem]
    /// Where it is entered until it has been in use.
    let start: String?
    /// Which item had focus last. Shared with whoever builds the row again.
    let place: TVPlayerCollectionPlace
    let onFocus: (String) -> Void
    let onSelect: (String) -> Void
    /// Opens what a held Select opens. False when there is nothing.
    var onHold: ((String, _ onFocusReturned: @escaping () -> Void) -> Bool)?
    var onVisible: ((String, Bool) -> Void)?

    func makeUIView(context: Context) -> TVPlayerCollectionView { TVPlayerCollectionView(self) }

    func updateUIView(_ view: TVPlayerCollectionView, context: Context) {
        view.update(
            self, locale: context.environment.locale, direction: context.environment.layoutDirection,
            isEnabled: context.environment.isEnabled
        )
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: TVPlayerCollectionView, context: Context) -> CGSize? {
        switch shape {
        case .row(let card): CGSize(width: proposal.width ?? 0, height: card.height + 2 * TVPlayerCollectionView.rowInset)
        case .column: proposal.replacingUnspecifiedDimensions()
        }
    }
}

@MainActor
final class TVPlayerCollectionPlace {
    var item: String?
}

final class TVPlayerCollectionView: UIView, UICollectionViewDelegate {
    /// Room for the ring around a picture.
    static let rowInset: CGFloat = 12

    private final class Layout: UICollectionViewFlowLayout {
        override var flipsHorizontallyInOppositeLayoutDirection: Bool { true }
    }

    private var model: TVPlayerCollection
    private var locale = Locale.current
    private var isEnabled = true
    private let list: UICollectionView
    private var source: UICollectionViewDiffableDataSource<Int, String>!
    private var items: [String: TVPlayerItem] = [:]
    private var ids: [String] = []
    private var isInside = false
    private var isPlaced = false
    /// The item it was scrolled to, or that had focus last.
    private var placedAt: String?

    /// The item that focus enters at.
    private var target: String? {
        [model.place.item, model.start].compactMap { $0 }.first { items[$0] != nil } ?? ids.first
    }

    init(_ model: TVPlayerCollection) {
        self.model = model
        let layout = Layout()
        switch model.shape {
        case .row(let card):
            layout.scrollDirection = .horizontal
            layout.itemSize = card
            layout.minimumLineSpacing = 24
            layout.sectionInset = UIEdgeInsets(
                top: Self.rowInset, left: TVPlayerMetrics.margin, bottom: Self.rowInset, right: TVPlayerMetrics.margin
            )
        case .column:
            layout.minimumLineSpacing = 6
            layout.sectionInset = UIEdgeInsets(top: 0, left: 20, bottom: 44, right: 20)
        }
        list = UICollectionView(frame: .zero, collectionViewLayout: layout)
        super.init(frame: .zero)
        list.backgroundColor = .clear
        // The ring and the cards at the edges are drawn past the row.
        list.clipsToBounds = !isRow
        list.showsHorizontalScrollIndicator = false
        list.showsVerticalScrollIndicator = false
        list.contentInsetAdjustmentBehavior = .never
        list.delegate = self
        addSubview(list)

        let channelCard = registration(TVPlayerChannelCardCell.self)
        let channelRow = registration(TVPlayerChannelRowCell.self)
        let allChannels = registration(TVPlayerAllChannelsCell.self)
        let picture = registration(TVPlayerPictureCell.self)
        let episode = registration(TVPlayerEpisodeCell.self)
        let text = registration(TVPlayerTextCell.self)
        source = UICollectionViewDiffableDataSource(collectionView: list) { [weak self] list, path, id in
            switch self?.items[id]?.content {
            case .channelRow: list.dequeueConfiguredReusableCell(using: channelRow, for: path, item: id)
            case .allChannels: list.dequeueConfiguredReusableCell(using: allChannels, for: path, item: id)
            case .picture: list.dequeueConfiguredReusableCell(using: picture, for: path, item: id)
            case .episode: list.dequeueConfiguredReusableCell(using: episode, for: path, item: id)
            case .text: list.dequeueConfiguredReusableCell(using: text, for: path, item: id)
            case .channelCard, nil: list.dequeueConfiguredReusableCell(using: channelCard, for: path, item: id)
            }
        }
    }

    required init?(coder: NSCoder) { fatalError("Not used from a storyboard.") }

    private var isRow: Bool { if case .row = model.shape { true } else { false } }

    private func registration<Cell: TVPlayerCell>(_: Cell.Type) -> UICollectionView.CellRegistration<Cell, String> {
        UICollectionView.CellRegistration { [weak self] cell, _, id in
            guard let self, let item = items[id] else { return }
            cell.onSelect = { [weak self] in self?.model.onSelect(id) }
            cell.onHold = model.onHold == nil || !item.hasPanel ? nil : { [weak self] returned in self?.model.onHold?(id, returned) ?? false }
            cell.show(item, locale: locale)
        }
    }

    // MARK: Contents

    func update(_ new: TVPlayerCollection, locale: Locale, direction: LayoutDirection, isEnabled: Bool) {
        let isNewLocale = locale != self.locale
        model = new
        self.locale = locale
        self.isEnabled = isEnabled
        let semantic: UISemanticContentAttribute = direction == .rightToLeft ? .forceRightToLeft : .forceLeftToRight
        if list.semanticContentAttribute != semantic { list.semanticContentAttribute = semantic }
        show(new.items, isNewLocale: isNewLocale)
        // Only the target takes focus from outside, so it has to be on screen:
        // another one after a choice in the menu, or the same one among others.
        if isPlaced, !isInside, target != placedAt || !isTargetOnScreen { isPlaced = false; setNeedsLayout() }
    }

    private var isTargetOnScreen: Bool {
        guard let target, let path = source.indexPath(for: target) else { return true }
        return list.layoutAttributesForItem(at: path).map { $0.frame.intersects(list.bounds) } ?? false
    }

    private func show(_ new: [TVPlayerItem], isNewLocale: Bool) {
        let newIDs = new.map(\.id)
        let changed = new.filter { item in items[item.id].map { $0 != item || isNewLocale } ?? false }.map(\.id)
        guard newIDs != ids || !changed.isEmpty else { return }
        // The one with focus went: the next one in its place is entered instead.
        if let item = model.place.item, let old = ids.firstIndex(of: item), !newIDs.contains(item) {
            model.place.item = newIDs.isEmpty ? nil : newIDs[min(old, newIDs.count - 1)]
        }
        let anchor = newIDs == ids ? nil : anchorRow()
        items = Dictionary(new.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        ids = newIDs
        var snapshot = NSDiffableDataSourceSnapshot<Int, String>()
        snapshot.appendSections([0])
        snapshot.appendItems(newIDs)
        snapshot.reconfigureItems(changed)
        source.apply(snapshot, animatingDifferences: false)
        if let anchor { keep(anchor) }
    }

    /// Rows that come in above must not move the ones on screen.
    private func anchorRow() -> (id: String, y: CGFloat)? {
        guard !isRow, isPlaced, let path = list.indexPathsForVisibleItems.min(), let id = source.itemIdentifier(for: path),
              let frame = list.layoutAttributesForItem(at: path)?.frame else { return nil }
        return (id, frame.minY - list.contentOffset.y)
    }

    private func keep(_ anchor: (id: String, y: CGFloat)) {
        guard let path = source.indexPath(for: anchor.id) else { return }
        list.layoutIfNeeded()
        guard let frame = list.layoutAttributesForItem(at: path)?.frame else { return }
        let limit = max(0, list.collectionViewLayout.collectionViewContentSize.height - list.bounds.height)
        let y = min(limit, max(0, frame.minY - anchor.y))
        if abs(list.contentOffset.y - y) > 0.5 { list.contentOffset.y = y }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        list.frame = bounds
        if case .column(let height) = model.shape, let layout = list.collectionViewLayout as? Layout {
            let size = CGSize(width: max(1, bounds.width - 40), height: height)
            if layout.itemSize != size { layout.itemSize = size }
        }
        guard !isPlaced, !bounds.isEmpty, let target, let path = source.indexPath(for: target) else { return }
        isPlaced = true
        placedAt = target
        list.layoutIfNeeded()
        list.scrollToItem(at: path, at: isRow ? .centeredHorizontally : .centeredVertically, animated: false)
    }

    func collectionView(_: UICollectionView, willDisplay _: UICollectionViewCell, forItemAt path: IndexPath) {
        if let onVisible = model.onVisible, let id = source.itemIdentifier(for: path) { onVisible(id, true) }
    }

    func collectionView(_: UICollectionView, didEndDisplaying cell: UICollectionViewCell, forItemAt _: IndexPath) {
        if let onVisible = model.onVisible, let id = (cell as? TVPlayerCell)?.item?.id { onVisible(id, false) }
    }

    // MARK: Focus

    /// From outside there is one way in: the item it was left from.
    func collectionView(_: UICollectionView, canFocusItemAt path: IndexPath) -> Bool {
        isEnabled && (isInside || source.itemIdentifier(for: path) == target)
    }

    override var preferredFocusEnvironments: [UIFocusEnvironment] {
        guard let target, let path = source.indexPath(for: target), let cell = list.cellForItem(at: path) else {
            return super.preferredFocusEnvironments
        }
        return [cell]
    }

    override func didUpdateFocus(in context: UIFocusUpdateContext, with coordinator: UIFocusAnimationCoordinator) {
        super.didUpdateFocus(in: context, with: coordinator)
        let cell = (context.nextFocusedItem as? TVPlayerCell).flatMap { $0.isDescendant(of: list) ? $0 : nil }
        isInside = cell != nil
        guard let id = cell?.item?.id else { return }
        model.place.item = id
        placedAt = id
        model.onFocus(id)
    }
}

// MARK: - Cell

/// What every card and row does with the remote. Subclasses draw.
class TVPlayerCell: UICollectionViewCell {
    fileprivate(set) var item: TVPlayerItem?
    fileprivate var onSelect: () -> Void = {}
    fileprivate var onHold: ((_ onFocusReturned: @escaping () -> Void) -> Bool)?
    /// Opens what a held Select opens. A collection view gives up on a press
    /// held for longer than about 0.4 seconds, so the cell times it itself.
    private var hold: Task<Void, Never>?
    private var isPressed = false { didSet { contentView.transform = isPressed ? CGAffineTransform(scaleX: 0.98, y: 0.98) : .identity } }
    /// What it opened has focus. The card keeps its highlight meanwhile.
    private var hasPanel = false { didSet { if hasPanel != oldValue { setNeedsUpdateConfiguration() } } }

    override init(frame: CGRect) {
        super.init(frame: frame)
        automaticallyUpdatesBackgroundConfiguration = false
        backgroundConfiguration = .clear()
    }

    required init?(coder: NSCoder) { fatalError("Not used from a storyboard.") }

    // MARK: Drawing

    func fill(with item: TVPlayerItem, locale: Locale) {}
    func draw(isLit: Bool) {}

    fileprivate func show(_ item: TVPlayerItem, locale: Locale) {
        if self.item?.id != item.id { letGo() }
        self.item = item
        fill(with: item, locale: locale)
        setNeedsLayout()
        setNeedsUpdateConfiguration()
    }

    override func updateConfiguration(using state: UICellConfigurationState) {
        super.updateConfiguration(using: state)
        draw(isLit: state.isFocused || hasPanel)
    }

    var isMirrored: Bool { effectiveUserInterfaceLayoutDirection == .rightToLeft }

    /// Places a part by its leading edge.
    func place(_ view: UIView, x: CGFloat, y: CGFloat, width: CGFloat, height: CGFloat) {
        let left = isMirrored ? contentView.bounds.width - x - width : x
        view.frame = CGRect(x: left, y: y, width: width, height: height)
    }

    /// Sizes are fixed.
    override func preferredLayoutAttributesFitting(
        _ attributes: UICollectionViewLayoutAttributes
    ) -> UICollectionViewLayoutAttributes { attributes }

    /// The page keeps clear of the edges of the screen. What is hosted in a cell
    /// would move off its place near them.
    override var safeAreaInsets: UIEdgeInsets { .zero }

    // MARK: Focus and presses

    /// Nothing in a card takes focus, so there is nothing to look for in it.
    override var focusItemContainer: UIFocusItemContainer? { nil }

    override func didUpdateFocus(in context: UIFocusUpdateContext, with coordinator: UIFocusAnimationCoordinator) {
        super.didUpdateFocus(in: context, with: coordinator)
        if context.nextFocusedItem !== self { letGo() }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { TVActionMenuPresenter.shared.watchSelect() } else { letGo() }
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        letGo()
    }

    private func letGo() {
        hold?.cancel()
        hold = nil
        if isPressed { isPressed = false }
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        guard presses.contains(where: { $0.type == .select }) else { return super.pressesBegan(presses, with: event) }
        // It keeps focus under its panel until Select is let go.
        guard !hasPanel else { return }
        hold?.cancel()
        isPressed = true
        hold = Task { [weak self] in
            try? await Task.sleep(for: .seconds(TVCardMenu.holdDuration))
            guard !Task.isCancelled, let self else { return }
            // With nothing to open, letting go doesn't click either.
            letGo()
            openPanel()
        }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        guard presses.contains(where: { $0.type == .select }) else { return super.pressesEnded(presses, with: event) }
        let isClick = hold != nil
        letGo()
        if isClick { onSelect() }
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        guard presses.contains(where: { $0.type == .select }) else { return super.pressesCancelled(presses, with: event) }
        letGo()
    }

    private func openPanel() {
        guard let onHold else { return }
        hasPanel = onHold { [weak self] in self?.hasPanel = false }
    }

    // MARK: Accessibility

    var isCurrentItem: Bool { false }
    var spoken: [String?] { [] }

    override var isAccessibilityElement: Bool { get { true } set {} }
    override var accessibilityTraits: UIAccessibilityTraits { get { isCurrentItem ? [.button, .selected] : .button } set {} }
    // Worked out when VoiceOver asks, not for every cell that scrolls in.
    override var accessibilityLabel: String? {
        get { spoken.compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", ") }
        set {}
    }
    override var accessibilityCustomActions: [UIAccessibilityCustomAction]? {
        get {
            guard onHold != nil else { return nil }
            return [UIAccessibilityCustomAction(name: AppLanguage.string(.detailMoreOptions)) { [weak self] _ in
                self?.openPanel()
                return true
            }]
        }
        set {}
    }

    override func accessibilityActivate() -> Bool {
        onSelect()
        return true
    }
}
#endif
