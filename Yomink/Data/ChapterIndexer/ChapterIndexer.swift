import Foundation

struct ChapterIndexer: Sendable {
    func indexChapters(
        for text: String
    ) -> [ImportedChapterDraft] {
        let candidates = Self.chapterCandidates(in: text)
        guard !Task.isCancelled else { return [] }
        guard candidates.isEmpty == false else {
            return Self.pseudoChapters(for: text)
        }

        let totalByteLength = text.utf8.count
        let bodyCandidateIndices = candidates.indices.filter {
            candidates[$0].kind != .special
        }
        if bodyCandidateIndices.isEmpty {
            return Self.pseudoChapters(for: text)
        }
        if let onlyBodyCandidateIndex = bodyCandidateIndices.first,
           bodyCandidateIndices.count == 1,
           (candidates.indices.contains(onlyBodyCandidateIndex + 1)
                ? candidates[onlyBodyCandidateIndex + 1].startOffset : totalByteLength)
                - candidates[onlyBodyCandidateIndex].startOffset > Self.fallbackHardMaximumChapterByteLength {
            return Self.pseudoChaptersForSingleBodyCandidate(
                candidates,
                bodyCandidateIndex: onlyBodyCandidateIndex,
                totalByteLength: totalByteLength,
                in: text
            )
        }

        var chapters = Self.prefaceChapterIfNeeded(
            before: candidates.first,
            in: text
        )
        Self.appendRegexChapters(
            from: candidates.indices,
            candidates: candidates,
            totalByteLength: totalByteLength,
            to: &chapters
        )

        return chapters.isEmpty
            ? Self.pseudoChapters(for: text)
            : chapters
    }

    private static func pseudoChaptersForSingleBodyCandidate(
        _ candidates: [ChapterCandidate],
        bodyCandidateIndex: Int,
        totalByteLength: Int,
        in text: String
    ) -> [ImportedChapterDraft] {
        var chapters = Self.prefaceChapterIfNeeded(
            before: candidates.first,
            in: text
        )

        let prefixIndices = candidates.indices.filter { $0 < bodyCandidateIndex }
        Self.appendRegexChapters(
            from: prefixIndices,
            candidates: candidates,
            totalByteLength: totalByteLength,
            to: &chapters
        )

        let bodyCandidate = candidates[bodyCandidateIndex]
        let bodyEndOffset = candidates.indices.contains(bodyCandidateIndex + 1)
            ? candidates[bodyCandidateIndex + 1].startOffset
            : totalByteLength
        if bodyEndOffset > bodyCandidate.startOffset {
            chapters.append(
                contentsOf: Self.pseudoChapters(
                    for: text,
                    from: bodyCandidate.lineStartIndex,
                    startOffset: bodyCandidate.startOffset,
                    endOffset: bodyEndOffset,
                    startingSortOrder: chapters.count
                )
            )
        }

        let suffixIndices = candidates.indices.filter { $0 > bodyCandidateIndex }
        Self.appendRegexChapters(
            from: suffixIndices,
            candidates: candidates,
            totalByteLength: totalByteLength,
            to: &chapters
        )

        return chapters
    }

    private static func prefaceChapterIfNeeded(
        before firstCandidate: ChapterCandidate?,
        in text: String
    ) -> [ImportedChapterDraft] {
        guard let firstCandidate = firstCandidate,
              firstCandidate.startOffset > 0,
              Self.containsMeaningfulText(text[..<firstCandidate.lineStartIndex])
        else {
            return []
        }

        return [
            Self.chapter(
                title: Self.prefaceTitle,
                startOffset: 0,
                endOffset: firstCandidate.startOffset,
                sortOrder: 0,
                source: .regex
            )
        ]
    }

    private static func appendRegexChapters(
        from indices: Range<Array<ChapterCandidate>.Index>,
        candidates: [ChapterCandidate],
        totalByteLength: Int,
        to chapters: inout [ImportedChapterDraft]
    ) {
        for index in indices {
            let endOffset = candidates.indices.contains(index + 1)
                ? candidates[index + 1].startOffset
                : totalByteLength
            Self.appendRegexChapter(
                candidate: candidates[index],
                endOffset: endOffset,
                to: &chapters
            )
        }
    }

