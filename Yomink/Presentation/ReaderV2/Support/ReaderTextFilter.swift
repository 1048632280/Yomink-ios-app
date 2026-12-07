import Foundation

enum ReaderChapterTextReaderError: LocalizedError {
    case invalidUTF8Content

    var errorDescription: String? {
        switch self {
        case .invalidUTF8Content:
            return NSLocalizedString("reader.error.invalidUTF8Content", comment: "")
        }
    }
}

enum ReaderChapterTextReader {
    static func readText(
        book: Book,
        chapter: Chapter,
        fileStore: AppFileStore
    ) throws -> String {
        let url = try fileStore.url(forRelativePath: book.sourcePath)
        let handle = try FileHandle(forReadingFrom: url)
        defer {
            try? handle.close()
        }
        try handle.seek(toOffset: UInt64(chapter.startOffset))
        let data = handle.readData(ofLength: chapter.byteLength)
        guard let text = String(data: data, encoding: .utf8) else {
            throw ReaderChapterTextReaderError.invalidUTF8Content
        }
        return text
    }

    static func readTextAsync(
        book: Book,
        chapter: Chapter,
        fileStore: AppFileStore,
        priority: TaskPriority = .utility
    ) async throws -> String {
        let task = Task.detached(priority: priority) {
            try Task.checkCancellation()
            let text = try readText(
                book: book,
                chapter: chapter,
                fileStore: fileStore
            )
            try Task.checkCancellation()
            return text
        }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }
}

struct FilteredReaderText: Sendable {
    let displayText: String
    let originalByteOffsetsByUTF16Index: [Int]

    func originalByteOffset(atDisplayUTF16Index index: Int) -> Int {
        guard originalByteOffsetsByUTF16Index.isEmpty == false else {
            return 0
        }

        let safeIndex = min(max(index, 0), originalByteOffsetsByUTF16Index.count - 1)
        return originalByteOffsetsByUTF16Index[safeIndex]
    }

    func displayUTF16Index(containingOriginalByteOffset offset: Int) -> Int {
        guard originalByteOffsetsByUTF16Index.isEmpty == false else {
            return 0
        }

        let clampedOffset = max(offset, 0)
        var lowerBound = 0
        var upperBound = originalByteOffsetsByUTF16Index.count

        while lowerBound < upperBound {
            let middle = (lowerBound + upperBound) / 2
            if originalByteOffsetsByUTF16Index[middle] < clampedOffset {
                lowerBound = middle + 1
            } else {
                upperBound = middle
            }
        }

        if lowerBound < originalByteOffsetsByUTF16Index.count,
           originalByteOffsetsByUTF16Index[lowerBound] == clampedOffset {
            var firstMatchingIndex = lowerBound
            while firstMatchingIndex > 0,
                  originalByteOffsetsByUTF16Index[firstMatchingIndex - 1] == clampedOffset {
                firstMatchingIndex -= 1
            }
            return firstMatchingIndex
        }

        return max(0, lowerBound - 1)
    }
}

enum ReaderTextFilter {
    static func identityFilteredText(for text: String) -> FilteredReaderText {
        var offsets: [Int] = []
        offsets.reserveCapacity(text.utf16.count + 1)

        var offset = 0
        offsets.append(offset)
        for character in text {
            let characterText = String(character)
            let previousOffset = offset
            offset += characterText.utf8.count
            let utf16Length = characterText.utf16.count
            if utf16Length > 1 {
                offsets.append(
                    contentsOf: Array(repeating: previousOffset, count: utf16Length - 1)
                )
            }
            offsets.append(offset)
        }

        return FilteredReaderText(
            displayText: text,
            originalByteOffsetsByUTF16Index: offsets
        )
    }

    static func readingFilteredText(
        rules: [TextFilterRule],
        to originalText: String
    ) -> FilteredReaderText {
        let filtered = rules.isEmpty
            ? identityFilteredText(for: originalText)
            : apply(rules: rules, to: originalText)
        return removingBlankLines(from: filtered)
    }

