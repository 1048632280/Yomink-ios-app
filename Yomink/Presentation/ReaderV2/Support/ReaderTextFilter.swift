import Foundation

struct FilteredReaderText: Sendable {
    let displayText: String
    let originalByteOffsetsByUTF16Index: [Int]
    // nil 表示尚未处理章名；空字符串表示标题被规则完全删除。
    var chapterTitle: String?
    // 搜索与排版共享完整映射，但不把前言、伪章节等自动补出的标题当成原文命中。
    var syntheticPrefixLength = 0

    func originalByteOffset(atDisplayUTF16Index index: Int) -> Int {
        guard originalByteOffsetsByUTF16Index.isEmpty == false else {
            return 0
        }

        let safeIndex = min(max(index, 0), originalByteOffsetsByUTF16Index.count - 1)
        return originalByteOffsetsByUTF16Index[safeIndex]
    }

    fileprivate func lowerBound(of offset: Int) -> Int {
        var lower = 0
        var upper = originalByteOffsetsByUTF16Index.count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if originalByteOffsetsByUTF16Index[middle] < offset {
                lower = middle + 1
            } else {
                upper = middle
            }
        }
        return lower
    }

    func displayUTF16Index(containingOriginalByteOffset offset: Int) -> Int {
        let index = lowerBound(of: offset)
        if index < originalByteOffsetsByUTF16Index.count, originalByteOffsetsByUTF16Index[index] == offset {
            return index
        }
        return max(0, index - 1)
    }

    // 长替换的多个字素共用同一原文起点，另记段内 UTF-16 位置；不把字素内部当成可选位置。
    func replacementOffset(atDisplayUTF16Index index: Int) -> Int {
        let offsets = originalByteOffsetsByUTF16Index
        guard index > 0, index < offsets.count - 1, offsets[index] == offsets[index - 1],
              (displayText as NSString).rangeOfComposedCharacterSequence(at: index).location == index else { return 0 }
        return index - lowerBound(of: offsets[index])
    }

    func visibleIndex(forOriginalByteOffset offset: Int, replacementOffset: Int = 0) -> Int {
        let offsets = originalByteOffsetsByUTF16Index
        let last = max(offsets.count - 2, 0)
        var start = min(displayUTF16Index(containingOriginalByteOffset: offset), last)
        // 按比例恢复的原文字节可能落在字素中间，章末锚点也必须落到最后一个完整字符。
        if start > 0, offsets[start] == offsets[start - 1] {
            start = (displayText as NSString).rangeOfComposedCharacterSequence(at: start).location
        }
        // 规则变化后不得越过原替换段，也不能落在代理对或组合字符中间。
        guard replacementOffset > 0, replacementOffset <= last - start else { return start }
        let index = start + replacementOffset
        guard offsets[index] == offset,
              (displayText as NSString).rangeOfComposedCharacterSequence(at: index).location == index else { return start }
        return index
    }
}

struct ReaderTextFilter: Sendable {
    private let rules: [Rule]
    var isEmpty: Bool { rules.isEmpty }

    init(_ rules: [TextFilterRule] = []) {
        self.rules = rules.compactMap { $0.source.isEmpty ? nil : Rule($0) }
    }

    // 正文、目录和搜索共用同一批规则。仅首次命中时拆分字素，未命中不展开替换串。
    private final class Rule: @unchecked Sendable {
        let source: String
        let replacement: String
        private let lock = NSLock()
        private var prepared: ([String], [Int])?

        init(_ rule: TextFilterRule) {
            source = rule.source
            replacement = rule.replacement ?? ""
        }

        func characters() throws -> ([String], [Int]) {
            lock.lock()
            defer { lock.unlock() }
            if let prepared { return prepared }
            var lengths: [Int] = []
            for character in replacement {
                if lengths.count & 4095 == 0 { try Task.checkCancellation() }
                lengths.append(character.utf16.count)
            }
            let result = (source.map(String.init), lengths)
            prepared = result
            return result
        }
    }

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

    func filteredTitle(_ title: String) throws -> String {
        guard !rules.isEmpty else { return title.trimmingCharacters(in: .whitespacesAndNewlines) }
        let filtered = try apply(to: title)
        // 替换结果可能包含换行，目录与正文使用相同的空行和缩进处理。
        return try removingBlankLines(from: filtered).trimmingWhitespace().normalizingLineBreaks().displayText
    }

    func readingFilteredText(
        to originalText: String,
        chapterTitle: String? = nil
    ) throws -> FilteredReaderText {
        // 过滤前定位索引里的真实标题行。伪章节和前言没有原文分隔符。
        var titleEnd: Int?
        if !rules.isEmpty, let chapterTitle, !chapterTitle.isEmpty {
            let firstLine = originalText.prefix { !$0.isNewline }
            if firstLine.trimmingCharacters(in: .whitespaces) == chapterTitle {
                titleEnd = firstLine.utf8.count
            }
        }
        let filtered = try apply(to: originalText, titleEnd: titleEnd)
        var body = try removingBlankLines(from: filtered).trimmingWhitespace().normalizingLineBreaks()
        if let titleEnd {
            // 按原文字节范围取出滤后标题，删除时不能把下一行升为标题。
            let end = min(body.lowerBound(of: titleEnd), body.displayText.utf16.count)
            body.chapterTitle = (body.displayText as NSString).substring(to: end)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        } else if let chapterTitle {
            body.chapterTitle = try filteredTitle(chapterTitle)
        }
        return body
    }