    private static func appendRegexChapters(
        from indices: [Array<ChapterCandidate>.Index],
        candidates: [ChapterCandidate],
        totalByteLength: Int,
        to chapters: inout [ImportedChapterDraft]
    ) {
        for index in indices {
            let endOffset = candidates.indices.contains(index + 1)
                ? candidates[index + 1].startOffset
                : totalByteLength
            Self.appendRegexChapter(
                candidate: candidates[index],
                endOffset: endOffset,
                to: &chapters
            )
        }
    }

    private static func appendRegexChapter(
        candidate: ChapterCandidate,
        endOffset: Int,
        to chapters: inout [ImportedChapterDraft]
    ) {
        guard endOffset > candidate.startOffset else {
            return
        }

        chapters.append(
            Self.chapter(
                title: candidate.title,
                startOffset: candidate.startOffset,
                endOffset: endOffset,
                sortOrder: chapters.count,
                source: .regex
            )
        )
    }

    private static func chapterCandidates(in text: String) -> [ChapterCandidate] {
        let bytes = text.utf8
        var candidates: [ChapterCandidate] = []
        var lineStart = bytes.startIndex
        var lineStartOffset = 0
        var index = bytes.startIndex
        var offset = 0
        var nextCancellationCheck = 0
        while index < bytes.endIndex {
            if offset >= nextCancellationCheck {
                if Task.isCancelled { return [] }
                nextCancellationCheck = offset + 65_536
            }
            let byte = bytes[index]
            var newlineLength = 0
            if byte == 0x0A || byte == 0x0D {
                newlineLength = 1
                if byte == 0x0D {
                    let next = bytes.index(after: index)
                    if next < bytes.endIndex, bytes[next] == 0x0A { newlineLength = 2 }
                }
            } else if byte == 0xC2 {
                let next = bytes.index(after: index)
                if next < bytes.endIndex, bytes[next] == 0x85 { newlineLength = 2 }
            } else if byte == 0xE2 {
                let next = bytes.index(after: index)
                if next < bytes.endIndex, bytes[next] == 0x80 {
                    let last = bytes.index(after: next)
                    if last < bytes.endIndex, bytes[last] == 0xA8 || bytes[last] == 0xA9 { newlineLength = 3 }
                }
            }
            if newlineLength > 0 {
                appendChapterCandidateIfNeeded(text: text, lineStartIndex: lineStart,
                    lineEndIndex: index, lineStartOffset: lineStartOffset, to: &candidates)
                index = bytes.index(index, offsetBy: newlineLength)
                offset += newlineLength
                lineStart = index
                lineStartOffset = offset
            } else {
                index = bytes.index(after: index)
                offset += 1
            }
        }
        appendChapterCandidateIfNeeded(text: text, lineStartIndex: lineStart,
            lineEndIndex: bytes.endIndex, lineStartOffset: lineStartOffset, to: &candidates)
        return filterNumberedListFalsePositives(candidates)
    }

    private static func appendChapterCandidateIfNeeded(
        text: String,
        lineStartIndex: String.Index,
        lineEndIndex: String.Index,
        lineStartOffset: Int,
        to candidates: inout [ChapterCandidate]
    ) {
        let line = text[lineStartIndex..<lineEndIndex]
        var start = line.startIndex
        var end = line.endIndex
        while start < end, line[start].isWhitespace { start = line.index(after: start) }
        while start < end {
            let previous = line.index(before: end)
            guard line[previous].isWhitespace else { break }
            end = previous
        }
        let trimmed = line[start..<end]
        // 只查看最多 50 个字形簇；正文长段落不构造 String，也不遍历整段计数。
        guard !trimmed.isEmpty, trimmed.prefix(maximumTitleCharacterCount).count < maximumTitleCharacterCount else { return }
        let rawLine = String(trimmed)
        if let kind = Self.chapterTitleKind(rawLine) {
            candidates.append(
                ChapterCandidate(
                    title: rawLine,
                    startOffset: lineStartOffset,
                    lineStartIndex: lineStartIndex,
                    kind: kind
                )
            )
        }
    }

