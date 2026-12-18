import SwiftUI
import UIKit

@MainActor
final class ReaderBookDetailEditViewController: UIViewController, UITextViewDelegate, UIGestureRecognizerDelegate, UINavigationControllerDelegate, UIViewControllerAnimatedTransitioning, UIViewControllerInteractiveTransitioning {
    private var book: Book
    private let repository: any BookDetailsRepository
    private let onSaved: (Book) -> Void
    private let scrollView = UIScrollView()
    private let stackView = UIStackView()
    private let titleTextField = UITextField()
    private let authorTextField = UITextField()
    private let tagsButton = UIButton(type: .system)
    private let introTextView = UITextView()
    private let introPlaceholderLabel = UILabel()
    private var introHeightConstraint: NSLayoutConstraint!
    private var isSaving = false
    private var availableTagNames: [UUID: String] = [:]
    private var selectedTagIDs: Set<UUID> = []
    private var hasLoadedTags = false
    private var isLoadingTags = false
    private var originalTagIDs: Set<UUID> = []
    private weak var previousPopDelegate: UIGestureRecognizerDelegate?
    private weak var previousNavigationDelegate: UINavigationControllerDelegate?
    private weak var protectedNavigationController: UINavigationController?
    private var allowsExit = false
    private var lastScrollViewportSize = CGSize.zero
    private var lastScrollContentSize = CGSize.zero

