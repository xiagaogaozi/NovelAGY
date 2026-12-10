import SwiftUI
import UIKit

struct PreloadedChapter {
    let detail: ChapterDetail
    let slices: [PageSlice]
}

struct PageCurlContainerView: UIViewControllerRepresentable {
    let chapterId: String
    let slices: [PageSlice]
    let fullChapterText, chapterTitle: String
    @Binding var currentPage: Int
    let transitionMode: PageTransitionMode
    let horizontalPadding, topSafeInset, bottomSafeInset: CGFloat
    let palette: AntigravityPalette
    let styleSignature: String
    let isDark, hasPreviousChapter, hasNextChapter: Bool
    let prevPreload, nextPreload: PreloadedChapter?
    let isCurrentPageBookmarked: (Int) -> Bool
    let highlightGlobalRange, ttsHighlightGlobalRange: NSRange?
    let isTTSActive: Bool
    let crossPageSelectionGlobalRange: NSRange?
    let programmaticTurnToken, programmaticTurnDirection: Int

    let onNeedPreviousChapter, onNeedNextChapter, onToggleOverlay, onSwipeDownBookmark: () -> Void
    let onManualEdit, onDeleteSelection, onSendToAGY: (TextSelectionPayload) -> Void
    let onStartTTSFromOffset, onTapParagraphOffset: (Int) -> Void
    let onCrossPageSelectionUpdate: (NSRange?) -> Void
    let onRequestCrossPageTurn: (Int, NSRange) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIViewController(context: Context) -> UIPageViewController {
        let isCurl = transitionMode == .curl
        let pvc = UIPageViewController(transitionStyle: isCurl ? .pageCurl : .scroll, navigationOrientation: .horizontal)
        pvc.isDoubleSided = isCurl; pvc.dataSource = context.coordinator; pvc.delegate = context.coordinator
        pvc.view.backgroundColor = palette.uiBgCanvas
        pvc.gestureRecognizers.filter { $0 is UITapGestureRecognizer }.forEach { $0.isEnabled = false }
        context.coordinator.pageViewController = pvc
        context.coordinator.lastProgrammaticTurnToken = programmaticTurnToken
        let safePage = max(0, min(currentPage, max(0, slices.count - 1)))
        if let vc = context.coordinator.makeVC(for: safePage) { pvc.setViewControllers([vc], direction: .forward, animated: false) }
        context.coordinator.recordSnapshot(for: self, page: safePage)
        return pvc
    }

    func updateUIViewController(_ pvc: UIPageViewController, context: Context) {
        context.coordinator.parent = self; context.coordinator.pageViewController = pvc
        pvc.view.backgroundColor = palette.uiBgCanvas
        if context.coordinator.lastProgrammaticTurnToken != programmaticTurnToken {
            context.coordinator.lastProgrammaticTurnToken = programmaticTurnToken
            if let active = pvc.viewControllers?.first as? NovelPageViewController {
                context.coordinator.performAnimatedTapTurn(direction: programmaticTurnDirection >= 0 ? .forward : .reverse, from: active)
                return
            }
        }
        let safePage = max(0, min(currentPage, max(0, slices.count - 1)))
        guard context.coordinator.needsReload(pvc: pvc, parent: self, safePage: safePage) else { return }
        if context.coordinator.isUserTransitioning { context.coordinator.pendingReloadAfterTransition = true; return }
        context.coordinator.applyReload(pvc: pvc, safePage: safePage)
    }

    final class Coordinator: NSObject, UIPageViewControllerDataSource, UIPageViewControllerDelegate {
        var parent: PageCurlContainerView
        weak var pageViewController: UIPageViewController?
        var isUserTransitioning = false, pendingReloadAfterTransition = false
        var queuedTapTurns: [UIPageViewController.NavigationDirection] = []
        var lastProgrammaticTurnToken = 0
        private var snap = ""
        private var lastCrossSig = ""

