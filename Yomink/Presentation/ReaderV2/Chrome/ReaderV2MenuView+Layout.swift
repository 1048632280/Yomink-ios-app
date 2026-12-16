import UIKit

extension ReaderV2MenuView {

    func configureViews() {
        addLayoutGuide(statusBarSpace)
        let height = statusBarSpace.heightAnchor.constraint(equalToConstant: 0)
        statusBarSpaceHeight = height
        NSLayoutConstraint.activate([
            statusBarSpace.topAnchor.constraint(equalTo: topAnchor),
            statusBarSpace.leadingAnchor.constraint(equalTo: leadingAnchor),
            statusBarSpace.trailingAnchor.constraint(equalTo: trailingAnchor),
            height
        ])
        backgroundColor = .clear
        alpha = 1

        topBar.effect = nil
        bottomBar.effect = nil
        topBar.translatesAutoresizingMaskIntoConstraints = false
        bottomBar.translatesAutoresizingMaskIntoConstraints = false
        addSubview(topBar)
        addSubview(bottomBar)
        addMenuOverlay(to: topBar)
        addMenuOverlay(to: bottomBar)

        configureTopBar()
        configureBottomBar()
        configureProgressTooltip()
        configureFloatingActionButtons()
        configureMoreMenu()
        applyMenuStyle()
    }

