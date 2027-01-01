import PipiRuntime
import UIKit

extension ChatChromeCollectionViewCell {
    func layoutHistoryHeader(
        width: CGFloat,
        topOffset: CGFloat,
        hasMore: Bool,
        isLoading: Bool,
        error: String?
    ) {
        if isLoading {
            let labelSize = primaryLabel.sizeThatFits(CGSize(width: max(1, width - 32), height: 40))
            let totalW = 18 + PipiSpacing.small + labelSize.width
            let startX = max(0, (width - totalW) / 2)
            let rowH = max(20, ceil(labelSize.height))
            spinner.center = CGPoint(x: startX + 9, y: topOffset + PipiSpacing.xSmall + rowH / 2)
            primaryLabel.frame = CGRect(
                x: startX + 18 + PipiSpacing.small,
                y: topOffset + PipiSpacing.xSmall,
                width: ceil(labelSize.width),
                height: rowH
            )
        } else if error != nil {
            let btnSize = actionButton.sizeThatFits(CGSize(width: 96, height: 32))
            let btnW = ceil(btnSize.width)
            let btnH = ceil(btnSize.height)
            let textW = max(1, width - PipiSpacing.medium * 2 - 16 - PipiSpacing.small * 2 - btnW - 4)
            let labelH = ceil(primaryLabel.sizeThatFits(CGSize(width: textW, height: 60)).height)
            let cardH = max(36, max(labelH, btnH) + PipiSpacing.small * 2)
            cardView.frame = CGRect(x: 0, y: topOffset, width: width, height: cardH)
            iconImageView.frame = CGRect(x: PipiSpacing.medium, y: topOffset + (cardH - 16) / 2, width: 16, height: 16)
            primaryLabel.frame = CGRect(
                x: iconImageView.frame.maxX + PipiSpacing.small,
                y: topOffset + (cardH - labelH) / 2,
                width: textW,
                height: labelH
            )
            actionButton.frame = CGRect(
                x: width - PipiSpacing.medium - btnW,
                y: topOffset + (cardH - btnH) / 2,
                width: btnW,
                height: btnH
            )
        } else if hasMore {
            let btnSize = actionButton.sizeThatFits(CGSize(width: width, height: 48))
            let btnW = ceil(btnSize.width)
            let btnH = ceil(btnSize.height)
            actionButton.frame = CGRect(x: (width - btnW) / 2, y: topOffset + PipiSpacing.xSmall, width: btnW, height: btnH)
        }
    }

    func layoutNotice(width: CGFloat, topOffset: CGFloat) {
        let textW = max(1, width - PipiSpacing.medium * 2 - 16 - PipiSpacing.small)
        let labelH = ceil(primaryLabel.sizeThatFits(CGSize(width: textW, height: .greatestFiniteMagnitude)).height)
        let cardH = max(32, labelH + PipiSpacing.small * 2)
        cardView.frame = CGRect(x: 0, y: topOffset, width: width, height: cardH)
        iconImageView.frame = CGRect(x: PipiSpacing.medium, y: topOffset + (cardH - 16) / 2, width: 16, height: 16)
        primaryLabel.frame = CGRect(
            x: iconImageView.frame.maxX + PipiSpacing.small,
            y: topOffset + (cardH - labelH) / 2,
            width: textW,
            height: labelH
        )
    }

    func layoutEmptyPlaceholder(width: CGFloat, topOffset: CGFloat, isInitialSyncing: Bool) {
        let padY = PipiSpacing.xLarge * 3
        if isInitialSyncing {
            let labelH = ceil(primaryLabel.sizeThatFits(CGSize(width: width, height: 40)).height)
            spinner.center = CGPoint(x: width / 2, y: topOffset + padY + 11)
            primaryLabel.frame = CGRect(x: 0, y: topOffset + padY + 22 + PipiSpacing.medium, width: width, height: labelH)
        } else {
            let titleH = ceil(primaryLabel.sizeThatFits(CGSize(width: width, height: 40)).height)
            let subH = ceil(secondaryLabel.sizeThatFits(CGSize(width: width, height: 40)).height)
            iconImageView.frame = CGRect(x: (width - 44) / 2, y: topOffset + padY, width: 44, height: 40)
            primaryLabel.frame = CGRect(
                x: 0,
                y: iconImageView.frame.maxY + PipiSpacing.small + PipiSpacing.xSmall,
                width: width,
                height: titleH
            )
            secondaryLabel.frame = CGRect(x: 0, y: primaryLabel.frame.maxY + PipiSpacing.small, width: width, height: subH)
        }
    }

