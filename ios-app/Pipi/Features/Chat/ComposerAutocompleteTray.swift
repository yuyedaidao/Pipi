import PipiProtocol
import SwiftUI

/// 输入框上方浮动的 `/` 斜杠命令与 `@` 文件引用补全面板。
///
/// 挂载在 `MessageListView.overlay(alignment: .bottom)` 内而非 `.safeAreaInset`，
/// 确保弹起与收起时 `UICollectionView` 的 `bottomContentInset` 与滚动锚点零抖动。
struct ComposerAutocompleteTray: View {
    enum Mode {
        case slash(commands: [SlashCommandDescriptor], isLoading: Bool, errorMessage: String?)
        case mention(files: [WorkspaceFileEntry], isLoading: Bool, query: String, errorMessage: String?)
    }

    let mode: Mode
    let onSelectCommand: (SlashCommandDescriptor) -> Void
    let onSelectFile: (WorkspaceFileEntry) -> Void
    let onRetry: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider().overlay(PipiColor.borderSubtle.opacity(0.6))
            contentBody
        }
        .background(
            PipiColor.bgElevated,
            in: .rect(cornerRadius: PipiRadius.card, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: PipiRadius.card, style: .continuous)
                .strokeBorder(PipiColor.borderSubtle, lineWidth: 0.5)
        )
        .shadow(color: .black.opacity(0.12), radius: 12, x: 0, y: 4)
        .frame(maxWidth: PipiSpacing.maxReadableWidth)
    }

    private var headerBar: some View {
        HStack(spacing: PipiSpacing.small) {
            switch mode {
            case let .slash(_, isLoading, _):
                Image(systemName: "terminal")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(PipiColor.accent)
                Text("斜杠命令")
                    .font(PipiTypography.caption.weight(.semibold))
                    .foregroundStyle(PipiColor.textSecondary)
                if isLoading { ProgressView().controlSize(.mini) }
            case let .mention(_, isLoading, _, _):
                Image(systemName: "at")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(PipiColor.accent)
                Text("引用文件")
                    .font(PipiTypography.caption.weight(.semibold))
                    .foregroundStyle(PipiColor.textSecondary)
                if isLoading { ProgressView().controlSize(.mini) }
            }
            Spacer()
            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(PipiColor.textSecondary)
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("关闭补全面板")
        }
        .padding(.horizontal, PipiSpacing.medium)
        .padding(.vertical, PipiSpacing.small)
    }

    @ViewBuilder
    private var contentBody: some View {
        switch mode {
        case let .slash(commands, isLoading, errorMessage):
            if commands.isEmpty {
                if let errorMessage, !isLoading {
                    errorRow(text: errorMessage)
                } else {
                    emptyRow(text: isLoading ? "正在读取可用命令…" : "未找到匹配的斜杠命令")
                }
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(commands) { command in
                            slashRow(command)
                            Divider().padding(.leading, PipiSpacing.medium)
                        }
                    }
                }
                .frame(maxHeight: 240)
            }
        case let .mention(files, isLoading, query, errorMessage):
            if files.isEmpty {
                if let errorMessage, !isLoading {
                    errorRow(text: errorMessage)
                } else {
                    emptyRow(text: isLoading ? "正在检索工作区文件…" : (query.isEmpty ? "当前目录暂无可引用文件" : "未找到匹配「\(query)」的文件"))
                }
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(files) { entry in
                            mentionRow(entry)
                            Divider().padding(.leading, PipiSpacing.medium)
                        }
                    }
                }
                .frame(maxHeight: 240)
            }
        }
    }

    private func slashRow(_ command: SlashCommandDescriptor) -> some View {
        Button {
            onSelectCommand(command)
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: PipiSpacing.small) {
                    Text("/\(command.name)")
                        .font(.system(.subheadline, design: .monospaced).weight(.semibold))
                        .foregroundStyle(PipiColor.textPrimary)
                        .lineLimit(1)
                    Text(sourceLabel(command.source))
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(PipiColor.textSecondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(PipiColor.bgSurface, in: Capsule())
                    Spacer()
                }
                if !command.description.isEmpty {
                    Text(command.description)
                        .font(PipiTypography.caption)
                        .foregroundStyle(PipiColor.textSecondary)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, PipiSpacing.medium)
            .padding(.vertical, 9)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func mentionRow(_ entry: WorkspaceFileEntry) -> some View {
        let components = splitRelativePath(entry.path)
        return Button {
            onSelectFile(entry)
        } label: {
            HStack(spacing: PipiSpacing.small) {
                Image(systemName: entry.isDir ? "folder" : "doc.text")
                    .font(.subheadline)
                    .foregroundStyle(PipiColor.textSecondary)
                    .frame(width: 20)
                VStack(alignment: .leading, spacing: 1) {
                    Text(components.fileName)
                        .font(PipiTypography.secondary.weight(.medium))
                        .foregroundStyle(PipiColor.textPrimary)
                        .lineLimit(1)
                    if !components.directory.isEmpty {
                        Text(components.directory)
                            .font(PipiTypography.caption)
                            .foregroundStyle(PipiColor.textSecondary)
                            .lineLimit(1)
                            .truncationMode(.head)
                    }
                }
                Spacer()
            }
            .padding(.horizontal, PipiSpacing.medium)
            .padding(.vertical, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func emptyRow(text: String) -> some View {
        Text(text)
            .font(PipiTypography.caption)
            .foregroundStyle(PipiColor.textSecondary)
            .frame(maxWidth: .infinity, alignment: .center)
            .padding(.vertical, PipiSpacing.large)
    }

    private func errorRow(text: String) -> some View {
        HStack(spacing: PipiSpacing.small) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundStyle(PipiColor.semanticDanger)
            Text(text)
                .font(PipiTypography.caption)
                .foregroundStyle(PipiColor.textSecondary)
                .lineLimit(2)
            Spacer()
            Button("重试", action: onRetry)
                .font(PipiTypography.caption.weight(.semibold))
                .buttonStyle(.bordered)
                .controlSize(.mini)
        }
        .padding(.horizontal, PipiSpacing.medium)
        .padding(.vertical, PipiSpacing.medium)
    }

    private func sourceLabel(_ raw: String) -> String {
        switch raw.lowercased() {
        case "builtin": return "内置"
        case "extension": return "扩展"
        case "prompt": return "模板"
        case "skill": return "技能"
        default: return "命令"
        }
    }

    private func splitRelativePath(_ path: String) -> (fileName: String, directory: String) {
        if let lastSlash = path.lastIndex(of: "/") {
            return (String(path[path.index(after: lastSlash)...]), String(path[..<lastSlash]))
        }
        return (path, "")
    }
}
