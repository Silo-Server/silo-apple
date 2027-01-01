#if os(tvOS)
import SwiftUI
import UIKit

/// A grid of cards in a page's own scroll view, for as many titles as there
/// are. The focus system owns the cells, and SwiftUI draws what is in them.
/// See "The Card Grid" in docs/tvos-focus.md.
struct TVCardGrid<Content: Equatable>: UIViewRepresentable {
    /// What the cards are drawn from. When it changes, they are laid out and
    /// the ones on screen set up again.
    let content: Content
    /// The title of each card, which keeps its focus as the list changes.
    let ids: () -> [String]
    let metrics: () -> TVCardGridMetrics
    let card: (Int, TVCardCellState) -> any View & Equatable
    let actions: (Int) -> TVCardActions
    let onShow: (Int) -> Void
    var onRowVisibilityChange: ((Range<Int>, Bool) -> Void)?
    /// The column with focus in a row the page has right above the grid.
    var columnAbove: Int?
    /// Moves focus into that row, to this column.
    var focusAbove: ((Int) -> Void)?
    /// The title that has focus, or whose menu does. Nil when focus leaves.
    var onFocus: ((String?) -> Void)?
    var libraryScroll: TVLibraryScroll?

    final class Coordinator {
        private var content: Content?
        private(set) var layout = TVCardGridView.Layout()

        /// A page draws itself more often than its titles change.
        func update(to grid: TVCardGrid) {
            guard content != grid.content else { return }
            content = grid.content
            layout = .init(ids: grid.ids(), metrics: grid.metrics(), revision: layout.revision + 1)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeUIView(context: Context) -> TVCardGridView { TVCardGridView() }

    func updateUIView(_ view: TVCardGridView, context: Context) {
        context.coordinator.update(to: self)
        view.update(
            to: context.coordinator.layout, environment: context.environment,
            card: card,
            actions: actions, onShow: onShow, onRowVisibilityChange: onRowVisibilityChange
        )
        view.setRowAbove(focusedColumn: columnAbove, focus: focusAbove)
        view.onFocus = onFocus
        view.libraryScroll = libraryScroll
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: TVCardGridView, context: Context) -> CGSize? {
        context.coordinator.update(to: self)
        let metrics = context.coordinator.layout.metrics
        return CGSize(width: max(proposal.width ?? 0, metrics.minimumWidth), height: metrics.height)
    }
}

/// What the buttons of the remote do on a card.
struct TVCardActions {
    let select: () -> Void
    /// Nil leaves Play/Pause to the page.
    var play: (() -> Void)?
    var menu: () -> [TVCardMenuAction] = { [] }
    let accessibilityLabel: () -> String
    let accessibilityIdentifier: String
}

/// How a cell is held by the remote, which its card draws.
@MainActor
@Observable
final class TVCardCellState {
    fileprivate(set) var isFocused = false
    fileprivate(set) var isPressed = false
    fileprivate(set) var isMenuOpen = false
}

/// Where the cards stand. A row is as tall as its tallest card.
struct TVCardGridMetrics: Equatable {
    var columnCount = 1
    var columnSpacing: CGFloat = 0
    var rowSpacing: CGFloat = 0
    /// The artwork of each card, which is what takes focus.
    var artwork: [CGSize] = []
    /// The top of each row, and the bottom of the last.
    private(set) var rows: [CGFloat] = [0]
    private var widest: CGFloat = 0

    private(set) var positionCount: Int?
    private var rowStride: CGFloat = 0
    var count: Int { positionCount ?? artwork.count }

    init() {}

    /// A full library reserves the second caption line on every row. Neither
    /// its geometry nor its data source needs an array of unloaded titles.
    init(positions: Int, columnCount: Int, columnSpacing: CGFloat, rowSpacing: CGFloat, size: CGSize, caption: CGFloat) {
        self.columnCount = max(1, columnCount)
        self.columnSpacing = columnSpacing
        self.rowSpacing = rowSpacing
        self.positionCount = positions
        self.widest = size.width
        self.artwork = [size]
        self.rowStride = size.height + caption + rowSpacing
    }