    static func paginationText(
        from filtered: FilteredReaderText,
        chapterTitle: String
    ) throws -> FilteredReaderText {
        let title = filtered.chapterTitle ?? chapterTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        try Task.checkCancellation()
        var body = filtered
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
                ),
                chapterTitle: title
            )
        }
        guard !title.isEmpty else { return body }
        if body.displayText == title || body.displayText.hasPrefix(title + "\n") {
            body.chapterTitle = title
            return body
        }
        let firstLine = body.displayText.prefix { !$0.isNewline }
        if firstLine.lazy.filter({ !$0.isWhitespace }).elementsEqual(title.lazy.filter { !$0.isWhitespace }) {
            // 真实标题直接保留整行的原文映射，正文中的同名行不能被再次移除。
            body.chapterTitle = String(firstLine)
            return body
        }
        // 前言、伪章节等没有对应的原文标题行，仅在排版时增加标题。
        let prefix = title + "\n"
        return FilteredReaderText(
            displayText: prefix + body.displayText,
            originalByteOffsetsByUTF16Index: Array(repeating: 0, count: prefix.utf16.count)
                + body.originalByteOffsetsByUTF16Index,
            chapterTitle: title,
            syntheticPrefixLength: prefix.utf16.count
        )
    }

    func apply(
        to originalText: String,
        titleEnd: Int? = nil
    ) throws -> FilteredReaderText {
        try Task.checkCancellation()

        var current: RuleText?
        let originalSearch = originalText as NSString
        let limit = originalSearch.length + Self.expansionLimit
        for rule in rules {
            try Task.checkCancellation()
            let text = current.map { $0.text as NSString } ?? originalSearch
            // 未命中不创建字符位置数组，也不复制正文和位置映射。
            let match = text.range(of: rule.source)
            guard match.location != NSNotFound else { continue }
            let base = try current ?? RuleText(originalText)
            current = try Self.replacing(rule: rule, firstMatch: match, in: base, limit: limit, titleEnd: titleEnd) ?? base
        }
        guard let current else { return try Self.identityFilteredText(for: originalText) }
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

    private func removingBlankLines(from filtered: FilteredReaderText) throws -> FilteredReaderText {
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

        // 拼接可能合并字素，也可能改变后续区域指示符的配对。每个新字素覆盖所有相交片段的原文范围。
        func realigned() throws -> RuleText {
            var corrected: RuleText?
            var first = 0
            var offset = 0
            for (index, character) in text.enumerated() {
                if index & 4095 == 0 { try Task.checkCancellation() }
                offset += character.utf16.count
                if corrected == nil {
                    if boundaries[first + 1] == offset {
                        first += 1
                        continue
                    }
                    corrected = RuleText(text: text, boundaries: Array(boundaries[...first]),
                        starts: Array(starts[..<first]), ends: Array(ends[..<first]))
                }
                var last = first
                while boundaries[last + 1] < offset { last += 1 }
                corrected?.boundaries.append(offset)
                corrected?.starts.append(starts[first])
                corrected?.ends.append(ends[last])
                first = boundaries[last + 1] == offset ? last + 1 : last
            }
            return corrected ?? self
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

    private static func replacing(
        rule: Rule, firstMatch: NSRange, in base: RuleText, limit: Int, titleEnd: Int?
    ) throws -> RuleText? {
        let nsText = base.text as NSString
        let replacement = rule.replacement
        let length = replacement.utf16.count
        guard length <= limit else { throw FilterError.expandedTextTooLarge }
        let (sourceCharacters, replacementLengths) = try rule.characters()
        var parts: [String] = []
        var boundaries = [0]
        var starts: [Int] = []
        var ends: [Int] = []
        var cursor = 0
        var match = firstMatch
        var didReplace = false

        // 首个换行是标题与正文的分界。连锁替换也按原文字节判断，正文内部仍允许跨行。
        func consumesTitleBreak(from first: Int, to end: Int) -> Bool {
            guard let titleEnd else { return false }
            return base.starts[first] <= titleEnd && titleEnd < base.ends[end - 1]
        }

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

        while match.location != NSNotFound {
            try Task.checkCancellation()
            let scanOffset: Int
            // 系统查找支持规范等价；校验字符边界，不能截断 Emoji 或组合字符。
            if let first = base.characterIndex(at: match.location),
               let end = base.characterIndex(at: NSMaxRange(match)),
               end - first == sourceCharacters.count,
               !consumesTitleBreak(from: first, to: end),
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
            guard scanOffset < nsText.length else { break }
            match = nsText.range(of: rule.source, options: [], range: NSRange(
                location: scanOffset, length: nsText.length - scanOffset
            ))
        }
        guard didReplace else { return nil }
        try appendUnchanged(until: base.starts.count)
        let result = RuleText(text: parts.joined(), boundaries: boundaries, starts: starts, ends: ends)
        return parts.count > 1 ? try result.realigned() : result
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