    // 排版中的去空白、标题替换也必须保留原文位置映射。
    static func paginationText(
        from filtered: FilteredReaderText,
        chapterTitle: String
    ) -> FilteredReaderText {
        let title = chapterTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        var body = filtered.trimmingWhitespace().normalizingLineBreaks()
        if body.displayText.isEmpty {
            let placeholder = NSLocalizedString(
                "reader.emptyChapter",
                tableName: nil,
                bundle: .main,
                value: "当前章节没有可显示的内容。",
                comment: ""
            )
            body = FilteredReaderText(
                displayText: placeholder,
                originalByteOffsetsByUTF16Index: Array(
                    repeating: body.originalByteOffset(atDisplayUTF16Index: 0),
                    count: placeholder.utf16.count + 1
                )
            )
        }
        if !title.isEmpty {
            let nsBody = body.displayText as NSString
            let newline = nsBody.range(of: "\n")
            let firstLineLength = newline.location == NSNotFound ? nsBody.length : newline.location
            let firstLine = nsBody.substring(to: firstLineLength)
            let normalizedFirstLine = firstLine.unicodeScalars.filter { !$0.properties.isWhitespace }
            let normalizedTitle = title.unicodeScalars.filter { !$0.properties.isWhitespace }
            if normalizedFirstLine.elementsEqual(normalizedTitle) {
                let start = newline.location == NSNotFound ? nsBody.length : NSMaxRange(newline)
                body = body.slicing(NSRange(location: start, length: nsBody.length - start))
                    .trimmingWhitespace()
            }
        }
        guard !title.isEmpty else {
            return body
        }
        let prefix = title + (body.displayText.isEmpty ? "" : "\n")
        return FilteredReaderText(
            displayText: prefix + body.displayText,
            originalByteOffsetsByUTF16Index: Array(repeating: 0, count: prefix.utf16.count)
                + body.originalByteOffsetsByUTF16Index
        )
    }

    static func apply(
        rules: [TextFilterRule],
        to originalText: String
    ) -> FilteredReaderText {
        let activeRules = rules.filter { !$0.source.isEmpty }
        guard activeRules.isEmpty == false else {
            return identityFilteredText(for: originalText)
        }

        var characters = originalText.map { character in
            FilteredCharacter(
                text: String(character),
                originalByteOffset: 0
            )
        }
        var offset = 0
        for index in characters.indices {
            characters[index].originalByteOffset = offset
            offset += characters[index].text.utf8.count
            characters[index].originalEndByteOffset = offset
        }

        for rule in activeRules {
            apply(rule: rule, to: &characters)
        }

        return filteredText(from: characters, fallbackEndOffset: offset)
    }

    private static func removingBlankLines(from filtered: FilteredReaderText) -> FilteredReaderText {
        guard filtered.displayText.isEmpty == false else {
            return filtered
        }

        let nsText = filtered.displayText as NSString
        let fullRange = NSRange(location: 0, length: nsText.length)
        var textParts: [String] = []
        var offsets: [Int] = []
        var lastKeptLineEndOffset = filtered.originalByteOffset(atDisplayUTF16Index: 0)
        var lastScannedOffset = lastKeptLineEndOffset

        nsText.enumerateSubstrings(
            in: fullRange,
            options: [.byLines, .substringNotRequired]
        ) { _, lineRange, enclosingRange, _ in
            let lineEndIndex = lineRange.location + lineRange.length
            let enclosingEndIndex = enclosingRange.location + enclosingRange.length
            let lineEndOffset = filtered.originalByteOffset(atDisplayUTF16Index: lineEndIndex)
            let enclosingEndOffset = filtered.originalByteOffset(atDisplayUTF16Index: enclosingEndIndex)
            let line = nsText.substring(with: lineRange)
            guard line.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false else {
                lastScannedOffset = enclosingEndOffset
                return
            }

            if textParts.isEmpty == false {
                textParts.append("\n")
                offsets.append(lastKeptLineEndOffset)
            }

            textParts.append(line)
            for index in lineRange.location..<lineEndIndex {
                offsets.append(filtered.originalByteOffset(atDisplayUTF16Index: index))
            }
            lastKeptLineEndOffset = lineEndOffset
            lastScannedOffset = enclosingEndOffset
        }

        guard textParts.isEmpty == false else {
            return FilteredReaderText(
                displayText: "",
                originalByteOffsetsByUTF16Index: [lastScannedOffset]
            )
        }

        offsets.append(lastScannedOffset)
        return FilteredReaderText(
            displayText: textParts.joined(),
            originalByteOffsetsByUTF16Index: offsets
        )
    }

