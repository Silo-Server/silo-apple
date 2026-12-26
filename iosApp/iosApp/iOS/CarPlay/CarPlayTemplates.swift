#if os(iOS)
import CarPlay
import OSLog

/// Screen changes and list states shared by every CarPlay screen.
///
/// CarPlay throws an exception when a push, present or root change fails and
/// no completion handler was given, so every change here passes one that logs
/// the failure instead. Pushes past the audio limit of five screens (the
/// root included) are refused rather than attempted.
@MainActor
enum CarPlayTemplates {
    static let maximumDepth = 5

    private nonisolated static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "org.siloserver.silo",
        category: "CarPlay"
    )

    static func canPush(on controller: CPInterfaceController) -> Bool {
        controller.templates.count < maximumDepth
    }

    /// Pushes `template` unless the stack is full. Returns whether it tried.
    @discardableResult
    static func push(_ template: CPTemplate, on controller: CPInterfaceController) -> Bool {
        guard canPush(on: controller) else {
            logger.notice("CarPlay push refused: the stack is at its limit")
            return false
        }
        controller.pushTemplate(template, animated: true) { _, error in log(error, "push") }
        return true
    }

    static func setRoot(_ template: CPTemplate, on controller: CPInterfaceController) {
        controller.setRootTemplate(template, animated: false) { _, error in log(error, "set root") }
    }

    static func pop(on controller: CPInterfaceController) {
        controller.popTemplate(animated: true) { _, error in log(error, "pop") }
    }

    /// Pops back to `template`. CarPlay throws, completion or not, when the
    /// target is the tab bar, which sits under a screen pushed from a tab's
    /// first list, so that case pops to the root instead.
    static func pop(to template: CPTemplate, on controller: CPInterfaceController) {
        if template is CPTabBarTemplate || template === controller.rootTemplate {
            controller.popToRootTemplate(animated: true) { _, error in log(error, "pop to root") }
        } else {
            controller.pop(to: template, animated: true) { _, error in log(error, "pop to") }
        }
    }

    /// Presents `template`, first dismissing whatever is presented: CarPlay
    /// shows one at a time, and the dismissal must finish before the next.
    static func present(_ template: CPTemplate, on controller: CPInterfaceController) {
        guard controller.presentedTemplate != nil else {
            controller.presentTemplate(template, animated: true) { _, error in log(error, "present") }
            return
        }
        controller.dismissTemplate(animated: false) { _, error in
            log(error, "dismiss")
            MainActor.assumeIsolated {
                guard controller.presentedTemplate == nil else { return }
                controller.presentTemplate(template, animated: true) { _, error in log(error, "present") }
            }
        }
    }

    static func dismiss(on controller: CPInterfaceController) {
        guard controller.presentedTemplate != nil else { return }
        controller.dismissTemplate(animated: true) { _, error in log(error, "dismiss") }
    }

    private nonisolated static func log(_ error: Error?, _ action: StaticString) {
        guard let error else { return }
        logger.error("CarPlay \(action, privacy: .public) failed: \(String(describing: error), privacy: .public)")
    }

    static func profileItem(_ profile: UserProfile, current: Bool, select: @escaping @MainActor () -> Void) -> CPListItem {
        let symbol = profile.hasPin ? "lock.fill" : (current ? "checkmark.circle.fill" : "person.crop.circle")
        let item = CPListItem(text: profile.name, detailText: profile.hasPin ? AppLanguage.string(.profilesPinProtected) : nil,
                              image: UIImage(systemName: symbol))
        guard !profile.hasPin else {
            item.isEnabled = false
            return item
        }
        item.handler = { _, completion in
            MainActor.assumeIsolated { select() }
            completion()
        }
        return item
    }

    static func bookDetail(
        _ book: CarPlayBookRow,
        play: @escaping @MainActor (CPListItem, @escaping () -> Void) -> Void
    ) -> CPListTemplate {
        let summary = CPListItem(text: book.title, detailText: book.detail, image: UIImage(systemName: "book.closed.fill"))
        summary.isEnabled = false
        if let progress = book.progress { summary.playbackProgress = CGFloat(progress) }
        let resume = book.progress.map { $0 > 0 && $0 < 1 } ?? false
        let action = CPListItem(
            text: AppLanguage.string(resume ? .detailResume : .commonPlay),
            detailText: nil, image: UIImage(systemName: "play.fill")
        )
        action.handler = { [weak action] _, completion in
            guard let action else { return completion() }
            MainActor.assumeIsolated { play(action, completion) }
        }
        return CPListTemplate(title: book.title, sections: [CPListSection(items: [summary, action])])
    }

    // MARK: - List states

    /// Waiting for data: the car's spinner where it has one, and the word.
    static func showLoading(_ template: CPListTemplate) {
        if #available(iOS 18.4, *) { template.showsSpinnerWhileEmpty = true }
        template.emptyViewTitleVariants = [AppLanguage.string(.commonLoading)]
        template.updateSections([])
    }

    /// The list's content, or `emptyTitle` when there is none.
    static func show(_ sections: [CPListSection], in template: CPListTemplate, emptyTitle: String) {
        if #available(iOS 18.4, *) { template.showsSpinnerWhileEmpty = false }
        template.emptyViewTitleVariants = [emptyTitle]
        template.updateSections(sections.filter { !$0.items.isEmpty })
    }

    /// The server could not be reached: says so and offers a Retry row, so
    /// the list is never a dead end.
    static func showFailure(_ template: CPListTemplate, retry: @escaping @MainActor () -> Void) {
        if #available(iOS 18.4, *) { template.showsSpinnerWhileEmpty = false }
        let unreachable = AppLanguage.string(.settingsProfilePrefsUnreachable)
        template.emptyViewTitleVariants = [unreachable]
        let item = CPListItem(
            text: AppLanguage.string(.commonRetry),
            detailText: unreachable,
            image: UIImage(systemName: "arrow.clockwise")
        )
        item.handler = { _, completion in
            MainActor.assumeIsolated { retry() }
            completion()
        }
        template.updateSections([CPListSection(items: [item])])
    }

    /// Standard pagination row shared across paged CarPlay lists.
    static func moreItem(action: @escaping @MainActor (@escaping () -> Void) -> Void) -> CPListItem {
        let item = CPListItem(text: AppLanguage.string(.detailMore), detailText: nil)
        item.handler = { _, completion in
            MainActor.assumeIsolated { action(completion) }
        }
        return item
    }

    /// Presents a short single-button alert on `controller`.
    static func showAlert(_ message: String, on controller: CPInterfaceController) {
        let ok = CPAlertAction(title: AppLanguage.string(.shellNoticeOk), style: .cancel) { _ in
            MainActor.assumeIsolated { dismiss(on: controller) }
        }
        present(CPAlertTemplate(titleVariants: [message], actions: [ok]), on: controller)
    }

    /// Errors indicating that a task was cancelled or the active account/profile
    /// changed mid-flight; callers discard the result silently instead of
    /// replacing the current screen with a network failure.
    nonisolated static func isStaleOwnerError(_ error: Error) -> Bool {
        switch error {
        case is CancellationError, is APIv2OwnerChangedBeforeDispatch,
             HTTPError.requestIdentityChanged, HTTPError.authorityChanged:
            return true
        default:
            return false
        }
    }

    // MARK: - Alerts

    /// What a driver is told when a book does not start. The phone's error
    /// text can ask for things a driver cannot do (delete a download, sign
    /// out) or name protocol details, so the car says only whether the
    /// server could be reached.
    static func playbackFailureMessage(_ error: ErrorState) -> String {
        error.isTransient
            ? AppLanguage.string(.settingsProfilePrefsUnreachable)
            : AppLanguage.string(.playerErrorCantPlayTitle)
    }
}
#endif
