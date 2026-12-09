import SwiftUI
import UIKit

struct PreloadedChapter {
    let detail: ChapterDetail
    let slices: [PageSlice]
}

struct PageCurlContainerView: UIViewControllerRepresentable {
    let chapterId: String
    let slices: [PageSlice]
    let fullChapterText: String
    let chapterTitle: String
    @Binding var currentPage: Int
    let transitionMode: PageTransitionMode
    let horizontalPadding: CGFloat
    let palette: AntigravityPalette
    let styleSignature: String
    let isDark: Bool
    let hasPreviousChapter: Bool
    let hasNextChapter: Bool
    let prevPreload: PreloadedChapter?
    let nextPreload: PreloadedChapter?
    let isCurrentPageBookmarked: (Int) -> Bool
    let highlightGlobalRange: NSRange?

    let onNeedPreviousChapter: () -> Void
    let onNeedNextChapter: () -> Void
    let onToggleOverlay: () -> Void
    let onSwipeDownBookmark: () -> Void
    let onManualEdit: (TextSelectionPayload) -> Void
    let onSendToAGY: (TextSelectionPayload) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeUIViewController(context: Context) -> UIPageViewController {
        let isCurl = (transitionMode == .curl)
        let pvc = UIPageViewController(
            transitionStyle: isCurl ? .pageCurl : .scroll,
            navigationOrientation: .horizontal
        )
        // 开启双面渲染以自定义暗黑模式翻页纸背色，彻底消除白背刺眼问题
        pvc.isDoubleSided = isCurl
        pvc.dataSource = context.coordinator
        pvc.delegate = context.coordinator
        pvc.view.backgroundColor = palette.uiBgCanvas
        // 禁用 UIPageViewController 内置点击手势，彻底消除与自定义左/中/右三区点击冲突，确保点中间呼出顶底栏与点击翻页百分百灵敏
        for g in pvc.gestureRecognizers where g is UITapGestureRecognizer {
            g.isEnabled = false
        }
        context.coordinator.pageViewController = pvc
        let safePage = max(0, min(currentPage, max(0, slices.count - 1)))
        if let firstVC = context.coordinator.makeVC(for: safePage) {
            pvc.setViewControllers([firstVC], direction: .forward, animated: false)
        }
        context.coordinator.recordSnapshot(for: self, page: safePage)
        return pvc
    }

    func updateUIViewController(_ pvc: UIPageViewController, context: Context) {
        context.coordinator.parent = self
        context.coordinator.pageViewController = pvc
        pvc.view.backgroundColor = palette.uiBgCanvas

        let safePage = max(0, min(currentPage, max(0, slices.count - 1)))
        let needsReload = context.coordinator.needsReload(pvc: pvc, parent: self, safePage: safePage)
        guard needsReload else { return }

        // 关键保护：用户手势翻页进行中绝对不可调用 setViewControllers，否则 UIPageViewController 状态机会死锁翻不动
        if context.coordinator.isUserTransitioning {
            context.coordinator.pendingReloadAfterTransition = true
            return
        }

        context.coordinator.applyReload(pvc: pvc, safePage: safePage)
    }

    final class Coordinator: NSObject, UIPageViewControllerDataSource, UIPageViewControllerDelegate {
        var parent: PageCurlContainerView
        weak var pageViewController: UIPageViewController?
        var isUserTransitioning: Bool = false
        var pendingReloadAfterTransition: Bool = false
        var queuedTapTurns: [UIPageViewController.NavigationDirection] = []

        var lastChapterId: String = ""
        var lastContentLength: Int = 0
        var lastContentHash: Int = 0
        var lastSliceCount: Int = 0
        var lastStyleSignature: String = ""
        var lastBookmarkFlag: Bool = false
        var lastHighlightSig: String = ""

        init(_ parent: PageCurlContainerView) {
            self.parent = parent
        }

        func recordSnapshot(for p: PageCurlContainerView, page: Int) {
            lastChapterId = p.chapterId
            lastContentLength = p.fullChapterText.count
            lastContentHash = p.fullChapterText.hashValue
            lastSliceCount = p.slices.count
            lastStyleSignature = p.styleSignature
            lastBookmarkFlag = p.isCurrentPageBookmarked(page)
            lastHighlightSig = p.highlightGlobalRange.map { "\($0.location)-\($0.length)" } ?? ""
        }

