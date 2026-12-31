#if os(tvOS)
import Nuke
import SwiftUI
import UIKit

// The highlight changes at once, never in a fade, and only colors change with
// it: a label draws its letters again, but nothing is laid out.

private extension UILabel {
    convenience init(_ size: CGFloat, _ weight: UIFont.Weight, monospacedDigits: Bool = false) {
        self.init()
        font = monospacedDigits ? .monospacedDigitSystemFont(ofSize: size, weight: weight) : .systemFont(ofSize: size, weight: weight)
        // Read as part of the card.
        isAccessibilityElement = false
    }
}

/// A hosted SwiftUI part that is the same with and without focus, such as artwork.
private final class TVPlayerHosted: UIView {
    private var content: (UIView & UIContentView)?

    func show(_ view: some View) {
        let configuration = UIHostingConfiguration { view }.margins(.all, 0)
        if let content, content.supports(configuration) {
            content.configuration = configuration
        } else {
            content?.removeFromSuperview()
            let new = configuration.makeContentView()
            new.backgroundColor = .clear
            addSubview(new)
            content = new
        }
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        content?.frame = bounds
    }

    override var safeAreaInsets: UIEdgeInsets { .zero }
}

/// How much of a program has been on.
private final class TVPlayerElapsedBar: UIView {
    private let part = UIView()
    var fraction: CGFloat? { didSet { isHidden = fraction == nil; setNeedsLayout() } }
    var isOnWhite = false {
        didSet { backgroundColor = isOnWhite ? .black.withAlphaComponent(0.2) : .white.withAlphaComponent(0.22) }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        layer.cornerRadius = 2.5
        part.layer.cornerRadius = 2.5
        part.backgroundColor = UIColor(Color.red)
        addSubview(part)
        isOnWhite = false
    }

    required init?(coder: NSCoder) { fatalError("Not used from a storyboard.") }

    override func layoutSubviews() {
        super.layoutSubviews()
        let width = bounds.width * min(1, max(0, fraction ?? 0))
        let isMirrored = superview.map { $0.effectiveUserInterfaceLayoutDirection == .rightToLeft } ?? false
        part.frame = CGRect(x: isMirrored ? bounds.width - width : 0, y: 0, width: width, height: bounds.height)
    }
}

private extension TVPlayerChannelFace {
    var card: LiveTVOnNowCard { LiveTVOnNowCard(item) }

    func fraction(_ card: LiveTVOnNowCard) -> CGFloat? {
        guard let start = card.start, let end = card.end, !card.isUnlisted else { return nil }
        return CGFloat(liveTVProgress(start: start, end: end, now: now))
    }

    /// "Watching", or how long the program still runs.
    func status(_ card: LiveTVOnNowCard, locale: Locale) -> String? {
        if item.channel.isUnplayable { return AppLanguage.string(.tvLiveUnplayable, locale: locale) }
        if isWatching { return AppLanguage.string(.tvPlayerWatching, locale: locale) }
        guard let end = card.end, !card.isUnlisted else { return nil }
        return AppLanguage.string(.tvProgressTimeLeft(format.duration(minutes: liveTVMinutesLeft(until: end, at: now))), locale: locale)
    }
}

/// A title of a few lines. While its card has the highlight, one that is still
/// too long rolls up after a pause, so all of it can be read. The letters are
/// drawn once for that; the screen only moves them.
private final class TVPlayerTitle: UIView {
    private let label: UILabel
    private let lines: Int
    var text: String? { get { label.text } set { if label.text != newValue { label.text = newValue; setNeedsLayout() } } }
    var textColor: UIColor? { get { label.textColor } set { label.textColor = newValue } }
    var textAlignment: NSTextAlignment { get { label.textAlignment } set { label.textAlignment = newValue } }
    var isLit = false { didSet { if isLit != oldValue { setNeedsLayout() } } }

    init(_ size: CGFloat, lines: Int) {
        label = UILabel(size, .semibold)
        self.lines = lines
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        clipsToBounds = true
        addSubview(label)
    }

    required init?(coder: NSCoder) { fatalError("Not used from a storyboard.") }

    func height(in width: CGFloat) -> CGFloat { min(fullHeight(in: width), ceil(label.font.lineHeight * CGFloat(lines))) }

