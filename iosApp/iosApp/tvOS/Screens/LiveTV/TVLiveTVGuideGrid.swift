#if os(tvOS)
import SwiftUI
import UIKit

/// The guide's rows: the channels, which stay in place, and their programs,
/// which scroll in time.
///
/// Both are collection views. In a SwiftUI grid every cell takes part in each
/// step of focus, whether it changes or not, and that alone took longer than a
/// frame. Here a step touches the cell it leaves and the one it enters. The
/// cells still draw SwiftUI views.
struct TVLiveTVGuideGrid: UIViewControllerRepresentable {
    /// A control of the grid that can have focus.
    enum Target: Hashable {
        case channel(String), block(String)

        var channelID: String {
            switch self {
            case .channel(let id): id
            case .block(let id): LiveTVGuideBlock.channelId(ofBlock: id)
            }
        }
    }

    static let channelColumnWidth: CGFloat = 340
    static let rowHeight: CGFloat = 84
    /// Between two cells, and between the channels and their programs.
    fileprivate static let gap = CGSize(width: 6, height: 10)
    fileprivate static let columnGap: CGFloat = 10
    fileprivate static let focusScale: CGFloat = 1.015

    static func width(of interval: TimeInterval) -> CGFloat {
        max(0, CGFloat(interval / 60) * 9)
    }

    let guide: LiveTVGuideWindow
    let store: LiveTVStore
    let format: LiveTVFormat
    let now: Date
    /// The block each channel shows now, by channel.
    let onNow: [String: String]
    let colorBy: LiveTVGuideColor
    let scroll: LiveTVGridScroll
    let focus: TVLiveTVGridFocus
    /// The row to rest at while nothing has brought one on screen: a list can
    /// begin far down the lineup.
    let restingRow: Int?
    @Binding var selection: LiveTVProgramSelection?
    let watch: (LiveTVChannel) -> Void
    /// Focus went to another cell, or left the grid.
    let onFocusMove: () -> Void

    func makeUIViewController(context: Context) -> TVLiveTVGridController {
        TVLiveTVGridController(grid: self, environment: context.environment)
    }

    func updateUIViewController(_ controller: TVLiveTVGridController, context: Context) {
        controller.update(self, environment: context.environment)
    }

    static func dismantleUIViewController(_ controller: TVLiveTVGridController, coordinator: ()) {
        controller.leave()
    }
}

/// Where focus is in the grid, which the focus system owns there.
@MainActor
@Observable
final class TVLiveTVGridFocus {
    /// Focus is somewhere in the grid. It changes only when focus enters or
    /// leaves, so a view can read it without being built on each step.
    fileprivate(set) var isInside = false
    /// The control that has focus.
    @ObservationIgnored fileprivate(set) var target: TVLiveTVGuideGrid.Target?
    /// Where focus enters the grid, from whichever side it comes.
    @ObservationIgnored var entry: TVLiveTVGuideGrid.Target?
    /// The time the viewer is looking at while focus is on a program.
    @ObservationIgnored var time: TVLiveTVTimeFocus?
    @ObservationIgnored fileprivate weak var controller: TVLiveTVGridController?

    /// Between two cells. Focus outside the grid does not follow a request made in it.
    func move(to target: TVLiveTVGuideGrid.Target) { controller?.moveFocus(to: target) }
    /// Shows the row of `target` near the top and the grid from `x` on, without
    /// moving focus.
    func show(_ target: TVLiveTVGuideGrid.Target, row: Int, x: CGFloat) { controller?.show(target, row: row, x: x) }
    func scrollToStart() { controller?.scrollToStart() }
    /// Moves the grid to the first row and the start of its time, in view.
    func glideToStart() async { await controller?.glideToStart() }
}

// MARK: - Controller

/// `vertical` scrolls the channels and programs, and `horizontal` in it the
/// programs. The focus system takes a held arrow over to scroll fast, which it
/// does well only in a view that scrolls one way. The collection views do not
/// scroll: they lie over the part on screen and draw what belongs there.
final class TVLiveTVGridController: UIViewController, UICollectionViewDelegate, UICollectionViewDataSource {
    private typealias Target = TVLiveTVGuideGrid.Target

    private var grid: TVLiveTVGuideGrid
    private var environment: EnvironmentValues
    /// The guide's rows with their short programs grouped, as they are drawn.
    private var rows: [LiveTVGuideChannelRow] = []
    private var rowIndex: [String: Int] = [:]
    /// Goes up when cells have to be set up again. The ones that wait off
    /// screen are set up as they appear.
    private var revision = 0
    /// The only cell that may take focus while the page moves it.
    private var claimed: Target?

    private let vertical = UIScrollView()
    private let horizontal = UIScrollView()
    private let programLayout = TVLiveTVProgramLayout()
    private let channelLayout = TVLiveTVChannelLayout()
    private lazy var channels = Self.collectionView(channelLayout)
    private lazy var programs = Self.collectionView(programLayout)
    private var channelSource: UICollectionViewDiffableDataSource<Int, String>!
    private var programSource: UICollectionViewDiffableDataSource<String, String>!
    private let nowLine = UIView()
    /// Asked for before the grid had a size.
    private var awaited: (target: Target, row: Int, x: CGFloat)?
    private let pageEnd = UIHostingController<TVLiveTVGridEnd?>(rootView: nil)
    /// Leads focus to `entry` from controls that stand to the side of it.
    private let entryGuide = UIFocusGuide()
    private struct Glide {
        let link: CADisplayLink
        let began: CFTimeInterval
        let top: CGFloat, time: CGFloat
        let done: CheckedContinuation<Void, Never>
    }
    private var glide: Glide?
    /// The rows that are not read yet, which can take focus like any other. So
    /// a held arrow has the whole lineup to go through, not the rows read.
    private let unreadLayout = TVLiveTVUnreadLayout()
    private lazy var unread = Self.collectionView(unreadLayout)
    /// The place in the lineup of the one with focus.
    private var unreadFocus: Int?
    private var reported: Range<Int>?
    private let hold = TVLibraryScroll()
    /// Focus left the cells for a held arrow, not for another control.
    private var isHeld = false