        init(_ parent: PageCurlContainerView) { self.parent = parent }
        private func rSig(_ r: NSRange?) -> String { r.map { "\($0.location)-\($0.length)" } ?? "" }

        private func buildSig(_ p: PageCurlContainerView, page: Int) -> String {
            "\(p.chapterId)|\(p.fullChapterText.count)|\(p.fullChapterText.hashValue)|\(p.slices.count)|\(p.styleSignature)|\(p.isCurrentPageBookmarked(page))|\(rSig(p.highlightGlobalRange))|\(rSig(p.ttsHighlightGlobalRange))|\(p.isTTSActive)"
        }

        func recordSnapshot(for p: PageCurlContainerView, page: Int) {
            snap = buildSig(p, page: page); lastCrossSig = rSig(p.crossPageSelectionGlobalRange)
        }

        func recordPreloaded(_ pre: PreloadedChapter) {
            snap = "\(pre.detail.id)|\(pre.detail.content.count)|\(pre.detail.content.hashValue)|\(pre.slices.count)|\(parent.styleSignature)|false|||\(parent.isTTSActive)"
            lastCrossSig = ""
        }

        func needsReload(pvc: UIPageViewController, parent p: PageCurlContainerView, safePage: Int) -> Bool {
            guard let cur = pvc.viewControllers?.first as? NovelPageViewController else { return true }
            let cross = rSig(p.crossPageSelectionGlobalRange)
            let crossChanged = (lastCrossSig != cross) && (cross.isEmpty || lastCrossSig.isEmpty || cur.pageIndex != safePage)
            return cur.chapterId != p.chapterId || cur.pageIndex != safePage || snap != buildSig(p, page: safePage) || crossChanged
        }

        func applyReload(pvc: UIPageViewController, safePage: Int) {
            guard !isUserTransitioning else { pendingReloadAfterTransition = true; return }
            if let vc = makeVC(for: safePage) {
                let curIdx = (pvc.viewControllers?.first as? NovelPageViewController)?.pageIndex ?? safePage
                pvc.setViewControllers([vc], direction: safePage >= curIdx ? .forward : .reverse, animated: false)
            }
            recordSnapshot(for: parent, page: safePage)
        }

        func makeVC(for idx: Int) -> NovelPageViewController? {
            guard idx >= 0, idx < parent.slices.count else { return nil }
            let vc = NovelPageViewController(
                chapterId: parent.chapterId, pageIndex: idx, slice: parent.slices[idx], fullChapterText: parent.fullChapterText,
                chapterTitle: parent.chapterTitle, totalPages: parent.slices.count, horizontalPadding: parent.horizontalPadding,
                topSafeInset: parent.topSafeInset, bottomSafeInset: parent.bottomSafeInset, palette: parent.palette,
                isBookmarked: parent.isCurrentPageBookmarked(idx), highlightGlobalRange: parent.highlightGlobalRange,
                ttsHighlightGlobalRange: parent.ttsHighlightGlobalRange, isTTSActive: parent.isTTSActive,
                crossPageSelectionGlobalRange: parent.crossPageSelectionGlobalRange
            )
            attach(to: vc); return vc
        }

        func makeAdjacentVC(_ pre: PreloadedChapter, pageIndex idx: Int) -> NovelPageViewController? {
            guard idx >= 0, idx < pre.slices.count else { return nil }
            let vc = NovelPageViewController(
                chapterId: pre.detail.id, pageIndex: idx, slice: pre.slices[idx], fullChapterText: pre.detail.content,
                chapterTitle: pre.detail.title, totalPages: pre.slices.count, horizontalPadding: parent.horizontalPadding,
                topSafeInset: parent.topSafeInset, bottomSafeInset: parent.bottomSafeInset, palette: parent.palette,
                isTTSActive: parent.isTTSActive
            )
            attach(to: vc); return vc
        }

