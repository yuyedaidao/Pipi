import PipiRuntime
import UIKit

/// 工具名称到语义 SF Symbol 的轻量映射。
enum ToolSemanticIcon {
    static func symbolName(for rawName: String) -> String {
        let lower = rawName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower.contains("bash") || lower.contains("shell") || lower.contains("exec") || lower.contains("term") {
            return "terminal"
        }
        if lower.contains("read") || lower.contains("view") || lower.contains("cat") || lower.contains("file") {
            return "doc.text"
        }
        if lower.contains("edit") || lower.contains("write") || lower.contains("patch") || lower.contains("replace") {
            return "pencil.line"
        }
        if lower.contains("grep") || lower.contains("search") || lower.contains("glob") || lower.contains("find") {
            return "magnifyingglass"
        }
        if lower.contains("web") || lower.contains("fetch") || lower.contains("http") || lower.contains("url") {
            return "globe"
        }
        return "wrench.and.screwdriver"
    }

    static func formatDuration(_ durationMs: Int) -> String {
        if durationMs >= 1000 {
            let seconds = Double(durationMs) / 1000.0
            return String(format: "%.1fs", seconds)
        }
        return "\(durationMs)ms"
    }
}

/// 可复用的纯 UIKit 单步工具行视图（供单卡与多步聚合卡共用，展开态采用纯 TextKit 2 `UITextView`）。
@MainActor
final class ChatToolStepView: UIView {
    struct Configuration {
        let messageId: String
        let tool: ChatToolCall
        let isExpanded: Bool
        let showFullOutput: Bool
        let wrapCodeLines: Bool
        let hapticsEnabled: Bool
        let resolveMeta: (String) -> ChatTranscriptAssistantMeta?
        let onToggle: () -> Void
        let onShowFullOutput: () -> Void
        let onSelectMessageText: (String) -> Void
    }

    enum Metrics {
        static let maxInlineDisplayChars = 8_000
        static let headerHorizontalPadding: CGFloat = PipiSpacing.medium
        static let headerVerticalPadding: CGFloat = PipiSpacing.small + 2
        static let headerSpacing: CGFloat = PipiSpacing.small
        static let statusWidth: CGFloat = 14
        static let dividerThickness: CGFloat = 0.5
        static let outputPadding: CGFloat = PipiSpacing.medium
        static let unwrappedMaxWidth: CGFloat = 100_000
    }

    let headerControl = UIControl()
    let spinner = UIActivityIndicatorView(style: .medium)
    let statusImageView = UIImageView()
    let failedDotView = UIView()
    let toolIconView = UIImageView()
    let nameLabel = UILabel()
    let summaryLabel = UILabel()
    let durationLabel = UILabel()
    let chevronView = UIImageView()

    let dividerView = UIView()
    let outputContainer = UIView()
    let outputTitleLabel = UILabel()
    let showFullButton = UIButton(type: .system)
    let copyButton = UIButton(type: .system)
    let scrollView = UIScrollView()
    let outputTextView = UITextView()

    private var currentMessageId: String?
    private var currentToolId: String?
    private var currentRawOutput: String = ""
    private var currentDisplayedText: String?
    private var currentIsExpanded = false
    private var currentShowFullOutput = false
    var currentWrapCodeLines = false
    private var currentHapticsEnabled = true
    private var appliedContentSizeCategory: UIContentSizeCategory?
    private var resolveMeta: ((String) -> ChatTranscriptAssistantMeta?)?
    private var onToggle: (() -> Void)?
    private var onShowFullOutput: (() -> Void)?
    private var onSelectMessageText: ((String) -> Void)?

    private var copyResetTask: Task<Void, Never>?
    var didCopy = false
    private let feedbackGenerator = UISelectionFeedbackGenerator()