    private func fullHeight(in width: CGFloat) -> CGFloat {
        let old = label.numberOfLines
        defer { label.numberOfLines = old }
        label.numberOfLines = 0
        return ceil(label.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let full = isLit ? fullHeight(in: bounds.width) : bounds.height, hidden = full - bounds.height
        label.layer.removeAnimation(forKey: "roll")
        guard isLit, hidden > 2 else {
            label.numberOfLines = lines
            label.frame = bounds
            return
        }
        label.numberOfLines = 0
        label.frame = CGRect(x: 0, y: 0, width: bounds.width, height: full)
        // A pause, a line a second, time to read the end, and back.
        let rolls = max(0.8, hidden / label.font.lineHeight), total = 1.5 + rolls + 2.5 + 0.4
        let roll = CAKeyframeAnimation(keyPath: "transform.translation.y")
        roll.values = [0, 0, -hidden, -hidden, 0]
        roll.keyTimes = [0, 1.5, 1.5 + rolls, 4 + rolls, total].map { NSNumber(value: Double($0 / total)) }
        roll.duration = total
        roll.repeatCount = .infinity
        if UIAccessibility.isReduceMotionEnabled {
            roll.calculationMode = .discrete
            roll.values = [0, -hidden]
            roll.keyTimes = [0, 0.4, 1]
        }
        label.layer.add(roll, forKey: "roll")
    }
}

/// A card that turns white with focus, as every control of the player does.
class TVPlayerPlainCell: TVPlayerCell {
    override init(frame: CGRect) {
        super.init(frame: frame)
        contentView.layer.cornerRadius = 20
        contentView.layer.cornerCurve = .continuous
        contentView.layer.borderWidth = 1
    }

    required init?(coder: NSCoder) { fatalError("Not used from a storyboard.") }

    override func draw(isLit: Bool) {
        contentView.backgroundColor = isLit ? .white : isCurrentItem ? .white.withAlphaComponent(0.2) : UIColor(white: 0.15, alpha: 1)
        contentView.layer.borderColor = UIColor.white.withAlphaComponent(isLit ? 0 : isCurrentItem ? 0.4 : 0.14).cgColor
    }
}

/// Marks a favorite channel, in the rows and in the list.
private final class TVPlayerFavoriteStar: UIImageView {
    init() {
        super.init(image: UIImage(systemName: "star.fill", withConfiguration: UIImage.SymbolConfiguration(pointSize: 18)))
        contentMode = .center
    }

    required init?(coder: NSCoder) { fatalError("Not used from a storyboard.") }

    var spoken: String? { isHidden ? nil : AppLanguage.string(.tvGuideFavorites) }
}

/// A channel and what is on it.
final class TVPlayerChannelCardCell: TVPlayerPlainCell {
    static let size = CGSize(width: 410, height: 226)
    private let tile = TVPlayerHosted()
    private let name = UILabel(26, .semibold), number = UILabel(21, .medium, monospacedDigits: true)
    private let title = UILabel(27, .semibold), status = UILabel(21, .medium)
    private let star = TVPlayerFavoriteStar()
    private let bar = TVPlayerElapsedBar()
    private var channel: LiveTVChannel?
    private var isWatching = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        for view in [tile, name, star, number, title, bar, status] { contentView.addSubview(view) }
    }

    required init?(coder: NSCoder) { fatalError("Not used from a storyboard.") }

    override var isCurrentItem: Bool { isWatching }
    override var spoken: [String?] { [name.text, star.spoken, number.text, title.text, status.text] }

