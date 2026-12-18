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
            return lowerBound
        }

        return max(0, lowerBound - 1)
    }
}

enum ReaderTextFilter {
    enum FilterError: LocalizedError {
        case expandedTextTooLarge

        var errorDescription: String? {
            NSLocalizedString("reader.filter.error.tooLarge", comment: "")
        }
    }

    // 限制规则额外产生的 UTF-16 单位。未扩展的原文不受固定长度限制。
    private static let expansionLimit = 1_048_576

    static func identityFilteredText(for text: String) throws -> FilteredReaderText {
        var offsets: [Int] = []
        offsets.reserveCapacity(text.utf16.count + 1)

        var offset = 0
        offsets.append(offset)
        var start = text.startIndex
        var nextCancellationCheck = 0
        while start < text.endIndex {
            if offsets.count >= nextCancellationCheck {
                try Task.checkCancellation()
                nextCancellationCheck = offsets.count + 4096
            }
            let end = text.index(after: start)
            let previousOffset = offset
            var utf16Length = 0
            // 直接遍历原字符串中的标量，保留整组字符共用原文字节起点的定位语义。
            for scalar in text.unicodeScalars[start..<end] {
                offset += scalar.utf8.count
                utf16Length += scalar.value <= 0xFFFF ? 1 : 2
            }
            for _ in 1..<utf16Length { offsets.append(previousOffset) }
            offsets.append(offset)
            start = end
        }

        return FilteredReaderText(
            displayText: text,
            originalByteOffsetsByUTF16Index: offsets
        )
    }

    static func readingFilteredText(
        rules: [TextFilterRule],
        to originalText: String
    ) throws -> FilteredReaderText {
        let filtered = try apply(rules: rules, to: originalText)
        return try removingBlankLines(from: filtered)
    }

    // 排版中的去空白、标题替换也必须保留原文位置映射。
    static func paginationText(
        from filtered: FilteredReaderText,
        chapterTitle: String
    ) throws -> FilteredReaderText {
        let title = chapterTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        try Task.checkCancellation()
        var body = try filtered.trimmingWhitespace().normalizingLineBreaks()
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
    ) throws -> FilteredReaderText {
        try Task.checkCancellation()
        let activeRules = rules.filter { !$0.source.isEmpty }
        guard activeRules.isEmpty == false else {
            return try identityFilteredText(for: originalText)
        }

        var current: RuleText?
        let originalSearch = originalText as NSString
        let limit = originalSearch.length + expansionLimit
        for rule in activeRules {
            try Task.checkCancellation()
            let text = current.map { $0.text as NSString } ?? originalSearch
            // 未命中不创建字符位置数组，也不复制正文和位置映射。
            guard text.range(of: rule.source).location != NSNotFound else { continue }
            let base = try current ?? RuleText(originalText)
            current = try replacing(rule: rule, in: base, limit: limit) ?? base
        }
        guard let current else { return try identityFilteredText(for: originalText) }
        var offsets: [Int] = []
        offsets.reserveCapacity(current.boundaries.last! + 1)
        for index in current.starts.indices {
            if index & 4095 == 0 { try Task.checkCancellation() }
            offsets.append(contentsOf: repeatElement(
                current.starts[index], count: current.boundaries[index + 1] - current.boundaries[index]
            ))
        }
        // 全删空仍指向原文末尾；最后保留字符的终点不能借用下一个字符的起点。
        offsets.append(current.ends.last ?? originalText.utf8.count)
        return FilteredReaderText(displayText: current.text, originalByteOffsetsByUTF16Index: offsets)
    }

    private static func removingBlankLines(from filtered: FilteredReaderText) throws -> FilteredReaderText {
        guard filtered.displayText.isEmpty == false else {
            return filtered
        }

        let nsText = filtered.displayText as NSString
        var output = ""
        var offsets: [Int] = []
        var cursor = 0
        var lastEnd: Int?
        var changed = false
        let nonBlank = CharacterSet.whitespacesAndNewlines.inverted
        while cursor < nsText.length {
            try Task.checkCancellation()
            var next = 0
            var end = 0
            nsText.getLineStart(nil, end: &next, contentsEnd: &end, for: NSRange(location: cursor, length: 0))
            let range = NSRange(location: cursor, length: end - cursor)
            let hasText = end > cursor && nsText.rangeOfCharacter(
                from: nonBlank, options: [], range: range
            ).location != NSNotFound
            if hasText {
                if let previous = lastEnd,
                   cursor != previous + 1 || nsText.character(at: previous) != 10 {
                    changed = true
                }
                if changed {
                    if let previous = lastEnd {
                        if output.isEmpty {
                            output = nsText.substring(to: previous)
                            offsets.append(contentsOf: filtered.originalByteOffsetsByUTF16Index[..<previous])
                        }
                        output.append("\n")
                        offsets.append(filtered.originalByteOffset(atDisplayUTF16Index: previous))
                    }
                    output.append(nsText.substring(with: range))
                    offsets.append(contentsOf: filtered.originalByteOffsetsByUTF16Index[cursor..<end])
                }
                lastEnd = end
            } else {
                changed = true
            }
            cursor = next
        }
        if !changed, lastEnd == nsText.length { return filtered }
        if output.isEmpty, let lastEnd {
            output = nsText.substring(to: lastEnd)
            offsets.append(contentsOf: filtered.originalByteOffsetsByUTF16Index[..<lastEnd])
        }
        offsets.append(filtered.originalByteOffset(atDisplayUTF16Index: nsText.length))
        return FilteredReaderText(displayText: output, originalByteOffsetsByUTF16Index: offsets)
    }