    private static func chapterTitleKind(_ trimmedLine: String) -> ChapterCandidate.Kind? {
        let matchingLine = normalizedLineForMatching(trimmedLine)
        let range = NSRange(matchingLine.startIndex..<matchingLine.endIndex, in: matchingLine)
        guard let kind = titleExpressions.first(where: { titleExpression in
            titleExpression.expression.firstMatch(in: matchingLine, options: [], range: range) != nil
        })?.kind else {
            return nil
        }

        if endsWithSentencePunctuation(trimmedLine, kind: kind) {
            return nil
        }

        return kind
    }

    private static func filterNumberedListFalsePositives(
        _ candidates: [ChapterCandidate]
    ) -> [ChapterCandidate] {
        let numberedCount = candidates.filter { $0.kind == .numbered }.count
        guard numberedCount > 0 else {
            return candidates
        }

        let hasRegularCandidate = candidates.contains { $0.kind == .regular }
        let shouldKeepNumberedCandidates = numberedCount >= minimumNumberedTitleCandidates
            || !hasRegularCandidate
        guard !shouldKeepNumberedCandidates else {
            return candidates
        }

        return candidates.filter { $0.kind != .numbered }
    }

    private static func endsWithSentencePunctuation(_ line: String, kind: ChapterCandidate.Kind) -> Bool {
        let scalars = line.unicodeScalars
        var endIndex = scalars.endIndex

        while endIndex > scalars.startIndex {
            let previousIndex = scalars.index(before: endIndex)
            guard trailingQuoteAndBracketScalars.contains(scalars[previousIndex]) else {
                break
            }
            endIndex = previousIndex
        }

        guard endIndex > scalars.startIndex else {
            return false
        }

        let lastMeaningfulScalar = scalars[scalars.index(before: endIndex)]
        return (kind == .numbered ? sentenceEndingScalars : narrativeEndingScalars).contains(lastMeaningfulScalar)
    }

    private static func containsMeaningfulText(_ text: Substring) -> Bool {
        text.unicodeScalars.contains { !$0.properties.isWhitespace }
    }

    private static func normalizedLineForMatching(_ line: String) -> String {
        var normalizedScalars = String.UnicodeScalarView()
        normalizedScalars.reserveCapacity(line.unicodeScalars.count)

        for scalar in line.unicodeScalars {
            normalizedScalars.append(
                scalar.properties.isWhitespace ? normalizedWhitespaceScalar : scalar
            )
        }

        return String(normalizedScalars)
    }

    private static func isLineBreakScalar(_ scalar: UnicodeScalar) -> Bool {
        lineBreakScalarValues.contains(scalar.value)
    }

    private static func utf8ByteLength(of scalar: UnicodeScalar) -> Int {
        switch scalar.value {
        case 0...0x7F:
            return 1
        case 0x80...0x7FF:
            return 2
        case 0x800...0xFFFF:
            return 3
        default:
            return 4
        }
    }

    private static func pseudoChapters(for text: String) -> [ImportedChapterDraft] {
        Self.pseudoChapters(
            for: text,
            from: text.startIndex,
            startOffset: 0,
            endOffset: text.utf8.count,
            startingSortOrder: 0
        )
    }

