import Foundation

/// 内部预处理：`:::question ... :::` 指令切分与选项解析（自动避开围栏代码块内的伪指令）。
enum QuestionBlockExtractor {
    enum Segment: Equatable {
        case markdown(String)
        case question(RawQuestionBlock)
    }

    struct RawQuestionBlock: Equatable {
        let header: String
        let bodyLines: [String]
    }

    static func split(_ normalizedMarkdown: String) -> [Segment] {
        let lines = normalizedMarkdown.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var segments: [Segment] = []
        var markdownBuffer: [String] = []
        var fenceChar: Character?
        var fenceLength = 0
        var index = 0

        func flushMarkdown() {
            guard !markdownBuffer.isEmpty else { return }
            let joined = markdownBuffer.joined(separator: "\n")
            if !joined.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                segments.append(.markdown(joined))
            }
            markdownBuffer.removeAll(keepingCapacity: true)
        }

        while index < lines.count {
            let line = lines[index]
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if let activeFence = fenceChar {
                markdownBuffer.append(line)
                if isClosingFence(trimmed, char: activeFence, minLength: fenceLength) {
                    fenceChar = nil
                    fenceLength = 0
                }
                index += 1
                continue
            }

            if let opening = parseOpeningFence(trimmed) {
                fenceChar = opening.char
                fenceLength = opening.length
                markdownBuffer.append(line)
                index += 1
                continue
            }

            if let headerRemainder = parseQuestionOpening(trimmed) {
                flushMarkdown()
                var bodyLines: [String] = []
                index += 1
                while index < lines.count {
                    let candidate = lines[index].trimmingCharacters(in: .whitespaces)
                    if isQuestionClosing(candidate) {
                        index += 1
                        break
                    }
                    bodyLines.append(lines[index])
                    index += 1
                }
                segments.append(.question(RawQuestionBlock(header: headerRemainder, bodyLines: bodyLines)))
                continue
            }

            markdownBuffer.append(line)
            index += 1
        }

