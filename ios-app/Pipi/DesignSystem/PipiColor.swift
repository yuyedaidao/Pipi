import SwiftUI
import UIKit

/// Pipi iOS 26+ 全局语义色彩 Token（全面基于 Apple 原生系统动态色，`docs/ios-design.md §2.2`）。
/// 自动适配浅色模式、深色模式、Sheet 升阶（Elevated）层次与系统高对比度无障碍模式。
enum PipiColor {
    static let bgCanvas = Color(uiColor: .systemBackground)
    static let bgGroupedCanvas = Color(uiColor: .systemGroupedBackground)
    static let bgSurface = Color(uiColor: .secondarySystemBackground)
    static let bgGroupedSurface = Color(uiColor: .secondarySystemGroupedBackground)
    static let bgElevated = Color(uiColor: .tertiarySystemBackground)
    static let borderSubtle = Color(uiColor: .separator)
    static let textPrimary = Color.primary
    static let textSecondary = Color.secondary
    static let accent = Color.accentColor
    static let semanticPending = Color.orange
    static let semanticSuccess = Color.green
    static let semanticDanger = Color.red

    // 代码语法高亮语义动态色（全面基于 Apple 系统色，自动适配浅/深色与高对比度模式）
    static let syntaxKeyword = Color(uiColor: .systemPurple)
    static let syntaxString = Color(uiColor: .systemPink)
    static let syntaxComment = Color(uiColor: .secondaryLabel)
    static let syntaxNumber = Color(uiColor: .systemBlue)
    static let syntaxType = Color(uiColor: .systemTeal)
    static let syntaxAttribute = Color(uiColor: .systemOrange)
}

extension View {
    func pipiActionCircle(diameter: CGFloat = 36, fill: Color, ink: Color = .white) -> some View {
        foregroundStyle(ink)
            .frame(width: diameter, height: diameter)
            .background(fill, in: Circle())
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
    }
}