    override func fill(with item: TVPlayerItem, locale: Locale) {
        guard case .channelCard(let face) = item.content else { return }
        let card = face.card
        if channel != face.item.channel {
            channel = face.item.channel
            tile.show(LiveTVChannelTile(channel: face.item.channel, size: 64))
        }
        isWatching = face.isWatching
        name.text = face.item.channel.name
        number.text = face.item.channel.number
        star.isHidden = !face.item.channel.favorite
        title.text = card.playerTitle(face.format)
        status.text = face.status(card, locale: locale)
        bar.fraction = face.fraction(card)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let width = contentView.bounds.width - 44, hasNumber = number.text?.isEmpty == false
        place(tile, x: 22, y: 20, width: 64, height: 64)
        let nameTop: CGFloat = hasNumber ? 21 : 36
        let nameWidth = min(ceil(name.intrinsicContentSize.width), width - 80 - (star.isHidden ? 0 : 31))
        place(name, x: 102, y: nameTop, width: nameWidth, height: 32)
        place(star, x: 102 + nameWidth + 9, y: nameTop + 5, width: 22, height: 22)
        place(number, x: 102, y: 56, width: width - 80, height: 26)
        place(title, x: 22, y: 98, width: width, height: 34)
        place(bar, x: 22, y: 167, width: width, height: 5)
        place(status, x: 22, y: 180, width: width, height: 26)
        for label in [name, number, title, status] { label.textAlignment = isMirrored ? .right : .left }
    }

    override func draw(isLit: Bool) {
        super.draw(isLit: isLit)
        let ink = isLit ? UIColor.black : .white
        for label in [name, title] { label.textColor = ink }
        for label in [number, status] { label.textColor = ink.withAlphaComponent(0.74) }
        star.tintColor = ink.withAlphaComponent(0.74)
        bar.isOnWhite = isLit
    }
}

/// Opens the whole channel list, at either end of the row it goes on from.
final class TVPlayerAllChannelsCell: TVPlayerPlainCell {
    private let icon = UIImageView(image: UIImage(
        systemName: "list.bullet", withConfiguration: UIImage.SymbolConfiguration(pointSize: 36, weight: .semibold)
    ))
    private let title = UILabel(26, .semibold), scope = UILabel(21, .medium)

    override init(frame: CGRect) {
        super.init(frame: frame)
        icon.contentMode = .left
        for view in [icon, title, scope] { contentView.addSubview(view) }
    }

    required init?(coder: NSCoder) { fatalError("Not used from a storyboard.") }

    override var spoken: [String?] { [title.text, scope.text] }

    override func fill(with item: TVPlayerItem, locale: Locale) {
        guard case .allChannels(let scope) = item.content else { return }
        title.text = AppLanguage.string(.tvPlayerAllChannels, locale: locale)
        self.scope.text = scope
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let width = contentView.bounds.width - 44
        icon.contentMode = isMirrored ? .right : .left
        place(icon, x: 22, y: 56, width: width, height: 44)
        place(title, x: 22, y: 112, width: width, height: 32)
        place(scope, x: 22, y: 147, width: width, height: 26)
        for label in [title, scope] { label.textAlignment = isMirrored ? .right : .left }
    }

    override func draw(isLit: Bool) {
        super.draw(isLit: isLit)
        let ink = isLit ? UIColor.black : .white
        icon.tintColor = ink
        title.textColor = ink
        scope.textColor = ink.withAlphaComponent(0.74)
    }
}

/// A time and a title, for chapters without pictures.
final class TVPlayerTextCell: TVPlayerPlainCell {
    /// Room for a title of four lines.
    static let size = CGSize(width: 330, height: 192)
    private let title = TVPlayerTitle(26, lines: 4)
    private let time = UILabel(21, .medium, monospacedDigits: true), caption = UILabel(21, .medium)

    override init(frame: CGRect) {
        super.init(frame: frame)
        for view in [time, caption, title] { contentView.addSubview(view) }
    }

    required init?(coder: NSCoder) { fatalError("Not used from a storyboard.") }

    override var isCurrentItem: Bool { caption.text != nil }
    override var spoken: [String?] { [title.text, time.text, caption.text] }

    override func fill(with item: TVPlayerItem, locale: Locale) {
        guard case .text(let title, let time, let caption) = item.content else { return }
        self.title.text = title
        self.time.text = time
        self.caption.text = caption
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let width = contentView.bounds.width - 44
        place(time, x: 22, y: 18, width: width / 2, height: 26)
        place(caption, x: 22 + width / 2, y: 18, width: width / 2, height: 26)
        time.textAlignment = isMirrored ? .right : .left
        title.textAlignment = isMirrored ? .right : .left
        caption.textAlignment = isMirrored ? .left : .right
        place(title, x: 22, y: 52, width: width, height: title.height(in: width))
    }

