import SwiftUI

/// 底部悬浮 Liquid Glass 搜索胶囊（用于「斜杠命令」与「引用文件」独立 Sheet）。
///
/// 保持单层玻璃与 `interactive: false`，避免复合容器内 `TextField` / 清除按钮出现触摸吞噬。
struct ComposerSheetSearchBar: View {
    @Binding var text: String
    let placeholder: String
    var isFocused: FocusState<Bool>.Binding

    var body: some View {
        HStack(spacing: PipiSpacing.small) {
            Image(systemName: "magnifyingglass")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(PipiColor.textSecondary)

            TextField(placeholder, text: $text)
                .font(PipiTypography.body)
                .foregroundStyle(PipiColor.textPrimary)
                .textFieldStyle(.plain)
                .submitLabel(.search)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .focused(isFocused)

            if !text.isEmpty {
                Button {
                    text = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.subheadline)
                        .foregroundStyle(PipiColor.textSecondary)
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("清除搜索")
            }
        }
        .padding(.horizontal, PipiSpacing.medium + 2)
        .padding(.vertical, 11)
        .pipiGlass(in: Capsule(), interactive: false)
        .padding(.horizontal, PipiSpacing.large)
        .padding(.vertical, PipiSpacing.small)
        .frame(maxWidth: PipiSpacing.maxReadableWidth)
        .frame(maxWidth: .infinity)
    }
}

struct ComposerFilterPillItem: Identifiable, Hashable {
    let id: String
    let title: String
}

/// 仿 Antigravity 的黑白反转横向筛选胶囊栏。
struct ComposerFilterPillRow: View {
    let items: [ComposerFilterPillItem]
    @Binding var selectedId: String

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: PipiSpacing.small) {
                ForEach(items) { item in
                    let isSelected = item.id == selectedId
                    Button {
                        selectedId = item.id
                    } label: {
                        Text(item.title)
                            .font(PipiTypography.caption.weight(.semibold))
                            .foregroundStyle(isSelected ? PipiColor.bgCanvas : PipiColor.textPrimary)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 7)
                            .background(
                                isSelected ? PipiColor.textPrimary : PipiColor.bgSurface,
                                in: Capsule()
                            )
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                }
            }
            .padding(.horizontal, PipiSpacing.large)
            .padding(.vertical, PipiSpacing.small)
        }
    }
}