    init(grid: TVLiveTVGuideGrid, environment: EnvironmentValues) {
        self.grid = grid
        self.environment = environment
        super.init(nibName: nil, bundle: nil)
        grid.focus.controller = self
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    private static func collectionView(_ layout: UICollectionViewLayout) -> UICollectionView {
        let view = TVLiveTVCellList(frame: .zero, collectionViewLayout: layout)
        view.backgroundColor = .clear
        view.contentInsetAdjustmentBehavior = .never
        view.isScrollEnabled = false
        view.clipsToBounds = false
        return view
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        let channel = UICollectionView.CellRegistration<TVLiveTVGridCell, String> { [weak self] cell, _, id in
            self?.configure(cell, as: .channel(id))
        }
        let program = UICollectionView.CellRegistration<TVLiveTVGridCell, String> { [weak self] cell, _, id in
            self?.configure(cell, as: .block(id))
        }
        channelSource = UICollectionViewDiffableDataSource(collectionView: channels) {
            $0.dequeueConfiguredReusableCell(using: channel, for: $1, item: $2)
        }
        programSource = UICollectionViewDiffableDataSource(collectionView: programs) {
            $0.dequeueConfiguredReusableCell(using: program, for: $1, item: $2)
        }
        channels.delegate = self
        programs.delegate = self
        unread.register(TVLiveTVUnreadCell.self, forCellWithReuseIdentifier: "unread")
        unread.dataSource = self
        unread.delegate = self
        for scroll in [vertical, horizontal] {
            scroll.delegate = self
            scroll.showsVerticalScrollIndicator = false
            scroll.showsHorizontalScrollIndicator = false
        }
        // It keeps clear of the edges of the screen for all that is in it. A
        // cell that knew of them would move its content off its place.
        vertical.contentInsetAdjustmentBehavior = .always
        horizontal.contentInsetAdjustmentBehavior = .never
        // Behind the cells: their fill is thin enough to show the line, and
        // titles stay in front of it.
        nowLine.backgroundColor = UIColor(Color.red.opacity(0.85))
        nowLine.isUserInteractionEnabled = false
        horizontal.addSubview(nowLine)
        horizontal.addSubview(programs)
        vertical.addSubview(channels)
        vertical.addSubview(horizontal)
        vertical.addSubview(unread)
        pageEnd.view.backgroundColor = .clear
        addChild(pageEnd)
        vertical.addSubview(pageEnd.view)
        pageEnd.didMove(toParent: self)
        view.addSubview(vertical)
        view.addLayoutGuide(entryGuide)
        NSLayoutConstraint.activate([
            entryGuide.topAnchor.constraint(equalTo: view.topAnchor),
            entryGuide.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            entryGuide.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            entryGuide.heightAnchor.constraint(equalToConstant: 1),
        ])
        apply(replacing: nil)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let isFirst = vertical.bounds.isEmpty
        layOut()
        if isFirst, !vertical.bounds.isEmpty {
            scrollToStart()
            if let awaited { show(awaited.target, row: awaited.row, x: awaited.x) }
            awaited = nil
        }
        rest()
        follow()
    }

    /// The room of the scroll views. They go on under the edges of the screen,
    /// and what is in `vertical` has its origin inside them.
    private func layOut() {
        let column = TVLiveTVGuideGrid.channelColumnWidth, safe = view.safeAreaInsets
        let width = view.bounds.width - column, time = timeOffset
        vertical.frame = view.bounds
        horizontal.contentInset = isRightToLeft ? UIEdgeInsets(top: 0, left: safe.left, bottom: 0, right: 0)
            : UIEdgeInsets(top: 0, left: 0, bottom: 0, right: safe.right)
        horizontal.frame = CGRect(x: isRightToLeft ? -safe.left : column, y: 0, width: width, height: programLayout.rowsHeight)
        horizontal.contentSize = programLayout.collectionViewContentSize
        // Offsets count from the left, and time from the right in a mirrored grid.
        if timeOffset != time { scroll(toTime: time) }
        let x = TVLiveTVGuideGrid.width(of: grid.now.timeIntervalSince(grid.guide.start))
        nowLine.isHidden = grid.now < grid.guide.start || grid.now >= grid.guide.end
        nowLine.frame = CGRect(x: (isRightToLeft ? horizontal.contentSize.width - x : x) - 1.5, y: 0,
                               width: 3, height: programLayout.rowsHeight)
    }

    // MARK: Updates

    func update(_ new: TVLiveTVGuideGrid, environment: EnvironmentValues) {
        let old = grid
        grid = new
        self.environment = environment
        new.focus.controller = self
        guard isViewLoaded else { return }
        apply(replacing: old)
        rest()
        updateEntryGuide()
    }

    private var isRightToLeft: Bool { environment.layoutDirection == .rightToLeft }
    private var isEnabled: Bool { environment.isEnabled }

    private func apply(replacing old: TVLiveTVGuideGrid?) {
        let direction: UISemanticContentAttribute = isRightToLeft ? .forceRightToLeft : .forceLeftToRight
        for list in [view!, vertical, horizontal, channels, programs, unread] where list.semanticContentAttribute != direction {
            list.semanticContentAttribute = direction
        }
        channelLayout.isRightToLeft = isRightToLeft
        unreadLayout.isRightToLeft = isRightToLeft
        programLayout.isRightToLeft = isRightToLeft
        let isNewGuide = old == nil || old?.guide != grid.guide
        let held = isNewGuide ? heldRow(in: old) : nil
        if isNewGuide {
            // A data source refuses two cells with one id, which a guide's
            // source can send.
            rows = grid.guide.rows.map { row in
                var row = row, seen = Set<String>()
                row.blocks = row.gridBlocks(shorterThan: LiveTVGuideBlock.shortProgram).filter { seen.insert($0.id).inserted }
                return row
            }
            rowIndex = Dictionary(uniqueKeysWithValues: rows.enumerated().map { ($1.id, $0) })
            programLayout.set(rows: rows, startOffset: grid.guide.startOffset, start: grid.guide.start, end: grid.guide.end)
            channelLayout.set(count: rows.count, startOffset: grid.guide.startOffset)
            applySnapshots()
            let end = grid.guide.startOffset + rows.count
            // Without a total nothing reads the rows above for these cells.
            let first = grid.guide.totalChannels == nil ? 0 : grid.guide.startOffset
            let total = max(grid.guide.totalChannels ?? 0, end)
            let isLonger = total != unreadLayout.count
            unreadLayout.set(count: total, read: first..<end)
            if isLonger { unread.reloadData() }
            reported = nil
        }
        if isNewGuide || old?.onNow != grid.onNow || old?.format != grid.format || old?.colorBy != grid.colorBy {
            revision += 1
            for case let cell as TVLiveTVGridCell in channels.visibleCells + programs.visibleCells { refresh(cell) }
        }
        layOut()
        follow()
        if let held { hold(held) }
        // A list that starts over can end above the place on screen.
        let room = vertical.bounds.inset(by: vertical.adjustedContentInset).height
        let last = max(0, vertical.contentSize.height - room)
        if isNewGuide, !vertical.bounds.isEmpty, vertical.contentOffset.y > last { vertical.contentOffset.y = last }
        if isNewGuide { focusReadRow() }
    }

    /// The row with focus has been read: focus goes to its program at the
    /// viewer's time, or to its channel.
    private func focusReadRow() {
        guard let place = unreadFocus, rows.indices.contains(place - grid.guide.startOffset) else { return }
        unreadFocus = nil
        view.layoutIfNeeded()
        let row = rows[place - grid.guide.startOffset]
        if let time = grid.focus.time?.time,
           let there = TVLiveTVTimeFocus(time: max(time, grid.guide.start)).target(in: row.blocks[...]), cell(for: .block(there)) != nil {
            moveFocus(to: .block(there))
        } else {
            moveFocus(to: .channel(row.id))
        }
    }

    /// The row the viewer is at and its place in the lineup: the one with
    /// focus, else the first on screen.
    private func heldRow(in old: TVLiveTVGuideGrid?) -> (id: String, place: Int, offset: CGFloat)? {
        guard let old, !rows.isEmpty, vertical.bounds.minY > 0 || grid.focus.isInside else { return nil }
        let top = Int(vertical.bounds.minY / TVLiveTVGuideGrid.rowHeight) - old.guide.startOffset
        guard let index = grid.focus.target.flatMap({ rowIndex[$0.channelID] }) ?? (rows.indices.contains(top) ? top : nil)
        else { return nil }
        return (rows[index].id, old.guide.startOffset + index, vertical.contentOffset.y)
    }

    /// Rows can come and go above it, as the channels that show one kind of
    /// program do. Neither focus nor the list follows by itself.
    /// `offset` is from before the list changed its size, which can cut the
    /// offset short by itself.
    private func hold(_ row: (id: String, place: Int, offset: CGFloat)) {
        guard let index = rowIndex[row.id] else { return }
        let moved = grid.guide.startOffset + index - row.place
        guard moved != 0 else { return }
        let inset = vertical.adjustedContentInset
        let last = max(-inset.top, vertical.contentSize.height + inset.bottom - vertical.bounds.height)
        vertical.contentOffset.y = min(last, max(-inset.top, row.offset + CGFloat(moved) * TVLiveTVGuideGrid.rowHeight))
    }

    private func applySnapshots() {
        var channel = NSDiffableDataSourceSnapshot<Int, String>()
        channel.appendSections([0])
        channel.appendItems(rows.map(\.id))
        channelSource.apply(channel, animatingDifferences: false)
        var program = NSDiffableDataSourceSnapshot<String, String>()
        program.appendSections(rows.map(\.id))
        for row in rows { program.appendItems(row.blocks.map(\.id), toSection: row.id) }
        programSource.apply(program, animatingDifferences: false)
    }

    // MARK: Cells

    private func block(_ id: String) -> (row: LiveTVGuideChannelRow, block: LiveTVGuideBlock)? {
        guard let index = rowIndex[LiveTVGuideBlock.channelId(ofBlock: id)],
              let block = rows[index].blocks.first(where: { $0.id == id }) else { return nil }
        return (rows[index], block)
    }

    private func refresh(_ cell: TVLiveTVGridCell) {
        if let target = cell.target, cell.revision != revision { configure(cell, as: target) }
    }

    func collectionView(_ collectionView: UICollectionView, willDisplay cell: UICollectionViewCell, forItemAt indexPath: IndexPath) {
        guard let cell = cell as? TVLiveTVGridCell else { return }
        refresh(cell)
        if collectionView === programs { placeLabel(of: cell) }
    }

    private func configure(_ cell: TVLiveTVGridCell, as target: Target) {
        cell.revision = revision
        cell.controller = self
        switch target {
        case .channel(let id):
            guard let index = rowIndex[id] else { return }
            cell.show(.channel(TVLiveTVChannelFace(channel: rows[index].channel)), as: target)
        case .block(let id):
            guard let (row, block) = block(id) else { return }
            cell.show(.program(TVLiveTVProgramFace(
                block: block, channel: row.channel, isNow: grid.onNow[row.id] == id,
                tint: grid.colorBy.tint(of: block, on: row.channel), format: grid.format, place: cell.place
            )), as: target)
            placeLabel(of: cell)
        }
    }

    /// Pins the label of a cell the leading edge passes through. Focus makes
    /// the cell larger, and more of it is past the edge then.
    private func placeLabel(of cell: TVLiveTVGridCell) {
        let past = isRightToLeft ? cell.frame.maxX - horizontal.bounds.maxX : horizontal.bounds.minX - cell.frame.minX
        let scale = cell.target == grid.focus.target ? TVLiveTVGuideGrid.focusScale : 1, middle = cell.frame.width / 2
        cell.pinLabel(past: max(0, middle - (middle - past) / scale))
    }

    // MARK: Scrolling

    /// How far the programs are scrolled in time.
    private var timeOffset: CGFloat {
        isRightToLeft ? horizontal.contentSize.width - horizontal.bounds.maxX : horizontal.bounds.minX
    }

    private func scroll(toTime time: CGFloat) {
        let room = horizontal.bounds.inset(by: horizontal.contentInset).width
        let leading = min(max(0, time), max(0, horizontal.contentSize.width - room))
        horizontal.contentOffset.x = isRightToLeft
            ? horizontal.contentSize.width - horizontal.bounds.width - leading : leading
    }

    private func scroll(toRow row: Int) {
        let room = vertical.bounds.inset(by: vertical.adjustedContentInset).height
        let top = CGFloat(max(0, row - 2)) * TVLiveTVGuideGrid.rowHeight
        vertical.contentOffset.y = min(top, max(0, vertical.contentSize.height - room))
    }

    func scrollToStart() { scroll(toTime: 0) }

    /// From far down only the last rows go by, so it takes as long from
    /// anywhere. Every frame is a scroll of its own: the cells on the way are
    /// only set up as the lists are laid over them.
    func glideToStart() async {
        endGlide()
        view.layoutIfNeeded()
        let top = min(vertical.contentOffset.y, 12 * TVLiveTVGuideGrid.rowHeight), time = timeOffset
        guard view.window != nil, !vertical.bounds.isEmpty, !UIAccessibility.isReduceMotionEnabled, top > 1 || time > 1
        else { return }
        vertical.contentOffset.y = top
        await withCheckedContinuation { done in
            let link = CADisplayLink(target: self, selector: #selector(stepGlide))
            glide = Glide(link: link, began: CACurrentMediaTime(), top: top, time: time, done: done)
            link.add(to: .main, forMode: .common)
        }
    }

    @objc private func stepGlide(_ link: CADisplayLink) {
        guard let glide else { return link.invalidate() }
        let part = min(1, max(0, (link.targetTimestamp - glide.began) / 0.55))
        let left = 1 - part * part * (3 - 2 * part)
        // The focus system scrolls to what has focus.
        guard !grid.focus.isInside, view.window != nil else { return endGlide() }
        vertical.contentOffset.y = glide.top * left
        scroll(toTime: glide.time * left)
        if part == 1 { endGlide() }
    }

    private func endGlide() {
        guard let ended = glide else { return }
        glide = nil
        ended.link.invalidate()
        ended.done.resume()
    }

    func show(_ target: TVLiveTVGuideGrid.Target, row: Int, x: CGFloat) {
        view.layoutIfNeeded()
        guard !vertical.bounds.isEmpty else { return awaited = (target, row, x) }
        // Focus can be back on it already. The viewer finds the grid as they left it then.
        let seen = vertical.bounds.inset(by: vertical.adjustedContentInset)
        if target == grid.focus.target, let frame = cell(for: target)?.frame,
           frame.minY >= seen.minY, frame.maxY <= seen.maxY { return }
        scroll(toTime: x)
        scroll(toRow: row)
        view.layoutIfNeeded()
    }

    /// Nothing else brings rows on screen while focus is not in a guide that
    /// begins far down the list.
    private func rest() {
        guard let row = grid.restingRow, !grid.focus.isInside, !isHeld, !vertical.bounds.isEmpty,
              vertical.bounds.minY < CGFloat(grid.guide.startOffset) * TVLiveTVGuideGrid.rowHeight else { return }
        scroll(toRow: row)
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        if scrollView === vertical, isHeld, glide == nil, !UIAccessibility.isReduceMotionEnabled {
            hold.advance(vertical, time: CACurrentMediaTime())
        }
        if scrollView === vertical || scrollView === horizontal { follow() }
    }

    /// Lays the collection views over what is on screen, and a little more for
    /// focus to move to.
    private func follow() {
        guard !vertical.bounds.isEmpty else { return }
        placePageEnd()
        placeUnread()
        let step = TVLiveTVGuideGrid.width(of: LiveTVGuideLoader.step)
        let part = CGRect(x: horizontal.bounds.minX, y: vertical.bounds.minY,
                          width: horizontal.bounds.width, height: vertical.bounds.height)
            .insetBy(dx: -TVLiveTVGuideGrid.gap.width, dy: -TVLiveTVGuideGrid.rowHeight)
            .intersection(CGRect(origin: .zero, size: programLayout.collectionViewContentSize))
        guard !part.isNull else { return }
        programs.frame = part
        programs.contentOffset = part.origin
        channels.frame = CGRect(x: isRightToLeft ? horizontal.frame.maxX : 0, y: part.minY,
                                width: TVLiveTVGuideGrid.channelColumnWidth, height: part.height)
        channels.contentOffset.y = part.minY
        guard timeOffset != grid.scroll.x || grid.scroll.window.stepCount == 0 else { return }
        for case let cell as TVLiveTVGridCell in programs.visibleCells { placeLabel(of: cell) }
        grid.scroll.update(x: timeOffset, viewportWidth: horizontal.bounds.width, stepWidth: step)
    }

    /// Covers what is on screen of the rows that are not read, above the ones
    /// that are or below them, and says which rows are on screen.
    private func placeUnread() {
        let seen = vertical.bounds.insetBy(dx: 0, dy: -TVLiveTVGuideGrid.rowHeight)
        let top = max(0, seen.minY), bottom = min(unreadLayout.rowsHeight, seen.maxY)
        let read = unreadLayout.read
        let firstRead = CGFloat(read.lowerBound) * TVLiveTVGuideGrid.rowHeight
        let lastRead = CGFloat(read.upperBound) * TVLiveTVGuideGrid.rowHeight
        let from = top < firstRead ? top : max(top, lastRead), to = top < firstRead ? min(bottom, firstRead) : bottom
        unread.isHidden = to <= from
        if to > from {
            let safe = view.safeAreaInsets
            unread.frame = CGRect(x: 0, y: from, width: view.bounds.width - safe.left - safe.right, height: to - from)
            unread.contentOffset.y = from
        }
        let onScreen = unreadLayout.rows(in: vertical.bounds)
        guard grid.guide.totalChannels != nil, onScreen != reported else { return }
        reported = onScreen
        // Not while SwiftUI updates the grid: the store tells its views at once.
        DispatchQueue.main.async { [weak self] in
            guard let self, reported == onScreen else { return }
            grid.store.guideShows(onScreen)
        }
    }

    /// The end of the rows read so far asks for the next ones as it comes near.
    private func placePageEnd() {
        let isNear = grid.guide.totalChannels == nil && grid.guide.hasMoreChannels
            && vertical.bounds.maxY >= programLayout.rowsHeight - 5 * TVLiveTVGuideGrid.rowHeight
        let content = isNear ? TVLiveTVGridEnd(
            count: rows.count, locale: environment.locale, isEnabled: isEnabled, store: grid.store
        ) : nil
        if pageEnd.rootView != content { pageEnd.rootView = content }
        let below = unreadLayout.rowsHeight + SiloTheme.largePadding
        let safe = view.safeAreaInsets, width = view.bounds.width - safe.left - safe.right
        pageEnd.view.frame = CGRect(x: 0, y: below, width: width, height: TVLiveTVGridEnd.height)
        let size = CGSize(width: width, height: below + (isNear ? TVLiveTVGridEnd.height : 0))
        if vertical.contentSize != size { vertical.contentSize = size }
    }

    // MARK: Focus

    override var preferredFocusEnvironments: [UIFocusEnvironment] {
        (claimed ?? grid.focus.entry).flatMap(cell(for:)).map { [$0] } ?? super.preferredFocusEnvironments
    }

    /// The cell of a control on screen. A few more are built than can be seen.
    private func cell(for target: Target) -> UICollectionViewCell? {
        let cell = switch target {
        case .channel(let id): channelSource.indexPath(for: id).flatMap(channels.cellForItem)
        case .block(let id): programSource.indexPath(for: id).flatMap(programs.cellForItem)
        }
        guard let cell, cell.convert(cell.bounds, to: vertical).intersects(vertical.bounds) else { return nil }
        return cell
    }

    func moveFocus(to target: TVLiveTVGuideGrid.Target) {
        guard isEnabled, grid.focus.target != target, cell(for: target) != nil,
              let system = UIFocusSystem.focusSystem(for: view) else { return }
        claimed = target
        system.requestFocusUpdate(to: self)
        system.updateFocusIfNeeded()
        claimed = nil
    }

    /// Up and Down lead to the program at the same time on the next channel,
    /// however wide it is, and Left to the program's own channel. The focus
    /// system makes every move itself: it is only given one place to go.
    private func canFocus(_ target: Target) -> Bool {
        guard isEnabled else { return false }
        if let claimed { return target == claimed }
        if let current = grid.focus.target {
            if case .channel = current, case .channel = target { return true }
            if current.channelID == target.channelID { return true }
            if case .channel = current { return false }
        } else if unreadFocus != nil, grid.focus.time == nil {
            if case .channel = target { return true }
            return false
        } else if !grid.focus.isInside, let entry = grid.focus.entry, cell(for: entry) != nil {
            return target == entry
        } else if grid.focus.entry == nil, UIFocusSystem.focusSystem(for: view)?.focusedItem == nil {
            // Focus is nowhere as the page opens, and the focus system picks a
            // place itself. In a mirrored guide it took a cell here, and its
            // scroll to that cell went on after the page had shown the right one.
            return false
        }
        // A held arrow can leave the cell it was on behind, and focus is on no
        // cell of the grid then. The viewer is still at the same time.
        guard let time = grid.focus.time?.time else { return true }
        guard case .block(let id) = target else { return false }
        // The clock can move the guide on past the time of a program that is still on.
        guard let row = block(id)?.row,
              let there = TVLiveTVTimeFocus(time: max(time, grid.guide.start)).target(in: row.blocks[...]),
              let frame = programSource.indexPath(for: there).flatMap(programLayout.layoutAttributesForItem)?.frame,
              frame.maxX > horizontal.bounds.minX, frame.minX < horizontal.bounds.maxX else { return true }
        return id == there
    }

    private func target(in list: UICollectionView, at path: IndexPath) -> Target? {
        if list === unread { return nil }
        return list === channels ? channelSource.itemIdentifier(for: path).map(Target.channel)
            : programSource.itemIdentifier(for: path).map(Target.block)
    }

    func collectionView(_ collectionView: UICollectionView, canFocusItemAt indexPath: IndexPath) -> Bool {
        if collectionView === unread {
            guard isEnabled, claimed == nil, !unreadLayout.read.contains(indexPath.item) else { return false }
            // From the controls, focus goes to the entry.
            return grid.focus.isInside || isHeld || grid.focus.entry.flatMap(cell(for:)) == nil
        }
        return target(in: collectionView, at: indexPath).map(canFocus) ?? false
    }

    func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int { unreadLayout.count }

    func collectionView(_ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
        collectionView.dequeueReusableCell(withReuseIdentifier: "unread", for: indexPath)
    }

    /// The grid goes, with focus in it or not. The next one starts anew.
    func leave() {
        endGlide()
        guard grid.focus.controller === self else { return }
        grid.focus.target = nil
        grid.focus.isInside = false
        entryGuide.preferredFocusEnvironments = []
    }

    override func didUpdateFocus(in context: UIFocusUpdateContext, with coordinator: UIFocusAnimationCoordinator) {
        super.didUpdateFocus(in: context, with: coordinator)
        let isInside = context.nextFocusedItem.map { contains($0) } ?? false
        // Its menu has focus for the cell, which gets it back.
        if !isInside, (context.previouslyFocusedItem as? TVLiveTVGridCell)?.isMenuOpen == true { return }
        let cell = context.nextFocusedItem as? TVLiveTVGridCell
        let target = isInside ? cell?.target : nil, moved = target != grid.focus.target
        grid.focus.target = target
        unreadFocus = isInside ? (context.nextFocusedItem as? TVLiveTVUnreadCell).flatMap(unread.indexPath)?.item : nil
        // tvOS takes focus off the cells for a held arrow, without a direction.
        // So do the details and the player, which cover the page.
        let isOnCell = cell != nil || unreadFocus != nil
        if !isOnCell, context.previouslyFocusedItem is TVLiveTVGridCell || context.previouslyFocusedItem is TVLiveTVUnreadCell {
            isHeld = context.focusHeading.isEmpty && isEnabled && presentedViewController == nil
            if isHeld { hold.leftGrid(at: vertical.contentOffset.y, time: CACurrentMediaTime()) }
        } else if isOnCell || context.nextFocusedItem != nil {
            isHeld = false
        }
        if !isHeld { hold.reset() }
        for case let cell as TVLiveTVGridCell in [context.previouslyFocusedItem, context.nextFocusedItem] {
            if case .block = cell.target { placeLabel(of: cell) }
        }
        if grid.focus.isInside != isInside { grid.focus.isInside = isInside }
        updateEntryGuide()
        if moved { grid.onFocusMove() }
    }

    private func updateEntryGuide() {
        entryGuide.isEnabled = isEnabled && !grid.focus.isInside
        entryGuide.preferredFocusEnvironments = [self]
    }

    // MARK: Actions

    fileprivate func select(_ target: TVLiveTVGuideGrid.Target) {
        switch target {
        case .channel(let id):
            if let index = rowIndex[id] { grid.watch(rows[index].channel) }
        case .block(let id):
            guard let (row, block) = block(id) else { return }
            let now = grid.store.serverNow
            if grid.store.usesLiveGuide && !(block.start <= now && now < block.end) {
                grid.selection = LiveTVProgramSelection(channel: row.channel, block: block)
            } else {
                grid.watch(row.channel)
            }
        }
    }

    /// Opens the menu of a cell beside it. False when there is none to show.
    fileprivate func openMenu(
        of target: TVLiveTVGuideGrid.Target, id: UUID, onFocusReturned: @escaping () -> Void
    ) -> Bool {
        let channel: LiveTVChannel, block: LiveTVGuideBlock?
        switch target {
        case .channel(let id):
            guard let index = rowIndex[id] else { return false }
            channel = rows[index].channel
            block = grid.onNow[id] == nil ? nil : grid.store.nowAndNext(for: id).now
        case .block(let id):
            guard let found = self.block(id) else { return false }
            (channel, block) = (found.row.channel, found.block)
        }
        let actions = TVCardMenuAction.liveTV(channel: channel, store: grid.store, locale: grid.format.locale, details: block.map { block in
            { [weak self] in self?.grid.selection = LiveTVProgramSelection(channel: channel, block: block) }
        })
        return TVCardMenu.present(
            actions, id: id, locale: grid.format.locale, layoutDirection: environment.layoutDirection
        ) { [weak self] in
            onFocusReturned()
            self?.menuClosed()
        }
    }

    /// A choice in the menu can lead focus on to another screen.
    private func menuClosed() {
        guard grid.focus.controller === self, grid.focus.isInside,
              UIFocusSystem.focusSystem(for: view)?.focusedItem.map({ contains($0) }) != true else { return }
        grid.focus.target = nil
        grid.focus.isInside = false
        updateEntryGuide()
        grid.onFocusMove()
    }
}

extension TVCardMenuAction {
    /// The long-press menu of a channel or a program, in the guide and On Now.
    @MainActor
    static func liveTV(
        channel: LiveTVChannel, store: LiveTVStore, locale: Locale, details: (() -> Void)?
    ) -> [TVCardMenuAction] {
        let favorite = TVCardMenuAction(
            title: AppLanguage.string(channel.favorite ? .tvMenuRemoveFavorite : .tvMenuAddFavorite, locale: locale),
            systemImage: channel.favorite ? "star.slash" : "star"
        ) {
            Task { await store.setFavorite(channelId: channel.id, favorite: !channel.favorite) }
        }
        guard let details else { return [favorite] }
        return [
            TVCardMenuAction(title: AppLanguage.string(.tvMenuDetails, locale: locale), systemImage: "info.circle", action: details),
            favorite,
        ]
    }
}

/// A list that something else scrolls. The focus system hands a held arrow to
/// the innermost list that is long enough, even one with scrolling disabled,
/// and stops there. The focus system does not see this one as a list. It gets
/// the cells on screen, and no others: a list builds what it is asked for.
final class TVLiveTVCellList: UICollectionView {
    private final class Cells: NSObject, UIFocusItemContainer {
        private weak var list: TVLiveTVCellList?

        init(of list: TVLiveTVCellList) { self.list = list }

        var coordinateSpace: UICoordinateSpace { list ?? UIView() }
        func focusItems(in rect: CGRect) -> [UIFocusItem] {
            guard let list, rect.intersects(list.bounds) else { return [] }
            return list.focusItems(in: rect.intersection(list.bounds))
        }
    }

    private lazy var cells = Cells(of: self)

    override var focusItemContainer: UIFocusItemContainer? { cells }
}

/// What a hosting controller of its own does not get from the page around it
/// is handed on here.
private struct TVLiveTVGridEnd: View, Equatable {
    /// Holds a spinner, or a button to try again.
    static let height: CGFloat = 100

    let count: Int
    let locale: Locale
    let isEnabled: Bool
    let store: LiveTVStore

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.count == rhs.count && lhs.locale == rhs.locale && lhs.isEnabled == rhs.isEnabled
    }

    var body: some View {
        LiveTVPageEnd(store: store, view: .fullGuide, count: count)
            .frame(maxHeight: .infinity, alignment: .top)
            .environment(\.locale, locale)
            .disabled(!isEnabled)
    }
}

// MARK: - Layout

/// Rows of one height, each at its place in the whole lineup, so that earlier
/// ones can arrive above the viewer without moving anything. While new rows
/// arrive, the collection view can still ask for as many as it had.
private class TVLiveTVRowLayout: UICollectionViewLayout {
    fileprivate(set) var startOffset = 0
    fileprivate(set) var count = 0
    /// The places are mirrored here: the collection view leaves them as they are.
    var isRightToLeft = false { didSet { if isRightToLeft != oldValue { invalidateLayout() } } }

