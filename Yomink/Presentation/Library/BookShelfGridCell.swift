import Foundation
import SwiftUI
import UIKit

enum BookGridStyle {
    static let columnSpacing: CGFloat = 14
    static let rowSpacing: CGFloat = 22
    static let coverHorizontalInset: CGFloat = 6
    static let coverInitialFontSize: CGFloat = 40
}

/// 容器和单元格共用测量结果，中文回落字体的高度不能仅按西文字体 lineHeight 估算。
struct BookShelfGridTextMetrics {
    let titleFont: UIFont
    let progressFont: UIFont
    let maximumTitleHeight: CGFloat
    let progressHeight: CGFloat

    init(width: CGFloat, traits: UITraitCollection) {
        titleFont = UIFontMetrics(forTextStyle: .subheadline).scaledFont(for: .systemFont(ofSize: 14), compatibleWith: traits)
        let caption = UIFont.preferredFont(forTextStyle: .caption1, compatibleWith: traits)
        progressFont = .monospacedDigitSystemFont(ofSize: caption.pointSize, weight: .regular)
        maximumTitleHeight = max(2 * ceil(titleFont.lineHeight), Self.height(of: "中\n中", font: titleFont, width: width))
        progressHeight = max(ceil(progressFont.lineHeight), Self.height(of: "中", font: progressFont, width: .greatestFiniteMagnitude))
    }

    private static func height(of text: String, font: UIFont, width: CGFloat) -> CGFloat {
        ceil((text as NSString).boundingRect(with: CGSize(width: max(1, width), height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: font], context: nil).height)
    }
}

final class BookShelfGridCell: UICollectionViewCell {
    private let cover = UIView()
    private let initialLabel = UILabel()
    private let selectionHighlight = UIView()
    private let titleLabel = UILabel()
    private let progressLabel = UILabel()
    private let pinBackground = UIView()
    private let pinImage = UIImageView(image: UIImage(systemName: "pin.fill"))
    private let selectionBackground = UIView()
    private let selectionImage = UIImageView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        cover.backgroundColor = .systemGray5
        cover.layer.cornerRadius = BookCoverStyle.cornerRadius
        initialLabel.textAlignment = .center
        initialLabel.textColor = .secondaryLabel
        initialLabel.font = .systemFont(ofSize: BookGridStyle.coverInitialFontSize, weight: .semibold)
        initialLabel.adjustsFontSizeToFitWidth = true
        initialLabel.minimumScaleFactor = 0.7
        titleLabel.numberOfLines = 2
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.textColor = .label
        progressLabel.textColor = .systemGray
        progressLabel.lineBreakMode = .byTruncatingTail
        titleLabel.adjustsFontForContentSizeCategory = true
        progressLabel.adjustsFontForContentSizeCategory = true
        pinBackground.backgroundColor = .systemBackground
        pinBackground.layer.cornerRadius = 12
        pinImage.tintColor = .secondaryLabel
        pinImage.contentMode = .scaleAspectFit
        selectionBackground.backgroundColor = .white
        selectionBackground.layer.borderWidth = 1.5
        selectionBackground.layer.shadowColor = UIColor.black.cgColor
        selectionBackground.layer.shadowOpacity = 0.1
        selectionBackground.layer.shadowRadius = 1
        selectionBackground.layer.shadowOffset = CGSize(width: 0, height: 1)
        selectionHighlight.layer.cornerRadius = BookCoverStyle.cornerRadius
        selectionImage.contentMode = .scaleAspectFit
        [cover, initialLabel, selectionHighlight, titleLabel, progressLabel, pinBackground, pinImage, selectionBackground, selectionImage].forEach(contentView.addSubview)
        isAccessibilityElement = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(book: Book, isSelecting: Bool, isSelected: Bool, hasSelection: Bool, isBusy: Bool) {
        let title = book.title.trimmingCharacters(in: .whitespacesAndNewlines)
        titleLabel.text = title.isEmpty ? NSLocalizedString("library.untitledBook", comment: "") : title
        initialLabel.text = title.shelfFirstBookCoverCharacter.map(String.init) ?? NSLocalizedString("library.cover.fallbackInitial", comment: "")
        let metrics = BookShelfGridTextMetrics(width: max(1, bounds.width - 2 * BookGridStyle.coverHorizontalInset), traits: traitCollection)
        titleLabel.font = metrics.titleFont
        progressLabel.font = metrics.progressFont
        let progress = ReadingProgressFormatter.percentString(from: min(max(book.progressPercentage, 0), 1))
        progressLabel.text = String(format: NSLocalizedString("library.grid.progress", comment: ""), progress)
        pinBackground.isHidden = book.pinnedAt == nil
        pinImage.isHidden = pinBackground.isHidden
        selectionImage.isHidden = !isSelecting
        selectionBackground.isHidden = !isSelecting || !isSelected
        let accent = UIColor(named: "AccentColor") ?? .systemBlue
        if isSelected {
            let palette = UIImage.SymbolConfiguration(paletteColors: [.white, accent])
            selectionImage.image = UIImage(systemName: "checkmark.circle.fill", withConfiguration: palette)
        } else { selectionImage.image = UIImage(systemName: "circle") }
        selectionImage.tintColor = isSelected ? accent : .secondaryLabel
        selectionBackground.layer.borderColor = UIColor.systemBackground.resolvedColor(with: traitCollection).cgColor
        selectionHighlight.isHidden = !isSelecting || !isSelected
        selectionHighlight.backgroundColor = accent.withAlphaComponent(traitCollection.userInterfaceStyle == .dark ? 0.08 : 0.04)
        let opacity: CGFloat = isSelecting && !isSelected && hasSelection ? 0.82 : 1
        [cover, initialLabel, titleLabel, progressLabel].forEach { $0.alpha = opacity }
        contentView.alpha = 1
        accessibilityLabel = [titleLabel.text, book.pinnedAt == nil ? nil : NSLocalizedString("library.pin", comment: "")].compactMap { $0 }.joined(separator: "，")
        accessibilityValue = progressLabel.text
        accessibilityTraits = [.button]
        if isSelecting && isSelected { accessibilityTraits.insert(.selected) }
        if isBusy { accessibilityTraits.insert(.notEnabled) }
        setNeedsLayout()
    }