    override func draw(isLit: Bool) {
        super.draw(isLit: isLit)
        let ink = isLit ? UIColor.black : .white
        title.textColor = ink
        title.isLit = isLit
        for label in [time, caption] { label.textColor = ink.withAlphaComponent(0.74) }
    }
}

/// A 16:9 picture with a title and a line under it. Focus rings the picture.
final class TVPlayerPictureCell: TVPlayerCell {
    static let size = CGSize(width: 300, height: 274)
    private static let picture = CGSize(width: 300, height: 169)

    /// Loads a picture as the card draws it, for a card that comes later.
    static func ready(_ url: URL) async {
        guard let request = PosterImageCache.displayRequest(
            url: url, pointSize: picture, scale: PosterImageCache.displayScale, priority: .low
        ), !ImagePipeline.shared.cache.containsCachedImage(for: request, caches: .memory) else { return }
        _ = try? await ImagePipeline.shared.image(for: request)
    }
    private let artwork = TVPlayerHosted(), ring = UIView()
    private let badge = UILabel(20, .semibold, monospacedDigits: true), plate = UIView()
    private let title = TVPlayerTitle(24, lines: 2), caption = UILabel(21, .regular)
    private var shown: TVPlayerPictureFace.Artwork?
    private var isCurrent = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        artwork.backgroundColor = UIColor(white: 0.13, alpha: 1)
        artwork.layer.cornerRadius = 14
        artwork.layer.cornerCurve = .continuous
        artwork.clipsToBounds = true
        ring.layer.cornerCurve = .continuous
        ring.layer.borderColor = UIColor.white.cgColor
        plate.backgroundColor = .black.withAlphaComponent(0.76)
        plate.layer.cornerRadius = 7
        badge.textAlignment = .center
        badge.textColor = .white
        title.textColor = .white
        caption.textColor = .white.withAlphaComponent(0.7)
        for view in [artwork, plate, badge, ring, title, caption] { contentView.addSubview(view) }
    }

    required init?(coder: NSCoder) { fatalError("Not used from a storyboard.") }

    override var isCurrentItem: Bool { isCurrent }
    override var spoken: [String?] { [title.text, badge.text, caption.text] }

    override func fill(with item: TVPlayerItem, locale: Locale) {
        guard case .picture(let face) = item.content else { return }
        title.text = face.title
        caption.text = face.caption
        badge.text = face.badge
        plate.isHidden = face.badge == nil
        isCurrent = face.isCurrent
        guard shown != face.artwork else { return }
        shown = face.artwork
        // A new identity: what the cell showed before is not a placeholder for it.
        artwork.show(TVPlayerArtwork(artwork: face.artwork).environment(\.locale, locale).id(item.id))
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let size = Self.picture
        artwork.frame = CGRect(origin: .zero, size: size)
        let badgeSize = badge.intrinsicContentSize
        let plateSize = CGSize(width: badgeSize.width + 18, height: badgeSize.height + 6)
        place(plate, x: size.width - 10 - plateSize.width, y: size.height - 10 - plateSize.height, width: plateSize.width, height: plateSize.height)
        badge.frame = plate.frame
        // The caption follows a title of one line or two.
        let titleHeight = title.height(in: size.width)
        place(title, x: 0, y: size.height + 12, width: size.width, height: titleHeight)
        place(caption, x: 0, y: size.height + 15 + titleHeight, width: size.width, height: 26)
        title.textAlignment = isMirrored ? .right : .left
        caption.textAlignment = title.textAlignment
    }

    override func draw(isLit: Bool) {
        title.isLit = isLit
        ring.isHidden = !isLit && !isCurrent
        ring.frame = CGRect(origin: .zero, size: Self.picture).insetBy(dx: isLit ? -9 : 0, dy: isLit ? -9 : 0)
        ring.layer.cornerRadius = isLit ? 23 : 14
        ring.layer.borderWidth = isLit ? 6 : 3
        ring.alpha = isLit ? 1 : 0.65
    }
}

