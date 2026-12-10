import SwiftUI
import UIKit

final class NovelPageViewController: UIViewController, UITextViewDelegate, UIGestureRecognizerDelegate {
    let chapterId: String
    let pageIndex: Int
    private let slice: PageSlice
    private let fullChapterText, chapterTitle: String
    private let palette: AntigravityPalette
    private let totalPages: Int
    private let horizontalPadding, topSafeInset, bottomSafeInset: CGFloat
    private let isBookmarked, isTTSActive: Bool
    private let highlightGlobalRange, ttsHighlightGlobalRange: NSRange?
    private var crossPageSelectionGlobalRange: NSRange?

    var onManualEdit, onDeleteSelection, onSendToAGY: ((TextSelectionPayload) -> Void)?
    var onStartTTSFromOffset, onTapParagraphOffset: ((Int) -> Void)?
    var onTapZone: ((TapZone) -> Void)?
    var onSwipeDownBookmark: (() -> Void)?
    var onCrossPageSelectionUpdate: ((NSRange?) -> Void)?
    var onRequestCrossPageTurn: ((Int, NSRange) -> Void)?

    enum TapZone { case left, center, right }

    private let headerLabel = UILabel()
    private let bookmarkIcon = UIImageView()
    private let footerLabel = UILabel()
    private let textView = UITextView()
    private var tapGesture: UITapGestureRecognizer?
    private var swipeDownGesture: UISwipeGestureRecognizer?
    private var edgeLongPressGesture: UILongPressGestureRecognizer?
    private var edgeTurnTimer: Timer?
    private var isApplyingSelection = false
    private var lastEdgeFire: TimeInterval = 0