        private func attach(to vc: NovelPageViewController) {
            vc.onManualEdit = parent.onManualEdit; vc.onDeleteSelection = parent.onDeleteSelection
            vc.onSendToAGY = parent.onSendToAGY; vc.onStartTTSFromOffset = parent.onStartTTSFromOffset
            vc.onTapParagraphOffset = parent.onTapParagraphOffset; vc.onSwipeDownBookmark = parent.onSwipeDownBookmark
            vc.onCrossPageSelectionUpdate = parent.onCrossPageSelectionUpdate; vc.onRequestCrossPageTurn = parent.onRequestCrossPageTurn
            vc.onTapZone = { [weak self, weak vc] zone in
                guard let self, let vc else { return }
                switch zone {
                case .center: self.parent.onToggleOverlay()
                case .left: self.performAnimatedTapTurn(direction: .reverse, from: vc)
                case .right: self.performAnimatedTapTurn(direction: .forward, from: vc)
                }
            }
        }

        func performAnimatedTapTurn(direction: UIPageViewController.NavigationDirection, from cur: NovelPageViewController) {
            guard let pvc = pageViewController else { return }
            if isUserTransitioning { if queuedTapTurns.count < 6 { queuedTapTurns.append(direction) }; return }

            var targetVC: NovelPageViewController?; var crossedNext, crossedPrev: PreloadedChapter?; var samePage: Int?
            if direction == .forward {
                if cur.chapterId == parent.chapterId && cur.pageIndex + 1 < parent.slices.count {
                    samePage = cur.pageIndex + 1; targetVC = makeVC(for: samePage!)
                } else if parent.hasNextChapter {
                    if let next = parent.nextPreload, !next.slices.isEmpty { targetVC = makeAdjacentVC(next, pageIndex: 0); crossedNext = next }
                    else { queuedTapTurns.removeAll(); parent.onNeedNextChapter(); return }
                } else { queuedTapTurns.removeAll(); return }
            } else {
                if cur.chapterId == parent.chapterId && cur.pageIndex > 0 {
                    samePage = cur.pageIndex - 1; targetVC = makeVC(for: samePage!)
                } else if parent.hasPreviousChapter {
                    if let prev = parent.prevPreload, !prev.slices.isEmpty { targetVC = makeAdjacentVC(prev, pageIndex: prev.slices.count - 1); crossedPrev = prev }
                    else { queuedTapTurns.removeAll(); parent.onNeedPreviousChapter(); return }
                } else { queuedTapTurns.removeAll(); return }
            }
            guard let nextFront = targetVC else { return }

            var vcs: [UIViewController] = [nextFront]
            if pvc.isDoubleSided {
                if direction == .reverse { nextFront.view.frame = pvc.view.bounds; nextFront.view.layoutIfNeeded() }
                vcs.append(makeBackside(for: direction == .forward ? cur : nextFront))
            }
            isUserTransitioning = true; pendingReloadAfterTransition = false
            pvc.view.layer.speed = queuedTapTurns.isEmpty ? 1.65 : 2.35
            pvc.setViewControllers(vcs, direction: direction, animated: true) { [weak self, weak pvc] done in
                guard let self else { return }
                pvc?.view.layer.speed = 1.0; self.isUserTransitioning = false
                if done {
                    if let n = crossedNext { self.recordPreloaded(n); self.parent.onNeedNextChapter() }
                    else if let p = crossedPrev { self.recordPreloaded(p); self.parent.onNeedPreviousChapter() }
                    else if let sp = samePage { self.recordSnapshot(for: self.parent, page: sp); self.parent.currentPage = sp }
                }
                if !self.queuedTapTurns.isEmpty, let pvc {
                    let nextDir = self.queuedTapTurns.removeFirst()
                    DispatchQueue.main.async { [weak self, weak pvc] in
                        guard let self, let pvc, !self.isUserTransitioning, let active = pvc.viewControllers?.first as? NovelPageViewController else { return }
                        self.performAnimatedTapTurn(direction: nextDir, from: active)
                    }
                    return
                }
                self.flushPendingReload(pvc)
            }
        }