    /// Down to the last row. Every row has its place, read or not.
    var rowsHeight: CGFloat { CGFloat(startOffset + count) * TVLiveTVGuideGrid.rowHeight }

    func y(ofRow row: Int) -> CGFloat { CGFloat(startOffset + row) * TVLiveTVGuideGrid.rowHeight }

    func rows(in rect: CGRect) -> Range<Int> {
        guard rect.minY.isFinite, rect.maxY.isFinite else { return 0..<0 }
        let first = Int((rect.minY / TVLiveTVGuideGrid.rowHeight).rounded(.down)) - startOffset
        let last = Int((rect.maxY / TVLiveTVGuideGrid.rowHeight).rounded(.up)) - startOffset
        let lower = min(max(0, first), count)
        return lower..<max(lower, min(count, last))
    }
}

private final class TVLiveTVChannelLayout: TVLiveTVRowLayout {
    func set(count: Int, startOffset: Int) {
        self.count = count
        self.startOffset = startOffset
        invalidateLayout()
    }

    override var collectionViewContentSize: CGSize { CGSize(width: TVLiveTVGuideGrid.channelColumnWidth, height: rowsHeight) }

    override func layoutAttributesForItem(at path: IndexPath) -> UICollectionViewLayoutAttributes? {
        let attributes = UICollectionViewLayoutAttributes(forCellWith: path)
        let gap = TVLiveTVGuideGrid.columnGap
        attributes.frame = CGRect(x: isRightToLeft ? gap : 0, y: y(ofRow: path.item),
                                  width: TVLiveTVGuideGrid.channelColumnWidth - gap, height: TVLiveTVGuideGrid.rowHeight)
            .insetBy(dx: 0, dy: TVLiveTVGuideGrid.gap.height / 2)
        return attributes
    }