    func top(of row: Int) -> CGFloat {
        positionCount == nil ? rows[row] : CGFloat(row) * rowStride
    }

    /// `captions` holds the height of each card below its artwork.
    init(columnCount: Int, columnSpacing: CGFloat, rowSpacing: CGFloat, artwork: [CGSize], captions: [CGFloat]) {
        self.columnCount = max(1, columnCount)
        self.columnSpacing = columnSpacing
        self.rowSpacing = rowSpacing
        self.artwork = artwork
        for start in stride(from: 0, to: artwork.count, by: self.columnCount) {
            var tallest: CGFloat = 0
            for card in start..<min(start + self.columnCount, artwork.count) {
                tallest = max(tallest, artwork[card].height + captions[card])
                widest = max(widest, artwork[card].width)
            }
            rows.append(rows[rows.count - 1] + tallest + rowSpacing)
        }
    }

    var height: CGFloat { max(0, top(of: rowCount) - rowSpacing) }
    var rowCount: Int { positionCount.map { ($0 + columnCount - 1) / columnCount } ?? (rows.count - 1) }
    /// Cards don't move closer together where they don't fit. They reach into
    /// the page's margin, as in a SwiftUI row.
    var minimumWidth: CGFloat {
        CGFloat(columnCount) * (widest + columnSpacing) - columnSpacing
    }

    /// In a grid `width` across, whose columns share it evenly. On whole pixels,
    /// or a card is drawn soft.
    func frame(at index: Int, width: CGFloat, scale: CGFloat = 1) -> CGRect {
        let column = CGFloat(index % columnCount), size = artwork[positionCount == nil ? index : 0]
        let columnWidth = (width - columnSpacing * CGFloat(columnCount - 1)) / CGFloat(columnCount)
        let x = column * (columnWidth + columnSpacing) + (columnWidth - size.width) / 2
        return CGRect(x: (x * scale).rounded() / scale, y: top(of: index / columnCount), width: size.width, height: size.height)
    }

    /// The rows with any part between `top` and `bottom`.
    func rows(from top: CGFloat, to bottom: CGFloat) -> Range<Int> {
        guard rowCount > 0, bottom > 0, top < height else { return 0..<0 }
        func row(at y: CGFloat) -> Int {
            if positionCount != nil { return min(rowCount - 1, Int(max(0, y) / rowStride)) }
            return rows.dropLast().lastIndex { $0 <= y } ?? 0
        }
        return row(at: top)..<row(at: min(bottom, height)) + 1
    }

    func items(in rows: Range<Int>) -> Range<Int> {
        min(rows.lowerBound * columnCount, count)..<min(rows.upperBound * columnCount, count)
    }
}

// MARK: - View

/// As tall as the whole grid. Its list covers the part on screen and a row more
/// on each side for focus to move to.
final class TVCardGridView: UIView, UICollectionViewDelegate, UICollectionViewDataSource {
    /// The cards of a page, which gives each change to them a new revision.
    struct Layout {
        var ids: [String] = []
        var metrics = TVCardGridMetrics()
        var revision = 0
    }

    private let layout = TVCardGridLayout()
    private lazy var list = TVLiveTVCellList(frame: .zero, collectionViewLayout: layout)
    /// A list can hold a title twice, and a data source can't.
    private enum CardID: Hashable {
        case item(String, occurrence: Int)
        case position(Int)

        var title: String? {
            if case let .item(id, _) = self { return id }
            return nil
        }
    }