        private func flushPendingReload(_ pvc: UIPageViewController?) {
            guard pendingReloadAfterTransition, let pvc else { return }
            pendingReloadAfterTransition = false
            let safePage = max(0, min(parent.currentPage, max(0, parent.slices.count - 1)))
            DispatchQueue.main.async { [weak self, weak pvc] in
                guard let self, let pvc, !self.isUserTransitioning, self.needsReload(pvc: pvc, parent: self.parent, safePage: safePage) else { return }
                self.applyReload(pvc: pvc, safePage: safePage)
            }
        }

        private func makeBackside(for front: NovelPageViewController, targetId: String? = nil) -> PageBacksideViewController {
            PageBacksideViewController(chapterId: targetId ?? front.chapterId, pageIndex: front.pageIndex, sourceView: front.view, isDark: parent.isDark)
        }

        func pageViewController(_ pvc: UIPageViewController, viewControllerBefore vc: UIViewController) -> UIViewController? {
            if let back = vc as? PageBacksideViewController {
                if back.chapterId == parent.chapterId, back.pageIndex >= 0, back.pageIndex < parent.slices.count { return makeVC(for: back.pageIndex) }
                if let prev = parent.prevPreload, back.chapterId == prev.detail.id, !prev.slices.isEmpty { return makeAdjacentVC(prev, pageIndex: max(0, min(back.pageIndex, prev.slices.count - 1))) }
                return (back.pageIndex < 0 && parent.hasPreviousChapter) ? ChapterEdgeTransitionVC(isPrev: true, palette: parent.palette) : nil
            }
            guard let cur = vc as? NovelPageViewController, cur.chapterId == parent.chapterId else { return nil }
            if pvc.isDoubleSided {
                if cur.pageIndex > 0, let pf = makeVC(for: cur.pageIndex - 1) { pf.view.frame = cur.view.bounds; pf.view.layoutIfNeeded(); return makeBackside(for: pf) }
                if cur.pageIndex == 0 && parent.hasPreviousChapter {
                    if let prev = parent.prevPreload, !prev.slices.isEmpty, let pl = makeAdjacentVC(prev, pageIndex: prev.slices.count - 1) {
                        pl.view.frame = cur.view.bounds; pl.view.layoutIfNeeded(); return makeBackside(for: pl, targetId: prev.detail.id)
                    }
                    return PageBacksideViewController(chapterId: "__prev__", pageIndex: -1, sourceView: nil, isDark: parent.isDark)
                }
                return nil
            }
            if cur.pageIndex > 0 { return makeVC(for: cur.pageIndex - 1) }
            guard cur.pageIndex == 0 && parent.hasPreviousChapter else { return nil }
            if let prev = parent.prevPreload, !prev.slices.isEmpty { return makeAdjacentVC(prev, pageIndex: prev.slices.count - 1) }
            return ChapterEdgeTransitionVC(isPrev: true, palette: parent.palette)
        }

        func pageViewController(_ pvc: UIPageViewController, viewControllerAfter vc: UIViewController) -> UIViewController? {
            if let back = vc as? PageBacksideViewController, back.chapterId == parent.chapterId {
                let ni = back.pageIndex + 1
                if ni >= 0 && ni < parent.slices.count { return makeVC(for: ni) }
                guard parent.hasNextChapter else { return nil }
                if let next = parent.nextPreload, !next.slices.isEmpty { return makeAdjacentVC(next, pageIndex: 0) }
                return ChapterEdgeTransitionVC(isPrev: false, palette: parent.palette)
            }
            guard let cur = vc as? NovelPageViewController, cur.chapterId == parent.chapterId else { return nil }
            if pvc.isDoubleSided {
                return (cur.pageIndex + 1 < parent.slices.count || parent.hasNextChapter) ? makeBackside(for: cur) : nil
            }
            if cur.pageIndex + 1 < parent.slices.count { return makeVC(for: cur.pageIndex + 1) }
            guard parent.hasNextChapter else { return nil }
            if let next = parent.nextPreload, !next.slices.isEmpty { return makeAdjacentVC(next, pageIndex: 0) }
            return ChapterEdgeTransitionVC(isPrev: false, palette: parent.palette)
        }