    private static func pseudoChapters(
        for text: String,
        from rangeStartIndex: String.Index,
        startOffset rangeStartOffset: Int,
        endOffset rangeEndOffset: Int,
        startingSortOrder: Int
    ) -> [ImportedChapterDraft] {
        var chapters: [ImportedChapterDraft] = []
        var chapterStartIndex = rangeStartIndex
        var chapterStartOffset = rangeStartOffset

        while chapterStartOffset < rangeEndOffset {
            if Task.isCancelled { return [] }
            let remainingByteLength = rangeEndOffset - chapterStartOffset
            let sortOrder = startingSortOrder + chapters.count
            let titleNumber = chapters.count
            guard remainingByteLength > fallbackHardMaximumChapterByteLength else {
                chapters.append(
                    chapter(
                        title: pseudoChapterTitle(number: titleNumber),
                        startOffset: chapterStartOffset,
                        endOffset: rangeEndOffset,
                        sortOrder: sortOrder,
                        source: .pseudo
                    )
                )
                break
            }

            let chunkEnd = Self.fallbackChunkEnd(
                from: chapterStartIndex,
                startOffset: chapterStartOffset,
                rangeEndOffset: rangeEndOffset,
                in: text
            )
            guard chunkEnd.offset > chapterStartOffset else {
                chapters.append(
                    chapter(
                        title: pseudoChapterTitle(number: titleNumber),
                        startOffset: chapterStartOffset,
                        endOffset: rangeEndOffset,
                        sortOrder: sortOrder,
                        source: .pseudo
                    )
                )
                break
            }

            chapters.append(
                chapter(
                    title: pseudoChapterTitle(number: titleNumber),
                    startOffset: chapterStartOffset,
                    endOffset: chunkEnd.offset,
                    sortOrder: sortOrder,
                    source: .pseudo
                )
            )
            chapterStartIndex = chunkEnd.index
            chapterStartOffset = chunkEnd.offset
        }

        if chapters.isEmpty {
            chapters.append(
                chapter(
                    title: pseudoChapterTitle(number: 0),
                    startOffset: rangeStartOffset,
                    endOffset: rangeEndOffset,
                    sortOrder: startingSortOrder,
                    source: .pseudo
                )
            )
        }

        return Self.mergingShortTrailingPseudoChapter(chapters)
    }

    private static func fallbackChunkEnd(
        from startIndex: String.Index,
        startOffset: Int,
        rangeEndOffset: Int,
        in text: String
    ) -> (index: String.Index, offset: Int) {
        let targetOffset = min(
            startOffset + fallbackTargetChapterByteLength,
            rangeEndOffset
        )
        let scanEndOffset = min(
            startOffset + fallbackHardMaximumChapterByteLength,
            rangeEndOffset
        )

        let scalars = text.unicodeScalars
        var boundaries: [FallbackBoundary] = []
        var hardFallbackIndex = startIndex
        var hardFallbackOffset = startOffset
        var index = startIndex
        var offset = startOffset

        while index < text.endIndex, offset < scanEndOffset {
            let character = scalars[index]
            let nextIndex = scalars.index(after: index)
            let nextOffset = offset + utf8ByteLength(of: character)
            guard nextOffset <= scanEndOffset, nextOffset <= rangeEndOffset else {
                break
            }

            if nextOffset <= targetOffset {
                hardFallbackIndex = nextIndex
                hardFallbackOffset = nextOffset
            }

            if let priority = fallbackBoundaryPriority(for: character) {
                let boundary = Self.fallbackBoundary(
                    nextIndex: nextIndex,
                    nextOffset: nextOffset,
                    priority: priority,
                    scanEndOffset: scanEndOffset,
                    rangeEndOffset: rangeEndOffset,
                    in: text
                )
                if String.Index(boundary.index, within: text) != nil {
                    boundaries.append(FallbackBoundary(index: boundary.index, offset: boundary.offset, priority: priority))
                }
            }

            index = nextIndex
            offset = nextOffset
        }

        if let boundary = Self.bestFallbackBoundary(
            in: boundaries,
            lowerOffset: max(
                startOffset + fallbackMinimumChapterByteLength,
                targetOffset - fallbackBoundarySearchWindowByteLength
            ),
            upperOffset: min(
                scanEndOffset,
                targetOffset + fallbackBoundarySearchWindowByteLength
            ),
            targetOffset: targetOffset,
            rangeEndOffset: rangeEndOffset
        ) {
            return (boundary.index, boundary.offset)
        }

        if let boundary = Self.bestFallbackBoundary(
            in: boundaries,
            lowerOffset: startOffset + fallbackMinimumChapterByteLength,
            upperOffset: scanEndOffset,
            targetOffset: targetOffset,
            rangeEndOffset: rangeEndOffset
        ) {
            return (boundary.index, boundary.offset)
        }

        while hardFallbackIndex > startIndex, String.Index(hardFallbackIndex, within: text) == nil {
            hardFallbackIndex = scalars.index(before: hardFallbackIndex)
            hardFallbackOffset -= utf8ByteLength(of: scalars[hardFallbackIndex])
        }
        if hardFallbackOffset > startOffset {
            return (hardFallbackIndex, hardFallbackOffset)
        }

        return (index, offset)
    }