    private lazy var source = UICollectionViewDiffableDataSource<Int, CardID>(collectionView: list) { [weak self] list, path, _ in
        let cell = list.dequeueReusableCell(withReuseIdentifier: "card", for: path)
        if let cell = cell as? TVCardCell { self?.setUp(cell, at: path.item) }
        return cell
    }
    /// Leads Up to the card above, since the top bar can be nearer, and Down to
    /// the same column from the page's row above the grid.
    private let between = UIFocusGuide()
    /// Leads Down to the last card from the columns a short last row leaves empty.
    private let afterLast = UIFocusGuide()
    private var betweenFrame: [NSLayoutConstraint] = [], afterLastFrame: [NSLayoutConstraint] = []
    private var columnAbove: Int?
    private var focusAbove: ((Int) -> Void)?
    var onFocus: ((String?) -> Void)?
    var libraryScroll: TVLibraryScroll?

    private weak var scrollView: UIScrollView?
    private var scrolling: NSKeyValueObservation?
    /// Environment values a cell draws from or takes focus by. Cells on screen
    /// are set up again when one changes.
    fileprivate struct Appearance: Equatable {
        let isEnabled: Bool
        let locale: Locale
        let layoutDirection: LayoutDirection
        let legibilityWeight: LegibilityWeight?
        let reducesMotion: Bool
        let scale: CGFloat
        let loadsArtwork: Bool

        init(_ environment: EnvironmentValues) {
            isEnabled = environment.isEnabled && !environment.isTVPageBehindMenu
            locale = environment.locale
            layoutDirection = environment.layoutDirection
            legibilityWeight = environment.legibilityWeight
            reducesMotion = environment.accessibilityReduceMotion
            scale = environment.displayScale
            loadsArtwork = environment.tvArtworkLoadingEnabled
        }
    }

    private var shownLayout = Layout()
    private var environment = EnvironmentValues()
    private var appearance = Appearance(EnvironmentValues())
    /// Goes up when cells have to be set up again. The ones that wait off
    /// screen are set up as they appear.
    private var revision = 0
    private var card: (Int, TVCardCellState) -> any View & Equatable = { _, _ in Color.clear }
    private var actions: ((Int) -> TVCardActions)?
    private var isMirrored: Bool { appearance.layoutDirection == .rightToLeft }
    private var onShow: (Int) -> Void = { _ in }
    private var onRowVisibilityChange: ((Range<Int>, Bool) -> Void)?
    /// The cards of each row on screen, as the page was told.
    private var shown: [Range<Int>] = []
    /// The card with focus, or whose menu has it.
    private var focusedCard: CardID?
    private var focusedIndex: Int? { focusedCard.flatMap(index(for:)) }

    // In a position-paged grid, focus belongs to a slot even while its title
    // loads. Other grids use title IDs so insertions and deletions follow it.
    private func index(for id: CardID) -> Int? {
        if case .position(let position) = id { return layout.metrics.positionCount == nil ? nil : position }
        guard layout.metrics.positionCount == nil else { return nil }
        return source.indexPath(for: id)?.item
    }

    private func identifier(at path: IndexPath) -> CardID? {
        if layout.metrics.positionCount != nil { return .position(path.item) }
        return source.itemIdentifier(for: path)
    }

    func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int {
        layout.metrics.count
    }

    func collectionView(_ collectionView: UICollectionView, cellForItemAt path: IndexPath) -> UICollectionViewCell {
        let cell = collectionView.dequeueReusableCell(withReuseIdentifier: "card", for: path)
        if let cell = cell as? TVCardCell { setUp(cell, at: path.item) }
        return cell
    }