    override func layoutAttributesForElements(in rect: CGRect) -> [UICollectionViewLayoutAttributes]? {
        rows(in: rect).filter { $0 < collectionView?.numberOfItems(inSection: 0) ?? 0 }
            .compactMap { layoutAttributesForItem(at: IndexPath(item: $0, section: 0)) }
    }
}

/// The rows that are not read yet, by their place in the whole lineup.
private final class TVLiveTVUnreadLayout: TVLiveTVRowLayout {
    private(set) var read = 0..<0

    func set(count: Int, read: Range<Int>) {
        self.count = count
        self.read = read
        invalidateLayout()
    }

    override var collectionViewContentSize: CGSize { CGSize(width: collectionView?.bounds.width ?? 0, height: rowsHeight) }

    override func shouldInvalidateLayout(forBoundsChange bounds: CGRect) -> Bool { bounds.width != collectionView?.bounds.width }

    override func layoutAttributesForItem(at path: IndexPath) -> UICollectionViewLayoutAttributes? {
        let attributes = UICollectionViewLayoutAttributes(forCellWith: path)
        attributes.frame = CGRect(x: 0, y: y(ofRow: path.item), width: collectionViewContentSize.width, height: TVLiveTVGuideGrid.rowHeight)
            .insetBy(dx: 0, dy: TVLiveTVGuideGrid.gap.height / 2)
        return attributes
    }

