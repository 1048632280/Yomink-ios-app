import CoreText
import UIKit

enum ReaderV2Error: LocalizedError {
    case emptyBook
    case layoutUnavailable
    case pageUnavailable

    var errorDescription: String? {
        switch self {
        case .emptyBook:
            return NSLocalizedString("reader.error.bookNotFound", comment: "")
        case .layoutUnavailable:
            return NSLocalizedString("reader.error.layoutUnavailable", comment: "")
        case .pageUnavailable:
            return NSLocalizedString("reader.error.pageUnavailable", comment: "")
        }
    }
}

struct ReaderDivisionPage: @unchecked Sendable {
    let attributedText: NSAttributedString
    let displayRange: NSRange
    let usedHeight: CGFloat
}

struct ReaderDivisionResult: Sendable {
    let pages: [ReaderDivisionPage]
    let pageSize: CGSize
    let positionMap: FilteredReaderText

    var pageCount: Int { pages.count }

    // 按映射、UTF-16 字符及页元数据估算缓存下限，不遍历富文本或重复计入切片。
    var estimatedBytes: Int {
        positionMap.originalByteOffsetsByUTF16Index.count * (MemoryLayout<Int>.stride + 2)
            + pages.count * MemoryLayout<ReaderDivisionPage>.stride
    }

    init(pages: [ReaderDivisionPage], pageSize: CGSize = .zero, positionMap: FilteredReaderText) {
        self.pages = pages
        self.pageSize = pageSize
        self.positionMap = positionMap
    }

    func containsBookmark(offset: Int, replacementOffset: Int = 0, onPage pageIndex: Int) -> Bool {
        guard pages.indices.contains(pageIndex) else { return false }
        let location = positionMap.visibleIndex(forOriginalByteOffset: offset, replacementOffset: replacementOffset)
        return NSLocationInRange(location, pages[pageIndex].displayRange)
    }

    func bookmarkPreview(pageIndex: Int, originalByteOffset: Int?, replacementOffset: Int = 0) -> String {
        guard pages.indices.contains(pageIndex) else { return "" }
        let text = positionMap.displayText as NSString
        guard text.length > 0 else { return "" }
        let location = originalByteOffset.map {
            positionMap.visibleIndex(forOriginalByteOffset: $0, replacementOffset: replacementOffset)
        } ?? pages[pageIndex].displayRange.location
        let start = text.rangeOfComposedCharacterSequence(at: location).location
        var index = String.Index(utf16Offset: start, in: positionMap.displayText)
        let display = positionMap.displayText
        while index < display.endIndex, display[index].isWhitespace { index = display.index(after: index) }
        return String(display[index...].prefix(80))
    }

    func pageIndex(for record: ReaderRecord) -> Int {
        if let offset = record.originalByteOffset {
            return pageIndex(containingOriginalByteOffset: offset, replacementOffset: record.replacementOffset)
        }
        return 0
    }

    func pageIndex(containingOriginalByteOffset offset: Int, replacementOffset: Int = 0) -> Int {
        pageIndex(containingDisplayLocation: positionMap.visibleIndex(
            forOriginalByteOffset: offset, replacementOffset: replacementOffset
        ))
    }

    private func pageIndex(containingDisplayLocation location: Int) -> Int {
        var first = 0
        var end = pages.count
        while first < end {
            let middle = first + (end - first) / 2
            if NSMaxRange(pages[middle].displayRange) <= location { first = middle + 1 }
            else { end = middle }
        }
        return min(first, max(0, pages.count - 1))
    }
}

struct PaibanManager: Sendable {
    private struct PageStitchingContext {
        let continuesFromPrevious: Bool
        let continuesToNext: Bool
        let hasFollowingText: Bool
    }

    var layout: ReaderLayout
    var theme: ReaderTheme
    private let fontManager = ReaderFontManager()

    init(
        layout: ReaderLayout = .notchedPhone,
        theme: ReaderTheme = .standard
    ) {
        self.layout = layout
        self.theme = theme
    }

    func divideText(
        _ source: FilteredReaderText,
        chapterTitle: String,
        pageSize: CGSize,
        returnsHeights: Bool = false
    ) throws -> ReaderDivisionResult {
        try Task.checkCancellation()
        let map = try ReaderTextFilter.paginationText(from: source, chapterTitle: chapterTitle)
        return try paginateDisplayText(map, pageSize: pageSize, returnsHeights: returnsHeights)
    }