    private static func fallbackBoundary(
        nextIndex: String.Index,
        nextOffset: Int,
        priority: Int,
        scanEndOffset: Int,
        rangeEndOffset: Int,
        in text: String
    ) -> (index: String.Index, offset: Int) {
        if priority == fallbackLineBreakPriority {
            return Self.boundaryAfterFollowingLineBreaks(
                from: nextIndex,
                offset: nextOffset,
                scanEndOffset: scanEndOffset,
                rangeEndOffset: rangeEndOffset,
                in: text
            )
        }

        return Self.boundaryAfterTrailingClosers(
            from: nextIndex,
            offset: nextOffset,
            scanEndOffset: scanEndOffset,
            rangeEndOffset: rangeEndOffset,
            in: text
        )
    }

    private static func boundaryAfterFollowingLineBreaks(
        from startIndex: String.Index,
        offset startOffset: Int,
        scanEndOffset: Int,
        rangeEndOffset: Int,
        in text: String
    ) -> (index: String.Index, offset: Int) {
        let scalars = text.unicodeScalars
        var index = startIndex
        var offset = startOffset

        while index < text.endIndex {
            let character = scalars[index]
            guard isLineBreakScalar(character) else {
                break
            }

            let nextIndex = scalars.index(after: index)
            let nextOffset = offset + utf8ByteLength(of: character)
            guard nextOffset <= scanEndOffset, nextOffset <= rangeEndOffset else {
                break
            }

            index = nextIndex
            offset = nextOffset
        }

        return (index, offset)
    }

    private static func boundaryAfterTrailingClosers(
        from startIndex: String.Index,
        offset startOffset: Int,
        scanEndOffset: Int,
        rangeEndOffset: Int,
        in text: String
    ) -> (index: String.Index, offset: Int) {
        let scalars = text.unicodeScalars
        var index = startIndex
        var offset = startOffset

        while index < text.endIndex {
            let character = scalars[index]
            guard fallbackTrailingQuoteAndBracketScalarValues.contains(character.value) else {
                break
            }

            let nextIndex = scalars.index(after: index)
            let nextOffset = offset + utf8ByteLength(of: character)
            guard nextOffset <= scanEndOffset, nextOffset <= rangeEndOffset else {
                break
            }

            index = nextIndex
            offset = nextOffset
        }

        return (index, offset)
    }

    private static func bestFallbackBoundary(
        in boundaries: [FallbackBoundary],
        lowerOffset: Int,
        upperOffset: Int,
        targetOffset: Int,
        rangeEndOffset: Int
    ) -> FallbackBoundary? {
        for priority in fallbackBoundaryPriorities {
            let candidates = boundaries.filter {
                $0.priority == priority
                    && $0.offset >= lowerOffset
                    && $0.offset <= upperOffset
                    && Self.hasAcceptableTrailingLength(
                        after: $0.offset,
                        rangeEndOffset: rangeEndOffset
                    )
            }
            if let candidate = candidates.min(by: { lhs, rhs in
                let lhsDistance = abs(lhs.offset - targetOffset)
                let rhsDistance = abs(rhs.offset - targetOffset)
                if lhsDistance == rhsDistance {
                    return lhs.offset > rhs.offset
                }
                return lhsDistance < rhsDistance
            }) {
                return candidate
            }
        }

        return nil
    }

    private static func fallbackBoundaryPriority(for scalar: UnicodeScalar) -> Int? {
        if isLineBreakScalar(scalar) { return fallbackLineBreakPriority }
        switch scalar.value {
        case _ where fallbackSentenceEndingScalarValues.contains(scalar.value): return fallbackSentenceEndingPriority
        case _ where fallbackSemicolonScalarValues.contains(scalar.value): return fallbackSemicolonPriority
        case _ where fallbackCommaScalarValues.contains(scalar.value): return fallbackCommaPriority
        default: return nil
        }
    }

