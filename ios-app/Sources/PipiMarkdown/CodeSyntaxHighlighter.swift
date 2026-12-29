import Foundation

/// 零依赖轻量词法着色器（纯 Swift 6，O(n) 单遍扫描，输出语义 Token 供 UI 层映射系统动态色）。
public enum CodeSyntaxHighlighter {
    /// 防止超大代码块在 33ms 流式合帧中阻塞主链路的安全阈值。
    public static let maxHighlightCharacters = 20_000

    private enum LanguageFamily {
        case swift
        case golang
        case jsTs
        case python
        case json
        case shell
    }

    /// 对给定代码按语言标识执行轻量词法着色；不支持的语言或超大文本快速回退为单段 `.plain`。
    public static func highlight(_ code: String, language: String?) -> [CodeToken] {
        guard !code.isEmpty else { return [] }
        guard code.count <= maxHighlightCharacters,
              let family = resolveFamily(language)
        else {
            return [CodeToken(text: code, kind: .plain)]
        }

        var scanner = TokenScanner(source: code, family: family)
        return scanner.scanAll()
    }

    private static func resolveFamily(_ rawLanguage: String?) -> LanguageFamily? {
        guard let raw = rawLanguage?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !raw.isEmpty
        else {
            return nil
        }
        switch raw {
        case "swift":
            return .swift
        case "go", "golang":
            return .golang
        case "ts", "tsx", "typescript", "js", "jsx", "javascript":
            return .jsTs
        case "py", "python", "python3":
            return .python
        case "json", "jsonc":
            return .json
        case "sh", "bash", "zsh", "shell":
            return .shell
        default:
            return nil
        }
    }

    private static func keywords(for family: LanguageFamily) -> Set<String> {
        switch family {
        case .swift:
            return [
                "actor", "as", "async", "await", "break", "case", "catch", "class", "continue",
                "default", "defer", "do", "else", "enum", "extension", "false", "fileprivate",
                "final", "for", "func", "guard", "if", "import", "in", "init", "internal", "is",
                "let", "mutating", "nil", "nonisolated", "open", "override", "private", "protocol",
                "public", "repeat", "rethrows", "return", "self", "Self", "some", "static",
                "struct", "super", "switch", "throw", "throws", "true", "try", "typealias",
                "var", "weak", "where", "while",
            ]
        case .golang:
            return [
                "break", "case", "chan", "const", "continue", "default", "defer", "else",
                "fallthrough", "false", "for", "func", "go", "goto", "if", "import", "interface",
                "iota", "map", "nil", "package", "range", "return", "select", "struct", "switch",
                "true", "type", "var", "any", "error", "string", "int", "int64", "uint64", "bool",
            ]
        case .jsTs:
            return [
                "as", "async", "await", "break", "case", "catch", "class", "const", "continue",
                "default", "delete", "do", "else", "enum", "export", "extends", "false", "finally",
                "for", "from", "function", "if", "implements", "import", "in", "instanceof",
                "interface", "let", "new", "null", "of", "private", "protected", "public",
                "readonly", "return", "static", "super", "switch", "this", "throw", "true", "try",
                "type", "typeof", "undefined", "var", "void", "while", "yield",
            ]
        case .python:
            return [
                "and", "as", "assert", "async", "await", "break", "class", "continue", "def",
                "del", "elif", "else", "except", "False", "finally", "for", "from", "global",
                "if", "import", "in", "is", "lambda", "None", "nonlocal", "not", "or", "pass",
                "raise", "return", "self", "True", "try", "while", "with", "yield",
            ]
        case .json:
            return ["true", "false", "null"]
        case .shell:
            return [
                "case", "do", "done", "elif", "else", "esac", "export", "fi", "for", "function",
                "if", "in", "local", "return", "set", "then", "unset", "until", "while",
            ]
        }
    }

    private struct TokenScanner {
        let chars: [Character]
        let family: LanguageFamily
        let keywordSet: Set<String>
        var index = 0
        var tokens: [CodeToken] = []

        init(source: String, family: LanguageFamily) {
            chars = Array(source)
            self.family = family
            keywordSet = CodeSyntaxHighlighter.keywords(for: family)
        }

        mutating func scanAll() -> [CodeToken] {
            while index < chars.count {
                if let token = scanNext() {
                    appendToken(token)
                }
            }
            return tokens
        }

        private mutating func appendToken(_ token: CodeToken) {
            guard !token.text.isEmpty else { return }
            if let last = tokens.last, last.kind == token.kind {
                tokens[tokens.count - 1] = CodeToken(text: last.text + token.text, kind: token.kind)
            } else {
                tokens.append(token)
            }
        }