    init(
        book: Book,
        repository: any BookDetailsRepository,
        onSaved: @escaping (Book) -> Void
    ) {
        self.book = book
        self.repository = repository
        self.onSaved = onSaved
        super.init(nibName: nil, bundle: nil)
        navigationItem.largeTitleDisplayMode = .never
        title = NSLocalizedString("reader.bookDetail.editTitle", comment: "")
        navigationItem.backButtonTitle = NSLocalizedString("common.back", comment: "")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemGroupedBackground
        navigationItem.rightBarButtonItem = UIBarButtonItem(
            title: NSLocalizedString("common.save", comment: ""),
            style: .done,
            target: self,
            action: #selector(saveButtonTapped)
        )
        navigationItem.rightBarButtonItem?.isEnabled = false
        configureFields()
        tagsButton.isEnabled = false
        configureLayout()
        loadTags()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        if let navigationController, navigationController.delegate !== self {
            protectedNavigationController = navigationController
            previousNavigationDelegate = navigationController.delegate
            navigationController.delegate = self
        }
        if let gesture = navigationController?.interactivePopGestureRecognizer {
            if gesture.delegate !== self { previousPopDelegate = gesture.delegate }
            gesture.delegate = self
            gesture.isEnabled = true
        }
        // 入场前完成简介高度与滚动状态，避免首帧先露出末尾再回到顶部。
        UIView.performWithoutAnimation { view.layoutIfNeeded() }
        if !hasLoadedTags, isViewLoaded {
            loadTags()
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        if let gesture = navigationController?.interactivePopGestureRecognizer, gesture.delegate === self {
            gesture.delegate = previousPopDelegate
        }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        // UIKit 在 willDisappear 之后才询问交互控制器；提前归还会把可取消转场变成普通 pop。
        if let navigationController = protectedNavigationController, navigationController.delegate === self {
            navigationController.delegate = previousNavigationDelegate
        }
    }

    override func viewWillLayoutSubviews() {
        super.viewWillLayoutSubviews()
        // 按约束中的左右卡片间距计算最终宽度，在布局前确定高度。
        updateIntroLayout(width: max(0, view.safeAreaLayoutGuide.layoutFrame.width - 60))
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        updateIntroLayout()
        scrollView.layoutIfNeeded()
        if scrollView.bounds.size != lastScrollViewportSize || scrollView.contentSize != lastScrollContentSize {
            lastScrollViewportSize = scrollView.bounds.size
            lastScrollContentSize = scrollView.contentSize
            revealIntroCaret()
        }
    }

    var hasUnsavedChanges: Bool {
        // 输入控件尚未装载原值时，不把它们的初始空值当成用户修改。
        guard isViewLoaded else { return false }
        return (titleTextField.text ?? "") != book.title
            || (authorTextField.text ?? "") != (book.author ?? "")
            || introTextView.text != (book.intro ?? "")
            || (hasLoadedTags && selectedTagIDs != originalTagIDs)
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let navigationController, navigationController.viewControllers.count > 1,
              navigationController.transitionCoordinator == nil, !isSaving else { return false }
        if hasUnsavedChanges {
            confirmDiscardChanges()
            return false
        }
        return true
    }

    func navigationController(_ navigationController: UINavigationController,
                              animationControllerFor operation: UINavigationController.Operation,
                              from fromVC: UIViewController, to toVC: UIViewController) -> UIViewControllerAnimatedTransitioning? {
        if operation == .pop, fromVC === self, !allowsExit, isSaving || hasUnsavedChanges {
            return self
        }
        return previousNavigationDelegate?.navigationController?(navigationController, animationControllerFor: operation, from: fromVC, to: toVC)
    }

    func navigationController(_ navigationController: UINavigationController,
                              interactionControllerFor animationController: UIViewControllerAnimatedTransitioning) -> UIViewControllerInteractiveTransitioning? {
        if animationController === self { return self }
        return previousNavigationDelegate?.navigationController?(navigationController, interactionControllerFor: animationController)
    }

    func navigationController(_ navigationController: UINavigationController, willShow viewController: UIViewController, animated: Bool) {
        previousNavigationDelegate?.navigationController?(navigationController, willShow: viewController, animated: animated)
    }

    func navigationController(_ navigationController: UINavigationController, didShow viewController: UIViewController, animated: Bool) {
        previousNavigationDelegate?.navigationController?(navigationController, didShow: viewController, animated: animated)
    }

    func navigationControllerSupportedInterfaceOrientations(_ navigationController: UINavigationController) -> UIInterfaceOrientationMask {
        previousNavigationDelegate?.navigationControllerSupportedInterfaceOrientations?(navigationController)
            ?? navigationController.topViewController?.supportedInterfaceOrientations ?? .all
    }

    func navigationControllerPreferredInterfaceOrientationForPresentation(_ navigationController: UINavigationController) -> UIInterfaceOrientation {
        previousNavigationDelegate?.navigationControllerPreferredInterfaceOrientationForPresentation?(navigationController)
            ?? navigationController.topViewController?.preferredInterfaceOrientationForPresentation ?? .portrait
    }

    func transitionDuration(using transitionContext: UIViewControllerContextTransitioning?) -> TimeInterval { 0 }

    func animateTransition(using transitionContext: UIViewControllerContextTransitioning) {
        transitionContext.completeTransition(!transitionContext.transitionWasCancelled)
    }

    var wantsInteractiveStart: Bool { true }

    func startInteractiveTransition(_ transitionContext: UIViewControllerContextTransitioning) {
        // 等 pop 调用完成导航栈初始化后再取消，否则同步恢复会被尚未结束的 pop 覆盖。
        DispatchQueue.main.async { [weak self] in
            transitionContext.cancelInteractiveTransition()
            transitionContext.completeTransition(false)
            DispatchQueue.main.async { [weak self] in self?.confirmDiscardChanges() }
        }
    }

    private func confirmDiscardChanges() {
        guard !isSaving, presentedViewController == nil else { return }
        view.endEditing(true)
        let alert = UIAlertController(
            title: NSLocalizedString("reader.bookDetail.unsavedTitle", comment: ""),
            message: NSLocalizedString("reader.bookDetail.unsavedMessage", comment: ""), preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: NSLocalizedString("reader.bookDetail.keepEditing", comment: ""), style: .cancel))
        alert.addAction(UIAlertAction(title: NSLocalizedString("reader.bookDetail.discardChanges", comment: ""), style: .destructive) { [weak self] _ in
            self?.popIfCurrentEditor()
        })
        present(alert, animated: true)
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if isViewLoaded {
            introPlaceholderLabel.font = .preferredFont(forTextStyle: .body, compatibleWith: traitCollection)
            configureTagsButtonTypography()
            view.setNeedsLayout()
        }
    }