    private static func hasAcceptableTrailingLength(
        after offset: Int,
        rangeEndOffset: Int
    ) -> Bool {
        let trailingLength = rangeEndOffset - offset
        return trailingLength == 0
            || trailingLength >= fallbackMinimumTrailingChapterByteLength
    }

    private static func mergingShortTrailingPseudoChapter(
        _ chapters: [ImportedChapterDraft]
    ) -> [ImportedChapterDraft] {
        guard chapters.count > 1,
              let trailingChapter = chapters.last,
              trailingChapter.endOffset - trailingChapter.startOffset < fallbackMinimumTrailingChapterByteLength
        else {
            return chapters
        }

        var mergedChapters = chapters
        let trailingEndOffset = trailingChapter.endOffset
        let previousIndex = mergedChapters.index(before: mergedChapters.index(before: mergedChapters.endIndex))
        mergedChapters[previousIndex].endOffset = trailingEndOffset
        mergedChapters.removeLast()
        return mergedChapters
    }

    private static func pseudoChapterTitle(number: Int) -> String {
        String(
            format: NSLocalizedString("chapter.pseudo.numbered", comment: ""),
            number + 1
        )
    }

    private static func chapter(
        title: String,
        startOffset: Int,
        endOffset: Int,
        sortOrder: Int,
        source: ChapterSource
    ) -> ImportedChapterDraft {
        ImportedChapterDraft(
            id: UUID(),
            title: title,
            startOffset: startOffset,
            endOffset: endOffset,
            sortOrder: sortOrder,
            source: source
        )
    }

    private static func makeExpression(
        _ pattern: String,
        options: NSRegularExpression.Options = []
    ) -> NSRegularExpression {
        do {
            return try NSRegularExpression(pattern: pattern, options: options)
        } catch {
            preconditionFailure("Invalid chapter title expression: \(pattern)")
        }
    }

