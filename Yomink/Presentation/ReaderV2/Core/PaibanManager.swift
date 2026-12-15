import CoreText
import UIKit

struct ReaderDivisionPage: @unchecked Sendable {
    let attributedText: NSAttributedString
    let displayRange: NSRange
    let usedHeight: CGFloat
    let sourceAttributedText: NSAttributedString

    init(
        attributedText: NSAttributedString,
        displayRange: NSRange,
        usedHeight: CGFloat,
        sourceAttributedText: NSAttributedString? = nil
    ) {
        self.attributedText = attributedText
        self.displayRange = displayRange
        self.usedHeight = usedHeight
        self.sourceAttributedText = sourceAttributedText ?? attributedText
    }
}

struct ReaderDivisionResult: @unchecked Sendable {
    let pages: [ReaderDivisionPage]
    let requestedDoubleColumn: Bool
    let usesDoubleColumn: Bool
    let pageSize: CGSize
    var positionMap: FilteredReaderText?

    var pageCount: Int {
        pages.count
    }

    var pageHeights: [CGFloat] {
        pages.map(\.usedHeight)
    }

    init(
        pages: [ReaderDivisionPage],
        requestedDoubleColumn: Bool = false,
        usesDoubleColumn: Bool = false,
        pageSize: CGSize = .zero,
        positionMap: FilteredReaderText? = nil
    ) {
        self.pages = pages
        self.requestedDoubleColumn = requestedDoubleColumn
        self.usesDoubleColumn = usesDoubleColumn
        self.pageSize = pageSize
        self.positionMap = positionMap
    }

    func containsBookmark(offset: Int, onPage pageIndex: Int) -> Bool {
        guard pages.indices.contains(pageIndex), let positionMap else { return false }
        let location = positionMap.displayUTF16Index(containingOriginalByteOffset: offset)
        return NSLocationInRange(location, pages[pageIndex].displayRange)
    }

    func bookmarkPreview(pageIndex: Int, originalByteOffset: Int?) -> String {
        guard pages.indices.contains(pageIndex) else { return "" }
        let text: String
        let location: Int
        if let originalByteOffset, let positionMap {
            // 使用章节展示文本，摘要可自然延续到下一分页切片。
            text = positionMap.displayText
            location = positionMap.displayUTF16Index(containingOriginalByteOffset: originalByteOffset)
        } else {
            text = pages[pageIndex].attributedText.string
            location = 0
        }
        let nsText = text as NSString
        guard nsText.length > 0 else { return "" }
        let safeLocation = min(max(location, 0), nsText.length)
        let boundary = safeLocation < nsText.length
            ? nsText.rangeOfComposedCharacterSequence(at: safeLocation).location : safeLocation
        return String(nsText.substring(from: boundary).trimmingCharacters(in: .whitespacesAndNewlines).prefix(80))
    }

    func pageIndex(for record: ReaderRecord) -> Int {
        if let offset = record.originalByteOffset {
            return pageIndex(containingOriginalByteOffset: offset)
        }
        guard !pages.isEmpty else {
            return 0
        }
        let length = pages.reduce(0) { max($0, $1.sourceAttributedText.length, NSMaxRange($1.displayRange)) }
        let location = min(Int(Double(length) * ReaderPageModel.clampedProgress(record.progress)), max(length - 1, 0))
        return pages.firstIndex { NSLocationInRange(location, $0.displayRange) }
            ?? ReaderPageCalculator.pageIndex(
                pageCount: pageCount, pageIndex: 0, progress: record.progress, usesPageIndex: false
            )
    }

    func pageIndex(containingOriginalByteOffset offset: Int) -> Int {
        guard let positionMap, !pages.isEmpty else {
            return 0
        }
        let location = min(
            positionMap.displayUTF16Index(containingOriginalByteOffset: offset),
            max(positionMap.displayText.utf16.count - 1, 0)
        )
        return pages.firstIndex { NSLocationInRange(location, $0.displayRange) } ?? max(pages.count - 1, 0)
    }
}