    init() {
        super.init(frame: .zero)
        list.backgroundColor = .clear
        list.clipsToBounds = false
        list.isScrollEnabled = false
        // The page scrolls this list, and it never lets go of the cells it
        // prepared ahead on the way up. The row on each side is ready anyway.
        list.isPrefetchingEnabled = false
        list.contentInsetAdjustmentBehavior = .never
        list.delegate = self
        list.register(TVCardCell.self, forCellWithReuseIdentifier: "card")
        addSubview(list)
        betweenFrame = place(between)
        afterLastFrame = place(afterLast)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    private func place(_ guide: UIFocusGuide) -> [NSLayoutConstraint] {
        guide.isEnabled = false
        addLayoutGuide(guide)
        let constraints = [
            guide.leftAnchor.constraint(equalTo: leftAnchor), guide.topAnchor.constraint(equalTo: topAnchor),
            guide.widthAnchor.constraint(equalToConstant: 0), guide.heightAnchor.constraint(equalToConstant: 0),
        ]
        NSLayoutConstraint.activate(constraints)
        return constraints
    }

    private func move(_ guide: [NSLayoutConstraint], to frame: CGRect) {
        for (constraint, value) in zip(guide, [frame.minX, frame.minY, frame.width, frame.height]) { constraint.constant = value }
    }

    // MARK: Updates

    func update(
        to new: Layout, environment: EnvironmentValues,
        card: @escaping (Int, TVCardCellState) -> any View & Equatable, actions: @escaping (Int) -> TVCardActions,
        onShow: @escaping (Int) -> Void, onRowVisibilityChange: ((Range<Int>, Bool) -> Void)?
    ) {
        // The page counts the rows by its own columns, so the old ones go first.
        if layout.metrics.columnCount != new.metrics.columnCount { report([]) }
        self.environment = environment
        self.card = card
        self.actions = actions
        self.onShow = onShow
        self.onRowVisibilityChange = onRowVisibilityChange
        let appearance = Appearance(environment)
        guard new.revision != shownLayout.revision || appearance != self.appearance else { return }
        self.appearance = appearance
        revision += 1
        // UIKit's own direction lags behind a change of language in the app.
        list.semanticContentAttribute = isMirrored ? .forceRightToLeft : .forceLeftToRight
        if layout.metrics != new.metrics {
            layout.metrics = new.metrics
            setNeedsLayout()
        }
        let ids = new.ids, isNewList = ids != shownLayout.ids
        let previousCount = shownLayout.metrics.positionCount
        shownLayout = new
        if let positions = new.metrics.positionCount {
            if previousCount != positions {
                focusedCard = nil
                list.dataSource = self
                list.reloadData()
            }
        } else if isNewList || previousCount != nil {
            if previousCount != nil {
                focusedCard = nil
                list.dataSource = source
            }
            var snapshot = NSDiffableDataSourceSnapshot<Int, CardID>(), seen: [String: Int] = [:]
            snapshot.appendSections([0])
            snapshot.appendItems(ids.map { id in
                seen[id, default: -1] += 1
                return CardID.item(id, occurrence: seen[id] ?? 0)
            })
            // The card with focus can go. The one that takes its place is next.
            if let focusedCard, let lastFocused = focusedIndex, snapshot.indexOfItem(focusedCard) == nil, !ids.isEmpty {
                let next = snapshot.itemIdentifiers[min(lastFocused, ids.count - 1)]
                self.focusedCard = next
                onFocus?(next.title)
            }
            source.apply(snapshot, animatingDifferences: false)
        }
        for case let cell as TVCardCell in list.visibleCells {
            if let path = list.indexPath(for: cell) { setUp(cell, at: path.item) }
        }
        updateGuides()
    }

    func setRowAbove(focusedColumn: Int?, focus: ((Int) -> Void)?) {
        focusAbove = focus
        guard focusedColumn != columnAbove else { return }
        columnAbove = focusedColumn
        updateGuides()
    }

    private func setUp(_ cell: TVCardCell, at index: Int) {
        guard index < layout.metrics.count, let id = identifier(at: IndexPath(item: index, section: 0)),
              cell.revision != revision || cell.id != AnyHashable(id) else { return }
        cell.revision = revision
        // Looked up when a button is pressed: the page can have moved on since.
        cell.show(card(index, cell.state), id: id, environment: environment, appearance: appearance) { [weak self] in
            guard let self, let index = self.index(for: id), index < layout.metrics.count else { return nil }
            return self.actions?(index)
        }
    }

    // MARK: Following the page

    override func didMoveToWindow() {
        super.didMoveToWindow()
        scrollView = window == nil ? nil : sequence(first: self as UIView, next: \.superview).first { $0 is UIScrollView } as? UIScrollView
        if window == nil { libraryScroll?.reset(); report([]) }
        scrolling = scrollView?.observe(\.contentOffset) { [weak self] _, _ in
            MainActor.assumeIsolated {
                guard let self, let scrollView = self.scrollView else { return }
                if self.layout.metrics.positionCount != nil, !self.appearance.reducesMotion {
                    self.libraryScroll?.advance(scrollView, time: CACurrentMediaTime())
                }
                self.follow()
            }
        }
        follow()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        follow()
        updateGuides()
    }

    private func follow() {
        guard let scrollView, !bounds.isEmpty else { return }
        let metrics = layout.metrics, seen = scrollView.convert(scrollView.bounds, to: self)
        let onScreen = metrics.rows(from: seen.minY, to: seen.maxY)
        report(onScreen.map { metrics.items(in: $0..<$0 + 1) })
        guard metrics.rowCount > 0 else { return }
        // Repeated presses can move focus more than a row ahead of the
        // animation before the native index takes over. Keep the next row
        // reachable or Up can skip straight to the first SwiftUI row.
        let margin = libraryScroll != nil && focusedCard != nil ? 2 : 1
        let near = if !onScreen.isEmpty {
            max(0, onScreen.lowerBound - margin)..<min(metrics.rowCount, onScreen.upperBound + margin)
        } else if seen.minY < metrics.height {
            0..<1
        } else {
            metrics.rowCount - 1..<metrics.rowCount
        }
        let part = CGRect(x: 0, y: metrics.top(of: near.lowerBound), width: bounds.width,
                          height: min(metrics.top(of: near.upperBound), metrics.height) - metrics.top(of: near.lowerBound))
        guard list.frame != part || list.contentOffset.y != part.minY else { return }
        list.frame = part
        list.contentOffset = CGPoint(x: 0, y: part.minY)
        list.layoutIfNeeded()
        // The card a guide leads to can have come or gone.
        updateGuides()
    }

    private func report(_ rows: [Range<Int>]) {
        guard rows != shown else { return }
        let old = shown
        shown = rows
        guard let onRowVisibilityChange else { return }
        for row in old where !rows.contains(row) { onRowVisibilityChange(row, false) }
        for row in rows where !old.contains(row) { onRowVisibilityChange(row, true) }
    }

    func collectionView(_ list: UICollectionView, willDisplay cell: UICollectionViewCell, forItemAt path: IndexPath) {
        // One prepared ahead can have been set up before its title changed.
        if let cell = cell as? TVCardCell { setUp(cell, at: path.item) }
        onShow(path.item)
    }

    // MARK: Focus

    func collectionView(_ list: UICollectionView, canFocusItemAt path: IndexPath) -> Bool { appearance.isEnabled }

    override var preferredFocusEnvironments: [UIFocusEnvironment] {
        if let focusedIndex, let cell = list.cellForItem(at: IndexPath(item: focusedIndex, section: 0)) { return [cell] }
        return super.preferredFocusEnvironments
    }

    override func didUpdateFocus(in context: UIFocusUpdateContext, with coordinator: UIFocusAnimationCoordinator) {
        super.didUpdateFocus(in: context, with: coordinator)
        let cell = context.nextFocusedItem as? TVCardCell
        // The menu of a card has focus for it, and can take the card away.
        if cell == nil, (context.previouslyFocusedItem as? TVCardCell)?.state.isMenuOpen == true { return }
        if let libraryScroll, let page = scrollView {
            // tvOS transfers focus to its fast-scroll index without a
            // direction. A normal move to another row or the rail has one.
            if context.focusHeading.isEmpty, cell == nil, context.previouslyFocusedItem is TVCardCell, appearance.isEnabled {
                libraryScroll.leftGrid(at: page.contentOffset.y, time: CACurrentMediaTime())
            } else if let cell, list.indexPath(for: cell) != nil {
                let frame = cell.convert(cell.bounds, to: page)
                let visible = frame.minY >= page.bounds.minY + 70 && frame.maxY <= page.bounds.maxY - 70
                libraryScroll.landed(at: page.contentOffset.y, visible: visible, time: CACurrentMediaTime())
            } else {
                libraryScroll.reset()
            }
        }
        focusedCard = cell.flatMap { list.indexPath(for: $0) }.flatMap(identifier(at:))
        // A grid that goes away with its last title takes focus along. The
        // page still has to know which title that was.
        if window != nil { onFocus?(focusedCard?.title) }
        updateGuides()
    }

    /// SwiftUI tells the focus system the wrong place for the cards of a row
    /// that reaches into the page's margin, and Up finds another column. Cards
    /// of the same column otherwise stand exactly above each other.
    override func shouldUpdateFocus(in context: UIFocusUpdateContext) -> Bool {
        guard context.focusHeading == .up, let focusAbove, let index = focusedIndex, index < layout.metrics.columnCount,
              let cell = context.previouslyFocusedItem as? TVCardCell, let next = context.nextFocusedItem, !(next is TVCardCell),
              let container = next.parentFocusEnvironment?.focusItemContainer else { return super.shouldUpdateFocus(in: context) }
        let found = container.coordinateSpace.convert(next.frame, to: self), card = cell.convert(cell.bounds, to: self)
        guard found.maxY < 0, abs(found.midX - card.midX) > 1 else { return super.shouldUpdateFocus(in: context) }
        focusAbove(index)
        return false
    }

    private func frame(at index: Int) -> CGRect {
        layout.metrics.frame(at: index, width: bounds.width, scale: traitCollection.displayScale)
    }

    private func updateGuides() {
        let metrics = layout.metrics, count = metrics.count, columns = metrics.columnCount
        // Outside the grid is above its first row.
        let row = focusedIndex.map { $0 / columns } ?? -1
        let above = focusedIndex.flatMap { row > 0 && $0 < count ? $0 - columns : nil }
        let target = above ?? columnAbove.map { min($0, count - 1) }
        between.isEnabled = appearance.isEnabled && count > 0 && target != nil
        if let target, between.isEnabled {
            let top = above == nil ? -metrics.rowSpacing : frame(at: target).maxY, bottom = above == nil ? 0 : metrics.top(of: row)
            move(betweenFrame, to: CGRect(x: 0, y: top, width: bounds.width, height: max(1, bottom - top - 1)))
            between.preferredFocusEnvironments = list.cellForItem(at: IndexPath(item: target, section: 0)).map { [$0] } ?? []
        }
        // There before focus comes to the row above it: a page scrolls to its
        // end when it finds nothing further down.
        let last = count - 1, isAboveGap = appearance.isEnabled && count % columns > 0 && row != metrics.rowCount - 1
        afterLast.isEnabled = isAboveGap
        if isAboveGap {
            let end = frame(at: last)
            let gap = CGRect(x: end.maxX + 1, y: end.minY, width: max(1, bounds.width - end.maxX - 1), height: end.height)
            move(afterLastFrame, to: isMirrored ? CGRect(x: 0, y: gap.minY, width: gap.width, height: gap.height) : gap)
            afterLast.preferredFocusEnvironments = list.cellForItem(at: IndexPath(item: last, section: 0)).map { [$0] } ?? []
        }
    }
}

private final class TVCardGridLayout: UICollectionViewLayout {
    var metrics = TVCardGridMetrics() {
        didSet {
            previous = oldValue
            invalidateLayout()
        }
    }
    private var previous = TVCardGridMetrics()