    init(
        chapterId: String, pageIndex: Int, slice: PageSlice, fullChapterText: String, chapterTitle: String,
        totalPages: Int, horizontalPadding: CGFloat, topSafeInset: CGFloat = 12, bottomSafeInset: CGFloat = 10,
        palette: AntigravityPalette, isBookmarked: Bool = false, highlightGlobalRange: NSRange? = nil,
        ttsHighlightGlobalRange: NSRange? = nil, isTTSActive: Bool = false, crossPageSelectionGlobalRange: NSRange? = nil
    ) {
        self.chapterId = chapterId; self.pageIndex = pageIndex; self.slice = slice
        self.fullChapterText = fullChapterText; self.chapterTitle = chapterTitle
        self.totalPages = totalPages; self.horizontalPadding = horizontalPadding
        self.topSafeInset = topSafeInset; self.bottomSafeInset = bottomSafeInset
        self.palette = palette; self.isBookmarked = isBookmarked
        self.highlightGlobalRange = highlightGlobalRange; self.ttsHighlightGlobalRange = ttsHighlightGlobalRange
        self.isTTSActive = isTTSActive; self.crossPageSelectionGlobalRange = crossPageSelectionGlobalRange
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    deinit { edgeTurnTimer?.invalidate() }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = palette.uiBgCanvas

        headerLabel.text = chapterTitle; headerLabel.font = .systemFont(ofSize: 12); headerLabel.textColor = palette.uiTextSecondary
        bookmarkIcon.image = UIImage(systemName: "bookmark.fill"); bookmarkIcon.tintColor = UIColor(hex: 0xE57373)
        bookmarkIcon.contentMode = .scaleAspectFit; bookmarkIcon.isHidden = !isBookmarked
        footerLabel.text = "\(pageIndex + 1) / \(max(totalPages, 1))"; footerLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        footerLabel.textColor = palette.uiTextSecondary; footerLabel.textAlignment = .right

        let styled = NSMutableAttributedString(attributedString: slice.attributedText)
        styled.addAttribute(.foregroundColor, value: palette.uiTextPrimary, range: NSRange(location: 0, length: styled.length))
        if let r = highlightGlobalRange { applyHighlight(r, UIColor(hex: 0xF59E0B, alpha: 0.32), to: styled) }
        if let r = ttsHighlightGlobalRange { applyHighlight(r, UIColor(hex: 0x3B82F6, alpha: 0.24), to: styled) }
        if let r = crossPageSelectionGlobalRange { applyHighlight(r, UIColor(hex: 0x3B82F6, alpha: 0.18), to: styled) }

        textView.attributedText = styled; textView.backgroundColor = .clear
        textView.isEditable = false; textView.isSelectable = true; textView.isScrollEnabled = false
        textView.panGestureRecognizer.isEnabled = false; textView.delaysContentTouches = false
        textView.textContainerInset = .zero; textView.textContainer.lineFragmentPadding = 0; textView.delegate = self

        for g in textView.gestureRecognizers ?? [] {
            if let lp = g as? UILongPressGestureRecognizer { lp.minimumPressDuration = max(lp.minimumPressDuration, 0.36) }
            else if let tp = g as? UITapGestureRecognizer { if tp.numberOfTapsRequired >= 2 { tp.isEnabled = false } else { tp.cancelsTouchesInView = false } }
        }

        [headerLabel, bookmarkIcon, textView, footerLabel].forEach { $0.translatesAutoresizingMaskIntoConstraints = false; view.addSubview($0) }
        NSLayoutConstraint.activate([
            headerLabel.topAnchor.constraint(equalTo: view.topAnchor, constant: topSafeInset + 4),
            headerLabel.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: horizontalPadding),
            headerLabel.trailingAnchor.constraint(equalTo: bookmarkIcon.leadingAnchor, constant: -8),
            headerLabel.heightAnchor.constraint(equalToConstant: 18),
            bookmarkIcon.centerYAnchor.constraint(equalTo: headerLabel.centerYAnchor),
            bookmarkIcon.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -horizontalPadding),
            bookmarkIcon.widthAnchor.constraint(equalToConstant: 16), bookmarkIcon.heightAnchor.constraint(equalToConstant: 16),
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
        tap.cancelsTouchesInView = false; tap.delegate = self; view.addGestureRecognizer(tap); tapGesture = tap
        let down = UISwipeGestureRecognizer(target: self, action: #selector(handleSwipeDown(_:)))
        down.direction = .down; down.cancelsTouchesInView = false; down.delegate = self; view.addGestureRecognizer(down); swipeDownGesture = down
        let edgeLP = UILongPressGestureRecognizer(target: self, action: #selector(handleEdgeLongPress(_:)))
        edgeLP.minimumPressDuration = 0.42; edgeLP.cancelsTouchesInView = false; edgeLP.delegate = self; view.addGestureRecognizer(edgeLP); edgeLongPressGesture = edgeLP
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard let cross = crossPageSelectionGlobalRange else { return }
        let inter = NSIntersectionRange(slice.range, cross)
        guard inter.length > 0 else { return }
        let local = NSRange(location: inter.location - slice.range.location, length: inter.length)
        guard local.location >= 0 && NSMaxRange(local) <= (textView.attributedText?.length ?? 0) else { return }
        isApplyingSelection = true; textView.selectedRange = local
        DispatchQueue.main.async { [weak self] in self?.isApplyingSelection = false }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated); edgeTurnTimer?.invalidate(); edgeTurnTimer = nil
    }

    private func applyHighlight(_ global: NSRange, _ color: UIColor, to styled: NSMutableAttributedString) {
        let inter = NSIntersectionRange(slice.range, global)
        guard inter.length > 0 else { return }
        let local = NSRange(location: inter.location - slice.range.location, length: inter.length)
        if local.location >= 0 && NSMaxRange(local) <= styled.length { styled.addAttribute(.backgroundColor, value: color, range: local) }
    }

    func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        if g === tapGesture { return !(other is UIPanGestureRecognizer || other is UILongPressGestureRecognizer) }
        if g === swipeDownGesture { return !(other is UITapGestureRecognizer) }
        return g === edgeLongPressGesture
    }

    func gestureRecognizer(_ g: UIGestureRecognizer, shouldRequireFailureOf other: UIGestureRecognizer) -> Bool {
        g === tapGesture && other is UIPanGestureRecognizer
    }

    @objc private func handleSwipeDown(_ g: UISwipeGestureRecognizer) {
        if textView.selectedRange.length == 0 && crossPageSelectionGlobalRange == nil { onSwipeDownBookmark?() }
    }