/// An episode or a title that Select plays instead. The picture stands on a
/// solid strip with a play symbol, so that nobody takes it for a chapter.
final class TVPlayerEpisodeCell: TVPlayerPlainCell {
    static let size = TVPlayerPictureCell.size
    private static let pictureHeight: CGFloat = 160
    private let artwork = TVPlayerHosted()
    private let play = UIImageView(image: UIImage(systemName: "play.fill", withConfiguration: UIImage.SymbolConfiguration(pointSize: 17)))
    private let mark = UILabel(24, .bold, monospacedDigits: true), runtime = UILabel(21, .medium, monospacedDigits: true)
    private let title = TVPlayerTitle(24, lines: 2)
    private var shown: TVPlayerPictureFace.Artwork?
    private var spokenMark: String?

    override init(frame: CGRect) {
        super.init(frame: frame)
        artwork.backgroundColor = UIColor(white: 0.13, alpha: 1)
        artwork.layer.cornerRadius = 20
        artwork.layer.cornerCurve = .continuous
        artwork.layer.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner]
        artwork.clipsToBounds = true
        play.contentMode = .center
        for view in [artwork, play, mark, runtime, title] { contentView.addSubview(view) }
    }

    required init?(coder: NSCoder) { fatalError("Not used from a storyboard.") }

    override var spoken: [String?] { [spokenMark, title.text, runtime.text] }

    override func fill(with item: TVPlayerItem, locale: Locale) {
        guard case .episode(let face) = item.content else { return }
        mark.text = face.name.mark
        spokenMark = face.name.spoken
        title.text = face.name.title
        runtime.text = face.runtime
        guard shown != face.artwork else { return }
        shown = face.artwork
        // A new identity: what the cell showed before is not a placeholder for it.
        artwork.show(TVPlayerArtwork(artwork: face.artwork).environment(\.locale, locale).id(item.id))
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let size = Self.size, width = size.width - 32, top = Self.pictureHeight + 9
        artwork.frame = CGRect(x: 0, y: 0, width: size.width, height: Self.pictureHeight)
        let runtimeWidth = ceil(runtime.intrinsicContentSize.width)
        place(play, x: 14, y: top, width: 24, height: 30)
        place(mark, x: 45, y: top, width: width - 39 - runtimeWidth, height: 30)
        place(runtime, x: 16 + width - runtimeWidth, y: top, width: runtimeWidth, height: 30)
        place(title, x: 16, y: top + 34, width: width, height: title.height(in: width))
        for label in [mark, runtime] { label.textAlignment = isMirrored ? .right : .left }
        title.textAlignment = mark.textAlignment
    }

    override func draw(isLit: Bool) {
        super.draw(isLit: isLit)
        let ink = isLit ? UIColor.black : .white
        play.tintColor = ink
        mark.textColor = ink
        title.textColor = ink
        title.isLit = isLit
        // Around the picture too, which the white behind it doesn't reach.
        contentView.layer.borderWidth = isLit ? 5 : 1
        if isLit { contentView.layer.borderColor = UIColor.white.cgColor }
        runtime.textColor = ink.withAlphaComponent(0.74)
    }
}