    func textViewDidChange(_ textView: UITextView) {
        updateIntroLayout()
        view.setNeedsLayout()
        view.layoutIfNeeded()
        scrollView.layoutIfNeeded()
        revealIntroCaret()
    }

    func textViewDidChangeSelection(_ textView: UITextView) {
        revealIntroCaret()
    }

    private func revealIntroCaret() {
        guard introTextView.isFirstResponder, let selection = introTextView.selectedTextRange else { return }
        // 先完成文本排版，再按更新后的整页内容尺寸定位光标。
        introTextView.layoutManager.ensureLayout(for: introTextView.textContainer)
        let caret = introTextView.caretRect(for: selection.end)
        let rect = introTextView.convert(caret, to: scrollView).insetBy(dx: 0, dy: -12)
        scrollView.scrollRectToVisible(rect, animated: false)
    }

    private func updateIntroLayout(width proposedWidth: CGFloat? = nil) {
        introPlaceholderLabel.isHidden = !introTextView.text.isEmpty
        let width = proposedWidth ?? introTextView.bounds.width
        guard width > 0 else { return }
        let padding = introTextView.textContainer.lineFragmentPadding
        introPlaceholderLabel.frame = CGRect(x: 10 + padding, y: 12,
            width: max(0, width - 20 - padding * 2), height: introPlaceholderLabel.font.lineHeight)
        let fittingHeight = ceil(introTextView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height)
        let height = max(120, fittingHeight)
        if introHeightConstraint.constant != height { introHeightConstraint.constant = height }
    }

    @objc private func titleTextChanged() {
        updateSaveButton()
    }

    private func updateSaveButton() {
        titleTextField.isEnabled = !isSaving
        authorTextField.isEnabled = !isSaving
        introTextView.isEditable = !isSaving
        tagsButton.isEnabled = !isSaving && !isLoadingTags
        let title = titleTextField.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        navigationItem.rightBarButtonItem?.isEnabled = hasLoadedTags && !isSaving && !title.isEmpty
    }