    func containsBookContent(_ point: CGPoint) -> Bool {
        layoutIfNeeded()
        return point.x >= 0 && point.x <= bounds.width && point.y >= 0 && point.y <= progressLabel.frame.maxY
    }

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        super.point(inside: point, with: event) && containsBookContent(point)
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        selectionImage.isHidden = true
        selectionImage.image = nil
        selectionBackground.isHidden = true
        selectionHighlight.isHidden = true
        pinImage.isHidden = true
        pinBackground.isHidden = true
        contentView.alpha = 1
        [cover, initialLabel, titleLabel, progressLabel].forEach { $0.alpha = 1 }
        accessibilityTraits = [.button]
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        selectionBackground.layer.borderColor = UIColor.systemBackground.resolvedColor(with: traitCollection).cgColor
        selectionHighlight.backgroundColor = (UIColor(named: "AccentColor") ?? .systemBlue)
            .withAlphaComponent(traitCollection.userInterfaceStyle == .dark ? 0.08 : 0.04)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let inset = BookGridStyle.coverHorizontalInset
        let width = max(0, contentView.bounds.width - 2 * inset)
        let coverHeight = width / BookCoverStyle.aspectRatio
        cover.frame = CGRect(x: inset, y: 0, width: width, height: coverHeight)
        initialLabel.frame = cover.frame
        selectionHighlight.frame = cover.frame
        let metrics = BookShelfGridTextMetrics(width: width, traits: traitCollection)
        let fittedTitleHeight = min(metrics.maximumTitleHeight,
            ceil(titleLabel.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height))
        titleLabel.frame = CGRect(x: inset, y: coverHeight + 6, width: width, height: fittedTitleHeight)
        progressLabel.frame = CGRect(x: inset, y: titleLabel.frame.maxY + 6, width: width, height: metrics.progressHeight)
        let pinFont = UIFont.preferredFont(forTextStyle: .caption1, compatibleWith: traitCollection)
        pinImage.preferredSymbolConfiguration = UIImage.SymbolConfiguration(font: pinFont)
        let pinSize = pinImage.intrinsicContentSize
        let pinBounds = CGRect(x: inset + 5, y: 5, width: pinSize.width + 10, height: pinSize.height + 10)
        let diameter = min(pinBounds.width, pinBounds.height)
        pinBackground.frame = CGRect(x: pinBounds.midX - diameter / 2, y: pinBounds.midY - diameter / 2,
            width: diameter, height: diameter)
        pinBackground.layer.cornerRadius = diameter / 2
        pinBackground.backgroundColor = UIColor.systemBackground.withAlphaComponent(0.9)
        pinImage.frame = CGRect(x: pinBounds.midX - pinSize.width / 2,
            y: pinBounds.midY - pinSize.height / 2, width: pinSize.width, height: pinSize.height)
        selectionImage.preferredSymbolConfiguration = UIImage.SymbolConfiguration(font: UIFont.preferredFont(forTextStyle: .title3, compatibleWith: traitCollection))
        let selectionSize = selectionImage.intrinsicContentSize
        selectionImage.frame = CGRect(x: cover.frame.maxX - selectionSize.width - 6,
            y: cover.frame.maxY - selectionSize.height - 6, width: selectionSize.width, height: selectionSize.height)
        selectionBackground.frame = selectionImage.frame
        selectionBackground.layer.cornerRadius = selectionBackground.bounds.width / 2
    }
}