    override func layoutAttributesForElements(in rect: CGRect) -> [UICollectionViewLayoutAttributes]? {
        rows(in: rect).filter { !read.contains($0) && $0 < collectionView?.numberOfItems(inSection: 0) ?? 0 }
            .compactMap { layoutAttributesForItem(at: IndexPath(item: $0, section: 0)) }
    }
}

/// A section for each channel, its programs as wide as they are long.
private final class TVLiveTVProgramLayout: TVLiveTVRowLayout {
    private var guideRows: [LiveTVGuideChannelRow] = []
    private var start = Date.distantPast
    private var end = Date.distantPast

    func set(rows: [LiveTVGuideChannelRow], startOffset: Int, start: Date, end: Date) {
        guideRows = rows
        count = rows.count
        self.startOffset = startOffset
        self.start = start
        self.end = end
        invalidateLayout()
    }

    private func x(_ date: Date) -> CGFloat { TVLiveTVGuideGrid.width(of: date.timeIntervalSince(start)) }

    override var collectionViewContentSize: CGSize { CGSize(width: x(end), height: rowsHeight) }

    override func layoutAttributesForItem(at path: IndexPath) -> UICollectionViewLayoutAttributes? {
        guard guideRows.indices.contains(path.section), guideRows[path.section].blocks.indices.contains(path.item) else { return nil }
        let block = guideRows[path.section].blocks[path.item]
        let attributes = UICollectionViewLayoutAttributes(forCellWith: path)
        // The shortest program can have focus too, on the way to the next channel.
        let gap = TVLiveTVGuideGrid.gap, width = max(gap.width + 1, x(block.end) - x(block.start))
        attributes.frame = CGRect(x: isRightToLeft ? x(end) - x(block.end) : x(block.start), y: y(ofRow: path.section),
                                  width: width, height: TVLiveTVGuideGrid.rowHeight).insetBy(dx: gap.width / 2, dy: gap.height / 2)
        return attributes
    }