    override var flipsHorizontallyInOppositeLayoutDirection: Bool { true }
    override func shouldInvalidateLayout(forBoundsChange bounds: CGRect) -> Bool { bounds.width != collectionView?.bounds.width }
    override var collectionViewContentSize: CGSize { CGSize(width: collectionView?.bounds.width ?? 0, height: metrics.height) }

    override func layoutAttributesForItem(at path: IndexPath) -> UICollectionViewLayoutAttributes? {
        // The list takes its new titles after the grid is laid out. Until then
        // it traps without a place for the card with focus, which a shorter
        // grid no longer has.
        attributes(for: path, in: metrics) ?? attributes(for: path, in: previous)
    }

    private func attributes(for path: IndexPath, in metrics: TVCardGridMetrics) -> UICollectionViewLayoutAttributes? {
        guard path.item < metrics.count else { return nil }
        let attributes = UICollectionViewLayoutAttributes(forCellWith: path)
        attributes.frame = metrics.frame(
            at: path.item, width: collectionViewContentSize.width, scale: collectionView?.traitCollection.displayScale ?? 1
        )
        // A later card is drawn over the shadow of the one before it.
        attributes.zIndex = path.item
        return attributes
    }

    override func layoutAttributesForElements(in rect: CGRect) -> [UICollectionViewLayoutAttributes]? {
        guard let list = collectionView, list.numberOfSections > 0 else { return nil }
        let count = list.numberOfItems(inSection: 0)
        return metrics.items(in: metrics.rows(from: rect.minY, to: rect.maxY)).filter { $0 < count }
            .compactMap { layoutAttributesForItem(at: IndexPath(item: $0, section: 0)) }
    }
}

// MARK: - Cell

/// As large as the card's artwork, so the page rests where it does for a button
/// of that size. The caption is drawn below it.
private final class TVCardCell: UICollectionViewCell {
    let state = TVCardCellState()
    private(set) var id: AnyHashable?
    var revision = -1
    private var actions: () -> TVCardActions? = { nil }
    /// What the cell last drew. A new page often leaves it unchanged.
    private var face: (any Equatable)?
    private var appearance = TVCardGridView.Appearance(EnvironmentValues())
    /// Opens the menu while Select is held.
    private var hold: Task<Void, Never>?
    /// Play/Pause went down on this card.
    private var isPlayHeld = false
    private var menuID: UUID?
    /// A closed menu keeps its ID until the card's highlight has settled, a
    /// little after focus is back. The card takes presses again before that.
    private var menuTakesPresses: Bool { menuID != nil && !TVActionMenuPresenter.shared.isReturningFocus }

