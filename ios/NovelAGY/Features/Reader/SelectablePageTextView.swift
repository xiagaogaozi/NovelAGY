import SwiftUI
import UIKit

struct TextSelectionPayload {
    let selectedText: String
    let globalOffset: Int
    let contextBefore: String
    let contextAfter: String
}

final class NovelPageViewController: UIViewController, UITextViewDelegate {
    let pageIndex: Int
    private let slice: PageSlice
    private let fullChapterText: String
    private let palette: AntigravityPalette
    private let chapterTitle: String
    private let totalPages: Int
    private let horizontalPadding: CGFloat

    var onManualEdit: ((TextSelectionPayload) -> Void)?
    var onSendToAGY: ((TextSelectionPayload) -> Void)?
    var onTapZone: ((TapZone) -> Void)?

    enum TapZone {
        case left
        case center
        case right
    }

    private let headerLabel = UILabel()
    private let footerLabel = UILabel()
    private let textView = UITextView()

    init(
        pageIndex: Int,
        slice: PageSlice,
        fullChapterText: String,
        chapterTitle: String,
        totalPages: Int,
        horizontalPadding: CGFloat,
        palette: AntigravityPalette
    ) {
        self.pageIndex = pageIndex
        self.slice = slice
        self.fullChapterText = fullChapterText
        self.chapterTitle = chapterTitle
        self.totalPages = totalPages
        self.horizontalPadding = horizontalPadding
        self.palette = palette
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = palette.uiBgCanvas

        headerLabel.text = chapterTitle
        headerLabel.font = .systemFont(ofSize: 12, weight: .regular)
        headerLabel.textColor = palette.uiTextSecondary
        headerLabel.translatesAutoresizingMaskIntoConstraints = false

        footerLabel.text = "\(pageIndex + 1) / \(max(totalPages, 1))"
        footerLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        footerLabel.textColor = palette.uiTextSecondary
        footerLabel.textAlignment = .right
        footerLabel.translatesAutoresizingMaskIntoConstraints = false

        // 强制使用当前最新主题文字色，彻底杜绝日夜切换瞬间黑底黑字/白底白字
        let styled = NSMutableAttributedString(attributedString: slice.attributedText)
        styled.addAttribute(.foregroundColor, value: palette.uiTextPrimary, range: NSRange(location: 0, length: styled.length))
        textView.attributedText = styled
        textView.backgroundColor = .clear
        textView.isEditable = false
        textView.isSelectable = true
        textView.isScrollEnabled = false
        textView.textContainerInset = .zero
        textView.textContainer.lineFragmentPadding = 0
        textView.delegate = self
        textView.translatesAutoresizingMaskIntoConstraints = false

        view.addSubview(headerLabel)
        view.addSubview(textView)
        view.addSubview(footerLabel)

        NSLayoutConstraint.activate([
            headerLabel.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 4),
            headerLabel.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: horizontalPadding),
            headerLabel.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -horizontalPadding),
            headerLabel.heightAnchor.constraint(equalToConstant: 18),

            footerLabel.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -4),
            footerLabel.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: horizontalPadding),
            footerLabel.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -horizontalPadding),
            footerLabel.heightAnchor.constraint(equalToConstant: 18),

            textView.topAnchor.constraint(equalTo: headerLabel.bottomAnchor, constant: 6),
            textView.bottomAnchor.constraint(equalTo: footerLabel.topAnchor, constant: -6),
            textView.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: horizontalPadding),
            textView.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -horizontalPadding),
        ])

        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
        tap.cancelsTouchesInView = false
        view.addGestureRecognizer(tap)
    }

    @objc private func handleTap(_ gesture: UITapGestureRecognizer) {
        if textView.selectedRange.length > 0 {
            return
        }
        let loc = gesture.location(in: view)
        let width = view.bounds.width
        if loc.x < width * 0.28 {
            onTapZone?(.left)
        } else if loc.x > width * 0.72 {
            onTapZone?(.right)
        } else {
            onTapZone?(.center)
        }
    }

    private func buildSelectionPayload(range: NSRange) -> TextSelectionPayload? {
        guard range.length > 0 else { return nil }
        let pageNS = slice.attributedText.string as NSString
        guard NSMaxRange(range) <= pageNS.length else { return nil }
        let selected = pageNS.substring(with: range)
        let globalOffset = slice.range.location + range.location

        let normalizedFull = fullChapterText.replacingOccurrences(of: "\r\n", with: "\n")
        let fullNS = normalizedFull as NSString
        let beforeStart = max(0, globalOffset - 120)
        let beforeLen = max(0, globalOffset - beforeStart)
        let afterStart = min(fullNS.length, globalOffset + range.length)
        let afterLen = min(120, fullNS.length - afterStart)

        let before = fullNS.substring(with: NSRange(location: beforeStart, length: beforeLen))
        let after = fullNS.substring(with: NSRange(location: afterStart, length: afterLen))
        return TextSelectionPayload(
            selectedText: selected,
            globalOffset: globalOffset,
            contextBefore: before,
            contextAfter: after
        )
    }

    func textView(_ textView: UITextView, editMenuForTextIn range: NSRange, suggestedActions: [UIMenuElement]) -> UIMenu? {
        guard let payload = buildSelectionPayload(range: range) else {
            return UIMenu(children: suggestedActions)
        }
        let manualAction = UIAction(title: "手动修改", image: UIImage(systemName: "pencil")) { [weak self] _ in
            self?.onManualEdit?(payload)
        }
        let agyAction = UIAction(title: "发给 AGY 重写", image: UIImage(systemName: "sparkles")) { [weak self] _ in
            self?.onSendToAGY?(payload)
        }
        return UIMenu(children: [manualAction, agyAction] + suggestedActions)
    }
}