        func recordPreloadedSnapshot(preload: PreloadedChapter, styleSignature: String) {
            lastChapterId = preload.detail.id
            lastContentLength = preload.detail.content.count
            lastContentHash = preload.detail.content.hashValue
            lastSliceCount = preload.slices.count
            lastStyleSignature = styleSignature
            lastBookmarkFlag = false
            lastHighlightSig = ""
        }

        func needsReload(pvc: UIPageViewController, parent p: PageCurlContainerView, safePage: Int) -> Bool {
            let bmFlag = p.isCurrentPageBookmarked(safePage)
            let hiSig = p.highlightGlobalRange.map { "\($0.location)-\($0.length)" } ?? ""
            guard let currentVC = pvc.viewControllers?.first as? NovelPageViewController else {
                return true
            }
            return currentVC.chapterId != p.chapterId
                || currentVC.pageIndex != safePage
                || lastChapterId != p.chapterId
                || lastContentLength != p.fullChapterText.count
                || lastContentHash != p.fullChapterText.hashValue
                || lastSliceCount != p.slices.count
                || lastStyleSignature != p.styleSignature
                || lastBookmarkFlag != bmFlag
                || lastHighlightSig != hiSig
        }

        func applyReload(pvc: UIPageViewController, safePage: Int) {
            guard !isUserTransitioning else {
                pendingReloadAfterTransition = true
                return
            }
            if let targetVC = makeVC(for: safePage) {
                let currentIdx = (pvc.viewControllers?.first as? NovelPageViewController)?.pageIndex ?? safePage
                let dir: UIPageViewController.NavigationDirection = (safePage >= currentIdx) ? .forward : .reverse
                pvc.setViewControllers([targetVC], direction: dir, animated: false)
            }
            recordSnapshot(for: parent, page: safePage)
        }

        func makeVC(for index: Int) -> NovelPageViewController? {
            guard index >= 0, index < parent.slices.count else { return nil }
            let vc = NovelPageViewController(
                chapterId: parent.chapterId,
                pageIndex: index,
                slice: parent.slices[index],
                fullChapterText: parent.fullChapterText,
                chapterTitle: parent.chapterTitle,
                totalPages: parent.slices.count,
                horizontalPadding: parent.horizontalPadding,
                palette: parent.palette,
                isBookmarked: parent.isCurrentPageBookmarked(index),
                highlightGlobalRange: parent.highlightGlobalRange
            )
            attachCallbacks(to: vc)
            return vc
        }

        func makeAdjacentVC(preload: PreloadedChapter, pageIndex: Int) -> NovelPageViewController? {
            guard pageIndex >= 0, pageIndex < preload.slices.count else { return nil }
            let vc = NovelPageViewController(
                chapterId: preload.detail.id,
                pageIndex: pageIndex,
                slice: preload.slices[pageIndex],
                fullChapterText: preload.detail.content,
                chapterTitle: preload.detail.title,
                totalPages: preload.slices.count,
                horizontalPadding: parent.horizontalPadding,
                palette: parent.palette,
                isBookmarked: false,
                highlightGlobalRange: nil
            )
            attachCallbacks(to: vc)
            return vc
        }

        private func attachCallbacks(to vc: NovelPageViewController) {
            vc.onManualEdit = parent.onManualEdit
            vc.onSendToAGY = parent.onSendToAGY
            vc.onSwipeDownBookmark = parent.onSwipeDownBookmark
            vc.onTapZone = { [weak self, weak vc] zone in
                guard let self, let vc else { return }
                switch zone {
                case .center:
                    self.parent.onToggleOverlay()
                case .left:
                    self.performAnimatedTapTurn(direction: .reverse, from: vc)
                case .right:
                    self.performAnimatedTapTurn(direction: .forward, from: vc)
                }
            }
        }