    private func configureTopBar() {
        [closeButton, favoriteButton, bookmarkButton, moreButton].forEach {
            $0.setPreferredSymbolConfiguration(MenuStyle.topBarSymbolConfiguration, forImageIn: .normal)
        }
        closeButton.setImage(UIImage(systemName: "chevron.left"), for: .normal)
        closeButton.accessibilityLabel = NSLocalizedString("reader.close", comment: "")
        closeButton.addTarget(self, action: #selector(closeTapped), for: .touchUpInside)
        closeButton.translatesAutoresizingMaskIntoConstraints = false

        titleLabel.font = .preferredFont(forTextStyle: .subheadline)
        titleLabel.adjustsFontForContentSizeCategory = true
        titleLabel.textAlignment = .left
        titleLabel.numberOfLines = 1
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        updateBookmark(isBookmarked: false)
        updateFavorite(isFavorite: false)
        favoriteButton.addTarget(self, action: #selector(favoriteTapped), for: .touchUpInside)
        favoriteButton.translatesAutoresizingMaskIntoConstraints = false

        bookmarkButton.addTarget(self, action: #selector(bookmarkTapped), for: .touchUpInside)
        bookmarkButton.translatesAutoresizingMaskIntoConstraints = false

        moreButton.setImage(UIImage(systemName: "ellipsis"), for: .normal)
        moreButton.accessibilityLabel = NSLocalizedString("reader.more", comment: "")
        moreButton.addTarget(self, action: #selector(moreTapped), for: .touchUpInside)
        moreButton.translatesAutoresizingMaskIntoConstraints = false

        let actionStack = UIStackView(arrangedSubviews: [favoriteButton, bookmarkButton, moreButton])
        actionStack.axis = .horizontal
        actionStack.alignment = .center
        actionStack.spacing = 0
        actionStack.translatesAutoresizingMaskIntoConstraints = false

        topBar.contentView.addSubview(closeButton)
        topBar.contentView.addSubview(titleLabel)
        topBar.contentView.addSubview(actionStack)

        NSLayoutConstraint.activate([
            topBar.leadingAnchor.constraint(equalTo: leadingAnchor),
            topBar.trailingAnchor.constraint(equalTo: trailingAnchor),
            topBar.topAnchor.constraint(equalTo: topAnchor),
            topBar.bottomAnchor.constraint(
                equalTo: statusBarSpace.bottomAnchor,
                constant: Layout.topBarContentHeight
            ),

            closeButton.leadingAnchor.constraint(equalTo: safeAreaLayoutGuide.leadingAnchor, constant: 2),
            closeButton.bottomAnchor.constraint(
                equalTo: topBar.contentView.bottomAnchor,
                constant: -Layout.topBarButtonBottomInset
            ),
            closeButton.widthAnchor.constraint(equalToConstant: 44),
            closeButton.heightAnchor.constraint(equalToConstant: 36),

            titleLabel.centerYAnchor.constraint(equalTo: closeButton.centerYAnchor),
            titleLabel.leadingAnchor.constraint(equalTo: closeButton.trailingAnchor, constant: 4),

            actionStack.leadingAnchor.constraint(equalTo: titleLabel.trailingAnchor, constant: 8),
            actionStack.trailingAnchor.constraint(equalTo: safeAreaLayoutGuide.trailingAnchor, constant: -6),
            actionStack.centerYAnchor.constraint(equalTo: closeButton.centerYAnchor),

            favoriteButton.widthAnchor.constraint(equalToConstant: 44),
            favoriteButton.heightAnchor.constraint(equalToConstant: 36),
            bookmarkButton.widthAnchor.constraint(equalToConstant: 44),
            bookmarkButton.heightAnchor.constraint(equalToConstant: 36),
            moreButton.widthAnchor.constraint(equalToConstant: 44),
            moreButton.heightAnchor.constraint(equalToConstant: 36)
        ])
    }

    private func configureBottomBar() {
        previousChapterButton.setTitle(NSLocalizedString("reader.previousChapter", comment: ""), for: .normal)
        previousChapterButton.titleLabel?.font = .preferredFont(forTextStyle: .callout)
        previousChapterButton.accessibilityLabel = NSLocalizedString("reader.previousChapter", comment: "")
        previousChapterButton.addTarget(self, action: #selector(previousChapterTapped), for: .touchUpInside)
        previousChapterButton.translatesAutoresizingMaskIntoConstraints = false

        nextChapterButton.setTitle(NSLocalizedString("reader.nextChapter", comment: ""), for: .normal)
        nextChapterButton.titleLabel?.font = .preferredFont(forTextStyle: .callout)
        nextChapterButton.accessibilityLabel = NSLocalizedString("reader.nextChapter", comment: "")
        nextChapterButton.addTarget(self, action: #selector(nextChapterTapped), for: .touchUpInside)
        nextChapterButton.translatesAutoresizingMaskIntoConstraints = false

        progressSlider.minimumValue = 0
        progressSlider.maximumValue = 1
        progressSlider.value = 0
        progressSlider.accessibilityLabel = NSLocalizedString("reader.progress.slider", comment: "")
        progressSlider.addTarget(self, action: #selector(progressSliderTouchBegan), for: .touchDown)
        progressSlider.addTarget(self, action: #selector(progressSliderChanged), for: .valueChanged)
        progressSlider.addTarget(
            self,
            action: #selector(progressSliderTouchFinished),
            for: [.touchUpInside, .touchUpOutside]
        )
        progressSlider.addTarget(self, action: #selector(progressSliderTouchCancelled), for: .touchCancel)
        progressSlider.translatesAutoresizingMaskIntoConstraints = false

        catalogButton.setImage(UIImage(systemName: "list.bullet"), for: .normal)
        catalogButton.setTitle(NSLocalizedString("reader.catalog", comment: ""), for: .normal)
        configureBottomActionButton(catalogButton)
        catalogButton.accessibilityLabel = NSLocalizedString("reader.catalog", comment: "")
        catalogButton.addTarget(self, action: #selector(catalogTapped), for: .touchUpInside)

        settingsButton.setImage(UIImage(systemName: "textformat"), for: .normal)
        settingsButton.setTitle(NSLocalizedString("reader.settings", comment: ""), for: .normal)
        configureBottomActionButton(settingsButton)
        settingsButton.accessibilityLabel = NSLocalizedString("reader.settings", comment: "")
        settingsButton.addTarget(self, action: #selector(settingsTapped), for: .touchUpInside)

        let leftProgressSeparator = makeVerticalMenuSeparator()
        let rightProgressSeparator = makeVerticalMenuSeparator()
        let actionRowTopSeparator = makeHorizontalMenuSeparator()
        let progressSliderContainer = UIView()
        progressSliderContainer.clipsToBounds = false
        progressSliderContainer.translatesAutoresizingMaskIntoConstraints = false
        progressSliderContainer.addSubview(progressSlider)

        let progressRowContainer = UIView()
        progressRowContainer.backgroundColor = MenuStyle.progressRowBackgroundColor
        progressRowContainer.translatesAutoresizingMaskIntoConstraints = false

        let progressRow = UIStackView(arrangedSubviews: [
            previousChapterButton,
            leftProgressSeparator,
            progressSliderContainer,
            rightProgressSeparator,
            nextChapterButton
        ])
        progressRow.axis = .horizontal
        progressRow.alignment = .fill
        progressRow.spacing = 0
        progressRow.translatesAutoresizingMaskIntoConstraints = false

        let actionRow = UIStackView(arrangedSubviews: [catalogButton, settingsButton])
        actionRow.axis = .horizontal
        actionRow.alignment = .fill
        actionRow.distribution = .fillEqually
        actionRow.spacing = 0
        actionRow.backgroundColor = MenuStyle.barBackgroundColor
        actionRow.translatesAutoresizingMaskIntoConstraints = false

        bottomBar.contentView.addSubview(progressRowContainer)
        progressRowContainer.addSubview(progressRow)
        bottomBar.contentView.addSubview(actionRowTopSeparator)
        bottomBar.contentView.addSubview(actionRow)

        NSLayoutConstraint.activate([
            bottomBar.leadingAnchor.constraint(equalTo: leadingAnchor),
            bottomBar.trailingAnchor.constraint(equalTo: trailingAnchor),
            bottomBar.bottomAnchor.constraint(equalTo: bottomAnchor),

            progressRowContainer.topAnchor.constraint(
                equalTo: bottomBar.topAnchor,
                constant: Layout.bottomBarTopInset
            ),
            progressRowContainer.leadingAnchor.constraint(equalTo: bottomBar.leadingAnchor),
            progressRowContainer.trailingAnchor.constraint(equalTo: bottomBar.trailingAnchor),
            progressRowContainer.heightAnchor.constraint(equalToConstant: Layout.progressRowHeight),

            progressRow.leadingAnchor.constraint(equalTo: progressRowContainer.leadingAnchor),
            progressRow.trailingAnchor.constraint(equalTo: progressRowContainer.trailingAnchor),
            progressRow.topAnchor.constraint(equalTo: progressRowContainer.topAnchor),
            progressRow.bottomAnchor.constraint(equalTo: progressRowContainer.bottomAnchor),
            progressRow.heightAnchor.constraint(equalToConstant: Layout.progressRowHeight),

            previousChapterButton.widthAnchor.constraint(equalToConstant: Layout.chapterButtonWidth),
            leftProgressSeparator.widthAnchor.constraint(equalToConstant: 1),
            progressSlider.leadingAnchor.constraint(
                equalTo: progressSliderContainer.leadingAnchor,
                constant: Layout.progressSliderHorizontalInset
            ),
            progressSlider.trailingAnchor.constraint(
                equalTo: progressSliderContainer.trailingAnchor,
                constant: -Layout.progressSliderHorizontalInset
            ),
            progressSlider.centerYAnchor.constraint(equalTo: progressSliderContainer.centerYAnchor),
            rightProgressSeparator.widthAnchor.constraint(equalToConstant: 1),
            nextChapterButton.widthAnchor.constraint(equalToConstant: Layout.chapterButtonWidth),

            actionRowTopSeparator.leadingAnchor.constraint(equalTo: bottomBar.leadingAnchor),
            actionRowTopSeparator.trailingAnchor.constraint(equalTo: bottomBar.trailingAnchor),
            actionRowTopSeparator.topAnchor.constraint(equalTo: progressRowContainer.bottomAnchor),
            actionRowTopSeparator.heightAnchor.constraint(equalToConstant: Layout.menuSeparatorThickness),

            actionRow.leadingAnchor.constraint(equalTo: bottomBar.leadingAnchor),
            actionRow.trailingAnchor.constraint(equalTo: bottomBar.trailingAnchor),
            actionRow.topAnchor.constraint(equalTo: actionRowTopSeparator.bottomAnchor),
            actionRow.bottomAnchor.constraint(
                equalTo: safeAreaLayoutGuide.bottomAnchor,
                constant: -Layout.bottomBarSafeAreaInset
            ),
            actionRow.heightAnchor.constraint(equalToConstant: Layout.bottomActionRowHeight)
        ])
    }

    private func configureProgressTooltip() {
        progressTooltipView.layer.cornerRadius = 4
        progressTooltipView.layer.masksToBounds = true
        progressTooltipView.alpha = 0
        progressTooltipView.isHidden = true
        progressTooltipView.isUserInteractionEnabled = false
        progressTooltipView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(progressTooltipView)

        progressTooltipLabel.font = .systemFont(ofSize: 14, weight: .regular)
        progressTooltipLabel.textColor = .white
        progressTooltipLabel.textAlignment = .center
        progressTooltipLabel.numberOfLines = 1
        progressTooltipLabel.adjustsFontSizeToFitWidth = true
        progressTooltipLabel.minimumScaleFactor = 0.86
        progressTooltipLabel.translatesAutoresizingMaskIntoConstraints = false
        progressTooltipView.addSubview(progressTooltipLabel)

        NSLayoutConstraint.activate([
            progressTooltipView.centerXAnchor.constraint(equalTo: centerXAnchor),
            progressTooltipView.widthAnchor.constraint(equalToConstant: Layout.progressTooltipWidth),
            progressTooltipView.bottomAnchor.constraint(
                equalTo: bottomBar.topAnchor,
                constant: -Layout.progressTooltipBottomSpacing
            ),
            progressTooltipLabel.leadingAnchor.constraint(
                equalTo: progressTooltipView.leadingAnchor,
                constant: Layout.progressTooltipHorizontalPadding
            ),
            progressTooltipLabel.trailingAnchor.constraint(
                equalTo: progressTooltipView.trailingAnchor,
                constant: -Layout.progressTooltipHorizontalPadding
            ),
            progressTooltipLabel.topAnchor.constraint(
                equalTo: progressTooltipView.topAnchor,
                constant: Layout.progressTooltipVerticalPadding
            ),
            progressTooltipLabel.bottomAnchor.constraint(
                equalTo: progressTooltipView.bottomAnchor,
                constant: -Layout.progressTooltipVerticalPadding
            )
        ])
    }

    private func configureFloatingActionButtons() {
        floatingActionStack.axis = .vertical
        floatingActionStack.alignment = .center
        floatingActionStack.distribution = .fill
        floatingActionStack.spacing = Layout.floatingButtonSpacing
        floatingActionStack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(floatingActionStack)

        configureFloatingButton(autoReadButton, systemName: "circle", titleKey: "reader.autoRead.placeholder")
        autoReadButton.addTarget(self, action: #selector(autoReadTapped), for: .touchUpInside)

        configureFloatingButton(darkModeButton, systemName: "moon.stars", titleKey: "reader.darkMode.placeholder")
        darkModeButton.addTarget(self, action: #selector(darkModeTapped), for: .touchUpInside)

        floatingActionStack.addArrangedSubview(autoReadButton)
        floatingActionStack.addArrangedSubview(darkModeButton)

        NSLayoutConstraint.activate([
            floatingActionStack.trailingAnchor.constraint(
                equalTo: safeAreaLayoutGuide.trailingAnchor,
                constant: -Layout.floatingButtonTrailingInset
            ),
            floatingActionStack.bottomAnchor.constraint(
                equalTo: bottomBar.topAnchor,
                constant: -Layout.floatingButtonBottomInset
            ),
            autoReadButton.widthAnchor.constraint(equalToConstant: Layout.floatingButtonSize),
            autoReadButton.heightAnchor.constraint(equalToConstant: Layout.floatingButtonSize),
            darkModeButton.widthAnchor.constraint(equalToConstant: Layout.floatingButtonSize),
            darkModeButton.heightAnchor.constraint(equalToConstant: Layout.floatingButtonSize)
        ])
    }

    private func configureFloatingButton(
        _ button: UIButton,
        systemName: String,
        titleKey: String
    ) {
        button.setImage(UIImage(systemName: systemName), for: .normal)
        button.setPreferredSymbolConfiguration(
            UIImage.SymbolConfiguration(pointSize: 18, weight: .regular),
            forImageIn: .normal
        )
        button.layer.cornerRadius = Layout.floatingButtonSize / 2
        button.layer.masksToBounds = true
        button.accessibilityLabel = NSLocalizedString(titleKey, comment: "")
        button.isUserInteractionEnabled = true
        button.translatesAutoresizingMaskIntoConstraints = false
    }

    private func configureMoreMenu() {
        moreMenuContainer.layer.cornerRadius = Layout.moreMenuCornerRadius
        moreMenuContainer.layer.masksToBounds = true
        moreMenuContainer.layer.borderWidth = 1
        moreMenuContainer.alpha = 0
        moreMenuContainer.isHidden = true
        moreMenuContainer.isUserInteractionEnabled = false
        moreMenuContainer.translatesAutoresizingMaskIntoConstraints = false
        addSubview(moreMenuContainer)

        moreMenuStack.axis = .vertical
        moreMenuStack.alignment = .fill
        moreMenuStack.distribution = .fill
        moreMenuStack.spacing = 0
        moreMenuStack.translatesAutoresizingMaskIntoConstraints = false
        moreMenuContainer.addSubview(moreMenuStack)

        let items: [(button: UIButton, titleKey: String, action: Selector)] = [
            (moreBookDetailButton, "reader.more.bookDetail", #selector(moreBookDetailTapped)),
            (moreContentSearchButton, "reader.more.contentSearch", #selector(moreContentSearchTapped)),
            (moreContentFilterButton, "reader.more.contentFilter", #selector(moreContentFilterTapped)),
            (morePageTouchAreasButton, "reader.more.pageTouchAreas", #selector(morePageTouchAreasTapped))
        ]
        let separatorCount = max(items.count - 1, 0)
        let menuHeight = CGFloat(items.count) * Layout.moreMenuRowHeight
            + CGFloat(separatorCount)

        for (index, item) in items.enumerated() {
            configureMoreMenuButton(item.button, titleKey: item.titleKey, action: item.action)
            moreMenuStack.addArrangedSubview(item.button)
            item.button.heightAnchor.constraint(equalToConstant: Layout.moreMenuRowHeight).isActive = true

            guard index < items.count - 1 else {
                continue
            }
            let separator = makeHorizontalMenuSeparator()
            moreMenuStack.addArrangedSubview(separator)
            separator.heightAnchor.constraint(equalToConstant: 1).isActive = true
        }

        NSLayoutConstraint.activate([
            moreMenuContainer.topAnchor.constraint(
                equalTo: topBar.bottomAnchor,
                constant: Layout.moreMenuTopSpacing
            ),
            moreMenuContainer.trailingAnchor.constraint(
                equalTo: safeAreaLayoutGuide.trailingAnchor,
                constant: -Layout.moreMenuTrailingInset
            ),
            moreMenuContainer.widthAnchor.constraint(equalToConstant: Layout.moreMenuWidth),
            moreMenuContainer.heightAnchor.constraint(equalToConstant: menuHeight),

            moreMenuStack.leadingAnchor.constraint(equalTo: moreMenuContainer.leadingAnchor),
            moreMenuStack.trailingAnchor.constraint(equalTo: moreMenuContainer.trailingAnchor),
            moreMenuStack.topAnchor.constraint(equalTo: moreMenuContainer.topAnchor),
            moreMenuStack.bottomAnchor.constraint(equalTo: moreMenuContainer.bottomAnchor)
        ])
    }

    private func configureMoreMenuButton(
        _ button: UIButton,
        titleKey: String,
        action: Selector
    ) {
        button.setTitle(NSLocalizedString(titleKey, comment: ""), for: .normal)
        button.titleLabel?.font = .preferredFont(forTextStyle: .callout)
        button.titleLabel?.adjustsFontForContentSizeCategory = true
        button.titleLabel?.lineBreakMode = .byTruncatingTail
        button.contentHorizontalAlignment = .leading
        button.contentEdgeInsets = UIEdgeInsets(
            top: 0,
            left: Layout.moreMenuHorizontalInset,
            bottom: 0,
            right: Layout.moreMenuHorizontalInset
        )
        button.addTarget(self, action: action, for: .touchUpInside)
        button.translatesAutoresizingMaskIntoConstraints = false
    }

    private func addMenuOverlay(to visualEffectView: UIVisualEffectView) {
        let overlayView = UIView()
        overlayView.backgroundColor = MenuStyle.barBackgroundColor
        overlayView.translatesAutoresizingMaskIntoConstraints = false
        overlayView.isUserInteractionEnabled = false
        visualEffectView.contentView.insertSubview(overlayView, at: 0)
        NSLayoutConstraint.activate([
            overlayView.leadingAnchor.constraint(equalTo: visualEffectView.contentView.leadingAnchor),
            overlayView.trailingAnchor.constraint(equalTo: visualEffectView.contentView.trailingAnchor),
            overlayView.topAnchor.constraint(equalTo: visualEffectView.contentView.topAnchor),
            overlayView.bottomAnchor.constraint(equalTo: visualEffectView.contentView.bottomAnchor)
        ])
    }

    private func makeVerticalMenuSeparator() -> UIView {
        let separator = UIView()
        separator.backgroundColor = MenuStyle.separatorColor
        separator.translatesAutoresizingMaskIntoConstraints = false
        return separator
    }

    private func makeHorizontalMenuSeparator() -> UIView {
        let separator = UIView()
        separator.backgroundColor = MenuStyle.separatorColor
        separator.translatesAutoresizingMaskIntoConstraints = false
        let edgeView = UIView()
        edgeView.backgroundColor = MenuStyle.separatorEdgeColor
        edgeView.translatesAutoresizingMaskIntoConstraints = false
        separator.addSubview(edgeView)
        NSLayoutConstraint.activate([
            edgeView.leadingAnchor.constraint(equalTo: separator.leadingAnchor),
            edgeView.trailingAnchor.constraint(equalTo: separator.trailingAnchor),
            edgeView.bottomAnchor.constraint(equalTo: separator.bottomAnchor),
            edgeView.heightAnchor.constraint(equalToConstant: 1)
        ])
        return separator
    }

    private func configureBottomActionButton(_ button: UIButton) {
        button.setPreferredSymbolConfiguration(
            UIImage.SymbolConfiguration(pointSize: 18, weight: .regular),
            forImageIn: .normal
        )
        var configuration = UIButton.Configuration.plain()
        configuration.title = button.title(for: .normal)
        configuration.image = button.image(for: .normal)
        configuration.baseForegroundColor = MenuStyle.primaryTextColor
        configuration.imagePlacement = .top
        configuration.imagePadding = 4
        configuration.contentInsets = NSDirectionalEdgeInsets(top: 12, leading: 0, bottom: 0, trailing: 0)
        configuration.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(pointSize: 18, weight: .regular)
        configuration.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
            var result = attributes
            result.font = UIFont.preferredFont(forTextStyle: .caption1)
            return result
        }
        button.configuration = configuration
        button.titleLabel?.adjustsFontForContentSizeCategory = true
        button.translatesAutoresizingMaskIntoConstraints = false
    }
}

extension ReaderV2MenuView {
    enum Layout {
        static let topBarContentHeight: CGFloat = 46
        static let topBarButtonBottomInset: CGFloat = 5
        static let bottomBarTopInset: CGFloat = 0
        static let bottomBarSafeAreaInset: CGFloat = 2
        static let progressRowHeight: CGFloat = 46
        static let bottomActionRowHeight: CGFloat = 48
        static let chapterButtonWidth: CGFloat = 74
        static let progressSliderHorizontalInset: CGFloat = 18
        static let progressTooltipBottomSpacing: CGFloat = 20
        static let progressTooltipHorizontalPadding: CGFloat = 12
        static let progressTooltipVerticalPadding: CGFloat = 6
        static let progressTooltipWidth: CGFloat = 140
        static let floatingButtonSize: CGFloat = 42
        static let floatingButtonSpacing: CGFloat = 16
        static let floatingButtonTrailingInset: CGFloat = 18
        static let floatingButtonBottomInset: CGFloat = 20
        static let moreMenuWidth: CGFloat = 188
        static let moreMenuRowHeight: CGFloat = 46
        static let moreMenuTopSpacing: CGFloat = 6
        static let moreMenuTrailingInset: CGFloat = 12
        static let moreMenuCornerRadius: CGFloat = 8
        static let moreMenuHorizontalInset: CGFloat = 18
        static let menuSeparatorThickness: CGFloat = 2
    }

    enum MenuStyle {
        static let topBarSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 20, weight: .light)
        static let topBarIconColor = UIColor(white: 0.68, alpha: 1)
        static let favoriteActiveColor = UIColor(red: 0.878, green: 0.424, blue: 0.396, alpha: 1)
        static let bookmarkActiveColor = UIColor(red: 216.0 / 255, green: 168.0 / 255, blue: 92.0 / 255, alpha: 1)
        static let barBackgroundColor = UIColor(red: 0.165, green: 0.165, blue: 0.165, alpha: 1)
        static let progressRowBackgroundColor = UIColor(red: 0.216, green: 0.216, blue: 0.216, alpha: 1)
        static let separatorColor = UIColor(red: 0.125, green: 0.125, blue: 0.125, alpha: 1)
        static let separatorEdgeColor = UIColor(red: 0.18, green: 0.18, blue: 0.18, alpha: 1)
        static let primaryTextColor = UIColor(white: 0.82, alpha: 1)
        static let secondaryTextColor = UIColor(white: 0.58, alpha: 1)
        static let progressTooltipBackgroundColor = UIColor(red: 0.133, green: 0.133, blue: 0.133, alpha: 1)
        static let floatingButtonColor = UIColor(red: 0.165, green: 0.165, blue: 0.165, alpha: 1)
        static let floatingButtonIconColor = UIColor(white: 0.48, alpha: 1)
    }
}