/// A channel of the list, with what is on and the way to its schedule.
final class TVPlayerChannelRowCell: TVPlayerCell {
    static let height: CGFloat = 114
    private let tile = TVPlayerHosted()
    private let number = UILabel(22, .bold, monospacedDigits: true), name = UILabel(22, .regular)
    private let status = UILabel(22, .regular, monospacedDigits: true)
    private let title = UILabel(28, .semibold), schedule = UILabel(24, .semibold)
    private let star = TVPlayerFavoriteStar()
    private let arrow = UIImageView(image: UIImage(
        systemName: "chevron.forward", withConfiguration: UIImage.SymbolConfiguration(pointSize: 22, weight: .bold)
    ))
    private let bar = TVPlayerElapsedBar()
    private var channel: LiveTVChannel?
    private var isWatching = false
    private var hasSchedule = false
    private var isUnplayable = false
    private var isLit = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        contentView.layer.cornerRadius = 18
        contentView.layer.cornerCurve = .continuous
        arrow.contentMode = .center
        for view in [tile, number, name, star, status, title, schedule, bar, arrow] { contentView.addSubview(view) }
    }

    required init?(coder: NSCoder) { fatalError("Not used from a storyboard.") }

    override var isCurrentItem: Bool { isWatching }
    override var spoken: [String?] { [number.text, name.text, star.spoken, title.text, status.text] }
    override var accessibilityHint: String? { get { hasSchedule ? schedule.text : nil } set {} }

    override func fill(with item: TVPlayerItem, locale: Locale) {
        guard case .channelRow(let face) = item.content else { return }
        let card = face.card
        if channel != face.item.channel {
            channel = face.item.channel
            tile.show(LiveTVChannelTile(channel: face.item.channel, size: 62))
        }
        isWatching = face.isWatching
        hasSchedule = face.item.next?.program.hasListing == true
        number.text = face.item.channel.number
        name.text = face.item.channel.name
        star.isHidden = !face.item.channel.favorite
        // What a search found the channel by can come later than what is on.
        let later = face.item.channel.matched?.upcoming
        title.text = later.map { face.format.upcoming($0, now: face.now) } ?? card.playerTitle(face.format)
        isUnplayable = face.item.channel.isUnplayable
        schedule.text = AppLanguage.string(.homeAddRowSectionSchedule, locale: locale)
        status.text = later == nil || isUnplayable || isWatching ? face.status(card, locale: locale) : nil
        bar.fraction = later == nil ? face.fraction(card) : nil
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        // The arrow's room is kept on every row, so the bars keep their length.
        let start: CGFloat = 94, end = contentView.bounds.width - 54, width = end - start
        place(tile, x: 14, y: 26, width: 62, height: 62)
        let statusWidth = min(width / 2, ceil(status.intrinsicContentSize.width))
        place(status, x: end - statusWidth, y: 16, width: statusWidth, height: 28)
        let numberWidth = number.text?.isEmpty == false ? ceil(number.intrinsicContentSize.width) : 0
        place(number, x: start, y: 16, width: numberWidth, height: 28)
        let nameStart = start + (numberWidth > 0 ? numberWidth + 9 : 0), starWidth: CGFloat = star.isHidden ? 0 : 31
        let nameWidth = max(0, min(ceil(name.intrinsicContentSize.width), end - statusWidth - 8 - starWidth - nameStart))
        place(name, x: nameStart, y: 16, width: nameWidth, height: 28)
        place(star, x: nameStart + nameWidth + 9, y: 18, width: 22, height: 22)
        let showsSchedule = isLit && hasSchedule
        let scheduleWidth = showsSchedule ? ceil(schedule.intrinsicContentSize.width) : 0
        place(schedule, x: end - scheduleWidth, y: 51, width: scheduleWidth, height: 32)
        place(title, x: start, y: 49, width: width - (showsSchedule ? scheduleWidth + 18 : 0), height: 36)
        place(bar, x: start, y: 91, width: width, height: 5)
        place(arrow, x: end + 18, y: 43, width: 28, height: 28)
        for label in [number, name, title] { label.textAlignment = isMirrored ? .right : .left }
    }

    override func draw(isLit: Bool) {
        let ink = isLit ? UIColor.black : .white
        title.textColor = ink
        for label in [number, name, status] { label.textColor = ink.withAlphaComponent(0.78) }
        star.tintColor = ink.withAlphaComponent(0.78)
        schedule.textColor = ink.withAlphaComponent(0.66)
        arrow.tintColor = ink
        bar.isOnWhite = isLit
        schedule.isHidden = !(isLit && hasSchedule)
        arrow.isHidden = schedule.isHidden
        contentView.alpha = isUnplayable && !isLit ? 0.5 : 1
        contentView.backgroundColor = isLit ? .white : .white.withAlphaComponent(isWatching ? 0.12 : 0)
        // A long title gives way to "Schedule".
        if self.isLit != isLit {
            self.isLit = isLit
            setNeedsLayout()
        }
    }
}

extension LiveTVOnNowCard {
    /// What the player's lists call what is on.
    func playerTitle(_ format: LiveTVFormat) -> String {
        if isUnlisted { return AppLanguage.string(.tvGuideNoListings, locale: format.locale) }
        return heading ?? AppLanguage.string(.tvGuideNothingScheduled, locale: format.locale)
    }
}
#endif