        private mutating func scanNext() -> CodeToken? {
            let char = chars[index]

            // 1. 注释
            if let comment = scanCommentIfPresent() {
                return comment
            }

            // 2. 字符串字面量
            if char == "\"" || (char == "'" && family != .json) || (char == "`" && (family == .golang || family == .jsTs)) {
                return scanString(quote: char)
            }

            // 3. 装饰器 / 注解（Swift @MainActor、Python @dataclass、TS @Injectable）
            if char == "@", family == .swift || family == .python || family == .jsTs {
                if index + 1 < chars.count, isIdentifierStart(chars[index + 1]) {
                    return scanAttribute()
                }
            }

            // 4. Shell 环境变量（$VAR / ${VAR}）
            if char == "$", family == .shell {
                return scanShellVariable()
            }

            // 5. 数字字面量
            if char.isNumber {
                return scanNumber()
            }

            // 6. 标识符 / 关键字 / 类型名
            if isIdentifierStart(char) {
                return scanIdentifier()
            }

            // 7. 普通字符
            index += 1
            return CodeToken(text: String(char), kind: .plain)
        }

        private mutating func scanCommentIfPresent() -> CodeToken? {
            let char = chars[index]
            let next: Character? = (index + 1 < chars.count) ? chars[index + 1] : nil

            if family == .swift || family == .golang || family == .jsTs || family == .json {
                if char == "/", next == "/" {
                    return scanLineComment()
                }
                if char == "/", next == "*" {
                    return scanBlockComment()
                }
            }
            if family == .python || family == .shell, char == "#" {
                return scanLineComment()
            }
            return nil
        }

        private mutating func scanLineComment() -> CodeToken {
            let start = index
            while index < chars.count, chars[index] != "\n" {
                index += 1
            }
            return CodeToken(text: String(chars[start ..< index]), kind: .comment)
        }

        private mutating func scanBlockComment() -> CodeToken {
            let start = index
            index += 2
            while index < chars.count {
                if chars[index] == "*", index + 1 < chars.count, chars[index + 1] == "/" {
                    index += 2
                    break
                }
                index += 1
            }
            return CodeToken(text: String(chars[start ..< index]), kind: .comment)
        }

        private mutating func scanString(quote: Character) -> CodeToken {
            let start = index
            index += 1
            let supportsEscape = !(family == .golang && quote == "`")
            while index < chars.count {
                let current = chars[index]
                index += 1
                if supportsEscape, current == "\\", index < chars.count {
                    index += 1
                    continue
                }
                if current == quote {
                    break
                }
                if current == "\n", quote != "`" {
                    break
                }
            }
            let text = String(chars[start ..< index])
            if family == .json, isFollowedByColon() {
                return CodeToken(text: text, kind: .attribute)
            }
            return CodeToken(text: text, kind: .string)
        }

        private func isFollowedByColon() -> Bool {
            var cursor = index
            while cursor < chars.count, chars[cursor] == " " || chars[cursor] == "\t" {
                cursor += 1
            }
            return cursor < chars.count && chars[cursor] == ":"
        }

        private mutating func scanAttribute() -> CodeToken {
            let start = index
            index += 1
            while index < chars.count, isIdentifierPart(chars[index]) {
                index += 1
            }
            return CodeToken(text: String(chars[start ..< index]), kind: .attribute)
        }

        private mutating func scanShellVariable() -> CodeToken {
            let start = index
            index += 1
            if index < chars.count, chars[index] == "{" {
                while index < chars.count {
                    let current = chars[index]
                    index += 1
                    if current == "}" { break }
                }
                return CodeToken(text: String(chars[start ..< index]), kind: .attribute)
            }
            while index < chars.count, isIdentifierPart(chars[index]) {
                index += 1
            }
            return CodeToken(text: String(chars[start ..< index]), kind: .attribute)
        }

        private mutating func scanNumber() -> CodeToken {
            let start = index
            index += 1
            while index < chars.count {
                let current = chars[index]
                if current.isNumber || current == "_" || current == "." || current == "x" || current == "X"
                    || (current >= "a" && current <= "f") || (current >= "A" && current <= "F") {
                    index += 1
                } else {
                    break
                }
            }
            return CodeToken(text: String(chars[start ..< index]), kind: .number)
        }

        private mutating func scanIdentifier() -> CodeToken {
            let start = index
            index += 1
            while index < chars.count, isIdentifierPart(chars[index]) {
                index += 1
            }
            let word = String(chars[start ..< index])
            if keywordSet.contains(word) {
                return CodeToken(text: word, kind: .keyword)
            }
            if family != .shell, family != .json, isPascalCaseType(word) {
                return CodeToken(text: word, kind: .type)
            }
            return CodeToken(text: word, kind: .plain)
        }

        private func isIdentifierStart(_ char: Character) -> Bool {
            char == "_" || char.isLetter
        }

        private func isIdentifierPart(_ char: Character) -> Bool {
            char == "_" || char.isLetter || char.isNumber
        }

        private func isPascalCaseType(_ word: String) -> Bool {
            guard word.count >= 2, let first = word.first, first.isUppercase else {
                return false
            }
            return word.contains(where: \.isLowercase)
        }
    }
}