        func pageViewController(_ pvc: UIPageViewController, willTransitionTo pendingViewControllers: [UIViewController]) { isUserTransitioning = true }

        func pageViewController(_ pvc: UIPageViewController, didFinishAnimating finished: Bool, previousViewControllers: [UIViewController], transitionCompleted completed: Bool) {
            isUserTransitioning = false
            if completed {
                if let cur = pvc.viewControllers?.first as? NovelPageViewController {
                    if let next = parent.nextPreload, cur.chapterId == next.detail.id { pendingReloadAfterTransition = false; recordPreloaded(next); parent.onNeedNextChapter(); return }
                    if let prev = parent.prevPreload, cur.chapterId == prev.detail.id { pendingReloadAfterTransition = false; recordPreloaded(prev); parent.onNeedPreviousChapter(); return }
                    parent.currentPage = cur.pageIndex; recordSnapshot(for: parent, page: cur.pageIndex)
                } else if let edge = pvc.viewControllers?.first as? ChapterEdgeTransitionVC {
                    pendingReloadAfterTransition = false
                    DispatchQueue.main.async { edge.isPrev ? self.parent.onNeedPreviousChapter() : self.parent.onNeedNextChapter() }
                    return
                }
            }
            flushPendingReload(pvc)
        }
    }
}

private final class PageBacksideViewController: UIViewController {
    let chapterId: String; let pageIndex: Int
    private let snapshot: UIImage?; private let backColor: UIColor

    init(chapterId: String, pageIndex: Int, sourceView: UIView?, isDark: Bool) {
        self.chapterId = chapterId; self.pageIndex = pageIndex
        self.backColor = isDark ? UIColor(hex: 0x161617) : UIColor(hex: 0xEFEFF2)
        if let v = sourceView, v.bounds.width > 0, v.bounds.height > 0 {
            let fmt = UIGraphicsImageRendererFormat(); fmt.scale = 1.0; fmt.opaque = true
            self.snapshot = UIGraphicsImageRenderer(bounds: v.bounds, format: fmt).image { v.layer.render(in: $0.cgContext) }
        } else { self.snapshot = nil }
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad(); view.backgroundColor = backColor
        if let snapshot {
            let iv = UIImageView(image: snapshot)
            iv.frame = view.bounds; iv.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            iv.contentMode = .scaleToFill; iv.transform = CGAffineTransform(scaleX: -1, y: 1); iv.alpha = 0.14
            view.addSubview(iv)
        }
    }
}

private final class ChapterEdgeTransitionVC: UIViewController {
    let isPrev: Bool; private let palette: AntigravityPalette
    init(isPrev: Bool, palette: AntigravityPalette) { self.isPrev = isPrev; self.palette = palette; super.init(nibName: nil, bundle: nil) }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad(); view.backgroundColor = palette.uiBgCanvas
        let lbl = UILabel()
        lbl.text = isPrev ? "正在切换上一章..." : "正在切换下一章..."
        lbl.textColor = palette.uiTextSecondary; lbl.font = .systemFont(ofSize: 15, weight: .medium)
        lbl.translatesAutoresizingMaskIntoConstraints = false; view.addSubview(lbl)
        NSLayoutConstraint.activate([lbl.centerXAnchor.constraint(equalTo: view.centerXAnchor), lbl.centerYAnchor.constraint(equalTo: view.centerYAnchor)])
    }
}
