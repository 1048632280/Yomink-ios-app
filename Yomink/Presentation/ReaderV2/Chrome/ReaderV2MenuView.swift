import UIKit

@MainActor
final class ReaderV2MenuView: UIView {
    let closeButton = UIButton(type: .system)
    let favoriteButton = UIButton(type: .system)
    let bookmarkButton = UIButton(type: .system)
    let moreButton = UIButton(type: .system)
    let previousChapterButton = UIButton(type: .system)
    let nextChapterButton = UIButton(type: .system)
    let progressSlider = ReaderV2MenuSlider()
    let catalogButton = UIButton(type: .system)
    let settingsButton = UIButton(type: .system)
    let autoReadButton = UIButton(type: .system)
    let darkModeButton = UIButton(type: .system)
    let moreBookDetailButton = UIButton(type: .system)
    let moreContentSearchButton = UIButton(type: .system)
    let moreContentFilterButton = UIButton(type: .system)
    let morePageTouchAreasButton = UIButton(type: .system)

    let statusBarSpace = UILayoutGuide()
    var statusBarSpaceHeight: NSLayoutConstraint?
    let topBar = UIVisualEffectView(effect: UIBlurEffect(style: .systemChromeMaterial))
    let bottomBar = UIVisualEffectView(effect: UIBlurEffect(style: .systemChromeMaterial))
    let titleLabel = UILabel()
    let progressTooltipView = UIView()
    let progressTooltipLabel = UILabel()
    let floatingActionStack = UIStackView()
    let moreMenuContainer = UIView()
    let moreMenuStack = UIStackView()

    private var menuTransitionID = 0
    private var isAnimatingMenu = false
    private var isTrackingProgressSlider = false
    private var tooltipTransitionID = 0
    private var dragStartProgress: (chapter: Double, global: Double, page: Int)?
    private var lastChapterProgress: Double = 0
    private var lastGlobalProgress: Double = 0
    private var lastPageIndex = 0
    private var lastPageCount = 1

    private(set) var isMenuVisible = false
    private(set) var isMoreMenuVisible = false
    private(set) var isTopBarVisible = false
    private var isBottomBarVisible = false
    private var isFloatingActionStackVisible = false
    var isFavorite = false
    var isBookmarked = false