    override init(frame: CGRect) {
        super.init(frame: frame)
        setupHeader()
        setupOutputSection()
        refreshTypography()
        applyCopyButtonStyle()

        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (self: Self, _) in
            self.refreshTypography()
            self.applyCopyButtonStyle()
            if self.currentIsExpanded, let displayed = self.currentDisplayedText {
                self.appliedContentSizeCategory = self.traitCollection.preferredContentSizeCategory
                self.outputTextView.attributedText = ChatProseAttributedBuilder.buildToolOutputText(
                    displayed,
                    traitCollection: self.traitCollection
                )
            }
            self.setNeedsLayout()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func resetForReuse() {
        copyResetTask?.cancel()
        copyResetTask = nil
        didCopy = false
        if outputTextView.isFirstResponder {
            outputTextView.resignFirstResponder()
        }
        outputTextView.selectedRange = NSRange(location: 0, length: 0)
        outputTextView.attributedText = nil
        scrollView.setContentOffset(.zero, animated: false)
        spinner.stopAnimating()
        currentMessageId = nil
        currentToolId = nil
        currentRawOutput = ""
        currentDisplayedText = nil
        currentIsExpanded = false
        currentShowFullOutput = false
        appliedContentSizeCategory = nil
        resolveMeta = nil
        onToggle = nil
        onShowFullOutput = nil
        onSelectMessageText = nil
        applyCopyButtonStyle()
    }

    func configure(_ configuration: Configuration) {
        let toolChanged = currentToolId != configuration.tool.id
        currentMessageId = configuration.messageId
        currentToolId = configuration.tool.id
        currentHapticsEnabled = configuration.hapticsEnabled
        resolveMeta = configuration.resolveMeta
        onToggle = configuration.onToggle
        onShowFullOutput = configuration.onShowFullOutput
        onSelectMessageText = configuration.onSelectMessageText

        if toolChanged && didCopy {
            copyResetTask?.cancel()
            copyResetTask = nil
            didCopy = false
            applyCopyButtonStyle()
        }

        let tool = configuration.tool
        updateStatusIcon(for: tool.status)

        let iconTint: UIColor = tool.status == .failed ? .systemRed : .secondaryLabel
        toolIconView.tintColor = iconTint
        let iconFont = UIFont.preferredFont(forTextStyle: .caption1, compatibleWith: traitCollection)
        toolIconView.image = UIImage(
            systemName: ToolSemanticIcon.symbolName(for: tool.name),
            withConfiguration: UIImage.SymbolConfiguration(font: iconFont, scale: .small)
        )
        nameLabel.text = tool.name
        summaryLabel.text = tool.status == .failed ? "失败 · \(tool.summary)" : tool.summary
        summaryLabel.textColor = iconTint

        if let durationMs = tool.durationMs {
            durationLabel.isHidden = false
            durationLabel.text = ToolSemanticIcon.formatDuration(durationMs)
        } else {
            durationLabel.isHidden = true
            durationLabel.text = nil
        }

        let sizeCategory = traitCollection.preferredContentSizeCategory
        currentIsExpanded = configuration.isExpanded
        currentShowFullOutput = configuration.showFullOutput
        currentWrapCodeLines = configuration.wrapCodeLines
        updateChevron(isExpanded: configuration.isExpanded)

        dividerView.isHidden = !configuration.isExpanded
        outputContainer.isHidden = !configuration.isExpanded

        if configuration.isExpanded {
            let rawOutput = tool.displayOutput
            currentRawOutput = rawOutput
            let isTruncated = rawOutput.count > Metrics.maxInlineDisplayChars && !configuration.showFullOutput
            let displayed = formattedDisplayedOutput(rawOutput: rawOutput, isTruncated: isTruncated)

            outputTitleLabel.isHidden = rawOutput.isEmpty
            copyButton.isHidden = rawOutput.isEmpty
            showFullButton.isHidden = !isTruncated

            if currentDisplayedText != displayed || appliedContentSizeCategory != sizeCategory {
                currentDisplayedText = displayed
                appliedContentSizeCategory = sizeCategory
                applyOutputText(displayed)
            }
        } else {
            currentRawOutput = ""
            currentDisplayedText = nil
            appliedContentSizeCategory = sizeCategory
            if outputTextView.isFirstResponder {
                outputTextView.resignFirstResponder()
            }
            outputTextView.selectedRange = NSRange(location: 0, length: 0)
            if outputTextView.attributedText?.length ?? 0 > 0 {
                outputTextView.attributedText = nil
            }
        }
        setNeedsLayout()
    }

    func heightThatFits(width: CGFloat) -> CGFloat {
        let headerH = measureHeaderHeight()
        guard currentIsExpanded else { return headerH }
        let toolbarH = currentRawOutput.isEmpty ? 0 : measureToolbarHeight()
        let bodyMetrics = measureBodyMetrics(for: width)
        return headerH + Metrics.dividerThickness + toolbarH + bodyMetrics.height
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let width = bounds.width
        guard width > 1 else { return }

        let headerH = measureHeaderHeight()
        headerControl.frame = CGRect(x: 0, y: 0, width: width, height: headerH)
        layoutHeaderSubviews(width: width, height: headerH)

        guard currentIsExpanded else { return }
        dividerView.frame = CGRect(x: 0, y: headerH, width: width, height: Metrics.dividerThickness)
        let containerTop = headerH + Metrics.dividerThickness
        let toolbarH = currentRawOutput.isEmpty ? 0 : measureToolbarHeight()
        let bodyMetrics = measureBodyMetrics(for: width)
        outputContainer.frame = CGRect(x: 0, y: containerTop, width: width, height: toolbarH + bodyMetrics.height)

        if !currentRawOutput.isEmpty {
            let copySize = copyButton.sizeThatFits(CGSize(width: 120, height: toolbarH))
            let copyW = ceil(copySize.width)
            let copyH = ceil(copySize.height)
            let centerY = PipiSpacing.small + (toolbarH - PipiSpacing.small) / 2
            copyButton.frame = CGRect(x: width - Metrics.outputPadding - copyW, y: centerY - copyH / 2, width: copyW, height: copyH)
            if !showFullButton.isHidden {
                let fullSize = showFullButton.sizeThatFits(CGSize(width: 120, height: toolbarH))
                let fullW = ceil(fullSize.width)
                let fullH = ceil(fullSize.height)
                showFullButton.frame = CGRect(x: copyButton.frame.minX - 12 - fullW, y: centerY - fullH / 2, width: fullW, height: fullH)
            }
            let titleSize = outputTitleLabel.sizeThatFits(CGSize(width: 80, height: toolbarH))
            outputTitleLabel.frame = CGRect(x: Metrics.outputPadding, y: centerY - ceil(titleSize.height) / 2, width: ceil(titleSize.width), height: ceil(titleSize.height))
        }

        scrollView.frame = CGRect(x: 0, y: toolbarH, width: width, height: bodyMetrics.height)
        scrollView.isScrollEnabled = !currentWrapCodeLines && bodyMetrics.contentWidth > width + 0.5
        scrollView.contentSize = CGSize(width: bodyMetrics.contentWidth, height: bodyMetrics.height)
        outputTextView.frame = CGRect(
            x: Metrics.outputPadding,
            y: Metrics.outputPadding,
            width: max(1, bodyMetrics.contentWidth - Metrics.outputPadding * 2),
            height: max(1, bodyMetrics.height - Metrics.outputPadding * 2)
        )
    }

    @objc func handleHeaderTapped() { onToggle?() }
    @objc func handleShowFullTapped() { onShowFullOutput?() }

    @objc func handleCopyTapped() {
        guard !currentRawOutput.isEmpty else { return }
        UIPasteboard.general.string = currentRawOutput
        didCopy = true
        applyCopyButtonStyle()
        if currentHapticsEnabled {
            feedbackGenerator.selectionChanged()
        }
        copyResetTask?.cancel()
        copyResetTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(1.5)) } catch { return }
            guard let self else { return }
            self.didCopy = false
            self.applyCopyButtonStyle()
        }
    }
}

extension ChatToolStepView: UITextViewDelegate {
    func textView(_ textView: UITextView, editMenuForTextIn range: NSRange, suggestedActions: [UIMenuElement]) -> UIMenu? {
        ChatTranscriptBaseCell.makeAssistantEditMenu(
            suggestedActions: suggestedActions,
            messageId: currentMessageId,
            resolveMeta: resolveMeta,
            onSelectMessageText: onSelectMessageText
        )
    }
}