    /// The page keeps clear of the edges of the screen. A cell that knew of
    /// them would move its card off its place.
    override var safeAreaInsets: UIEdgeInsets { .zero }

    func show<Card: View & Equatable>(
        _ card: Card, id: AnyHashable, environment: EnvironmentValues, appearance: TVCardGridView.Appearance,
        actions: @escaping () -> TVCardActions?
    ) {
        if self.id != id { letGo() }
        self.actions = actions
        if self.id == id, face as? Card == card, self.appearance == appearance { return }
        self.id = id
        face = card
        self.appearance = appearance
        backgroundConfiguration = .clear()
        contentConfiguration = UIHostingConfiguration {
            Color.clear
                .overlay(alignment: .top) { card.fixedSize() }
                .ignoresSafeArea()
                .environment(\.self, environment)
        }
        .margins(.all, 0)
    }

    override func preferredLayoutAttributesFitting(
        _ attributes: UICollectionViewLayoutAttributes
    ) -> UICollectionViewLayoutAttributes { attributes }

    override func prepareForReuse() {
        super.prepareForReuse()
        face = nil
        revision = -1
        letGo()
        state.isFocused = false
    }

    /// The cell is about to show another card, or none. A press on this one
    /// must not reach that, and nor must its menu.
    private func letGo() {
        release()
        guard let menuID else { return }
        self.menuID = nil
        state.isMenuOpen = false
        TVActionMenuPresenter.shared.close(menuID)
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { TVActionMenuPresenter.shared.watchSelect() } else { letGo() }
    }