    @objc private func handleTap(_ g: UITapGestureRecognizer) {
        if textView.selectedRange.length > 0 || crossPageSelectionGlobalRange != nil {
            isApplyingSelection = true; textView.selectedRange = NSRange(location: 0, length: 0); isApplyingSelection = false
            if crossPageSelectionGlobalRange != nil { crossPageSelectionGlobalRange = nil; onCrossPageSelectionUpdate?(nil) }
            return
        }
        let loc = g.location(in: view)
        if isTTSActive, textView.frame.contains(loc), let ci = charIndex(at: loc, strict: true) {
            onTapParagraphOffset?(slice.range.location + ci); return
        }
        let w = view.bounds.width
        onTapZone?(loc.x < w * 0.25 ? .left : (loc.x > w * 0.75 ? .right : .center))
    }

    @objc private func handleEdgeLongPress(_ g: UILongPressGestureRecognizer) {
        guard g.state == .began else { return }
        let sel = textView.selectedRange, pageLen = textView.attributedText?.length ?? 0
        guard (sel.length > 0 || crossPageSelectionGlobalRange != nil), pageLen > 0,
              let idx = charIndex(at: g.location(in: view), strict: false) else { return }
        let now = Date().timeIntervalSince1970
        guard now - lastEdgeFire > 0.7, let merged = mergedGlobalRange(for: sel) else { return }
        if idx >= max(0, pageLen - 8) {
            lastEdgeFire = now; UIImpactFeedbackGenerator(style: .medium).impactOccurred(); onRequestCrossPageTurn?(1, merged)
        } else if idx <= 5 && slice.range.location > 0 {
            lastEdgeFire = now; UIImpactFeedbackGenerator(style: .medium).impactOccurred(); onRequestCrossPageTurn?(-1, merged)
        }
    }

    private func charIndex(at viewPoint: CGPoint, strict: Bool) -> Int? {
        let pt = view.convert(viewPoint, to: textView), total = textView.attributedText?.length ?? 0
        guard total > 0, (!strict || textView.bounds.contains(pt)) else { return nil }
        let adj = CGPoint(x: max(0, min(pt.x - textView.textContainerInset.left, textView.bounds.width)), y: max(0, min(pt.y - textView.textContainerInset.top, textView.bounds.height)))
        var frac: CGFloat = 0
        let ci = textView.layoutManager.characterIndex(for: adj, in: textView.textContainer, fractionOfDistanceBetweenInsertionPoints: &frac)
        if strict {
            guard ci < total else { return nil }
            let rect = textView.layoutManager.lineFragmentUsedRect(forGlyphAt: textView.layoutManager.glyphIndexForCharacter(at: ci), effectiveRange: nil)
            return (adj.y > rect.maxY + 28 || adj.y < rect.minY - 18) ? nil : ci
        }
        return min(ci, total - 1)
    }

    func textViewDidChangeSelection(_ textView: UITextView) {
        guard !isApplyingSelection else { return }
        edgeTurnTimer?.invalidate(); edgeTurnTimer = nil
        let sel = textView.selectedRange, pageLen = textView.attributedText?.length ?? 0
        guard sel.length > 0, pageLen > 0, let merged = mergedGlobalRange(for: sel) else { return }
        if let cross = crossPageSelectionGlobalRange, !NSEqualRanges(cross, merged) {
            crossPageSelectionGlobalRange = merged; onCrossPageSelectionUpdate?(merged)
        }
        if NSMaxRange(sel) >= max(1, pageLen - 4) { scheduleEdgeTurn(1, merged) }
        else if sel.location <= 2 && slice.range.location > 0 { scheduleEdgeTurn(-1, merged) }
    }

    private func scheduleEdgeTurn(_ dir: Int, _ merged: NSRange) {
        edgeTurnTimer = Timer.scheduledTimer(withTimeInterval: 0.55, repeats: false) { [weak self] _ in
            guard let self, self.hasActiveSelectionTouch(in: self.textView) else { return }
            let now = Date().timeIntervalSince1970
            guard now - self.lastEdgeFire > 0.7 else { return }
            self.lastEdgeFire = now; UIImpactFeedbackGenerator(style: .medium).impactOccurred(); self.onRequestCrossPageTurn?(dir, merged)
        }
    }