    override func layoutAttributesForElements(in rect: CGRect) -> [UICollectionViewLayoutAttributes]? {
        let from = isRightToLeft ? x(end) - rect.maxX : rect.minX, to = from + rect.width
        guard let list = collectionView else { return nil }
        return rows(in: rect).filter { $0 < list.numberOfSections }.flatMap { row in
            guideRows[row].blocks.indices.prefix(list.numberOfItems(inSection: row)).compactMap { item in
                let block = guideRows[row].blocks[item]
                guard x(block.end) > from, x(block.start) < to else { return nil }
                return layoutAttributesForItem(at: IndexPath(item: item, section: row))
            }
        }
    }
}

// MARK: - Cells

/// Where a program's label stands in its cell.
@MainActor
@Observable
final class TVLiveTVLabelPlace {
    /// How much of the cell is past the leading edge.
    fileprivate(set) var hidden: CGFloat = 0
    /// The label fits beside that on one line, so it only has to move. Any
    /// other is laid out again in the room it has left, on each frame.
    fileprivate(set) var hasRoom = true
}

/// A channel and its programs while they are read.
private final class TVLiveTVUnreadCell: UICollectionViewCell {
    private let channel = UIView(), programs = UIView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        for part in [channel, programs] {
            part.layer.cornerRadius = 12
            part.layer.cornerCurve = .continuous
            contentView.addSubview(part)
        }
        fill()
        isAccessibilityElement = true
        accessibilityLabel = AppLanguage.string(.commonLoading)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let column = TVLiveTVGuideGrid.channelColumnWidth, gap = TVLiveTVGuideGrid.columnGap
        let isMirrored = effectiveUserInterfaceLayoutDirection == .rightToLeft, rest = max(0, bounds.width - column)
        channel.frame = CGRect(x: isMirrored ? rest + gap : 0, y: 0, width: column - gap, height: bounds.height)
        programs.frame = CGRect(x: isMirrored ? 0 : column, y: 0, width: rest, height: bounds.height)
    }

    override func didUpdateFocus(in context: UIFocusUpdateContext, with coordinator: UIFocusAnimationCoordinator) {
        super.didUpdateFocus(in: context, with: coordinator)
        fill()
    }