    // MARK: Focus and presses

    /// Nothing in a card takes focus, so there is nothing to look for in it.
    override var focusItemContainer: UIFocusItemContainer? { nil }

    override func didUpdateFocus(in context: UIFocusUpdateContext, with coordinator: UIFocusAnimationCoordinator) {
        super.didUpdateFocus(in: context, with: coordinator)
        state.isFocused = context.nextFocusedItem === self
        if !state.isFocused { release() }
    }

    /// A collection view gives up on a press held for longer than about 0.4
    /// seconds, before the menu opens. The cell times it instead.
    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let kinds = Set(presses.map(\.type))
        // The cell keeps focus under its menu until Select is let go.
        if menuTakesPresses { return }
        if kinds.contains(.select) {
            hold?.cancel()
            state.isPressed = true
            hold = Task { [weak self] in
                try? await Task.sleep(for: .seconds(TVCardMenu.holdDuration))
                guard !Task.isCancelled else { return }
                self?.openMenu()
            }
        } else if kinds.contains(.playPause), actions()?.play != nil {
            isPlayHeld = true
        } else {
            super.pressesBegan(presses, with: event)
        }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let kinds = Set(presses.map(\.type))
        if menuTakesPresses { return }
        if kinds.contains(.select) {
            let isClick = hold != nil
            releaseSelect()
            if isClick { actions()?.select() }
        } else if kinds.contains(.playPause), isPlayHeld {
            isPlayHeld = false
            actions()?.play?()
        } else {
            super.pressesEnded(presses, with: event)
        }
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let kinds = Set(presses.map(\.type))
        if kinds.contains(.select) {
            releaseSelect()
        } else if kinds.contains(.playPause), isPlayHeld {
            isPlayHeld = false
        } else {
            super.pressesCancelled(presses, with: event)
        }
    }