struct PaibanManager {
    private struct PageStitchingContext {
        let continuesFromPrevious: Bool
        let continuesToNext: Bool
        let hasFollowingText: Bool
    }

    var layout: ReaderLayout
    var theme: ReaderTheme
    var fontManager: ReaderFontManager

    init(
        layout: ReaderLayout = .notchedPhone,
        theme: ReaderTheme = .standard,
        fontManager: ReaderFontManager = ReaderFontManager()
    ) {
        self.layout = layout
        self.theme = theme
        self.fontManager = fontManager
    }

    func divideText(
        _ text: String,
        chapterTitle: String,
        chapterIndex _: Int,
        pageSize: CGSize,
        doubleColumn: Bool = false,
        returnsHeights: Bool = false,
        sourceText: FilteredReaderText? = nil
    ) -> ReaderDivisionResult {
        let title = chapterTitle.trimmingUnicodeWhitespace()
        let positionMap = ReaderTextFilter.paginationText(
            from: sourceText ?? ReaderTextFilter.identityFilteredText(for: text),
            chapterTitle: title
        )
        let attributedText = attributedText(
            text: positionMap.displayText,
            chapterTitle: title
        )
        var result = paginate(
            attributedText,
            pageSize: pageSize,
            requestedDoubleColumn: doubleColumn,
            returnsHeights: returnsHeights
        )
        result.positionMap = positionMap
        return result
    }

    func pageIndex(
        pageCount: Int,
        pageIndex: Int,
        progress: Double,
        usesPageIndex: Bool
    ) -> Int {
        ReaderPageCalculator.pageIndex(
            pageCount: pageCount,
            pageIndex: pageIndex,
            progress: progress,
            usesPageIndex: usesPageIndex
        )
    }

    func pageProgress(
        pageCount: Int,
        pageIndex: Int,
        progress: Double,
        usesPageIndex: Bool
    ) -> Double {
        ReaderPageCalculator.pageProgress(
            pageCount: pageCount,
            pageIndex: pageIndex,
            progress: progress,
            usesPageIndex: usesPageIndex
        )
    }

    func attributedText(
        text: String,
        chapterTitle: String
    ) -> NSAttributedString {
        let title = chapterTitle.trimmingUnicodeWhitespace()
        let body = Self.normalizedBodyForDisplay(text, chapterTitle: title)
        let fullText: String
        if title.isEmpty {
            fullText = body
        } else if body.isEmpty {
            fullText = title
        } else {
            fullText = "\(title)\n\(body)"
        }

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
                length: min(fullRange.length, $0.length + (body.isEmpty ? 0 : 1))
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
        requestedDoubleColumn: Bool,
        returnsHeights: Bool
    ) -> ReaderDivisionResult {
        let pageSize = Self.normalizedPageSize(pageSize)
        guard attributedText.length > 0 else {
            return ReaderDivisionResult(
                pages: [],
                requestedDoubleColumn: requestedDoubleColumn,
                usesDoubleColumn: false,
                pageSize: pageSize
            )
        }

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
        var location = 0
        while location < attributedText.length {
            let frame = CTFramesetterCreateFrame(
                framesetter,
                CFRange(location: location, length: attributedText.length - location),
                path,
                nil
            )
            let visible = CTFrameGetVisibleStringRange(frame)
            let range = Self.visibleRange(
                visible,
                fallbackLocation: location,
                textLength: attributedText.length,
                fullText: attributedText.string
            )
            let stitchingContext = Self.pageStitchingContext(
                for: range,
                in: attributedText.string
            )

            let pageAttributedText = Self.pageAttributedText(
                from: attributedText,
                range: range,
                continuesFromPrevious: stitchingContext.continuesFromPrevious,
                normalizesTrailingParagraphSpacing: returnsHeights
            )
            let height = returnsHeights
                ? Self.suggestedHeight(
                    for: pageAttributedText,
                    fittingWidth: pageRect.width,
                    fallback: pageRect.height
                ) + Self.trailingSpacing(
                    for: stitchingContext,
                    layout: layout
                )
                : pageRect.height
            pages.append(
                ReaderDivisionPage(
                    attributedText: pageAttributedText,
                    displayRange: range,
                    usedHeight: height,
                    sourceAttributedText: attributedText
                )
            )
            location = range.location + range.length
        }

        return ReaderDivisionResult(
            pages: pages,
            requestedDoubleColumn: requestedDoubleColumn,
            usesDoubleColumn: false,
            pageSize: pageSize
        )
    }

