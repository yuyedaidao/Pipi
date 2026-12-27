import PipiProtocol
import SwiftUI

/// 新建会话 Sheet 中的远程目录浏览分段（支持从 `allowed_roots` 向下逐层浏览子目录）。
struct RemoteDirectoryBrowserSection: View {
    let availableRoots: [String]
    @Binding var selectedPath: String
    let browsingPath: String?
    let listing: FsListDirResponse?
    let isLoading: Bool
    let errorMessage: String?
    let isDisabled: Bool
    let onSelectRoot: (String) -> Void
    let onBrowsePath: (String) -> Void
    let onGoUp: () -> Void
    let onRetry: () -> Void

    var body: some View {
        Section {
            if availableRoots.isEmpty {
                emptyRootsView
            } else if let browsingPath {
                subdirBrowserRows(browsingPath: browsingPath)
            } else {
                rootListRows
            }
        } header: {
            Text(browsingPath == nil ? "白名单项目目录（allowed_roots）" : "远程浏览目录")
        } footer: {
            if browsingPath != nil, listing?.truncated == true {
                Text("当前目录超过 200 个子目录，仅显示前 200 项。")
            } else if browsingPath != nil {
                Text("当前选中：\(HomeFormatters.compactPath(selectedPath))")
                    .font(.caption2.monospaced())
            }
        }
    }

    private var emptyRootsView: some View {
        VStack(alignment: .leading, spacing: PipiSpacing.small) {
            Text("尚未同步到可用的白名单目录")
                .font(PipiTypography.secondary.weight(.semibold))
                .foregroundStyle(PipiColor.textPrimary)
            Text("请检查宿主机 ~/.config/pipi/config.toml 中的 allowed_roots 配置，或等待主机握手完成。")
                .font(PipiTypography.caption)
                .foregroundStyle(PipiColor.textSecondary)
        }
        .padding(.vertical, PipiSpacing.xSmall)
    }

    private var rootListRows: some View {
        ForEach(availableRoots, id: \.self) { root in
            HStack(spacing: PipiSpacing.medium) {
                Button {
                    onSelectRoot(root)
                } label: {
                    HStack(spacing: PipiSpacing.small) {
                        Image(
                            systemName: selectedPath == root ? "checkmark.circle.fill" : "folder"
                        )
                        .foregroundStyle(selectedPath == root ? PipiColor.accent : PipiColor.textSecondary)

                        VStack(alignment: .leading, spacing: 2) {
                            Text(URL(fileURLWithPath: root).lastPathComponent)
                                .font(PipiTypography.secondary.weight(.semibold))
                                .foregroundStyle(PipiColor.textPrimary)
                            Text(HomeFormatters.compactPath(root))
                                .font(PipiTypography.codeBlock)
                                .foregroundStyle(PipiColor.textSecondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(isDisabled)

                Button {
                    onBrowsePath(root)
                } label: {
                    HStack(spacing: 2) {
                        Text("浏览")
                            .font(PipiTypography.caption.weight(.medium))
                        Image(systemName: "chevron.right")
                            .font(.caption2.weight(.semibold))
                    }
                    .foregroundStyle(PipiColor.accent)
                    .padding(.vertical, 4)
                    .padding(.horizontal, 6)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(isDisabled)
                .accessibilityLabel("浏览 \(URL(fileURLWithPath: root).lastPathComponent) 子目录")
            }
        }
    }

    @ViewBuilder
    private func subdirBrowserRows(browsingPath: String) -> some View {
        // 当前目录与返回上级控制条
        HStack(spacing: PipiSpacing.small) {
            Button(action: onGoUp) {
                HStack(spacing: 4) {
                    Image(systemName: "chevron.left")
                        .font(.caption.weight(.semibold))
                    Text(listing?.canGoUp == true ? "返回上级" : "返回根目录")
                        .font(PipiTypography.caption.weight(.semibold))
                }
                .foregroundStyle(PipiColor.accent)
            }
            .buttonStyle(.plain)
            .disabled(isDisabled)

            Spacer()

            Text(URL(fileURLWithPath: browsingPath).lastPathComponent)
                .font(PipiTypography.caption.weight(.semibold))
                .foregroundStyle(PipiColor.textPrimary)
                .lineLimit(1)
        }

        if isLoading {
            HStack(spacing: PipiSpacing.small) {
                ProgressView()
                Text("正在读取宿主机目录…")
                    .font(PipiTypography.caption)
                    .foregroundStyle(PipiColor.textSecondary)
            }
            .padding(.vertical, PipiSpacing.xSmall)
        } else if let errorMessage {
            VStack(alignment: .leading, spacing: PipiSpacing.small) {
                Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                    .font(PipiTypography.caption)
                    .foregroundStyle(PipiColor.semanticDanger)
                Button("重试", action: onRetry)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
            .padding(.vertical, PipiSpacing.xSmall)
        } else if let entries = listing?.entries, entries.isEmpty {
            Text("此目录下无子文件夹，可直接在此目录创建会话。")
                .font(PipiTypography.caption)
                .foregroundStyle(PipiColor.textSecondary)
                .padding(.vertical, PipiSpacing.xSmall)
        } else if let entries = listing?.entries {
            ForEach(entries) { entry in
                Button {
                    onBrowsePath(entry.path)
                } label: {
                    HStack(spacing: PipiSpacing.small) {
                        Image(systemName: selectedPath == entry.path ? "checkmark.circle.fill" : "folder")
                            .foregroundStyle(
                                selectedPath == entry.path ? PipiColor.accent : PipiColor.textSecondary
                            )

                        Text(entry.name)
                            .font(PipiTypography.secondary.weight(.medium))
                            .foregroundStyle(PipiColor.textPrimary)
                            .lineLimit(1)

                        if entry.isGitRepo {
                            Text("Git")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(PipiColor.semanticSuccess)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1)
                                .background(
                                    PipiColor.semanticSuccess.opacity(0.14),
                                    in: .rect(cornerRadius: 6, style: .continuous)
                                )
                        }

                        Spacer()

                        Image(systemName: "chevron.right")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(PipiColor.textSecondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(isDisabled)
            }
        }
    }
}