    /// 仅保存字符边界和原文起止位置，不持有正文逐字 String 数组。
    private struct RuleText {
        var text: String
        var boundaries: [Int]
        var starts: [Int]
        var ends: [Int]

        init(_ text: String) throws {
            self.text = text
            boundaries = [0]
            starts = []
            ends = []
            var byteOffset = 0
            var utf16Offset = 0
            for character in text {
                if starts.count & 4095 == 0 { try Task.checkCancellation() }
                starts.append(byteOffset)
                let value = String(character)
                byteOffset += value.utf8.count
                utf16Offset += value.utf16.count
                ends.append(byteOffset)
                boundaries.append(utf16Offset)
            }
        }

        init(text: String, boundaries: [Int], starts: [Int], ends: [Int]) {
            self.text = text
            self.boundaries = boundaries
            self.starts = starts
            self.ends = ends
        }

        func characterIndex(at offset: Int) -> Int? {
            var low = 0
            var high = boundaries.count
            while low < high {
                let middle = (low + high) / 2
                if boundaries[middle] < offset { low = middle + 1 } else { high = middle }
            }
            return low < boundaries.count && boundaries[low] == offset ? low : nil
        }
    }

    private static func replacing(rule: TextFilterRule, in base: RuleText, limit: Int) throws -> RuleText? {
        let sourceCharacters = rule.source.map(String.init)
        let nsText = base.text as NSString
        let replacement = rule.replacement ?? ""
        let length = replacement.utf16.count
        guard length <= limit else { throw FilterError.expandedTextTooLarge }
        var replacementLengths: [Int] = []
        for character in replacement {
            if replacementLengths.count & 4095 == 0 { try Task.checkCancellation() }
            replacementLengths.append(character.utf16.count)
        }
        var parts: [String] = []
        var boundaries = [0]
        var starts: [Int] = []
        var ends: [Int] = []
        var cursor = 0
        var scanOffset = 0
        var didReplace = false

        func appendUnchanged(until end: Int) throws {
            guard cursor < end else { return }
            let lower = base.boundaries[cursor]
            let upper = base.boundaries[end]
            guard boundaries.last! + upper - lower <= limit else { throw FilterError.expandedTextTooLarge }
            parts.append(nsText.substring(with: NSRange(location: lower, length: upper - lower)))
            let shift = boundaries.last! - lower
            boundaries.append(contentsOf: base.boundaries[(cursor + 1)...end].lazy.map { $0 + shift })
            starts.append(contentsOf: base.starts[cursor..<end])
            ends.append(contentsOf: base.ends[cursor..<end])
        }

        while scanOffset < nsText.length {
            try Task.checkCancellation()
            let match = nsText.range(of: rule.source, options: [], range: NSRange(
                location: scanOffset, length: nsText.length - scanOffset
            ))
            guard match.location != NSNotFound else { break }
            // 系统查找支持规范等价；校验字符边界，不能截断 Emoji 或组合字符。
            if let first = base.characterIndex(at: match.location),
               let end = base.characterIndex(at: NSMaxRange(match)),
               end - first == sourceCharacters.count,
               sourceCharacters.indices.allSatisfy({ index in
                   let start = base.boundaries[first + index]
                   let length = base.boundaries[first + index + 1] - start
                   return nsText.substring(with: NSRange(location: start, length: length)) == sourceCharacters[index]
               }) {
                try appendUnchanged(until: first)
                guard boundaries.last! + length <= limit else { throw FilterError.expandedTextTooLarge }
                if !replacementLengths.isEmpty {
                    parts.append(replacement)
                    for utf16Length in replacementLengths {
                        if starts.count & 4095 == 0 { try Task.checkCancellation() }
                        boundaries.append(boundaries.last! + utf16Length)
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
        try appendUnchanged(until: base.starts.count)
        return RuleText(text: parts.joined(), boundaries: boundaries, starts: starts, ends: ends)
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
        if start == displayText.startIndex, end == displayText.endIndex { return self }
        return slicing(NSRange(start..<end, in: displayText))
    }

    func normalizingLineBreaks() throws -> FilteredReaderText {
        // 一次扫描空白段，仅在换行和两侧空白实际变化时复制。
        let nsText = displayText as NSString
        var output = ""
        var offsets: [Int] = []
        var cursor = 0
        var index = 0
        var start = 0
        var newline = false

        func flush() {
            if newline && (index - start != 1 || nsText.character(at: start) != 10) {
                output.append(nsText.substring(with: NSRange(location: cursor, length: start - cursor)))
                output.append("\n")
                offsets.append(contentsOf: originalByteOffsetsByUTF16Index[cursor...start])
                cursor = index
            }
            newline = false
        }
        for scalar in displayText.unicodeScalars {
            if index & 4095 <= 1 { try Task.checkCancellation() }
            let length = scalar.value <= 0xFFFF ? 1 : 2
            if scalar.properties.isWhitespace {
                if CharacterSet.newlines.contains(scalar) { newline = true }
            } else {
                if newline { flush() }
                start = index + length
            }
            index += length
        }
        flush()
        guard cursor != 0 else { return self }
        output.append(nsText.substring(from: cursor))
        offsets.append(contentsOf: originalByteOffsetsByUTF16Index[cursor...])
        return FilteredReaderText(displayText: output, originalByteOffsetsByUTF16Index: offsets)
    }
}
