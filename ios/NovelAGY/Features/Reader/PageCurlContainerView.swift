import SwiftUI
import UIKit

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

        func needsReload(pvc: UIPageViewController, parent p: PageCurlContainerView, safePage: Int) -> Bool {
            let bmFlag = p.isCurrentPageBookmarked(safePage)
            let hiSig = p.highlightGlobalRange.map { "\($0.location)-\($0.length)" } ?? ""
            guard let currentVC = pvc.viewControllers?.first as? NovelPageViewController else {
                return true
            }
            return currentVC.pageIndex != safePage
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
            vc.onManualEdit = parent.onManualEdit
            vc.onSendToAGY = parent.onSendToAGY
            vc.onSwipeDownBookmark = parent.onSwipeDownBookmark
            vc.onTapZone = { [weak self, weak vc] zone in
                guard let self, let vc else { return }
                switch zone {
                case .center:
                    self.parent.onToggleOverlay()
                case .left:
                    if vc.pageIndex > 0 {
                        self.parent.currentPage = vc.pageIndex - 1
                    } else if self.parent.hasPreviousChapter {
                        self.parent.onNeedPreviousChapter()
                    }
                case .right:
                    if vc.pageIndex + 1 < self.parent.slices.count {
                        self.parent.currentPage = vc.pageIndex + 1
                    } else if self.parent.hasNextChapter {
                        self.parent.onNeedNextChapter()
                    }
                }
            }
            return vc
        }

        private func makeBacksideVC(for frontVC: NovelPageViewController) -> PageBacksideViewController {
            PageBacksideViewController(
                pageIndex: frontVC.pageIndex,
                sourceView: frontVC.view,
                isDark: parent.isDark,
                palette: parent.palette
            )
        }

        func pageViewController(_ pageViewController: UIPageViewController, viewControllerBefore viewController: UIViewController) -> UIViewController? {
            if let backVC = viewController as? PageBacksideViewController {
                if backVC.pageIndex >= 0 && backVC.pageIndex < parent.slices.count {
                    return makeVC(for: backVC.pageIndex)
                }
                if backVC.pageIndex < 0 && parent.hasPreviousChapter {
                    return ChapterEdgeTransitionVC(direction: .previous, palette: parent.palette)
                }
                return nil
            }
            guard let vc = viewController as? NovelPageViewController else { return nil }
            if pageViewController.isDoubleSided {
                if vc.pageIndex > 0, let prevFront = makeVC(for: vc.pageIndex - 1) {
                    prevFront.view.frame = vc.view.bounds
                    prevFront.view.layoutIfNeeded()
                    return makeBacksideVC(for: prevFront)
                }
                if parent.hasPreviousChapter {
                    return PageBacksideViewController(pageIndex: -1, sourceView: nil, isDark: parent.isDark, palette: parent.palette)
                }
                return nil
            } else {
                if vc.pageIndex > 0 {
                    return makeVC(for: vc.pageIndex - 1)
                }
                if parent.hasPreviousChapter {
                    return ChapterEdgeTransitionVC(direction: .previous, palette: parent.palette)
                }
                return nil
            }
        }

        func pageViewController(_ pageViewController: UIPageViewController, viewControllerAfter viewController: UIViewController) -> UIViewController? {
            if let backVC = viewController as? PageBacksideViewController {
                let nextIdx = backVC.pageIndex + 1
                if nextIdx >= 0 && nextIdx < parent.slices.count {
                    return makeVC(for: nextIdx)
                }
                if parent.hasNextChapter {
                    return ChapterEdgeTransitionVC(direction: .next, palette: parent.palette)
                }
                return nil
            }
            guard let vc = viewController as? NovelPageViewController else { return nil }
            if pageViewController.isDoubleSided {
                if vc.pageIndex + 1 < parent.slices.count || parent.hasNextChapter {
                    return makeBacksideVC(for: vc)
                }
                return nil
            } else {
                if vc.pageIndex + 1 < parent.slices.count {
                    return makeVC(for: vc.pageIndex + 1)
                }
                if parent.hasNextChapter {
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
    let pageIndex: Int
    private let snapshotImage: UIImage?
    private let backColor: UIColor

    init(pageIndex: Int, sourceView: UIView?, isDark: Bool, palette: AntigravityPalette) {
        self.pageIndex = pageIndex
        self.backColor = isDark ? UIColor(hex: 0x161617) : UIColor(hex: 0xEFEFF2)
        if let sourceView, sourceView.bounds.width > 0, sourceView.bounds.height > 0 {
            let renderer = UIGraphicsImageRenderer(bounds: sourceView.bounds)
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