    // 缓存已有完整的展示文本和原文映射，尺寸变化时只需重新分页。
    func paginateDisplayText(_ map: FilteredReaderText, pageSize: CGSize, returnsHeights: Bool) throws -> ReaderDivisionResult {
        try Task.checkCancellation()
        let attributed = styledDisplayText(map.displayText, chapterTitle: map.chapterTitle ?? "")
        let size = Self.normalizedPageSize(pageSize)
        let pages = try paginate(attributed, pageSize: size, returnsHeights: returnsHeights)
        return ReaderDivisionResult(pages: pages, pageSize: size, positionMap: map)
    }

    // 展示文本已经携带原文映射，此处只赋属性，不能再次删改字符。
    private func styledDisplayText(_ fullText: String, chapterTitle title: String) -> NSAttributedString {
        let attributed = NSMutableAttributedString(string: fullText)
        guard attributed.length > 0 else {
            return attributed
        }

        let nsText = fullText as NSString
        let fullRange = NSRange(location: 0, length: nsText.length)
        let titleTextRange = title.isEmpty
            ? nil
            : NSRange(location: 0, length: (title as NSString).length)
        let titleAttributeRange = titleTextRange.map {
            NSRange(
                location: $0.location,
                length: min(fullRange.length, $0.length + (fullRange.length > $0.length ? 1 : 0))
            )
        }
        let bodyStart = titleAttributeRange.map { NSMaxRange($0) } ?? 0
        let bodyRange = NSRange(
            location: min(bodyStart, fullRange.length),
            length: max(fullRange.length - bodyStart, 0)
        )

        if let titleAttributeRange, titleAttributeRange.length > 0 {
            attributed.addAttributes(
                textAttributes(
                    fontSize: layout.fontSize + layout.titleFontSizeOffset,
                    lineSpacing: layout.titleLineSpacing,
                    paragraphSpacing: layout.titleParagraphSpacing,
                    wordSpacing: layout.titleWordSpacing,
                    firstLineIndent: 0,
                    fontWeight: layout.titleFontWeight
                ),
                range: titleAttributeRange
            )
        }
        if bodyRange.length > 0 {
            attributed.addAttributes(
                textAttributes(
                    fontSize: layout.fontSize,
                    lineSpacing: layout.lineSpacing,
                    paragraphSpacing: layout.paragraphSpacing,
                    wordSpacing: layout.wordSpacing,
                    firstLineIndent: layout.fontSize * layout.headIndent,
                    fontWeight: layout.fontWeight
                ),
                range: bodyRange
            )
        }

        return attributed
    }

    private func textAttributes(
        fontSize: CGFloat,
        lineSpacing: CGFloat,
        paragraphSpacing: CGFloat,
        wordSpacing: CGFloat,
        firstLineIndent: CGFloat,
        fontWeight: CGFloat
    ) -> [NSAttributedString.Key: Any] {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .justified
        paragraph.lineBreakMode = .byWordWrapping
        paragraph.lineSpacing = lineSpacing
        paragraph.paragraphSpacing = paragraphSpacing
        paragraph.firstLineHeadIndent = firstLineIndent

        return [
            .font: fontManager.font(size: fontSize, weightValue: fontWeight),
            .foregroundColor: theme.contentColor,
            .paragraphStyle: paragraph,
            .kern: NSNumber(value: Double(wordSpacing))
        ]
    }

    private func paginate(
        _ attributedText: NSAttributedString,
        pageSize: CGSize,
        returnsHeights: Bool
    ) throws -> [ReaderDivisionPage] {
        let framesetter = CTFramesetterCreateWithAttributedString(attributedText)
        let pageRect = CGRect(
            x: 0,
            y: 0,
            width: pageSize.width,
            height: pageSize.height
        )
        let path = CGMutablePath()
        path.addRect(pageRect)

        var pages: [ReaderDivisionPage] = []
        let fullText = attributedText.string
        var location = 0
        var consecutiveEmptyFrames = 0
        while location < attributedText.length {
            try Task.checkCancellation()
            let frame = CTFramesetterCreateFrame(
                framesetter,
                CFRange(location: location, length: attributedText.length - location),
                path,
                nil
            )
            let visible = CTFrameGetVisibleStringRange(frame)
            // 偶发空帧按字素前进，持续空帧则中止，避免为整章创建不可见的单字页。
            consecutiveEmptyFrames = visible.length == 0 ? consecutiveEmptyFrames + 1 : 0
            guard consecutiveEmptyFrames <= 128 else { throw ReaderV2Error.layoutUnavailable }
            let range = Self.visibleRange(
                visible,
                fallbackLocation: location,
                textLength: attributedText.length,
                fullText: fullText
            )
            let stitchingContext = Self.pageStitchingContext(
                for: range,
                in: fullText
            )

            let pageAttributedText = Self.pageAttributedText(
                from: attributedText,
                range: range,
                continuesFromPrevious: stitchingContext.continuesFromPrevious,
                normalizesTrailingParagraphSpacing: returnsHeights
            )
            let height = returnsHeights
                ? Self.measuredHeight(
                    for: pageAttributedText,
                    fittingWidth: pageRect.width,
                    fallback: pageRect.height
                ) + Self.trailingSpacing(
                    for: stitchingContext,
                    paragraphStyle: attributedText.attribute(.paragraphStyle,
                        at: NSMaxRange(range) - 1, effectiveRange: nil) as? NSParagraphStyle,
                    layout: layout
                )
                : pageRect.height
            pages.append(
                ReaderDivisionPage(
                    attributedText: pageAttributedText,
                    displayRange: range,
                    usedHeight: height
                )
            )
            location = range.location + range.length
        }

        return pages
    }

