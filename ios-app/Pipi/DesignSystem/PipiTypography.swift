import SwiftUI

/// 语义字号阶梯（支持 Dynamic Type 自动缩放，`docs/ios-design.md §2.3`）。
enum PipiTypography {
    static let heading1: Font = .title2.bold()
    static let heading2: Font = .title3.weight(.semibold)
    static let heading3: Font = .headline
    static let body: Font = .body
    static let secondary: Font = .subheadline
    static let caption: Font = .caption
    static let codeInline: Font = .system(.callout, design: .monospaced)
    static let codeBlock: Font = .system(.footnote, design: .monospaced)
}

/// 4pt 网格间距与同心圆角常量（`docs/ios-design.md §2.3`）。
enum PipiSpacing {
    static let xSmall: CGFloat = 4
    static let small: CGFloat = 8
    static let medium: CGFloat = 12
    static let large: CGFloat = 16
    static let xLarge: CGFloat = 24
    static let maxReadableWidth: CGFloat = 680
}

enum PipiRadius {
    static let badge: CGFloat = 8
    static let codeBlock: CGFloat = 12
    static let card: CGFloat = 16
    static let floatingDock: CGFloat = 24
}

/// 统一动效曲线（`docs/ios-design.md §2.5`，自动响应系统「减弱动态效果」）。
enum PipiMotion {
    static func standard(reduceMotion: Bool) -> Animation {
        if reduceMotion {
            return .easeInOut(duration: 0.15)
        }
        return .spring(response: 0.32, dampingFraction: 0.86)
    }
}