    private func configureFields() {
        configureTextField(
            titleTextField,
            placeholder: NSLocalizedString("reader.bookDetail.name", comment: "")
        )
        titleTextField.text = book.title
        titleTextField.returnKeyType = .next
        titleTextField.addTarget(self, action: #selector(titleTextChanged), for: .editingChanged)
        titleTextField.addTarget(
            self,
            action: #selector(titleReturnTapped),
            for: .editingDidEndOnExit
        )

        configureTextField(
            authorTextField,
            placeholder: NSLocalizedString("reader.bookDetail.author", comment: "")
        )
        authorTextField.text = book.author
        authorTextField.returnKeyType = .next
        authorTextField.addTarget(
            self,
            action: #selector(authorReturnTapped),
            for: .editingDidEndOnExit
        )

        configureTagsButton()

        introTextView.isScrollEnabled = false
        introTextView.text = book.intro ?? ""
        introTextView.selectedRange = NSRange(location: 0, length: 0)
        introTextView.font = .preferredFont(forTextStyle: .body)
        introTextView.adjustsFontForContentSizeCategory = true
        introTextView.backgroundColor = .clear
        introTextView.textContainerInset = UIEdgeInsets(top: 12, left: 10, bottom: 12, right: 10)
        introTextView.delegate = self
        introTextView.translatesAutoresizingMaskIntoConstraints = false
        introPlaceholderLabel.text = NSLocalizedString("reader.bookDetail.introPlaceholder", comment: "")
        introPlaceholderLabel.font = .preferredFont(forTextStyle: .body)
        introPlaceholderLabel.adjustsFontForContentSizeCategory = true
        introPlaceholderLabel.textColor = .placeholderText
        introPlaceholderLabel.isUserInteractionEnabled = false
        introTextView.addSubview(introPlaceholderLabel)
        introHeightConstraint = introTextView.heightAnchor.constraint(equalToConstant: 120)
        introHeightConstraint.isActive = true
    }

    private func configureTextField(
        _ textField: UITextField,
        placeholder: String
    ) {
        textField.placeholder = placeholder
        textField.font = .preferredFont(forTextStyle: .body)
        textField.adjustsFontForContentSizeCategory = true
        textField.backgroundColor = .clear
        textField.clearButtonMode = .whileEditing
        textField.translatesAutoresizingMaskIntoConstraints = false
        textField.heightAnchor.constraint(greaterThanOrEqualToConstant: 48).isActive = true
    }

    private func configureTagsButton() {
        var configuration = UIButton.Configuration.plain()
        configuration.image = UIImage(systemName: "chevron.right", withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .semibold))
        configuration.imagePlacement = .trailing
        configuration.imagePadding = 8
        configuration.contentInsets = .zero
        configuration.baseForegroundColor = .secondaryLabel
        configuration.titleLineBreakMode = .byTruncatingTail
        tagsButton.configuration = configuration
        configureTagsButtonTypography()
        tagsButton.contentHorizontalAlignment = .right
        tagsButton.addTarget(
            self,
            action: #selector(tagsButtonTapped),
            for: .touchUpInside
        )
        tagsButton.translatesAutoresizingMaskIntoConstraints = false
        tagsButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 48).isActive = true
        updateTagsButtonTitle()
    }

    private func configureTagsButtonTypography() {
        let font = UIFont.preferredFont(forTextStyle: .body, compatibleWith: traitCollection)
        tagsButton.configuration?.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
            var result = attributes
            result.font = font
            return result
        }
    }

    private func configureLayout() {
        stackView.axis = .vertical
        stackView.spacing = 14
        stackView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.keyboardDismissMode = .interactive
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(scrollView)
        scrollView.addSubview(stackView)

        stackView.addArrangedSubview(
            fieldRow(
                title: NSLocalizedString("reader.bookDetail.name", comment: ""),
                content: titleTextField
            )
        )
        stackView.addArrangedSubview(
            fieldRow(
                title: NSLocalizedString("reader.bookDetail.author", comment: ""),
                content: authorTextField
            )
        )
        stackView.addArrangedSubview(
            fieldRow(
                title: NSLocalizedString("tags.field.title", comment: ""),
                content: tagsButton
            )
        )
        stackView.addArrangedSubview(introRow())

        NSLayoutConstraint.activate([
            scrollView.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor),
            stackView.leadingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.leadingAnchor, constant: 16),
            stackView.trailingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.trailingAnchor, constant: -16),
            stackView.widthAnchor.constraint(equalTo: scrollView.frameLayoutGuide.widthAnchor, constant: -32),
            stackView.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor, constant: 16),
            stackView.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor, constant: -16)
        ])
    }

    private func fieldRow(
        title: String,
        content: UIView
    ) -> UIView {
        let titleLabel = UILabel()
        titleLabel.text = title
        titleLabel.font = .preferredFont(forTextStyle: .body)
        titleLabel.adjustsFontForContentSizeCategory = true
        titleLabel.textColor = .label
        titleLabel.setContentHuggingPriority(.required, for: .horizontal)
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.numberOfLines = 0
        titleLabel.widthAnchor.constraint(equalToConstant: 64).isActive = true

        let row = UIStackView(arrangedSubviews: [titleLabel, content])
        row.axis = .horizontal
        row.alignment = .center
        row.spacing = 12
        row.translatesAutoresizingMaskIntoConstraints = false

        return formContainer(containing: row, verticalInset: 0)
    }

    private func introRow() -> UIView {
        let titleLabel = UILabel()
        titleLabel.text = NSLocalizedString("reader.bookDetail.intro", comment: "")
        titleLabel.font = .preferredFont(forTextStyle: .body)
        titleLabel.adjustsFontForContentSizeCategory = true
        titleLabel.textColor = .label

        let stack = UIStackView(arrangedSubviews: [titleLabel, introTextView])
        stack.axis = .vertical
        stack.spacing = 4
        stack.translatesAutoresizingMaskIntoConstraints = false

        return formContainer(containing: stack, verticalInset: 12)
    }

    private func formContainer(
        containing content: UIView,
        verticalInset: CGFloat
    ) -> UIView {
        let container = UIView()
        container.backgroundColor = .secondarySystemGroupedBackground
        container.layer.cornerRadius = 8
        container.addSubview(content)

        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 14),
            content.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -14),
            content.topAnchor.constraint(equalTo: container.topAnchor, constant: verticalInset),
            content.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -verticalInset)
        ])
        return container
    }

    @objc private func titleReturnTapped() {
        authorTextField.becomeFirstResponder()
    }

    @objc private func authorReturnTapped() {
        introTextView.becomeFirstResponder()
    }

    @objc private func tagsButtonTapped() {
        guard !isSaving else { return }
        guard hasLoadedTags else { loadTags(); return }
        let navigationActions = BookTagPickerNavigationActions()
        let picker = ReaderBookTagPickerHostView(
            repository: repository,
            initialSelectedTagIDs: selectedTagIDs,
            navigationActions: navigationActions,
            onSelectionChanged: { [weak self] nextValue in
                guard let self else {
                    return
                }
                self.selectedTagIDs = nextValue
                self.updateTagsButtonTitle()
            },
            onCatalogChanged: { [weak self] in
                self?.loadAvailableTags()
            }
        )
        let hostingController = UIHostingController(rootView: picker)
        hostingController.title = NSLocalizedString("tags.select.title", comment: "")
        hostingController.navigationItem.largeTitleDisplayMode = .never
        hostingController.navigationItem.rightBarButtonItem = UIBarButtonItem(
            title: NSLocalizedString("common.new", comment: ""),
            style: .plain,
            target: navigationActions,
            action: #selector(BookTagPickerNavigationActions.createTagButtonTapped)
        )
        navigationActions.createButton = hostingController.navigationItem.rightBarButtonItem
        navigationController?.pushViewController(hostingController, animated: true)
    }

    @objc private func saveButtonTapped() {
        guard hasLoadedTags, !isSaving else { return }
        // 先提交输入法中仍在组合的文字，再读取并校验本次保存的字段。
        view.endEditing(true)
        let title = titleTextField.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !title.isEmpty else { return }
        isSaving = true
        updateSaveButton()
        let author = authorTextField.text
        let intro = introTextView.text
        let tagIDs = selectedTagIDs == originalTagIDs ? nil : selectedTagIDs

        Task { [weak self] in
            guard let self else {
                return
            }
            do {
                let updated = try await repository.updateBookDetails(
                    id: book.id,
                    title: title,
                    author: author,
                    intro: intro,
                    tagIDs: tagIDs
                )
                self.book = updated
                if let tagIDs { self.originalTagIDs = tagIDs }
                self.onSaved(updated)
                // 保存可能恰好在一次被拦截的返回期间完成，等取消落地后再正常退出。
                if let coordinator = self.navigationController?.transitionCoordinator,
                   coordinator.animate(alongsideTransition: nil, completion: { [weak self] _ in
                       DispatchQueue.main.async { self?.popIfCurrentEditor() }
                   }) { return }
                self.popIfCurrentEditor()
            } catch {
                self.isSaving = false
                self.updateSaveButton()
                self.showError(error)
            }
        }
    }

    private func popIfCurrentEditor() {
        guard let navigationController, navigationController.topViewController === self,
              navigationController.viewControllers.count > 1 else {
            // 保存期间若已进入其他页面，返回时应能继续编辑，且以数据库规范化后的值为准。
            if isSaving {
                titleTextField.text = book.title
                authorTextField.text = book.author
                introTextView.text = book.intro
                isSaving = false
                updateSaveButton()
            }
            return
        }
        allowsExit = true
        navigationController.popViewController(animated: true)
    }

    private func loadTags() {
        guard !isLoadingTags, !hasLoadedTags else { return }
        isLoadingTags = true
        tagsButton.isEnabled = false
        let bookID = book.id
        let repository = repository
        Task { [weak self] in
            do {
                async let fetchedUsages = repository.fetchTagsWithUsage()
                async let fetchedBookTags = repository.fetchTags(bookID: bookID)
                let usages = try await fetchedUsages
                let bookTags = try await fetchedBookTags

                await MainActor.run {
                    guard let self else {
                        return
                    }
                    self.availableTagNames = Dictionary(
                        uniqueKeysWithValues: usages.map { usage in
                            (usage.id, usage.tag.name)
                        }
                    )
                    for tag in bookTags {
                        self.availableTagNames[tag.id] = tag.name
                    }
                    self.selectedTagIDs = Set(bookTags.map(\.id))
                    self.originalTagIDs = self.selectedTagIDs
                    self.isLoadingTags = false
                    self.hasLoadedTags = true
                    self.tagsButton.isEnabled = true
                    self.updateSaveButton()
                    self.updateTagsButtonTitle()
                }
            } catch {
                await MainActor.run {
                    guard let self else { return }
                    self.isLoadingTags = false
                    self.tagsButton.isEnabled = true
                    self.tagsButton.configuration?.title = NSLocalizedString("reader.bookDetail.retryTags", comment: "")
                    self.showError(error, retry: { [weak self] in self?.loadTags() })
                }
            }
        }
    }

    private func loadAvailableTags() {
        let repository = repository
        Task { [weak self] in
            do {
                let usages = try await repository.fetchTagsWithUsage()
                await MainActor.run {
                    guard let self else {
                        return
                    }
                    self.availableTagNames = Dictionary(
                        uniqueKeysWithValues: usages.map { usage in
                            (usage.id, usage.tag.name)
                        }
                    )
                    self.updateTagsButtonTitle()
                }
            } catch {
                await MainActor.run {
                    self?.showError(error)
                }
            }
        }
    }

    private func updateTagsButtonTitle() {
        let title: String
        let names = selectedTagIDs.compactMap { availableTagNames[$0] }.sorted {
            $0.localizedCaseInsensitiveCompare($1) == .orderedAscending
        }
        if selectedTagIDs.isEmpty {
            title = NSLocalizedString("tags.none", comment: "")
        } else if names.isEmpty {
            title = String(format: NSLocalizedString("tags.selected.count", comment: ""), selectedTagIDs.count)
        } else {
            let visibleNames = names.prefix(3).joined(separator: ", ")
            title = names.count <= 3 ? visibleNames : String(
                format: NSLocalizedString("tags.summary.more", comment: ""), visibleNames, names.count - 3
            )
        }
        tagsButton.configuration?.title = title
    }

    private func showError(_ error: Error, retry: (() -> Void)? = nil) {
        let alert = UIAlertController(
            title: NSLocalizedString("reader.error.title", comment: ""),
            message: error.localizedDescription,
            preferredStyle: .alert
        )
        if let retry {
            alert.addAction(UIAlertAction(title: NSLocalizedString("common.retry", comment: ""), style: .default) { _ in retry() })
            alert.addAction(UIAlertAction(title: NSLocalizedString("common.cancel", comment: ""), style: .cancel))
        } else {
            alert.addAction(UIAlertAction(title: NSLocalizedString("common.ok", comment: ""), style: .default))
        }
        present(alert, animated: true)
    }
}