    private func fill() {
        channel.backgroundColor = UIColor(white: 1, alpha: isFocused ? 0.3 : 0.06)
        programs.backgroundColor = UIColor(white: 1, alpha: isFocused ? 0.2 : 0.06)
    }

    override var focusItemContainer: UIFocusItemContainer? { nil }
}

private final class TVLiveTVGridCell: UICollectionViewCell {
    enum Face: Equatable {
        case channel(TVLiveTVChannelFace), program(TVLiveTVProgramFace)
    }

    private(set) var target: TVLiveTVGuideGrid.Target?
    var revision = 0
    let place = TVLiveTVLabelPlace()
    /// What the cell last drew, so it is set up again only for a change.
    private var face: Face?
    private var labelWidth: CGFloat?
    weak var controller: TVLiveTVGridController?
    /// Opens the menu while Select is held.
    private var hold: Task<Void, Never>?
    private var menuID: UUID?
    /// The cell stays drawn with focus until the menu gives it back.
    var isMenuOpen: Bool { menuID != nil }

    func show(_ face: Face, as target: TVLiveTVGuideGrid.Target) {
        if self.target != target { letGo() }
        self.target = target
        guard self.face != face else { return }
        self.face = face
        labelWidth = nil
        pinLabel(past: 0)
        isAccessibilityElement = true
        accessibilityTraits = .button
        setNeedsUpdateConfiguration()
    }

    /// Keeps the label in the visible part of the cell.
    func pinLabel(past width: CGFloat) {
        guard width != place.hidden, case .program(let face) = face else { return }
        if width > 0, labelWidth == nil { labelWidth = face.labelWidth }
        // Bold text is wider than what was measured.
        let hasRoom = width == 0 || bounds.width - width >= labelWidth ?? 0 && !UIAccessibility.isBoldTextEnabled
        if hasRoom != place.hasRoom { place.hasRoom = hasRoom }
        place.hidden = width
    }

    override func updateConfiguration(using state: UICellConfigurationState) {
        backgroundConfiguration = .clear()
        guard let face else { return }
        let isFocused = state.isFocused || isMenuOpen
        contentConfiguration = UIHostingConfiguration {
            Group {
                switch face {
                case .channel(let face): face.focused(isFocused)
                case .program(let face): face.focused(isFocused)
                }
            }
            .scaleEffect(state.isHighlighted ? 0.98 : 1)
            .animation(.easeOut(duration: SiloTheme.fastDuration), value: state.isHighlighted)
        }
        .margins(.all, 0)
    }

    /// Nothing in a cell takes focus, so there is nothing to look for in it.
    override var focusItemContainer: UIFocusItemContainer? { nil }

    // MARK: Presses

    override func prepareForReuse() {
        super.prepareForReuse()
        letGo()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { TVActionMenuPresenter.shared.watchSelect() } else { letGo() }
    }

    override func didUpdateFocus(in context: UIFocusUpdateContext, with coordinator: UIFocusAnimationCoordinator) {
        super.didUpdateFocus(in: context, with: coordinator)
        if context.nextFocusedItem !== self { release() }
    }

    /// A collection view gives up on a press held for longer than about 0.4
    /// seconds, before the menu opens. The cell times it instead.
    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        guard presses.contains(where: { $0.type == .select }) else { return super.pressesBegan(presses, with: event) }
        guard !menuTakesPresses else { return }
        hold?.cancel()
        isHighlighted = true
        hold = Task { [weak self] in
            try? await Task.sleep(for: .seconds(TVCardMenu.holdDuration))
            guard !Task.isCancelled else { return }
            self?.openMenu()
        }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        guard presses.contains(where: { $0.type == .select }) else { return super.pressesEnded(presses, with: event) }
        guard !menuTakesPresses else { return }
        let isClick = hold != nil
        release()
        if isClick { _ = accessibilityActivate() }
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        guard presses.contains(where: { $0.type == .select }) else { return super.pressesCancelled(presses, with: event) }
        release()
    }

    /// The cell keeps focus under its menu until Select is let go.
    private var menuTakesPresses: Bool { isMenuOpen && !TVActionMenuPresenter.shared.isReturningFocus }

    private func release() {
        hold?.cancel()
        hold = nil
        if isHighlighted { isHighlighted = false }
    }

    /// The cell is about to show something else. Neither a press on it nor its
    /// menu may reach that.
    private func letGo() {
        release()
        guard let menuID else { return }
        self.menuID = nil
        setNeedsUpdateConfiguration()
        TVActionMenuPresenter.shared.close(menuID)
    }

    private func openMenu() {
        hold = nil
        guard let target, let controller else { return }
        let id = UUID()
        guard controller.openMenu(of: target, id: id, onFocusReturned: { [weak self] in
            guard let self, menuID == id else { return }
            menuID = nil
            setNeedsUpdateConfiguration()
        }) else { return }
        menuID = id
        isHighlighted = false
        setNeedsUpdateConfiguration()
    }

    override func accessibilityActivate() -> Bool {
        guard let target, let controller else { return false }
        controller.select(target)
        return true
    }

    override var accessibilityCustomActions: [UIAccessibilityCustomAction]? {
        get {
            [UIAccessibilityCustomAction(name: AppLanguage.string(.detailMoreOptions)) { [weak self] _ in
                self?.openMenu()
                return true
            }]
        }
        set {}
    }

    /// The layout knows the size of every cell. Asking instead measures its text.
    override func preferredLayoutAttributesFitting(
        _ layoutAttributes: UICollectionViewLayoutAttributes
    ) -> UICollectionViewLayoutAttributes { layoutAttributes }

    // Worked out when VoiceOver asks, not for every cell that scrolls in.
    override var accessibilityLabel: String? {
        get {
            switch face {
            case .channel(let face): face.accessibilityLabel
            case .program(let face): face.accessibilityLabel
            case nil: nil
            }
        }
        set {}
    }

    override var accessibilityHint: String? {
        get { if case .channel(let face) = face { face.accessibilityHint } else { nil } }
        set {}
    }
}

private struct TVLiveTVChannelFace: View, Equatable {
    let channel: LiveTVChannel
    var isFocused = false

    func focused(_ isFocused: Bool) -> Self {
        var face = self
        face.isFocused = isFocused
        return face
    }

    @MainActor var accessibilityLabel: String { AppLanguage.string(.tvChannelWatch(channel.displayName)) }
    @MainActor var accessibilityHint: String? { channel.isUnplayable ? AppLanguage.string(.tvLiveUnplayable) : nil }

    var body: some View {
        HStack(spacing: 12) {
            LiveTVChannelTile(channel: channel, size: 60)
            LiveTVChannelLabel(
                channel: channel,
                numberFont: .system(size: 23, weight: .semibold),
                nameFont: .system(size: 26, weight: .semibold),
                highlighted: isFocused
            )
            .minimumScaleFactor(0.82)
            if channel.favorite {
                Image(systemName: "star.fill")
                    .font(.system(size: 20))
                    .foregroundStyle(isFocused ? Color.black : .yellow)
            }
            Spacer(minLength: 0)
        }
        // The header says why once the row has focus.
        .opacity(channel.isUnplayable && !isFocused ? 0.45 : 1)
        .padding(.horizontal, 8)
        .frame(width: TVLiveTVGuideGrid.channelColumnWidth - TVLiveTVGuideGrid.columnGap,
               height: TVLiveTVGuideGrid.rowHeight - TVLiveTVGuideGrid.gap.height)
        .background(isFocused ? Color.white : .clear, in: RoundedRectangle(cornerRadius: 12))
        .scaleEffect(isFocused ? TVLiveTVGuideGrid.focusScale : 1)
    }
}