    func layoutSystemError(width: CGFloat, topOffset: CGFloat) {
        let textX = PipiSpacing.medium + 18 + PipiSpacing.small
        let textW = max(1, width - textX - PipiSpacing.medium)
        let textH = max(18, ceil(errorTextView.sizeThatFits(CGSize(width: textW, height: .greatestFiniteMagnitude)).height))
        let cardH = textH + PipiSpacing.medium * 2
        cardView.frame = CGRect(x: 0, y: topOffset, width: width, height: cardH)
        iconImageView.frame = CGRect(x: PipiSpacing.medium, y: topOffset + PipiSpacing.medium + 1, width: 18, height: 18)
        errorTextView.frame = CGRect(x: textX, y: topOffset + PipiSpacing.medium, width: textW, height: textH)
    }

    func layoutStreamingFooter(width: CGFloat, topOffset: CGFloat) {
        let footerTop = topOffset + PipiSpacing.xSmall
        let labelH = max(18, ceil(primaryLabel.sizeThatFits(CGSize(width: max(1, width - 26), height: 40)).height))
        spinner.center = CGPoint(x: 9, y: footerTop + labelH / 2)
        primaryLabel.frame = CGRect(x: 18 + PipiSpacing.small, y: footerTop, width: max(1, width - 26), height: labelH)
    }

    func measureContentHeight(for width: CGFloat) -> CGFloat {
        switch currentMode {
        case let .historyHeader(hasMore, isLoading, error):
            if isLoading {
                let labelH = ceil(primaryLabel.sizeThatFits(CGSize(width: max(1, width - 32), height: 40)).height)
                return max(20, labelH) + PipiSpacing.xSmall * 2
            } else if error != nil {
                let btnSize = actionButton.sizeThatFits(CGSize(width: 96, height: 32))
                let textW = max(1, width - PipiSpacing.medium * 2 - 16 - PipiSpacing.small * 2 - ceil(btnSize.width) - 4)
                let labelH = ceil(primaryLabel.sizeThatFits(CGSize(width: textW, height: 60)).height)
                return max(36, max(labelH, ceil(btnSize.height)) + PipiSpacing.small * 2)
            } else if hasMore {
                return ceil(actionButton.sizeThatFits(CGSize(width: width, height: 48)).height) + PipiSpacing.xSmall * 2
            }
            return 1
        case .notice:
            let textW = max(1, width - PipiSpacing.medium * 2 - 16 - PipiSpacing.small)
            let labelH = ceil(primaryLabel.sizeThatFits(CGSize(width: textW, height: .greatestFiniteMagnitude)).height)
            return max(32, labelH + PipiSpacing.small * 2)
        case let .emptyPlaceholder(isInitialSyncing):
            let padY = PipiSpacing.xLarge * 6
            if isInitialSyncing {
                let labelH = ceil(primaryLabel.sizeThatFits(CGSize(width: width, height: 40)).height)
                return padY + 22 + PipiSpacing.medium + labelH
            }
            let titleH = ceil(primaryLabel.sizeThatFits(CGSize(width: width, height: 40)).height)
            let subH = ceil(secondaryLabel.sizeThatFits(CGSize(width: width, height: 40)).height)
            return padY + 40 + PipiSpacing.small * 2 + PipiSpacing.xSmall + titleH + subH
        case .systemError:
            let textW = max(1, width - PipiSpacing.medium * 2 - 18 - PipiSpacing.small)
            let textH = max(18, ceil(errorTextView.sizeThatFits(CGSize(width: textW, height: .greatestFiniteMagnitude)).height))
            return textH + PipiSpacing.medium * 2
        case .streamingFooter:
            let labelH = max(18, ceil(primaryLabel.sizeThatFits(CGSize(width: max(1, width - 26), height: 40)).height))
            return PipiSpacing.xSmall + labelH
        case .hidden:
            return 1
        }
    }
}