    private static func normalizedPageSize(_ size: CGSize) -> CGSize {
        CGSize(
            width: max(size.width.isFinite ? size.width : 0, 1),
            height: max(size.height.isFinite ? size.height : 0, 1)
        )
    }

    private static func pageAttributedText(
        from attributedText: NSAttributedString,
        range: NSRange,
        continuesFromPrevious: Bool,
        normalizesTrailingParagraphSpacing: Bool
    ) -> NSAttributedString {
        let pageAttributedText = NSMutableAttributedString(
            attributedString: attributedText.attributedSubstring(from: range)
        )
        guard pageAttributedText.length > 0 else {
            return pageAttributedText
        }

        if continuesFromPrevious {
            normalizeLeadingParagraphIndent(in: pageAttributedText)
        }

        if normalizesTrailingParagraphSpacing {
            normalizeTrailingParagraphSpacing(in: pageAttributedText)
        }

        return pageAttributedText
    }

    private static func normalizeLeadingParagraphIndent(
        in pageAttributedText: NSMutableAttributedString
    ) {
        let paragraphRange = (pageAttributedText.string as NSString)
            .paragraphRange(for: NSRange(location: 0, length: 0))
        guard let paragraphStyle = paragraphStyle(
            in: pageAttributedText,
            paragraphRange: paragraphRange
        ) else {
            return
        }
        let adjustedStyle = paragraphStyle.mutableCopy() as? NSMutableParagraphStyle
        adjustedStyle?.firstLineHeadIndent = 0
        if let adjustedStyle {
            pageAttributedText.addAttribute(
                .paragraphStyle,
                value: adjustedStyle,
                range: paragraphRange
            )
        }
    }

    private static func normalizeTrailingParagraphSpacing(
        in pageAttributedText: NSMutableAttributedString
    ) {
        let nsText = pageAttributedText.string as NSString
        let lastLocation = max(pageAttributedText.length - 1, 0)
        let paragraphRange = nsText.paragraphRange(
            for: NSRange(location: lastLocation, length: 0)
        )
        guard let paragraphStyle = paragraphStyle(
            in: pageAttributedText,
            paragraphRange: paragraphRange
        ) else {
            return
        }
        let adjustedStyle = paragraphStyle.mutableCopy() as? NSMutableParagraphStyle
        adjustedStyle?.paragraphSpacing = 0
        if let adjustedStyle {
            pageAttributedText.addAttribute(
                .paragraphStyle,
                value: adjustedStyle,
                range: paragraphRange
            )
        }
    }

    private static func paragraphStyle(
        in pageAttributedText: NSAttributedString,
        paragraphRange: NSRange
    ) -> NSParagraphStyle? {
        guard pageAttributedText.length > 0,
              paragraphRange.length > 0 else {
            return nil
        }
        let styleLocation = min(
            max(paragraphRange.location, 0),
            pageAttributedText.length - 1
        )
        return pageAttributedText.attribute(
            .paragraphStyle,
            at: styleLocation,
            effectiveRange: nil
        ) as? NSParagraphStyle
    }

    private static func pageStitchingContext(
        for range: NSRange,
        in text: String
    ) -> PageStitchingContext {
        let end = range.location + range.length
        let nsText = text as NSString
        let hasFollowingText = end < nsText.length
        return PageStitchingContext(
            continuesFromPrevious: isParagraphContinuation(at: range.location, in: text),
            continuesToNext: hasFollowingText
                && isParagraphContinuation(at: end, in: text),
            hasFollowingText: hasFollowingText
        )
    }