    var onClose: (() -> Void)?
    var onCatalog: (() -> Void)?
    var onFavorite: (() -> Void)?
    var onBookmark: (() -> Void)?
    var onSettings: (() -> Void)?
    var onPreviousChapter: (() -> Void)?
    var onNextChapter: (() -> Void)?
    var onAutoRead: (() -> Void)?
    var onDarkMode: (() -> Void)?
    var onMoreBookDetail: (() -> Void)?
    var onMoreContentSearch: (() -> Void)?
    var onMoreContentFilter: (() -> Void)?
    var onMorePageTouchAreas: (() -> Void)?
    var onProgressSliderBegan: (() -> Void)?
    var onProgressSliderChanged: ((Double) -> Void)?
    var onProgressSliderFinished: ((Double) -> Void)?
    var onProgressSliderCancelled: (() -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        configureViews()
        setMenuVisible(false, animated: false)
        setMoreMenuVisible(false, animated: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        updateStatusBarSpace()
    }

    override func safeAreaInsetsDidChange() {
        super.safeAreaInsetsDidChange()
        updateStatusBarSpace()
    }

    private func updateStatusBarSpace() {
        // 系统导航栏出现时 safeAreaInsets.top 会增大，阅读菜单只跟随窗口状态栏，不跟随导航栏。
        guard let window else { return }
        let top = max(0, window.safeAreaInsets.top - convert(bounds, to: window).minY)
        if let constraint = statusBarSpaceHeight, abs(constraint.constant - top) > 0.5 {
            constraint.constant = top
        }
    }

    override func layoutSubviews() {
        updateStatusBarSpace()
        super.layoutSubviews()
        // 动画期间的位置由动画管理，布局不能把菜单提前移到目标位置。
        if !isAnimatingMenu { applyMenuPosition() }
    }

    override func point(
        inside point: CGPoint,
        with event: UIEvent?
    ) -> Bool {
        guard isMenuVisible else {
            return false
        }
        return containsInteractiveContent(at: point)
    }

    func configure(bookTitle: String) {
        titleLabel.text = bookTitle
    }

    func updateProgress(
        chapterTitle _: String,
        chapterProgress: Double,
        globalProgress: Double,
        pageIndex: Int,
        pageCount: Int
    ) {
        lastChapterProgress = ReaderPageModel.clampedProgress(chapterProgress)
        lastGlobalProgress = ReaderPageModel.clampedProgress(globalProgress)
        lastPageIndex = max(pageIndex, 0)
        lastPageCount = max(pageCount, 1)
        progressTooltipLabel.text = progressTooltipText(
            chapterProgress: lastChapterProgress,
            pageIndex: lastPageIndex
        )
        progressSlider.accessibilityValue = ReadingProgressFormatter.percentString(from: lastChapterProgress)
        if !isTrackingProgressSlider {
            progressSlider.value = Float(lastChapterProgress)
        }
    }

    func updateProgressPreview(
        chapterProgress: Double,
        globalProgress: Double,
        pageIndex: Int
    ) {
        let chapterProgress = ReaderPageModel.clampedProgress(chapterProgress)
        let globalProgress = ReaderPageModel.clampedProgress(globalProgress)
        let pageIndex = max(pageIndex, 0)
        lastChapterProgress = chapterProgress
        lastGlobalProgress = globalProgress
        lastPageIndex = pageIndex
        progressTooltipLabel.text = progressTooltipText(
            chapterProgress: chapterProgress,
            pageIndex: pageIndex
        )
        progressSlider.accessibilityValue = ReadingProgressFormatter.percentString(from: chapterProgress)
    }

    func updateAutoRead(isReading: Bool) {
        autoReadButton.isSelected = false
        autoReadButton.setImage(UIImage(systemName: isReading ? "pause.circle" : "circle"), for: .normal)
        autoReadButton.accessibilityValue = NSLocalizedString(isReading ? "reader.autoRead.running" : "reader.autoRead.stopped", comment: "")
    }

    func updateDarkMode(isDark: Bool) {
        let imageName = isDark ? "sun.max.fill" : "moon.stars"
        darkModeButton.setImage(UIImage(systemName: imageName), for: .normal)
    }

    func updateFavorite(isFavorite: Bool) {
        self.isFavorite = isFavorite
        let imageName = isFavorite ? "heart.fill" : "heart"
        favoriteButton.setImage(UIImage(systemName: imageName), for: .normal)
        favoriteButton.tintColor = isFavorite ? MenuStyle.favoriteActiveColor : MenuStyle.topBarIconColor
        favoriteButton.accessibilityLabel = NSLocalizedString(
            isFavorite ? "reader.favorite.remove" : "reader.favorite.add",
            comment: ""
        )
    }

    func setFavoriteButtonEnabled(_ isEnabled: Bool) {
        favoriteButton.isEnabled = isEnabled
        favoriteButton.alpha = isEnabled ? 1 : 0.45
    }

    func updateBookmark(isBookmarked: Bool) {
        self.isBookmarked = isBookmarked
        let imageName = isBookmarked ? "bookmark.fill" : "bookmark"
        bookmarkButton.setImage(UIImage(systemName: imageName), for: .normal)
        bookmarkButton.tintColor = isBookmarked ? MenuStyle.bookmarkActiveColor : MenuStyle.topBarIconColor
        bookmarkButton.accessibilityLabel = NSLocalizedString(
            isBookmarked ? "reader.bookmark.remove" : "reader.bookmark.add",
            comment: ""
        )
    }

    func setBookmarkButtonEnabled(_ isEnabled: Bool) {
        bookmarkButton.isEnabled = isEnabled
        bookmarkButton.alpha = isEnabled ? 1 : 0.45
    }

    func updateChapterNavigation(
        canGoPrevious: Bool,
        canGoNext: Bool
    ) {
        setNavigationButton(previousChapterButton, enabled: canGoPrevious)
        setNavigationButton(nextChapterButton, enabled: canGoNext)
    }

    func applyMenuStyle() {
        topBar.effect = nil
        topBar.backgroundColor = MenuStyle.barBackgroundColor
        topBar.contentView.backgroundColor = MenuStyle.barBackgroundColor
        bottomBar.effect = nil
        bottomBar.backgroundColor = MenuStyle.barBackgroundColor
        bottomBar.contentView.backgroundColor = MenuStyle.barBackgroundColor
        moreMenuContainer.backgroundColor = MenuStyle.barBackgroundColor
        moreMenuContainer.layer.borderColor = MenuStyle.separatorColor.cgColor
        progressTooltipView.backgroundColor = MenuStyle.progressTooltipBackgroundColor

        titleLabel.textColor = MenuStyle.secondaryTextColor

        closeButton.tintColor = MenuStyle.topBarIconColor
        favoriteButton.tintColor = isFavorite ? MenuStyle.favoriteActiveColor : MenuStyle.topBarIconColor
        bookmarkButton.tintColor = isBookmarked ? MenuStyle.bookmarkActiveColor : MenuStyle.topBarIconColor

        [
            previousChapterButton,
            nextChapterButton,
            catalogButton,
            settingsButton
        ].forEach { button in
            button.tintColor = MenuStyle.secondaryTextColor
            if var configuration = button.configuration {
                configuration.baseForegroundColor = MenuStyle.secondaryTextColor
                button.configuration = configuration
            } else {
                button.setTitleColor(MenuStyle.secondaryTextColor, for: .normal)
                button.setTitleColor(MenuStyle.primaryTextColor, for: .highlighted)
            }
        }

        [
            autoReadButton,
            darkModeButton
        ].forEach { button in
            button.backgroundColor = MenuStyle.floatingButtonColor
            button.tintColor = MenuStyle.floatingButtonIconColor
        }

        [
            moreBookDetailButton,
            moreContentSearchButton,
            moreContentFilterButton,
            morePageTouchAreasButton
        ].forEach { button in
            button.backgroundColor = MenuStyle.barBackgroundColor
            button.tintColor = MenuStyle.primaryTextColor
            button.setTitleColor(MenuStyle.primaryTextColor, for: .normal)
            button.setTitleColor(.white, for: .highlighted)
        }

        moreButton.tintColor = isMoreMenuVisible ? .white : MenuStyle.topBarIconColor
    }

    func setMenuVisible(
        _ visible: Bool,
        animated: Bool
    ) {
        setBarsVisible(top: visible, bottom: visible, floatingActions: visible, animated: animated)
    }

    func setBarsVisible(
        top: Bool,
        bottom: Bool,
        floatingActions: Bool,
        animated: Bool
    ) {
        // 先按旧状态完成布局，保留动画反向切换时的当前位置。
        layoutIfNeeded()
        if !top {
            setMoreMenuVisible(false, animated: animated)
        }

        menuTransitionID += 1
        let transitionID = menuTransitionID
        if !bottom && isTrackingProgressSlider { progressSliderTouchCancelled() }
        isMenuVisible = top || bottom || floatingActions
        isTopBarVisible = top
        isBottomBarVisible = bottom
        isFloatingActionStackVisible = floatingActions
        updateMenuInteraction()
        isUserInteractionEnabled = isMenuVisible
        isHidden = false
        isAnimatingMenu = animated

        let changes = { self.applyMenuPosition() }
        let completion: (Bool) -> Void = { [weak self] _ in
            // 被新动画替代的回调不能再隐藏菜单或结束当前过渡。
            guard let self, self.menuTransitionID == transitionID else { return }
            self.isAnimatingMenu = false
            self.isHidden = !self.isMenuVisible
            self.setNeedsLayout()
        }

        if animated {
            UIView.animate(
                withDuration: 0.24,
                delay: 0,
                options: [.beginFromCurrentState, .curveEaseOut, .allowUserInteraction],
                animations: changes,
                completion: completion
            )
        } else {
            [topBar, bottomBar, floatingActionStack].forEach { $0.layer.removeAllAnimations() }
            UIView.performWithoutAnimation(changes)
            completion(true)
        }
    }

    func setMoreMenuVisible(
        _ visible: Bool,
        animated: Bool
    ) {
        guard visible != isMoreMenuVisible || moreMenuContainer.isHidden == visible else {
            moreButton.isSelected = visible
            moreButton.tintColor = visible ? .white : MenuStyle.topBarIconColor
            return
        }

        isMoreMenuVisible = visible
        moreMenuContainer.isUserInteractionEnabled = visible
        moreButton.isSelected = visible
        moreButton.tintColor = visible ? .white : MenuStyle.topBarIconColor

        if visible {
            moreMenuContainer.isHidden = false
            moreMenuContainer.alpha = 0
            moreMenuContainer.transform = CGAffineTransform(scaleX: 0.96, y: 0.96)
                .translatedBy(x: 4, y: -4)
            bringSubviewToFront(moreMenuContainer)
        }

        let animations = {
            self.moreMenuContainer.alpha = visible ? 1 : 0
            self.moreMenuContainer.transform = visible
                ? .identity
                : CGAffineTransform(scaleX: 0.96, y: 0.96).translatedBy(x: 4, y: -4)
        }
        let completion: (Bool) -> Void = { _ in
            guard !visible,
                  !self.isMoreMenuVisible else {
                return
            }
            self.moreMenuContainer.isHidden = true
            self.moreMenuContainer.transform = .identity
            self.moreMenuContainer.isUserInteractionEnabled = false
        }

        if animated {
            UIView.animate(
                withDuration: 0.18,
                delay: 0,
                options: [.beginFromCurrentState, .curveEaseOut],
                animations: animations,
                completion: completion
            )
        } else {
            animations()
            completion(true)
        }
    }

    func containsInteractiveContent(at point: CGPoint) -> Bool {
        guard isMenuVisible else {
            return false
        }
        return (isTopBarVisible && topBar.frame.contains(point))
            || (isBottomBarVisible && bottomBar.frame.contains(point))
            || (isFloatingActionStackVisible && floatingActionStack.frame.contains(point))
            || (isMoreMenuVisible && moreMenuContainer.frame.contains(point))
    }

    func containsMoreMenuOrButton(at point: CGPoint) -> Bool {
        guard isMenuVisible else {
            return false
        }
        let moreButtonFrame = moreButton.convert(moreButton.bounds, to: self)
        return moreButtonFrame.contains(point)
            || (isMoreMenuVisible && moreMenuContainer.frame.contains(point))
    }

    private func updateMenuInteraction() {
        topBar.isUserInteractionEnabled = isTopBarVisible
        bottomBar.isUserInteractionEnabled = isBottomBarVisible
        floatingActionStack.isUserInteractionEnabled = isFloatingActionStackVisible
    }

    private func applyMenuPosition() {
        let topTranslation = -(topBar.bounds.height + 1)
        let bottomTranslation = bottomBar.bounds.height + 1
        let floatingHiddenOffset = floatingActionStack.bounds.width
            + Layout.floatingButtonTrailingInset
            + safeAreaInsets.right
            + 1
        topBar.transform = isMenuVisible
            && isTopBarVisible ? .identity
            : CGAffineTransform(translationX: 0, y: topTranslation)
        bottomBar.transform = isMenuVisible
            && isBottomBarVisible ? .identity
            : CGAffineTransform(translationX: 0, y: bottomTranslation)
        floatingActionStack.transform = isMenuVisible
            && isFloatingActionStackVisible ? .identity
            : CGAffineTransform(translationX: floatingHiddenOffset, y: 0)
    }

    private func setProgressTooltipVisible(_ visible: Bool) {
        tooltipTransitionID += 1
        let transitionID = tooltipTransitionID
        if visible {
            progressTooltipView.isHidden = false
        }
        UIView.animate(
            withDuration: 0.08,
            delay: 0,
            options: [.beginFromCurrentState, .curveEaseOut]
        ) {
            self.progressTooltipView.alpha = visible ? 1 : 0
        } completion: { [weak self] _ in
            guard let self, self.tooltipTransitionID == transitionID else { return }
            self.progressTooltipView.isHidden = !visible
        }
    }

    private func estimatedPageIndex(for chapterProgress: Double) -> Int {
        let last = max(lastPageCount - 1, 0)
        guard last > 0 else {
            return 0
        }
        return min(max(Int((Double(last) * chapterProgress).rounded()), 0), last)
    }

    private func progressTooltipText(
        chapterProgress: Double,
        pageIndex: Int
    ) -> String {
        String(
            format: NSLocalizedString("reader.progress.tooltip.format", comment: ""),
            ReadingProgressFormatter.tooltipPercentString(from: chapterProgress),
            pageIndex + 1
        )
    }

    private func setNavigationButton(
        _ button: UIButton,
        enabled: Bool
    ) {
        button.isEnabled = enabled
        button.alpha = enabled ? 1 : 0.45
    }

    @objc func closeTapped() {
        setMoreMenuVisible(false, animated: true)
        onClose?()
    }

    @objc func catalogTapped() {
        setMoreMenuVisible(false, animated: true)
        onCatalog?()
    }

    @objc func favoriteTapped() {
        setMoreMenuVisible(false, animated: true)
        onFavorite?()
    }

    @objc func bookmarkTapped() {
        setMoreMenuVisible(false, animated: true)
        onBookmark?()
    }

    @objc func settingsTapped() {
        setMoreMenuVisible(false, animated: true)
        onSettings?()
    }

    @objc func previousChapterTapped() {
        setMoreMenuVisible(false, animated: true)
        onPreviousChapter?()
    }

    @objc func nextChapterTapped() {
        setMoreMenuVisible(false, animated: true)
        onNextChapter?()
    }

    @objc func autoReadTapped() {
        setMoreMenuVisible(false, animated: true)
        onAutoRead?()
    }

    @objc func darkModeTapped() {
        setMoreMenuVisible(false, animated: true)
        onDarkMode?()
    }

    @objc func moreTapped() {
        setMoreMenuVisible(!isMoreMenuVisible, animated: true)
    }

    @objc func moreBookDetailTapped() {
        setMoreMenuVisible(false, animated: true)
        onMoreBookDetail?()
    }

    @objc func moreContentSearchTapped() {
        setMoreMenuVisible(false, animated: true)
        onMoreContentSearch?()
    }

    @objc func moreContentFilterTapped() {
        setMoreMenuVisible(false, animated: true)
        onMoreContentFilter?()
    }

    @objc func morePageTouchAreasTapped() {
        setMoreMenuVisible(false, animated: true)
        onMorePageTouchAreas?()
    }

    @objc func progressSliderTouchBegan() {
        dragStartProgress = (lastChapterProgress, lastGlobalProgress, lastPageIndex)
        isTrackingProgressSlider = true
        let progress = ReaderPageModel.clampedProgress(Double(progressSlider.value))
        updateProgressPreview(
            chapterProgress: progress,
            globalProgress: lastGlobalProgress,
            pageIndex: estimatedPageIndex(for: progress)
        )
        setProgressTooltipVisible(true)
        onProgressSliderBegan?()
    }

    @objc func progressSliderChanged() {
        let progress = ReaderPageModel.clampedProgress(Double(progressSlider.value))
        if !isTrackingProgressSlider {
            // VoiceOver 等非触摸调节没有按下/抬起事件，单次调节直接完成提交。
            onProgressSliderBegan?()
            onProgressSliderChanged?(progress)
            setProgressTooltipVisible(false)
            onProgressSliderFinished?(progress)
            return
        }
        updateProgressPreview(
            chapterProgress: progress,
            globalProgress: lastGlobalProgress,
            pageIndex: estimatedPageIndex(for: progress)
        )
        setProgressTooltipVisible(true)
        onProgressSliderChanged?(progress)
    }

    @objc func progressSliderTouchFinished() {
        guard isTrackingProgressSlider else { return }
        dragStartProgress = nil
        isTrackingProgressSlider = false
        setProgressTooltipVisible(false)
        onProgressSliderFinished?(ReaderPageModel.clampedProgress(Double(progressSlider.value)))
    }

    @objc func progressSliderTouchCancelled() {
        guard isTrackingProgressSlider else { return }
        isTrackingProgressSlider = false
        if let start = dragStartProgress {
            progressSlider.value = Float(start.chapter)
            updateProgressPreview(chapterProgress: start.chapter, globalProgress: start.global, pageIndex: start.page)
        }
        dragStartProgress = nil
        setProgressTooltipVisible(false)
        onProgressSliderCancelled?()
    }
}