        /// 点击左侧/右侧时触发与手势一致的真实翻页动画，并支持快速连点队列连续翻页不吞键
        private func performAnimatedTapTurn(direction: UIPageViewController.NavigationDirection, from currentVC: NovelPageViewController) {
            guard let pvc = pageViewController else { return }
            if isUserTransitioning {
                // 动画进行中收到快速连点：记录到队列（最多 6 步），当前页一翻完立刻衔接下一击
                if queuedTapTurns.count < 6 {
                    queuedTapTurns.append(direction)
                }
                return
            }

            let targetVC: NovelPageViewController?
            var crossedToNext: PreloadedChapter? = nil
            var crossedToPrev: PreloadedChapter? = nil
            var targetSameChapterPage: Int? = nil

            if direction == .forward {
                if currentVC.chapterId == parent.chapterId && currentVC.pageIndex + 1 < parent.slices.count {
                    let nextIdx = currentVC.pageIndex + 1
                    targetVC = makeVC(for: nextIdx)
                    targetSameChapterPage = nextIdx
                } else if parent.hasNextChapter {
                    if let next = parent.nextPreload, !next.slices.isEmpty {
                        targetVC = makeAdjacentVC(preload: next, pageIndex: 0)
                        crossedToNext = next
                    } else {
                        queuedTapTurns.removeAll()
                        parent.onNeedNextChapter()
                        return
                    }
                } else {
                    queuedTapTurns.removeAll()
                    return
                }
            } else {
                if currentVC.chapterId == parent.chapterId && currentVC.pageIndex > 0 {
                    let prevIdx = currentVC.pageIndex - 1
                    targetVC = makeVC(for: prevIdx)
                    targetSameChapterPage = prevIdx
                } else if parent.hasPreviousChapter {
                    if let prev = parent.prevPreload, !prev.slices.isEmpty {
                        targetVC = makeAdjacentVC(preload: prev, pageIndex: prev.slices.count - 1)
                        crossedToPrev = prev
                    } else {
                        queuedTapTurns.removeAll()
                        parent.onNeedPreviousChapter()
                        return
                    }
                } else {
                    queuedTapTurns.removeAll()
                    return
                }
            }

            guard let nextFrontVC = targetVC else { return }

            let viewControllersToSet: [UIViewController]
            if pvc.isDoubleSided {
                // UIKit 规范：spineLocation == .min 且 isDoubleSided == true 且 animated == true 时必须传入 [新正面, 纸背] 两个控制器
                let backVC: PageBacksideViewController
                if direction == .forward {
                    backVC = makeBacksideVC(for: currentVC)
                } else {
                    nextFrontVC.view.frame = pvc.view.bounds
                    nextFrontVC.view.layoutIfNeeded()
                    backVC = makeBacksideVC(for: nextFrontVC)
                }
                viewControllersToSet = [nextFrontVC, backVC]
            } else {
                viewControllersToSet = [nextFrontVC]
            }

            isUserTransitioning = true
            pendingReloadAfterTransition = false
            // 略微加快点击翻页节奏（连点队列积压时更轻快），既保留清晰翻页动画又跟手爽快
            pvc.view.layer.speed = queuedTapTurns.isEmpty ? 1.65 : 2.35
            pvc.setViewControllers(viewControllersToSet, direction: direction, animated: true) { [weak self, weak pvc] completed in
                guard let self else { return }
                pvc?.view.layer.speed = 1.0
                self.isUserTransitioning = false
                if completed {
                    if let next = crossedToNext {
                        self.recordPreloadedSnapshot(preload: next, styleSignature: self.parent.styleSignature)
                        self.parent.onNeedNextChapter()
                    } else if let prev = crossedToPrev {
                        self.recordPreloadedSnapshot(preload: prev, styleSignature: self.parent.styleSignature)
                        self.parent.onNeedPreviousChapter()
                    } else if let samePage = targetSameChapterPage {
                        self.recordSnapshot(for: self.parent, page: samePage)
                        self.parent.currentPage = samePage
                    }
                }

                // 若用户刚才快速连点了多下，立即在下一拍无缝续播队列中的下一次翻页
                if !self.queuedTapTurns.isEmpty, let pvc {
                    let nextDir = self.queuedTapTurns.removeFirst()
                    DispatchQueue.main.async { [weak self, weak pvc] in
                        guard let self, let pvc, !self.isUserTransitioning,
                              let activeVC = pvc.viewControllers?.first as? NovelPageViewController else { return }
                        self.performAnimatedTapTurn(direction: nextDir, from: activeVC)
                    }
                    return
                }

                if self.pendingReloadAfterTransition, let pvc {
                    self.pendingReloadAfterTransition = false
                    let safePage = max(0, min(self.parent.currentPage, max(0, self.parent.slices.count - 1)))
                    DispatchQueue.main.async { [weak self, weak pvc] in
                        guard let self, let pvc, !self.isUserTransitioning else { return }
                        if self.needsReload(pvc: pvc, parent: self.parent, safePage: safePage) {
                            self.applyReload(pvc: pvc, safePage: safePage)
                        }
                    }
                }
            }
        }