private struct ReaderBookTagPickerHostView: View {
    let repository: any BookDetailsRepository
    let navigationActions: BookTagPickerNavigationActions
    let onSelectionChanged: (Set<UUID>) -> Void
    let onCatalogChanged: () -> Void

    @State private var selectedTagIDs: Set<UUID>

    init(
        repository: any BookDetailsRepository,
        initialSelectedTagIDs: Set<UUID>,
        navigationActions: BookTagPickerNavigationActions,
        onSelectionChanged: @escaping (Set<UUID>) -> Void,
        onCatalogChanged: @escaping () -> Void
    ) {
        self.repository = repository
        self.navigationActions = navigationActions
        self.onSelectionChanged = onSelectionChanged
        self.onCatalogChanged = onCatalogChanged
        _selectedTagIDs = State(initialValue: initialSelectedTagIDs)
    }

    var body: some View {
        BookTagPickerPage(
            repository: repository,
            selectedTagIDs: $selectedTagIDs,
            onCatalogChanged: onCatalogChanged,
            navigationChrome: .system,
            navigationActions: navigationActions
        )
        .onChange(of: selectedTagIDs) { nextValue in
            onSelectionChanged(nextValue)
        }
        .onDisappear {
            onSelectionChanged(selectedTagIDs)
        }
    }
}