    private static func makeTitleExpressions() -> [TitleExpression] {
        let optionalOpening = #"[【\[\(（「『《]?\s*"#
        let optionalClosing = #"\s*[】\]\)）」』》]?\s*"#
        let chineseNumber = #"[0-9０-９零〇一二两三四五六七八九十百千万壹贰貳叁參肆伍陆陸柒捌玖拾佰仟廿卅]+(?:\s*[0-9０-９零〇一二两三四五六七八九十百千万壹贰貳叁參肆伍陆陸柒捌玖拾佰仟廿卅]+)*"#
        let chineseChapterUnit = #"[章回节折卷部篇集话幕]"#
        let englishChapterNumber = #"(?:[0-9０-９]+|[IVXLCDM]+|one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve|thirteen|fourteen|fifteen|sixteen|seventeen|eighteen|nineteen|twenty)"#
        let specialTitle = #"(前言|引子|序|序言|序章|楔子|后记|尾声|终章|外传)"#
        return [
            TitleExpression(
                expression: makeExpression(#"^\s*"# + optionalOpening + #"第\s*("# + chineseNumber + #")\s*"# + chineseChapterUnit + #"\s*(.*?)"# + optionalClosing + #"$"#),
                kind: .regular
            ),
            TitleExpression(
                expression: makeExpression(#"^\s*"# + optionalOpening + #"卷\s*("# + chineseNumber + #")(?=$|\s|[:：—–\-】\]\)）」』》])\s*(.*?)"# + optionalClosing + #"$"#),
                kind: .regular
            ),
            TitleExpression(
                expression: makeExpression(#"^\s*"# + optionalOpening + #"Chapter\s+"# + englishChapterNumber + #"(?:\s*[-:：\.\)]?\s*.*?)?"# + optionalClosing + #"$"#, options: [.caseInsensitive]),
                kind: .regular
            ),
            TitleExpression(
                expression: makeExpression(#"^\s*(?:[0-9０-９]+|[零〇一二两三四五六七八九十百千万壹贰貳叁參肆伍陆陸柒捌玖拾佰仟廿卅]+)[\.．、]\s*.+$"#),
                kind: .numbered
            ),
            TitleExpression(
                expression: makeExpression(#"^\s*[\(（]?(?:[0-9０-９]+|[零〇一二两三四五六七八九十百千万壹贰貳叁參肆伍陆陸柒捌玖拾佰仟廿卅]+)[\)）][\s\.．、]*.+$"#),
                kind: .numbered
            ),
            TitleExpression(
                expression: makeExpression(#"^\s*"# + optionalOpening + specialTitle + #"(\s+.*|[:：].*)?"# + optionalClosing + #"$"#),
                kind: .special
            ),
            TitleExpression(
                expression: makeExpression(#"^\s*"# + optionalOpening + #"番外(?=$|\s|[:：0-9０-９零〇一二三四五六七八九十壹贰貳叁參肆伍陆陸柒捌玖拾廿卅\(（【\[】\]\)）」』》])\s*.*"# + optionalClosing + #"$"#),
                kind: .special
            )
        ]
    }

    private static let titleExpressions: [TitleExpression] = makeTitleExpressions()
    private static let prefaceTitle = NSLocalizedString("chapter.preface", comment: "")
    private static let maximumTitleCharacterCount = 50
    private static let minimumNumberedTitleCandidates = 3
    private static let fallbackTargetChapterByteLength = 9_000
    private static let fallbackBoundarySearchWindowByteLength = 1_500
    private static let fallbackMinimumChapterByteLength = 7_200
    private static let fallbackHardMaximumChapterByteLength = 13_500
    private static let fallbackMinimumTrailingChapterByteLength = 3_600
    private static let fallbackLineBreakPriority = 0
    private static let fallbackSentenceEndingPriority = 1
    private static let fallbackSemicolonPriority = 2
    private static let fallbackCommaPriority = 3
    private static let fallbackBoundaryPriorities = [
        fallbackLineBreakPriority,
        fallbackSentenceEndingPriority,
        fallbackSemicolonPriority,
        fallbackCommaPriority
    ]
    private static let fallbackSentenceEndingScalarValues: Set<UInt32> = [
        0x0021,
        0x002E,
        0x003F,
        0x3002,
        0xFF01,
        0xFF1F
    ]
    private static let fallbackSemicolonScalarValues: Set<UInt32> = [
        0x003B,
        0xFF1B
    ]
    private static let fallbackCommaScalarValues: Set<UInt32> = [
        0x002C,
        0xFF0C
    ]
    private static let fallbackTrailingQuoteAndBracketScalarValues: Set<UInt32> = [
        0x0022,
        0x0027,
        0x0029,
        0x005D,
        0x007D,
        0x2019,
        0x201D,
        0x3009,
        0x300B,
        0x300D,
        0x300F,
        0x3011,
        0xFF09
    ]
    private static let normalizedWhitespaceScalar = UnicodeScalar(" ")
    private static let lineFeedScalarValue: UInt32 = 0x000A
    private static let carriageReturnScalarValue: UInt32 = 0x000D
    private static let lineBreakScalarValues: Set<UInt32> = [
        lineFeedScalarValue,
        carriageReturnScalarValue,
        0x0085,
        0x2028,
        0x2029
    ]
    private static let narrativeEndingScalars = Set("。，；,;".unicodeScalars)
    private static let sentenceEndingScalars = Set("。！？!?".unicodeScalars)
    private static let trailingQuoteAndBracketScalars = Set("\"'”’」』》）)]}".unicodeScalars)
}

private struct TitleExpression {
    let expression: NSRegularExpression
    let kind: ChapterCandidate.Kind
}

private struct ChapterCandidate {
    enum Kind {
        case regular
        case numbered
        case special
    }

    let title: String
    let startOffset: Int
    let lineStartIndex: String.Index
    let kind: Kind
}

private struct FallbackBoundary {
    let index: String.Index
    let offset: Int
    let priority: Int
}
