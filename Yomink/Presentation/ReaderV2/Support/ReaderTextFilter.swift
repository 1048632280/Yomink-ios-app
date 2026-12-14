import Foundation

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

        var current: RuleText?
        let originalSearch = originalText.decomposedStringWithCanonicalMapping as NSString
        for rule in activeRules {
            let searchText = current.map { $0.searchText as NSString } ?? originalSearch
            let source = rule.source.decomposedStringWithCanonicalMapping
            // 未命中不创建字符位置数组，也不复制正文和位置映射。
            guard searchText.range(of: source, options: .literal).location != NSNotFound else { continue }
            let base = current ?? RuleText(originalText)
            current = replacing(rule: rule, source: source, in: base, searchText: searchText) ?? base
        }
        guard let current else { return identityFilteredText(for: originalText) }
        var offsets: [Int] = []
        offsets.reserveCapacity(current.boundaries.last! + 1)
        for index in current.starts.indices {
            offsets.append(contentsOf: repeatElement(
                current.starts[index], count: current.boundaries[index + 1] - current.boundaries[index]
            ))
        }
        // 全删空仍指向原文末尾；最后保留字符的终点不能借用下一个字符的起点。
        offsets.append(current.ends.last ?? originalText.utf8.count)
        return FilteredReaderText(displayText: current.text, originalByteOffsetsByUTF16Index: offsets)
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

    /// 仅保存字符边界和原文起止位置，不持有正文逐字 String 数组。
    private struct RuleText {
        var text: String
        var boundaries: [Int]
        // 搜索副本按旧字符边界规范分解，既支持规范等价，也不把替换后新组合的字符重新分段。
        var searchText: String
        var searchBoundaries: [Int]
        var starts: [Int]
        var ends: [Int]

        init(_ text: String) {
            self.text = text
            boundaries = [0]
            searchText = text.decomposedStringWithCanonicalMapping
            searchBoundaries = [0]
            starts = []
            ends = []
            var byteOffset = 0
            var utf16Offset = 0
            for character in text {
                starts.append(byteOffset)
                let value = String(character)
                byteOffset += value.utf8.count
                utf16Offset += value.utf16.count
                ends.append(byteOffset)
                boundaries.append(utf16Offset)
                searchBoundaries.append(searchBoundaries.last! + value.decomposedStringWithCanonicalMapping.utf16.count)
            }
        }

        init(text: String, boundaries: [Int], searchText: String, searchBoundaries: [Int], starts: [Int], ends: [Int]) {
            self.text = text
            self.boundaries = boundaries
            self.searchText = searchText
            self.searchBoundaries = searchBoundaries
            self.starts = starts
            self.ends = ends
        }

        func characterIndex(at offset: Int) -> Int? {
            var low = 0
            var high = searchBoundaries.count
            while low < high {
                let middle = (low + high) / 2
                if searchBoundaries[middle] < offset { low = middle + 1 } else { high = middle }
            }
            return low < searchBoundaries.count && searchBoundaries[low] == offset ? low : nil
        }
    }

    private static func replacing(rule: TextFilterRule, source: String, in base: RuleText, searchText: NSString) -> RuleText? {
        let sourceCharacters = rule.source.map(String.init)
        let nsText = base.text as NSString
        let replacement = rule.replacement ?? ""
        let replacementCharacters = replacement.map(String.init)
        let replacementSearch = replacementCharacters.map { $0.decomposedStringWithCanonicalMapping }
        var parts: [String] = []
        var searchParts: [String] = []
        var boundaries = [0]
        var searchBoundaries = [0]
        var starts: [Int] = []
        var ends: [Int] = []
        var cursor = 0
        var scanOffset = 0
        var didReplace = false

        func appendUnchanged(until end: Int) {
            guard cursor < end else { return }
            let lower = base.boundaries[cursor]
            let upper = base.boundaries[end]
            parts.append(nsText.substring(with: NSRange(location: lower, length: upper - lower)))
            let shift = boundaries.last! - lower
            boundaries.append(contentsOf: base.boundaries[(cursor + 1)...end].lazy.map { $0 + shift })
            let searchLower = base.searchBoundaries[cursor]
            let searchUpper = base.searchBoundaries[end]
            searchParts.append(searchText.substring(with: NSRange(location: searchLower, length: searchUpper - searchLower)))
            let searchShift = searchBoundaries.last! - searchLower
            searchBoundaries.append(contentsOf: base.searchBoundaries[(cursor + 1)...end].lazy.map { $0 + searchShift })
            starts.append(contentsOf: base.starts[cursor..<end])
            ends.append(contentsOf: base.ends[cursor..<end])
        }

        while scanOffset < searchText.length {
            let match = searchText.range(of: source, options: .literal, range: NSRange(
                location: scanOffset, length: searchText.length - scanOffset
            ))
            guard match.location != NSNotFound else { break }
            // NSString 按区间查找，仍校验旧实现的字符边界及规范等价，不能截断 Emoji 或组合字符。
            if let first = base.characterIndex(at: match.location),
               let end = base.characterIndex(at: NSMaxRange(match)),
               end - first == sourceCharacters.count,
               sourceCharacters.indices.allSatisfy({ index in
                   let start = base.boundaries[first + index]
                   let length = base.boundaries[first + index + 1] - start
                   return nsText.substring(with: NSRange(location: start, length: length)) == sourceCharacters[index]
               }) {
                appendUnchanged(until: first)
                if !replacementCharacters.isEmpty {
                    parts.append(replacement)
                    searchParts.append(replacementSearch.joined())
                    for index in replacementCharacters.indices {
                        boundaries.append(boundaries.last! + replacementCharacters[index].utf16.count)
                        searchBoundaries.append(searchBoundaries.last! + replacementSearch[index].utf16.count)
                        starts.append(base.starts[first])
                        ends.append(base.ends[end - 1])
                    }
                }
                cursor = end
                didReplace = true
                scanOffset = NSMaxRange(match)
            } else {
                // 无效命中可能与下一处合法命中重叠，不能直接跳过整个命中范围。
                scanOffset = match.location + 1
            }
        }
        guard didReplace else { return nil }
        appendUnchanged(until: base.starts.count)
        return RuleText(text: parts.joined(), boundaries: boundaries,
                        searchText: searchParts.joined(), searchBoundaries: searchBoundaries,
                        starts: starts, ends: ends)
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