    private static func apply(
        rule: TextFilterRule,
        to characters: inout [FilteredCharacter]
    ) {
        let sourceCharacters = Array(rule.source)
        guard sourceCharacters.isEmpty == false,
              characters.isEmpty == false
        else {
            return
        }

        let replacement = rule.replacement ?? ""
        var result: [FilteredCharacter] = []
        result.reserveCapacity(characters.count)

        var index = 0
        while index < characters.count {
            if matches(sourceCharacters, in: characters, at: index) {
                let originalOffset = characters[index].originalByteOffset
                let originalEndOffset = characters[
                    min(index + sourceCharacters.count - 1, characters.count - 1)
                ].originalEndByteOffset
                for replacementCharacter in replacement {
                    result.append(
                        FilteredCharacter(
                            text: String(replacementCharacter),
                            originalByteOffset: originalOffset,
                            originalEndByteOffset: originalEndOffset
                        )
                    )
                }
                index += sourceCharacters.count
            } else {
                result.append(characters[index])
                index += 1
            }
        }

        characters = result
    }

    private static func matches(
        _ sourceCharacters: [Character],
        in characters: [FilteredCharacter],
        at index: Int
    ) -> Bool {
        guard index + sourceCharacters.count <= characters.count else {
            return false
        }

        for offset in sourceCharacters.indices where characters[index + offset].text != String(sourceCharacters[offset]) {
            return false
        }
        return true
    }

    private static func filteredText(
        from characters: [FilteredCharacter],
        fallbackEndOffset: Int
    ) -> FilteredReaderText {
        let visibleCharacters = characters.filter { !$0.text.isEmpty }
        guard visibleCharacters.isEmpty == false else {
            return FilteredReaderText(
                displayText: "",
                originalByteOffsetsByUTF16Index: [fallbackEndOffset]
            )
        }

        var textParts: [String] = []
        textParts.reserveCapacity(visibleCharacters.count)
        var offsets: [Int] = []
        offsets.reserveCapacity(visibleCharacters.count + 1)

        for character in visibleCharacters {
            textParts.append(character.text)
            let utf16Length = character.text.utf16.count
            offsets.append(
                contentsOf: Array(
                    repeating: character.originalByteOffset,
                    count: utf16Length
                )
            )
        }
        offsets.append(visibleCharacters.last?.originalEndByteOffset ?? fallbackEndOffset)

        return FilteredReaderText(
            displayText: textParts.joined(),
            originalByteOffsetsByUTF16Index: offsets
        )
    }

    private struct FilteredCharacter {
        var text: String
        var originalByteOffset: Int
        var originalEndByteOffset: Int = 0
    }
}

private extension FilteredReaderText {
    func slicing(_ range: NSRange) -> FilteredReaderText {
        FilteredReaderText(
            displayText: (displayText as NSString).substring(with: range),
            originalByteOffsetsByUTF16Index: Array(
                originalByteOffsetsByUTF16Index[range.location...NSMaxRange(range)]
            )
        )
    }

    func trimmingWhitespace() -> FilteredReaderText {
        var start = displayText.startIndex
        var end = displayText.endIndex
        while start < end, displayText[start].unicodeScalars.allSatisfy({ $0.properties.isWhitespace }) {
            start = displayText.index(after: start)
        }
        while end > start {
            let previous = displayText.index(before: end)
            guard displayText[previous].unicodeScalars.allSatisfy({ $0.properties.isWhitespace }) else {
                break
            }
            end = previous
        }
        return slicing(NSRange(start..<end, in: displayText))
    }

    func normalizingLineBreaks() -> FilteredReaderText {
        guard let expression = try? NSRegularExpression(pattern: #"\s*[\r\n]+\s*"#) else {
            return self
        }
        let nsText = displayText as NSString
        let matches = expression.matches(in: displayText, range: NSRange(location: 0, length: nsText.length))
        var parts: [String] = []
        var offsets: [Int] = []
        var cursor = 0
        for match in matches {
            parts.append(nsText.substring(with: NSRange(location: cursor, length: match.range.location - cursor)))
            offsets.append(contentsOf: originalByteOffsetsByUTF16Index[cursor..<match.range.location])
            parts.append("\n")
            offsets.append(originalByteOffset(atDisplayUTF16Index: match.range.location))
            cursor = NSMaxRange(match.range)
        }
        parts.append(nsText.substring(from: cursor))
        offsets.append(contentsOf: originalByteOffsetsByUTF16Index[cursor...nsText.length])
        return FilteredReaderText(displayText: parts.joined(), originalByteOffsetsByUTF16Index: offsets)
    }
}