    private static func normalizedPageSize(_ size: CGSize) -> CGSize {
        CGSize(
            width: max(size.width.isFinite ? size.width : 0, 1),
            height: max(size.height.isFinite ? size.height : 0, 1)
        )
    }

    private static func normalizedBodyForDisplay(
        _ text: String,
        chapterTitle: String
    ) -> String {
        let normalizedLines = text
            .trimmingUnicodeWhitespace()
            .components(separatedBy: "\n")
            .map { line in
                line.trimmingUnicodeWhitespace()
            }
        let body = normalizedLines.joined(separator: "\n")
        guard let firstLine = normalizedLines.first,
              normalizedTitleLine(firstLine) == normalizedTitleLine(chapterTitle) else {
            return body
        }
        return normalizedLines
            .dropFirst()
            .joined(separator: "\n")
            .trimmingUnicodeWhitespace()
    }

    private static func normalizedTitleLine(_ text: String) -> String {
        text.unicodeScalars
            .filter { !$0.properties.isWhitespace }
            .map(String.init)
            .joined()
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
        layout: ReaderLayout
    ) -> CGFloat {
        guard stitchingContext.hasFollowingText else {
            return chapterBreakSpacing(layout: layout)
        }
        return stitchingContext.continuesToNext
            ? max(0, layout.lineSpacing)
            : max(0, layout.paragraphSpacing * 1.65)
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
        let location = min(max(visible.location, fallbackLocation), textLength)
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

    private static func suggestedHeight(
        for attributedText: NSAttributedString,
        range: NSRange? = nil,
        fittingWidth: CGFloat,
        fallback: CGFloat
    ) -> CGFloat {
        guard attributedText.length > 0 else {
            return max(1, fallback)
        }
        let frameRange: CFRange
        if let range {
            let start = min(max(range.location, 0), attributedText.length)
            let end = min(max(range.location + range.length, start), attributedText.length)
            frameRange = CFRange(location: start, length: max(end - start, 0))
        } else {
            frameRange = CFRange(location: 0, length: attributedText.length)
        }
        guard frameRange.length > 0 else {
            return max(1, fallback)
        }
        let framesetter = CTFramesetterCreateWithAttributedString(attributedText)
        let constraint = CGSize(
            width: max(1, fittingWidth),
            height: CGFloat.greatestFiniteMagnitude
        )
        let size = CTFramesetterSuggestFrameSizeWithConstraints(
            framesetter,
            frameRange,
            nil,
            constraint,
            nil
        )
        let suggestedHeight = size.height.isFinite ? size.height : fallback
        let frameHeight = measuredLineHeight(
            framesetter: framesetter,
            frameRange: frameRange,
            fittingWidth: fittingWidth,
            fallback: fallback
        )
        let measuredHeight = max(suggestedHeight, frameHeight)
        return max(1, ceil(measuredHeight))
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

private extension String {
    func trimmingUnicodeWhitespace() -> String {
        var start = startIndex
        var end = endIndex
        while start < end,
              self[start].unicodeScalars.allSatisfy({ $0.properties.isWhitespace }) {
            start = index(after: start)
        }
        while end > start {
            let previous = index(before: end)
            guard self[previous].unicodeScalars.allSatisfy({ $0.properties.isWhitespace }) else {
                break
            }
            end = previous
        }
        return String(self[start..<end])
    }
}