private struct TVLiveTVProgramFace: View, Equatable {
    let block: LiveTVGuideBlock
    let channel: LiveTVChannel
    let isNow: Bool
    let tint: LiveTVChannelColor?
    let format: LiveTVFormat
    let place: TVLiveTVLabelPlace
    private var label: TVLiveTVProgramLabel
    private let markWidths: TVLiveTVProgramLabel.MarkWidths
    private var isFocused = false

    init(
        block: LiveTVGuideBlock, channel: LiveTVChannel, isNow: Bool,
        tint: LiveTVChannelColor?, format: LiveTVFormat, place: TVLiveTVLabelPlace
    ) {
        self.block = block
        self.channel = channel
        self.isNow = isNow
        self.tint = tint
        self.format = format
        self.place = place
        label = TVLiveTVProgramLabel(
            title: block.gridTitle(locale: format.locale)
                ?? AppLanguage.string(.tvGuideNothingScheduled, locale: format.locale),
            line: block.shortProgramCount == 0 ? block.program.flatMap(format.episodeLine) : nil,
            mark: block.detailProgram?.mark(onNow: isNow), isUnlisted: block.isUnlisted
        )
        markWidths = label.markWidths
    }

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.block == rhs.block && lhs.channel == rhs.channel && lhs.isNow == rhs.isNow && lhs.tint == rhs.tint
            && lhs.format == rhs.format && lhs.label == rhs.label && lhs.isFocused == rhs.isFocused
    }

    func focused(_ isFocused: Bool) -> Self {
        var face = self
        face.isFocused = isFocused
        face.label.isFocused = isFocused
        return face
    }

    @MainActor var accessibilityLabel: String { format.accessibilityLabel(for: block, channel: channel, isOnNow: isNow) }

    private var width: CGFloat { TVLiveTVGuideGrid.width(of: block.end.timeIntervalSince(block.start)) }
    /// The room the label takes on one line, with its insets.
    var labelWidth: CGFloat { label.width + 2 * Self.inset }
    private static let inset: CGFloat = 14

    var body: some View {
        // Pin the label inside the visible part of a long program.
        let hidden = min(place.hidden, max(0, width - TVLiveTVGuideGrid.gap.width)), available = width - hidden
        ZStack(alignment: .leading) {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(fill)
            // A plain bar inside the cell. One cut to the cell's corners, or a
            // gradient, costs more with every step.
            if let tint, !isFocused {
                Capsule().fill(tint.accent.opacity(isNow ? 0.95 : 0.6)).frame(width: 4, height: 44).padding(.leading, 5)
            }
            if available >= 110 {
                label.marked(markWidths.place(in: available - TVLiveTVGuideGrid.gap.width - 2 * Self.inset))
                    .equatable()
                    .padding(.horizontal, Self.inset)
                    .padding(.leading, place.hasRoom ? 0 : hidden)
                    .offset(x: place.hasRoom ? hidden : 0)
            }
        }
        .frame(width: max(0, width - TVLiveTVGuideGrid.gap.width), height: TVLiveTVGuideGrid.rowHeight - TVLiveTVGuideGrid.gap.height)
        .scaleEffect(isFocused ? TVLiveTVGuideGrid.focusScale : 1)
    }

    private var fill: Color {
        if isFocused { return Color.white }
        if !block.hasListing { return Color.white.opacity(0.04) }
        if let tint { return tint.accent.opacity(isNow ? 0.4 : 0.17) }
        return Color.white.opacity(isNow ? 0.2 : 0.1)
    }
}

/// A program's words. The edge of the grid moves them in their cell, which is
/// no reason to write them again.
private struct TVLiveTVProgramLabel: View, Equatable {
    let title: String
    let line: String?
    let mark: LiveTVMark?
    let isUnlisted: Bool
    var isFocused = false
    enum MarkPlace { case title, line, nowhere }
    var markPlace = MarkPlace.title

    /// The least room the mark takes in each place.
    struct MarkWidths {
        let title: CGFloat
        let line: CGFloat?

        func place(in room: CGFloat) -> MarkPlace {
            if title <= room { return .title }
            return line.map { $0 <= room } == true ? .line : .nowhere
        }
    }

    private static let titleFont = UIFont.systemFont(ofSize: 26, weight: .semibold)
    private static let lineFont = UIFont.systemFont(ofSize: 23)
    /// How far a title shrinks before it is cut short.
    private static let smallestText: CGFloat = 0.85
    private func width(of text: String, _ font: UIFont) -> CGFloat {
        (text as NSString).size(withAttributes: [.font: font]).width
    }

    private func width(of mark: LiveTVMark) -> CGFloat {
        32 + width(of: AppLanguage.string(mark.name).uppercased(), .systemFont(ofSize: 18, weight: .heavy))
    }

    /// The title wraps to make room for the mark, as long as two lines still
    /// hold all of it. Above an episode line it keeps to one, and the mark goes
    /// down to that line, of which it leaves the start.
    var markWidths: MarkWidths {
        guard let mark else { return MarkWidths(title: 0, line: nil) }
        let lines = line == nil ? Self.smallestText * widthOnTwoLines : width(of: title, Self.titleFont)
        let episode = line.map { min(120, width(of: $0, Self.lineFont)) }
        let badge = width(of: mark)
        return MarkWidths(title: (lines + badge).rounded(.up), line: episode.map { ($0 + badge).rounded(.up) })
    }

    /// The least room in which two lines hold the whole title.
    private var widthOnTwoLines: CGFloat {
        let words = title.split(separator: " ").map { width(of: String($0), Self.titleFont) }
        let space = width(of: " ", Self.titleFont)
        let whole = words.reduce(0, +) + space * CGFloat(max(0, words.count - 1))
        var first = -space, least = whole
        for word in words.dropLast() {
            first += space + word
            least = min(least, max(first, whole - first - space))
        }
        return least
    }

    func marked(_ place: MarkPlace) -> Self {
        var label = self
        label.markPlace = place
        return label
    }

    /// Never less than what it takes: a few points more do no harm.
    var width: CGFloat {
        var title = width(of: title, Self.titleFont)
        if let mark { title += width(of: mark) }
        return max(title, line.map { width(of: $0, Self.lineFont) } ?? 0).rounded(.up) + 4
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: title)
                .font(.system(size: 26, weight: .semibold))
                .marked(markPlace == .title ? mark : nil, orElse: .shortensTitle)
                .minimumScaleFactor(Self.smallestText)
                .lineLimit(2)
                .multilineTextAlignment(.leading)
                .layoutPriority(1)
            if let line {
                Text(verbatim: line)
                    .font(.system(size: 23))
                    .opacity(0.75)
                    .lineLimit(1)
                    .marked(markPlace == .line ? mark : nil, orElse: .shortensTitle)
            }
        }
        .foregroundStyle(isFocused ? Color.black : Color.white.opacity(isUnlisted ? 0.6 : 1))
    }
}
#endif
