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
    private let topSafeInset: CGFloat
    private let bottomSafeInset: CGFloat
    private let isBookmarked: Bool
    private let highlightGlobalRange: NSRange?
    private let ttsHighlightGlobalRange: NSRange?
    private let isTTSActive: Bool
    private var crossPageSelectionGlobalRange: NSRange?

    var onManualEdit: ((TextSelectionPayload) -> Void)?
    var onDeleteSelection: ((TextSelectionPayload) -> Void)?
    var onSendToAGY: ((TextSelectionPayload) -> Void)?
    var onStartTTSFromOffset: ((Int) -> Void)?
    var onTapParagraphOffset: ((Int) -> Void)?
    var onTapZone: ((TapZone) -> Void)?
    var onSwipeDownBookmark: (() -> Void)?
    var onCrossPageSelectionUpdate: ((NSRange?) -> Void)?
    var onRequestCrossPageTurn: ((Int, NSRange) -> Void)?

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
    private var edgeLongPressGesture: UILongPressGestureRecognizer?
    private var edgeTurnTimer: Timer?
    private var isApplyingProgrammaticSelection = false
    private var lastEdgeTurnFireTime: TimeInterval = 0

    init(
        chapterId: String,
        pageIndex: Int,
        slice: PageSlice,
        fullChapterText: String,
        chapterTitle: String,
        totalPages: Int,
        horizontalPadding: CGFloat,
        topSafeInset: CGFloat = 12,
        bottomSafeInset: CGFloat = 10,
        palette: AntigravityPalette,
        isBookmarked: Bool = false,
        highlightGlobalRange: NSRange? = nil,
        ttsHighlightGlobalRange: NSRange? = nil,
        isTTSActive: Bool = false,
        crossPageSelectionGlobalRange: NSRange? = nil
    ) {
        self.chapterId = chapterId
        self.pageIndex = pageIndex
        self.slice = slice
        self.fullChapterText = fullChapterText
        self.chapterTitle = chapterTitle
        self.totalPages = totalPages
        self.horizontalPadding = horizontalPadding
        self.topSafeInset = topSafeInset
        self.bottomSafeInset = bottomSafeInset
        self.palette = palette
        self.isBookmarked = isBookmarked
        self.highlightGlobalRange = highlightGlobalRange
        self.ttsHighlightGlobalRange = ttsHighlightGlobalRange
        self.isTTSActive = isTTSActive
        self.crossPageSelectionGlobalRange = crossPageSelectionGlobalRange
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        edgeTurnTimer?.invalidate()
    }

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

        let styled = NSMutableAttributedString(attributedString: slice.attributedText)
        styled.addAttribute(.foregroundColor, value: palette.uiTextPrimary, range: NSRange(location: 0, length: styled.length))

        // 搜索命中高亮（暖琥珀色）
        if let hi = highlightGlobalRange {
            applyHighlight(globalRange: hi, color: UIColor(hex: 0xF59E0B, alpha: 0.32), to: styled)
        }
        // 朗读当前句高亮（柔和科技蓝）
        if let ttsHi = ttsHighlightGlobalRange {
            applyHighlight(globalRange: ttsHi, color: UIColor(hex: 0x3B82F6, alpha: 0.24), to: styled)
        }
        // 跨页选区高亮底色（避免失焦时看不到选区）
        if let crossHi = crossPageSelectionGlobalRange {
            applyHighlight(globalRange: crossHi, color: UIColor(hex: 0x3B82F6, alpha: 0.18), to: styled)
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

        // 禁用 UITextView 内部双击/多击选词手势，彻底防止快速连点翻页被误判为双击选词（划词继续使用长按）
        if let tvGestures = textView.gestureRecognizers {
            for g in tvGestures {
                if let lp = g as? UILongPressGestureRecognizer {
                    lp.minimumPressDuration = max(lp.minimumPressDuration, 0.36)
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
            headerLabel.topAnchor.constraint(equalTo: view.topAnchor, constant: topSafeInset + 4),
            headerLabel.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: horizontalPadding),
            headerLabel.trailingAnchor.constraint(equalTo: bookmarkIcon.leadingAnchor, constant: -8),
            headerLabel.heightAnchor.constraint(equalToConstant: 18),

            bookmarkIcon.centerYAnchor.constraint(equalTo: headerLabel.centerYAnchor),
            bookmarkIcon.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -horizontalPadding),
            bookmarkIcon.widthAnchor.constraint(equalToConstant: 16),
            bookmarkIcon.heightAnchor.constraint(equalToConstant: 16),

            footerLabel.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -(bottomSafeInset + 4)),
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

        let swipeDown = UISwipeGestureRecognizer(target: self, action: #selector(handleSwipeDown(_:)))
        swipeDown.direction = .down
        swipeDown.cancelsTouchesInView = false
        swipeDown.delegate = self
        view.addGestureRecognizer(swipeDown)
        self.swipeDownGesture = swipeDown

        // 页尾最后一个字 / 页首第一个字长按触发跨页选择翻页
        let edgeLP = UILongPressGestureRecognizer(target: self, action: #selector(handleEdgeLongPress(_:)))
        edgeLP.minimumPressDuration = 0.42
        edgeLP.cancelsTouchesInView = false
        edgeLP.delegate = self
        view.addGestureRecognizer(edgeLP)
        self.edgeLongPressGesture = edgeLP
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        restoreCrossPageSelectionIfNeeded()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        edgeTurnTimer?.invalidate()
        edgeTurnTimer = nil
    }

    private func applyHighlight(globalRange: NSRange, color: UIColor, to styled: NSMutableAttributedString) {
        let intersection = NSIntersectionRange(slice.range, globalRange)
        guard intersection.length > 0 else { return }
        let localRange = NSRange(location: intersection.location - slice.range.location, length: intersection.length)
        if localRange.location >= 0 && NSMaxRange(localRange) <= styled.length {
            styled.addAttribute(.backgroundColor, value: color, range: localRange)
        }
    }

    private func restoreCrossPageSelectionIfNeeded() {
        guard let cross = crossPageSelectionGlobalRange else { return }
        let intersection = NSIntersectionRange(slice.range, cross)
        guard intersection.length > 0 else { return }
        let localRange = NSRange(location: intersection.location - slice.range.location, length: intersection.length)
        let pageLen = textView.attributedText?.length ?? 0
        guard localRange.location >= 0 && NSMaxRange(localRange) <= pageLen else { return }
        isApplyingProgrammaticSelection = true
        textView.selectedRange = localRange
        DispatchQueue.main.async { [weak self] in
            self?.isApplyingProgrammaticSelection = false
        }
    }

    // MARK: - UIGestureRecognizerDelegate

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer === tapGesture {
            if otherGestureRecognizer is UIPanGestureRecognizer || otherGestureRecognizer is UILongPressGestureRecognizer {
                return false
            }
            return true
        }
        if gestureRecognizer === swipeDownGesture {
            return !(otherGestureRecognizer is UITapGestureRecognizer)
        }
        if gestureRecognizer === edgeLongPressGesture {
            return true
        }
        return false
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRequireFailureOf otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer === tapGesture {
            if otherGestureRecognizer is UIPanGestureRecognizer {
                return true
            }
        }
        return false
    }

    // MARK: - 手势处理

    @objc private func handleSwipeDown(_ gesture: UISwipeGestureRecognizer) {
        if textView.selectedRange.length > 0 || crossPageSelectionGlobalRange != nil { return }
        onSwipeDownBookmark?()
    }

    @objc private func handleTap(_ gesture: UITapGestureRecognizer) {
        if textView.selectedRange.length > 0 || crossPageSelectionGlobalRange != nil {
            isApplyingProgrammaticSelection = true
            textView.selectedRange = NSRange(location: 0, length: 0)
            isApplyingProgrammaticSelection = false
            if crossPageSelectionGlobalRange != nil {
                crossPageSelectionGlobalRange = nil
                onCrossPageSelectionUpdate?(nil)
            }
            return
        }

        let locInView = gesture.location(in: view)

        // 朗读激活时：点击正文区域中的任意段落/文字，直接切换朗读位置
        if isTTSActive, textView.frame.contains(locInView), let charIdx = characterIndex(atViewPoint: locInView) {
            let globalOffset = slice.range.location + charIdx
            onTapParagraphOffset?(globalOffset)
            return
        }

        let width = view.bounds.width
        if locInView.x < width * 0.25 {
            onTapZone?(.left)
        } else if locInView.x > width * 0.75 {
            onTapZone?(.right)
        } else {
            onTapZone?(.center)
        }
    }

    @objc private func handleEdgeLongPress(_ gesture: UILongPressGestureRecognizer) {
        guard gesture.state == .began else { return }
        // 仅在已有文字选区或处于跨页选择态时，长按页尾最后一个字 / 页首第一个字触发跨页翻页
        let sel = textView.selectedRange
        guard sel.length > 0 || crossPageSelectionGlobalRange != nil else { return }

        let locInView = gesture.location(in: view)
        let pageLen = textView.attributedText?.length ?? 0
        guard pageLen > 0 else { return }

        let charIdx = characterIndex(atViewPoint: locInView) ?? nearestCharacterIndex(atViewPoint: locInView)
        guard let idx = charIdx else { return }

        let now = Date().timeIntervalSince1970
        guard now - lastEdgeTurnFireTime > 0.7 else { return }

        if idx >= max(0, pageLen - 8) {
            // 长按本页最后一个字区域 -> 向下一页跨页延续选区
            if let merged = mergedGlobalSelectionRange(forLocalSelection: sel) {
                lastEdgeTurnFireTime = now
                let gen = UIImpactFeedbackGenerator(style: .medium)
                gen.impactOccurred()
                onRequestCrossPageTurn?(1, merged)
            }
        } else if idx <= 5 && slice.range.location > 0 {
            // 长按本页第一个字区域 -> 向上一页跨页延续选区
            if let merged = mergedGlobalSelectionRange(forLocalSelection: sel) {
                lastEdgeTurnFireTime = now
                let gen = UIImpactFeedbackGenerator(style: .medium)
                gen.impactOccurred()
                onRequestCrossPageTurn?(-1, merged)
            }
        }
    }

    private func characterIndex(atViewPoint viewPoint: CGPoint) -> Int? {
        let pt = view.convert(viewPoint, to: textView)
        guard textView.bounds.contains(pt) else { return nil }
        let layoutManager = textView.layoutManager
        let textContainer = textView.textContainer
        var adjusted = CGPoint(x: pt.x - textView.textContainerInset.left, y: pt.y - textView.textContainerInset.top)
        adjusted.x = max(0, min(adjusted.x, textView.bounds.width))
        adjusted.y = max(0, min(adjusted.y, textView.bounds.height))

        var fraction: CGFloat = 0
        let charIdx = layoutManager.characterIndex(for: adjusted, in: textContainer, fractionOfDistanceBetweenInsertionPoints: &fraction)
        let totalLen = textView.attributedText?.length ?? 0
        guard charIdx < totalLen else { return nil }
        // 过滤明显落在正文最后一行下方大块空白处的点击
        let glyphIdx = layoutManager.glyphIndexForCharacter(at: charIdx)
        let lineRect = layoutManager.lineFragmentUsedRect(forGlyphAt: glyphIdx, effectiveRange: nil)
        if adjusted.y > lineRect.maxY + 28 || adjusted.y < lineRect.minY - 18 {
            return nil
        }
        return charIdx
    }

    private func nearestCharacterIndex(atViewPoint viewPoint: CGPoint) -> Int? {
        let pt = view.convert(viewPoint, to: textView)
        let totalLen = textView.attributedText?.length ?? 0
        guard totalLen > 0 else { return nil }
        let adjusted = CGPoint(
            x: max(0, min(pt.x - textView.textContainerInset.left, textView.bounds.width)),
            y: max(0, min(pt.y - textView.textContainerInset.top, textView.bounds.height))
        )
        var fraction: CGFloat = 0
        let idx = textView.layoutManager.characterIndex(for: adjusted, in: textView.textContainer, fractionOfDistanceBetweenInsertionPoints: &fraction)
        return min(idx, totalLen - 1)
    }

    // MARK: - 选区监听 & 拖到页尾/页首自动翻页

    func textViewDidChangeSelection(_ textView: UITextView) {
        guard !isApplyingProgrammaticSelection else { return }
        edgeTurnTimer?.invalidate()
        edgeTurnTimer = nil

        let sel = textView.selectedRange
        let pageLen = textView.attributedText?.length ?? 0
        guard sel.length > 0, pageLen > 0 else { return }

        let merged = mergedGlobalSelectionRange(forLocalSelection: sel)
        if let cross = crossPageSelectionGlobalRange, let merged, !NSEqualRanges(cross, merged) {
            crossPageSelectionGlobalRange = merged
            onCrossPageSelectionUpdate?(merged)
        }

        // 若手指拖动手柄停留在页尾最后几个字，0.55 秒后自动翻到下一页继续选择
        if NSMaxRange(sel) >= max(1, pageLen - 4), let merged {
            scheduleEdgeCrossPageTurn(direction: 1, mergedRange: merged)
        } else if sel.location <= 2 && slice.range.location > 0, let merged {
            scheduleEdgeCrossPageTurn(direction: -1, mergedRange: merged)
        }
    }

    private func scheduleEdgeCrossPageTurn(direction: Int, mergedRange: NSRange) {
        edgeTurnTimer?.invalidate()
        edgeTurnTimer = Timer.scheduledTimer(withTimeInterval: 0.55, repeats: false) { [weak self] _ in
            guard let self else { return }
            guard self.hasActiveSelectionTouch() else { return }
            let now = Date().timeIntervalSince1970
            guard now - self.lastEdgeTurnFireTime > 0.7 else { return }
            self.lastEdgeTurnFireTime = now
            let gen = UIImpactFeedbackGenerator(style: .medium)
            gen.impactOccurred()
            self.onRequestCrossPageTurn?(direction, mergedRange)
        }
    }

    private func hasActiveSelectionTouch() -> Bool {
        func checkView(_ v: UIView) -> Bool {
            if let gs = v.gestureRecognizers {
                for g in gs where g !== tapGesture && g !== swipeDownGesture {
                    if g.state == .began || g.state == .changed {
                        return true
                    }
                }
            }
            for sub in v.subviews {
                if checkView(sub) { return true }
            }
            return false
        }
        return checkView(textView)
    }

    private func mergedGlobalSelectionRange(forLocalSelection sel: NSRange) -> NSRange? {
        let localGlobal = NSRange(location: slice.range.location + sel.location, length: sel.length)
        if let cross = crossPageSelectionGlobalRange {
            if sel.length == 0 { return cross }
            if slice.range.location >= cross.location {
                // 本页在跨页选区起点之后：保留起点，以本页选区末尾作为新终点
                let newEnd = max(cross.location + 1, NSMaxRange(localGlobal))
                return NSRange(location: cross.location, length: newEnd - cross.location)
            } else if NSMaxRange(slice.range) <= NSMaxRange(cross) {
                // 本页在跨页选区终点之前：保留终点，以本页选区起点作为新起点
                let end = NSMaxRange(cross)
                let newStart = min(localGlobal.location, max(0, end - 1))
                return NSRange(location: newStart, length: max(1, end - newStart))
            }
            return NSUnionRange(cross, localGlobal)
        }
        return sel.length > 0 ? localGlobal : nil
    }

    // MARK: - 选区 Payload 与全中文长按菜单

    private func buildSelectionPayload(localRange: NSRange) -> TextSelectionPayload? {
        guard let globalRange = mergedGlobalSelectionRange(forLocalSelection: localRange),
              globalRange.length > 0 else { return nil }

        let normalizedFull = fullChapterText.replacingOccurrences(of: "\r\n", with: "\n")
        let fullNS = normalizedFull as NSString
        let safeLoc = max(0, min(globalRange.location, fullNS.length))
        let safeLen = max(0, min(globalRange.length, fullNS.length - safeLoc))
        guard safeLen > 0 else { return nil }

        let selected = fullNS.substring(with: NSRange(location: safeLoc, length: safeLen))
        let beforeStart = max(0, safeLoc - 120)
        let beforeLen = max(0, safeLoc - beforeStart)
        let afterStart = min(fullNS.length, safeLoc + safeLen)
        let afterLen = min(120, fullNS.length - afterStart)

        let before = fullNS.substring(with: NSRange(location: beforeStart, length: beforeLen))
        let after = fullNS.substring(with: NSRange(location: afterStart, length: afterLen))
        return TextSelectionPayload(
            selectedText: selected,
            globalOffset: safeLoc,
            contextBefore: before,
            contextAfter: after
        )
    }

    func textView(_ textView: UITextView, editMenuForTextIn range: NSRange, suggestedActions: [UIMenuElement]) -> UIMenu? {
        guard let payload = buildSelectionPayload(localRange: range) else {
            return UIMenu(children: localizeMenuElements(suggestedActions, dropCopy: false))
        }

        let editAction = UIAction(title: "修改", image: UIImage(systemName: "pencil")) { [weak self] _ in
            self?.onManualEdit?(payload)
        }
        let deleteAction = UIAction(title: "删除", image: UIImage(systemName: "trash"), attributes: .destructive) { [weak self, weak textView] _ in
            textView?.selectedTextRange = nil
            self?.onDeleteSelection?(payload)
        }
        let agyAction = UIAction(title: "发给AGY", image: UIImage(systemName: "sparkles")) { [weak self] _ in
            self?.onSendToAGY?(payload)
        }
        let ttsAction = UIAction(title: "从此处朗读", image: UIImage(systemName: "speaker.wave.2")) { [weak self] _ in
            self?.onStartTTSFromOffset?(payload.globalOffset)
        }
        let copyAction = UIAction(title: "复制", image: UIImage(systemName: "doc.on.doc")) { _ in
            UIPasteboard.general.string = payload.selectedText
        }

        let localizedRest = localizeMenuElements(suggestedActions, dropCopy: true)
        return UIMenu(children: [editAction, deleteAction, agyAction, ttsAction, copyAction] + localizedRest)
    }

    /// 将系统菜单中的英文项兜底翻译为简体中文，并移除重复的 Copy（改用支持跨页的自定义「复制」）
    private func localizeMenuElements(_ elements: [UIMenuElement], dropCopy: Bool) -> [UIMenuElement] {
        var result: [UIMenuElement] = []
        for el in elements {
            if let menu = el as? UIMenu {
                let children = localizeMenuElements(menu.children, dropCopy: dropCopy)
                if children.isEmpty { continue }
                let translatedTitle = Self.translateSystemMenuTitle(menu.title)
                if translatedTitle != menu.title {
                    let rebuilt = UIMenu(
                        title: translatedTitle,
                        image: menu.image,
                        identifier: menu.identifier,
                        options: menu.options,
                        children: children
                    )
                    result.append(rebuilt)
                } else {
                    result.append(menu.replacingChildren(children))
                }
            } else if let action = el as? UIAction {
                let lower = action.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if dropCopy && (lower == "copy" || lower == "拷贝" || lower == "复制") {
                    continue
                }
                let translated = Self.translateSystemMenuTitle(action.title)
                if translated != action.title {
                    action.title = translated
                }
                result.append(action)
            } else if let cmd = el as? UICommand {
                let lower = cmd.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if dropCopy && (lower == "copy" || lower == "拷贝" || lower == "复制" || cmd.action == #selector(UIResponderStandardEditActions.copy(_:))) {
                    continue
                }
                let translated = Self.translateSystemMenuTitle(cmd.title)
                if translated != cmd.title {
                    cmd.title = translated
                }
                result.append(cmd)
            } else {
                result.append(el)
            }
        }
        return result
    }

    private static func translateSystemMenuTitle(_ title: String) -> String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        switch trimmed.lowercased() {
        case "copy": return "复制"
        case "look up": return "查询"
        case "translate": return "翻译"
        case "search web": return "搜索网页"
        case "share...", "share": return "共享"
        case "select all": return "全选"
        case "select": return "选择"
        case "speak": return "系统朗读"
        case "pause": return "暂停"
        case "spell...", "spell": return "拼写"
        case "autofill": return "自动填充"
        case "writing tools": return "写作工具"
        case "cut": return "剪切"
        case "paste": return "粘贴"
        case "replace...", "replace": return "替换"
        case "define": return "词典"
        case "find selection": return "查找所选内容"
        default: return title
        }
    }
}
