import SwiftUI

/// 原生 iOS 26 Liquid Glass 悬浮表面封装（`docs/ios-design.md §2.4`）。
///
/// 红线：
/// 1. 仅用于脱离系统导航栏的自定义悬浮容器（如底部悬浮输入胶囊、Plan 审阅底部审批栏、回到底部悬浮圆钮）；
/// 2. **严禁在 `NavigationStack` 的 `.toolbar` / `ToolbarItem` 内叠加 `.pipiGlass` 或 `PipiGlassGroup`**
///    （系统会自动为导航栏按钮渲染单层原生 Liquid Glass，叠加会导致双重玻璃背景）；
/// 3. 内容画布与卡片内按钮一律使用系统原生 `.buttonStyle(.bordered / .borderedProminent)`，悬浮单按钮优先使用 `.buttonStyle(.glass)`；
/// 4. 当开启系统「降低透明度」时自动回退为高对比度实底。
struct PipiGlassModifier<GlassShape: InsettableShape>: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    let shape: GlassShape
    let isInteractive: Bool

    func body(content: Content) -> some View {
        if reduceTransparency {
            content
                .background(PipiColor.bgElevated, in: shape)
                .overlay(
                    shape.strokeBorder(PipiColor.borderSubtle, lineWidth: 1)
                )
        } else if isInteractive {
            content
                .glassEffect(.regular.interactive(), in: shape)
        } else {
            content
                .glassEffect(.regular, in: shape)
        }
    }
}

extension View {
    /// 为单个悬浮交互控件或状态胶囊附加原生 iOS 26 Liquid Glass 效果。
    func pipiGlass<S: InsettableShape>(
        in shape: S = Capsule(),
        interactive: Bool = true
    ) -> some View {
        modifier(PipiGlassModifier(shape: shape, isInteractive: interactive))
    }
}

/// 在多个相邻悬浮控件之间提供原生液态融合容器（`GlassEffectContainer`）。
struct PipiGlassGroup<Content: View>: View {
    let spacing: CGFloat
    @ViewBuilder let content: () -> Content

    init(spacing: CGFloat = PipiSpacing.small, @ViewBuilder content: @escaping () -> Content) {
        self.spacing = spacing
        self.content = content
    }

    var body: some View {
        GlassEffectContainer(spacing: spacing) {
            content()
        }
    }
}

/// 状态呼吸圆点（用于主机在线/离线/待审状态标识）。
struct PipiStatusDot: View {
    let color: Color
    var size: CGFloat = 8

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: size, height: size)
    }
}