        private func makeBacksideVC(for frontVC: NovelPageViewController, targetChapterId: String? = nil) -> PageBacksideViewController {
            PageBacksideViewController(
                chapterId: targetChapterId ?? frontVC.chapterId,
                pageIndex: frontVC.pageIndex,
                sourceView: frontVC.view,
                isDark: parent.isDark,
                palette: parent.palette
            )
        }

        func pageViewController(_ pageViewController: UIPageViewController, viewControllerBefore viewController: UIViewController) -> UIViewController? {
            if let backVC = viewController as? PageBacksideViewController {
                if backVC.chapterId == parent.chapterId, backVC.pageIndex >= 0, backVC.pageIndex < parent.slices.count {
                    return makeVC(for: backVC.pageIndex)
                }
                if let prev = parent.prevPreload, backVC.chapterId == prev.detail.id, !prev.slices.isEmpty {
                    let lastIdx = max(0, min(backVC.pageIndex, prev.slices.count - 1))
                    return makeAdjacentVC(preload: prev, pageIndex: lastIdx)
                }
                if backVC.pageIndex < 0 && parent.hasPreviousChapter {
                    return ChapterEdgeTransitionVC(direction: .previous, palette: parent.palette)
                }
                return nil
            }
            guard let vc = viewController as? NovelPageViewController else { return nil }
            if pageViewController.isDoubleSided {
                if vc.chapterId == parent.chapterId && vc.pageIndex > 0, let prevFront = makeVC(for: vc.pageIndex - 1) {
                    prevFront.view.frame = vc.view.bounds
                    prevFront.view.layoutIfNeeded()
                    return makeBacksideVC(for: prevFront)
                }
                if vc.chapterId == parent.chapterId && vc.pageIndex == 0 && parent.hasPreviousChapter {
                    if let prev = parent.prevPreload, !prev.slices.isEmpty,
                       let prevLast = makeAdjacentVC(preload: prev, pageIndex: prev.slices.count - 1) {
                        prevLast.view.frame = vc.view.bounds
                        prevLast.view.layoutIfNeeded()
                        return makeBacksideVC(for: prevLast, targetChapterId: prev.detail.id)
                    }
                    return PageBacksideViewController(chapterId: "__prev__", pageIndex: -1, sourceView: nil, isDark: parent.isDark, palette: parent.palette)
                }
                return nil
            } else {
                if vc.chapterId == parent.chapterId && vc.pageIndex > 0 {
                    return makeVC(for: vc.pageIndex - 1)
                }
                if vc.chapterId == parent.chapterId && vc.pageIndex == 0 && parent.hasPreviousChapter {
                    if let prev = parent.prevPreload, !prev.slices.isEmpty {
                        return makeAdjacentVC(preload: prev, pageIndex: prev.slices.count - 1)
                    }
                    return ChapterEdgeTransitionVC(direction: .previous, palette: parent.palette)
                }
                return nil
            }
        }

        func pageViewController(_ pageViewController: UIPageViewController, viewControllerAfter viewController: UIViewController) -> UIViewController? {
            if let backVC = viewController as? PageBacksideViewController {
                if backVC.chapterId == parent.chapterId {
                    let nextIdx = backVC.pageIndex + 1
                    if nextIdx >= 0 && nextIdx < parent.slices.count {
                        return makeVC(for: nextIdx)
                    }
                    if parent.hasNextChapter {
                        if let next = parent.nextPreload, !next.slices.isEmpty {
                            return makeAdjacentVC(preload: next, pageIndex: 0)
                        }
                        return ChapterEdgeTransitionVC(direction: .next, palette: parent.palette)
                    }
                }
                return nil
            }
            guard let vc = viewController as? NovelPageViewController else { return nil }
            if pageViewController.isDoubleSided {
                if vc.chapterId == parent.chapterId && (vc.pageIndex + 1 < parent.slices.count || parent.hasNextChapter) {
                    return makeBacksideVC(for: vc)
                }
                return nil
            } else {
                if vc.chapterId == parent.chapterId && vc.pageIndex + 1 < parent.slices.count {
                    return makeVC(for: vc.pageIndex + 1)
                }
                if vc.chapterId == parent.chapterId && parent.hasNextChapter {
                    if let next = parent.nextPreload, !next.slices.isEmpty {
                        return makeAdjacentVC(preload: next, pageIndex: 0)
                    }
                    return ChapterEdgeTransitionVC(direction: .next, palette: parent.palette)
                }
                return nil
            }
        }