    private static func isParagraphContinuation(
        at location: Int,
        in text: String
    ) -> Bool {
        let nsText = text as NSString
        guard location > 0,
              location < nsText.length else {
            return false
        }
        return !isNewline(at: location - 1, in: nsText)
            && !isNewline(at: location, in: nsText)
    }

    private static func trailingSpacing(
        for stitchingContext: PageStitchingContext,
        paragraphStyle: NSParagraphStyle?,
        layout: ReaderLayout
    ) -> CGFloat {
        guard stitchingContext.hasFollowingText else {
            return chapterBreakSpacing(layout: layout)
        }
        let lineSpacing = paragraphStyle?.lineSpacing ?? layout.lineSpacing
        let paragraphSpacing = paragraphStyle?.paragraphSpacing ?? layout.paragraphSpacing
        return max(0, lineSpacing + (stitchingContext.continuesToNext ? 0 : paragraphSpacing))
    }

    private static func chapterBreakSpacing(layout: ReaderLayout) -> CGFloat {
        let lineHeight = layout.fontSize + max(0, layout.lineSpacing)
        return max(lineHeight * 6, layout.paragraphSpacing)
    }

    private static func visibleRange(
        _ visible: CFRange,
        fallbackLocation: Int,
        textLength: Int,
        fullText: String
    ) -> NSRange {
        // 每页从上一页末尾开始；CoreText 返回的可见起点不能造成原文空洞。
        let location = min(max(fallbackLocation, 0), textLength)
        let visibleEnd = min(max(visible.location + visible.length, location), textLength)
        let visibleLength = max(visibleEnd - location, 0)
        if visibleLength > 0 {
            return NSRange(location: location, length: visibleLength)
        }

        guard fallbackLocation < textLength else {
            return NSRange(location: textLength, length: 0)
        }
        let nsText = fullText as NSString
        let composed = nsText.rangeOfComposedCharacterSequence(at: fallbackLocation)
        return NSRange(
            location: fallbackLocation,
            length: min(max(composed.length, 1), textLength - fallbackLocation)
        )
    }

    private static func isNewline(
        at location: Int,
        in nsText: NSString
    ) -> Bool {
        guard location >= 0,
              location < nsText.length else {
            return false
        }
        let character = nsText.substring(with: NSRange(location: location, length: 1))
        return character.rangeOfCharacter(from: .newlines) != nil
    }

    private static func measuredHeight(
        for attributedText: NSAttributedString,
        fittingWidth: CGFloat,
        fallback: CGFloat
    ) -> CGFloat {
        guard attributedText.length > 0 else { return max(1, fallback) }
        // 切片已调整首行缩进和末段间距，只对最终绘制文本建一次测量帧。
        let framesetter = CTFramesetterCreateWithAttributedString(attributedText)
        return max(1, ceil(measuredLineHeight(
            framesetter: framesetter,
            frameRange: CFRange(location: 0, length: attributedText.length),
            fittingWidth: fittingWidth,
            fallback: fallback
        )))
    }

    private static func measuredLineHeight(
        framesetter: CTFramesetter,
        frameRange: CFRange,
        fittingWidth: CGFloat,
        fallback: CGFloat
    ) -> CGFloat {
        let pathHeight = max(fallback * 2, 1_000)
        let path = CGMutablePath()
        path.addRect(
            CGRect(
                x: 0,
                y: 0,
                width: max(1, fittingWidth),
                height: pathHeight
            )
        )
        let frame = CTFramesetterCreateFrame(
            framesetter,
            frameRange,
            path,
            nil
        )
        let lines = CTFrameGetLines(frame)
        let lineCount = CFArrayGetCount(lines)
        guard lineCount > 0 else {
            return fallback
        }

        var origins = Array(repeating: CGPoint.zero, count: lineCount)
        CTFrameGetLineOrigins(frame, CFRange(location: 0, length: 0), &origins)
        var minY = CGFloat.greatestFiniteMagnitude
        var maxY = -CGFloat.greatestFiniteMagnitude
        for index in 0..<lineCount {
            let line = unsafeBitCast(
                CFArrayGetValueAtIndex(lines, index),
                to: CTLine.self
            )
            var ascent: CGFloat = 0
            var descent: CGFloat = 0
            var leading: CGFloat = 0
            CTLineGetTypographicBounds(line, &ascent, &descent, &leading)
            let baselineY = origins[index].y
            minY = min(minY, baselineY - descent)
            maxY = max(maxY, baselineY + ascent + leading)
        }
        guard minY.isFinite,
              maxY.isFinite,
              maxY >= minY else {
            return fallback
        }
        return max(1, maxY - minY)
    }

}