    private func release() {
        releaseSelect()
        isPlayHeld = false
    }

    private func releaseSelect() {
        hold?.cancel()
        hold = nil
        if state.isPressed { state.isPressed = false }
    }

    private func openMenu() {
        // With nothing to offer, holding does nothing. Letting go doesn't click.
        hold = nil
        guard let items = actions()?.menu(), !items.isEmpty else { return }
        let id = UUID()
        guard TVCardMenu.present(
            items, id: id, locale: appearance.locale, layoutDirection: appearance.layoutDirection,
            onFocusReturned: { [weak self] in
                guard let self, menuID == id else { return }
                menuID = nil
                state.isMenuOpen = false
            }
        ) else { return }
        menuID = id
        state.isPressed = false
        state.isMenuOpen = true
    }

    // MARK: Accessibility

    override var isAccessibilityElement: Bool { get { true } set {} }
    override var accessibilityTraits: UIAccessibilityTraits { get { .button } set {} }
    // Worked out when VoiceOver asks, not for every cell that scrolls in.
    override var accessibilityLabel: String? { get { actions()?.accessibilityLabel() } set {} }
    override var accessibilityIdentifier: String? { get { actions()?.accessibilityIdentifier } set {} }
    override var accessibilityCustomActions: [UIAccessibilityCustomAction]? {
        get {
            [UIAccessibilityCustomAction(name: AppLanguage.string(.detailMoreOptions, locale: appearance.locale)) { [weak self] _ in
                self?.openMenu()
                return true
            }]
        }
        set {}
    }

    override func accessibilityActivate() -> Bool {
        guard let actions = actions() else { return false }
        actions.select()
        return true
    }
}
#endif
