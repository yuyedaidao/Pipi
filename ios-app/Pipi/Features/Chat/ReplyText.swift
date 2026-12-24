import PipiStorage
import SwiftUI

struct ReplyText: View {
    @Environment(AppStore.self) private var store
    let source: String
    @State private var blocks: [Block] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(blocks) { block in
                if let code = block.code {
                    Group {
                        if store.preferences.wrapCodeLines {
                            Text(verbatim: code)
                        } else {
                            ScrollView(.horizontal) {
                                Text(verbatim: code).fixedSize()
                            }
                        }
                    }
                    .font(PipiTypography.codeBlock)
                    .padding(12)
                    .background(PipiColor.bgSurface, in: .rect(cornerRadius: PipiRadius.codeBlock))
                } else {
                    Text(block.prose).lineSpacing(5)
                }
            }
        }
        .task(id: source) {
            let result = await Self.parse(source)
            if !Task.isCancelled { blocks = result }
        }
    }

    private struct Block: Identifiable, Sendable {
        let id: Int
        var prose = AttributedString()
        var code: String?
    }

    // 流式尾部可能尚未闭合代码围栏。用源文本偏移量保持已完成块的身份。
    @concurrent private static func parse(_ source: String) async -> [Block] {
        var result: [Block] = []
        var offset = 0
        var code = false
        for part in source.components(separatedBy: "```") {
            if Task.isCancelled { break }
            var block = Block(id: offset)
            let raw = code ? String(part.drop(while: { $0 != "\n" }).dropFirst()) : part
            let text = raw.trimmingCharacters(in: .newlines)
            if !text.isEmpty {
                if code {
                    block.code = text
                } else {
                    let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
                    block.prose = (try? AttributedString(markdown: text, options: options)) ?? AttributedString(text)
                }
                result.append(block)
            }
            offset += part.utf8.count + 3
            code.toggle()
        }
        return result
    }
}