        flushMarkdown()
        return segments
    }

    static func parseQuestion(_ raw: RawQuestionBlock, questionId: String) -> PlanQuestion? {
        var mode = detectMode(in: raw.header) ?? .single
        var promptLines: [String] = []
        var optionBuilders: [OptionBuilder] = []

        for line in raw.bodyLines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                continue
            }
            if optionBuilders.isEmpty, let explicitMode = parseMetadataMode(trimmed) {
                mode = explicitMode
                continue
            }
            if let parsedOption = parseOptionLine(trimmed) {
                optionBuilders.append(parsedOption)
                continue
            }
            if !optionBuilders.isEmpty {
                let lastIndex = optionBuilders.count - 1
                optionBuilders[lastIndex].detailLines.append(trimmed)
            } else {
                promptLines.append(trimmed)
            }
        }

        let prompt = promptLines
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let options: [PlanQuestionOption] = optionBuilders.enumerated().compactMap { idx, builder in
            let cleanTitle = builder.title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanTitle.isEmpty else { return nil }
            let detailText = builder.detailLines.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            return PlanQuestionOption(
                id: "\(questionId)_opt_\(idx + 1)",
                title: cleanTitle,
                detail: detailText.isEmpty ? nil : detailText,
                isRecommended: builder.isRecommended,
                isDefaultSelected: builder.isDefaultSelected
            )
        }

        guard !prompt.isEmpty || !options.isEmpty else {
            return nil
        }

        let finalPrompt = prompt.isEmpty ? "请确认以下选项" : prompt
        return PlanQuestion(
            id: questionId,
            prompt: finalPrompt,
            selectionMode: mode,
            options: options
        )
    }

    // MARK: - Helpers

    private struct OptionBuilder {
        var title: String
        var detailLines: [String] = []
        var isRecommended: Bool
        var isDefaultSelected: Bool
    }

    private static func parseOpeningFence(_ trimmed: String) -> (char: Character, length: Int)? {
        guard let first = trimmed.first, first == "`" || first == "~" else { return nil }
        let count = trimmed.prefix(while: { $0 == first }).count
        guard count >= 3 else { return nil }
        return (first, count)
    }

    private static func isClosingFence(_ trimmed: String, char: Character, minLength: Int) -> Bool {
        let count = trimmed.prefix(while: { $0 == char }).count
        guard count >= minLength else { return false }
        return trimmed.dropFirst(count).trimmingCharacters(in: .whitespaces).isEmpty
    }

    private static func parseQuestionOpening(_ trimmed: String) -> String? {
        guard trimmed.hasPrefix(":::") else { return nil }
        let afterColons = trimmed.dropFirst(3).trimmingCharacters(in: .whitespaces)
        let lowered = afterColons.lowercased()
        guard lowered.hasPrefix("question") else { return nil }
        let afterKeyword = afterColons.dropFirst("question".count)
        if let first = afterKeyword.first, first.isLetter || first.isNumber {
            return nil
        }
        return afterKeyword.trimmingCharacters(in: .whitespaces)
    }

    private static func isQuestionClosing(_ trimmed: String) -> Bool {
        trimmed.hasPrefix(":::") && trimmed.dropFirst(3).allSatisfy { $0 == ":" || $0 == " " || $0 == "\t" }
    }

    private static func detectMode(in text: String) -> PlanQuestionSelectionMode? {
        let lower = text.lowercased()
        if lower.contains("multi") || lower.contains("checkbox") || lower.contains("多选") {
            return .multiple
        }
        if lower.contains("single") || lower.contains("radio") || lower.contains("单选") {
            return .single
        }
        return nil
    }

    private static func parseMetadataMode(_ trimmed: String) -> PlanQuestionSelectionMode? {
        let lower = trimmed.lowercased()
        if lower.hasPrefix("type:") || lower.hasPrefix("mode:") || lower.hasPrefix("selection:") {
            return detectMode(in: lower)
        }
        if lower.hasPrefix("multi:") || lower.hasPrefix("multiple:") {
            let value = lower.split(separator: ":", maxSplits: 1).last?.trimmingCharacters(in: .whitespaces) ?? ""
            if value == "true" || value == "yes" || value == "1" {
                return .multiple
            }
            if value == "false" || value == "no" || value == "0" {
                return .single
            }
        }
        return nil
    }

    private static func parseOptionLine(_ trimmed: String) -> OptionBuilder? {
        var remainder: Substring?
        if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") || trimmed.hasPrefix("+ ") {
            remainder = trimmed.dropFirst(2)
        } else if let dotIndex = trimmed.firstIndex(of: "."),
                  dotIndex > trimmed.startIndex,
                  trimmed[..<dotIndex].allSatisfy(\.isNumber) {
            let afterDot = trimmed.index(after: dotIndex)
            if afterDot < trimmed.endIndex, trimmed[afterDot] == " " {
                remainder = trimmed[trimmed.index(after: afterDot)...]
            }
        }

        guard let rawOption = remainder else { return nil }
        var text = rawOption.trimmingCharacters(in: .whitespaces)
        var isDefaultSelected = false

        if text.hasPrefix("[ ] ") {
            text = String(text.dropFirst(4)).trimmingCharacters(in: .whitespaces)
        } else if text.hasPrefix("[x] ") || text.hasPrefix("[X] ") {
            isDefaultSelected = true
            text = String(text.dropFirst(4)).trimmingCharacters(in: .whitespaces)
        }

        let (cleanedTitle, isRecommended) = stripRecommendedMarker(text)
        return OptionBuilder(
            title: cleanedTitle,
            isRecommended: isRecommended,
            isDefaultSelected: isDefaultSelected
        )
    }

    private static func stripRecommendedMarker(_ text: String) -> (title: String, isRecommended: Bool) {
        let patterns = [
            #"\s*\(recommended\)\s*"#,
            #"\s*\[recommended\]\s*"#,
            #"\s*（推荐）\s*"#,
            #"\s*\(推荐\)\s*"#,
            #"\s*\[推荐\]\s*"#,
        ]
        var working = text
        var recommended = false

        for pattern in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) {
                let range = NSRange(working.startIndex..<working.endIndex, in: working)
                if regex.firstMatch(in: working, range: range) != nil {
                    recommended = true
                    working = regex.stringByReplacingMatches(in: working, range: range, withTemplate: " ")
                }
            }
        }

        let cleaned = working
            .components(separatedBy: .whitespaces)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        return (cleaned, recommended)
    }
}