    private func hasActiveSelectionTouch(in v: UIView) -> Bool {
        if (v.gestureRecognizers ?? []).contains(where: { $0 !== tapGesture && $0 !== swipeDownGesture && ($0.state == .began || $0.state == .changed) }) { return true }
        return v.subviews.contains { hasActiveSelectionTouch(in: $0) }
    }

    private func mergedGlobalRange(for sel: NSRange) -> NSRange? {
        let lg = NSRange(location: slice.range.location + sel.location, length: sel.length)
        guard let cross = crossPageSelectionGlobalRange else { return sel.length > 0 ? lg : nil }
        if sel.length == 0 { return cross }
        if slice.range.location >= cross.location { return NSRange(location: cross.location, length: max(1, max(cross.location + 1, NSMaxRange(lg)) - cross.location)) }
        if NSMaxRange(slice.range) <= NSMaxRange(cross) {
            let end = NSMaxRange(cross), ns = min(lg.location, max(0, end - 1))
            return NSRange(location: ns, length: max(1, end - ns))
        }
        return NSUnionRange(cross, lg)
    }

    func textView(_ textView: UITextView, editMenuForTextIn range: NSRange, suggestedActions: [UIMenuElement]) -> UIMenu? {
        guard let global = mergedGlobalRange(for: range), global.length > 0,
              let payload = TextSelectionPayload.build(from: fullChapterText, globalRange: global) else {
            return UIMenu(children: localizeMenu(suggestedActions, dropCopy: false))
        }
        let actions: [UIMenuElement] = [
            UIAction(title: "修改", image: UIImage(systemName: "pencil")) { [weak self] _ in self?.onManualEdit?(payload) },
            UIAction(title: "删除", image: UIImage(systemName: "trash"), attributes: .destructive) { [weak self, weak textView] _ in textView?.selectedTextRange = nil; self?.onDeleteSelection?(payload) },
            UIAction(title: "发给AGY", image: UIImage(systemName: "sparkles")) { [weak self] _ in self?.onSendToAGY?(payload) },
            UIAction(title: "从此处朗读", image: UIImage(systemName: "speaker.wave.2")) { [weak self] _ in self?.onStartTTSFromOffset?(payload.globalOffset) },
            UIAction(title: "复制", image: UIImage(systemName: "doc.on.doc")) { _ in UIPasteboard.general.string = payload.selectedText },
        ]
        return UIMenu(children: actions + localizeMenu(suggestedActions, dropCopy: true))
    }

    private static let zhMap: [String: String] = [
        "copy": "复制", "look up": "查询", "translate": "翻译", "search web": "搜索网页", "share...": "共享", "share": "共享",
        "select all": "全选", "select": "选择", "speak": "系统朗读", "pause": "暂停", "spell...": "拼写", "spell": "拼写",
        "autofill": "自动填充", "writing tools": "写作工具", "cut": "剪切", "paste": "粘贴", "replace...": "替换",
        "replace": "替换", "define": "词典", "find selection": "查找所选内容",
    ]

    private func localizeMenu(_ elements: [UIMenuElement], dropCopy: Bool) -> [UIMenuElement] {
        elements.compactMap { el in
            if let m = el as? UIMenu {
                let kids = localizeMenu(m.children, dropCopy: dropCopy)
                guard !kids.isEmpty else { return nil }
                let tr = Self.zhMap[m.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()] ?? m.title
                return tr == m.title ? m.replacingChildren(kids) : UIMenu(title: tr, image: m.image, identifier: m.identifier, options: m.options, children: kids)
            }
            if let a = el as? UIAction {
                let low = a.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if dropCopy && ["copy", "拷贝", "复制"].contains(low) { return nil }
                if let tr = Self.zhMap[low] { a.title = tr }
                return a
            }
            if let c = el as? UICommand {
                let low = c.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if dropCopy && (["copy", "拷贝", "复制"].contains(low) || c.action == #selector(UIResponderStandardEditActions.copy(_:))) { return nil }
                if let tr = Self.zhMap[low] { c.title = tr }
                return c
            }
            return el
        }
    }
}