        func pageViewController(_ pageViewController: UIPageViewController, willTransitionTo pendingViewControllers: [UIViewController]) {
            isUserTransitioning = true
        }

        func pageViewController(_ pageViewController: UIPageViewController, didFinishAnimating finished: Bool, previousViewControllers: [UIViewController], transitionCompleted completed: Bool) {
            isUserTransitioning = false
            if completed {
                if let currentVC = pageViewController.viewControllers?.first as? NovelPageViewController {
                    if let next = parent.nextPreload, currentVC.chapterId == next.detail.id {
                        // 无缝翻入下一章第一页：先对齐快照，避免 updateUIViewController 二次重载导致闪烁
                        pendingReloadAfterTransition = false
                        recordPreloadedSnapshot(preload: next, styleSignature: parent.styleSignature)
                        parent.onNeedNextChapter()
                        return
                    }
                    if let prev = parent.prevPreload, currentVC.chapterId == prev.detail.id {
                        // 无缝翻回上一章最后一页：先对齐快照，零闪烁切章
                        pendingReloadAfterTransition = false
                        recordPreloadedSnapshot(preload: prev, styleSignature: parent.styleSignature)
                        parent.onNeedPreviousChapter()
                        return
                    }
                    parent.currentPage = currentVC.pageIndex
                    recordSnapshot(for: parent, page: currentVC.pageIndex)
                } else if let edgeVC = pageViewController.viewControllers?.first as? ChapterEdgeTransitionVC {
                    pendingReloadAfterTransition = false
                    DispatchQueue.main.async {
                        switch edgeVC.direction {
                        case .previous:
                            self.parent.onNeedPreviousChapter()
                        case .next:
                            self.parent.onNeedNextChapter()
                        }
                    }
                    return
                }
            }
            if pendingReloadAfterTransition {
                pendingReloadAfterTransition = false
                let safePage = max(0, min(parent.currentPage, max(0, parent.slices.count - 1)))
                DispatchQueue.main.async { [weak self, weak pageViewController] in
                    guard let self, let pvc = pageViewController, !self.isUserTransitioning else { return }
                    if self.needsReload(pvc: pvc, parent: self.parent, safePage: safePage) {
                        self.applyReload(pvc: pvc, safePage: safePage)
                    }
                }
            }
        }
    }
}

/// 仿真翻页纸背控制器：在黑夜模式下渲染深暗纸张色+微弱镜像背透字，消除白背
private final class PageBacksideViewController: UIViewController {
    let chapterId: String
    let pageIndex: Int
    private let snapshotImage: UIImage?
    private let backColor: UIColor

    init(chapterId: String, pageIndex: Int, sourceView: UIView?, isDark: Bool, palette: AntigravityPalette) {
        self.chapterId = chapterId
        self.pageIndex = pageIndex
        self.backColor = isDark ? UIColor(hex: 0x161617) : UIColor(hex: 0xEFEFF2)
        if let sourceView, sourceView.bounds.width > 0, sourceView.bounds.height > 0 {
            // 使用 1x 缩放渲染纸背透印，渲染像素减少 9 倍，大幅提升翻页起手灵敏度
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1.0
            format.opaque = true
            let renderer = UIGraphicsImageRenderer(bounds: sourceView.bounds, format: format)
            self.snapshotImage = renderer.image { ctx in
                sourceView.layer.render(in: ctx.cgContext)
            }
        } else {
            self.snapshotImage = nil
        }
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = backColor
        if let snapshotImage {
            let iv = UIImageView(image: snapshotImage)
            iv.frame = view.bounds
            iv.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            iv.contentMode = .scaleToFill
            // 水平镜像并调低透明度模拟真实纸张背面透印
            iv.transform = CGAffineTransform(scaleX: -1, y: 1)
            iv.alpha = 0.14
            view.addSubview(iv)
        }
    }
}

private final class ChapterEdgeTransitionVC: UIViewController {
    enum Direction {
        case previous
        case next
    }

    let direction: Direction
    private let palette: AntigravityPalette

    init(direction: Direction, palette: AntigravityPalette) {
        self.direction = direction
        self.palette = palette
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = palette.uiBgCanvas
        let label = UILabel()
        label.text = direction == .previous ? "正在切换上一章..." : "正在切换下一章..."
        label.textColor = palette.uiTextSecondary
        label.font = .systemFont(ofSize: 15, weight: .medium)
        label.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(label)
        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            label.centerYAnchor.constraint(equalTo: view.centerYAnchor),
        ])
    }
}
