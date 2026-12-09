import SwiftUI
import UIKit

struct TextSelectionPayload {
    let selectedText: String
    let globalOffset: Int
    let contextBefore: String
    let contextAfter: String
}

final class NovelPageViewController: UIViewController, UITextViewDelegate, UIGestureRecognizerDelegate {
    let chapterId: String
    let pageIndex: Int
    private let slice: PageSlice
    private let fullChapterText: String
    private let palette: AntigravityPalette
    private let chapterTitle: String
    private let totalPages: Int
    private let horizontalPadding: CGFloat
    private let isBookmarked: Bool
    private let highlightGlobalRange: NSRange?

    var onManualEdit: ((TextSelectionPayload) -> Void)?
    var onSendToAGY: ((TextSelectionPayload) -> Void)?
    var onTapZone: ((TapZone) -> Void)?
    var onSwipeDownBookmark: (() -> Void)?

    enum TapZone {
        case left
        case center
        case right
    }

    private let headerLabel = UILabel()
    private let bookmarkIcon = UIImageView()
    private let footerLabel = UILabel()
    private let textView = UITextView()
    private var tapGesture: UITapGestureRecognizer?
    private var swipeDownGesture: UISwipeGestureRecognizer?

    init(
        chapterId: String,
        pageIndex: Int,
        slice: PageSlice,
        fullChapterText: String,
        chapterTitle: String,
        totalPages: Int,
        horizontalPadding: CGFloat,
        palette: AntigravityPalette,
        isBookmarked: Bool = false,
        highlightGlobalRange: NSRange? = nil
    ) {
        self.chapterId = chapterId
        self.pageIndex = pageIndex
        self.slice = slice
        self.fullChapterText = fullChapterText
        self.chapterTitle = chapterTitle
        self.totalPages = totalPages
        self.horizontalPadding = horizontalPadding
        self.palette = palette
        self.isBookmarked = isBookmarked
        self.highlightGlobalRange = highlightGlobalRange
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

        bookmarkIcon.image = UIImage(systemName: "bookmark.fill")
        bookmarkIcon.tintColor = UIColor(hex: 0xE57373)
        bookmarkIcon.contentMode = .scaleAspectFit
        bookmarkIcon.isHidden = !isBookmarked
        bookmarkIcon.translatesAutoresizingMaskIntoConstraints = false

        footerLabel.text = "\(pageIndex + 1) / \(max(totalPages, 1))"
        footerLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        footerLabel.textColor = palette.uiTextSecondary
        footerLabel.textAlignment = .right
        footerLabel.translatesAutoresizingMaskIntoConstraints = false

        // 强制同步最新文字前景色，避免日夜切换时颜色延迟；若本页含搜索命中项则高亮标注
        let styled = NSMutableAttributedString(attributedString: slice.attributedText)
        styled.addAttribute(.foregroundColor, value: palette.uiTextPrimary, range: NSRange(location: 0, length: styled.length))
        if let hi = highlightGlobalRange {
            let intersection = NSIntersectionRange(slice.range, hi)
            if intersection.length > 0 {
                let localRange = NSRange(location: intersection.location - slice.range.location, length: intersection.length)
                if NSMaxRange(localRange) <= styled.length {
                    styled.addAttribute(.backgroundColor, value: UIColor(hex: 0x8AB4F8, alpha: 0.35), range: localRange)
                }
            }
        }
        textView.attributedText = styled
        textView.backgroundColor = .clear
        textView.isEditable = false
        textView.isSelectable = true
        textView.isScrollEnabled = false
        textView.panGestureRecognizer.isEnabled = false
        textView.delaysContentTouches = false
        textView.textContainerInset = .zero
        textView.textContainer.lineFragmentPadding = 0
        textView.delegate = self
        textView.translatesAutoresizingMaskIntoConstraints = false

        // 禁用 UITextView 内部双击/多击选词手势，彻底防止快速连点翻页被误判为双击选词（划词改稿继续使用长按）
        if let tvGestures = textView.gestureRecognizers {
            for g in tvGestures {
                if let lp = g as? UILongPressGestureRecognizer {
                    lp.minimumPressDuration = max(lp.minimumPressDuration, 0.38)
                } else if let tapG = g as? UITapGestureRecognizer {
                    if tapG.numberOfTapsRequired >= 2 {
                        tapG.isEnabled = false
                    } else {
                        tapG.cancelsTouchesInView = false
                    }
                }
            }
        }

        view.addSubview(headerLabel)
        view.addSubview(bookmarkIcon)
        view.addSubview(textView)
        view.addSubview(footerLabel)

        NSLayoutConstraint.activate([
            headerLabel.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 4),
            headerLabel.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: horizontalPadding),
            headerLabel.trailingAnchor.constraint(equalTo: bookmarkIcon.leadingAnchor, constant: -8),
            headerLabel.heightAnchor.constraint(equalToConstant: 18),

            bookmarkIcon.centerYAnchor.constraint(equalTo: headerLabel.centerYAnchor),
            bookmarkIcon.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -horizontalPadding),
            bookmarkIcon.widthAnchor.constraint(equalToConstant: 16),
            bookmarkIcon.heightAnchor.constraint(equalToConstant: 16),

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
        tap.numberOfTapsRequired = 1
        tap.cancelsTouchesInView = false
        tap.delegate = self
        view.addGestureRecognizer(tap)
        self.tapGesture = tap

        // 垂直向下滑手势触发添加/取消当前页书签，不干扰左右翻页
        let swipeDown = UISwipeGestureRecognizer(target: self, action: #selector(handleSwipeDown(_:)))
        swipeDown.direction = .down
        swipeDown.cancelsTouchesInView = false
        swipeDown.delegate = self
        view.addGestureRecognizer(swipeDown)
        self.swipeDownGesture = swipeDown
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer === tapGesture {
            // 与 UITextView 内部单击共存以确保点中间 100% 灵敏，但滑动/长按开始时让位不误触点击
            if otherGestureRecognizer is UIPanGestureRecognizer || otherGestureRecognizer is UILongPressGestureRecognizer {
                return false
            }
            return true
        }
        if gestureRecognizer === swipeDownGesture {
            return !(otherGestureRecognizer is UITapGestureRecognizer)
        }
        return false
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRequireFailureOf otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer === tapGesture {
            // 仅在真正拖动手势识别失败时才触发点击，防止轻滑翻页被误判为点击
            if otherGestureRecognizer is UIPanGestureRecognizer {
                return true
            }
        }
        return false
    }

    @objc private func handleSwipeDown(_ gesture: UISwipeGestureRecognizer) {
        if textView.selectedRange.length > 0 { return }
        onSwipeDownBookmark?()
    }

    @objc private func handleTap(_ gesture: UITapGestureRecognizer) {
        if textView.selectedRange.length > 0 {
            textView.selectedRange = NSRange(location: 0, length: 0)
            return
        }
        let loc = gesture.location(in: view)
        let width = view.bounds.width
        // 放宽中间呼出区为 25%~75%，左右点击翻页各占 25%，手感更灵敏
        if loc.x < width * 0.25 {
            onTapZone?(.left)
        } else if loc.x > width * 0.75 {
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
