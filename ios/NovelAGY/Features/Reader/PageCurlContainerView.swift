import SwiftUI
import UIKit

struct PageCurlContainerView: UIViewControllerRepresentable {
    let slices: [PageSlice]
    let fullChapterText: String
    let chapterTitle: String
    @Binding var currentPage: Int
    let transitionMode: PageTransitionMode
    let horizontalPadding: CGFloat
    let palette: AntigravityPalette

    let onNeedPreviousChapter: () -> Void
    let onNeedNextChapter: () -> Void
    let onToggleOverlay: () -> Void
    let onManualEdit: (TextSelectionPayload) -> Void
    let onSendToAGY: (TextSelectionPayload) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeUIViewController(context: Context) -> UIPageViewController {
        let style: UIPageViewController.TransitionStyle = (transitionMode == .curl) ? .pageCurl : .scroll
        let pvc = UIPageViewController(transitionStyle: style, navigationOrientation: .horizontal)
        pvc.dataSource = context.coordinator
        pvc.delegate = context.coordinator
        pvc.view.backgroundColor = palette.uiBgCanvas
        if let firstVC = context.coordinator.makeVC(for: currentPage) {
            pvc.setViewControllers([firstVC], direction: .forward, animated: false)
        }
        return pvc
    }

    func updateUIViewController(_ pvc: UIPageViewController, context: Context) {
        context.coordinator.parent = self
        pvc.view.backgroundColor = palette.uiBgCanvas
        let safePage = max(0, min(currentPage, max(0, slices.count - 1)))
        if let currentVC = pvc.viewControllers?.first as? NovelPageViewController {
            let needsReload = currentVC.pageIndex != safePage || context.coordinator.lastContentHash != fullChapterText.hashValue || context.coordinator.lastSliceCount != slices.count || context.coordinator.lastPaletteBg != palette.uiBgCanvas
            if needsReload, let targetVC = context.coordinator.makeVC(for: safePage) {
                let dir: UIPageViewController.NavigationDirection = (safePage >= currentVC.pageIndex) ? .forward : .reverse
                pvc.setViewControllers([targetVC], direction: dir, animated: false)
            }
        } else if let targetVC = context.coordinator.makeVC(for: safePage) {
            pvc.setViewControllers([targetVC], direction: .forward, animated: false)
        }
        context.coordinator.lastContentHash = fullChapterText.hashValue
        context.coordinator.lastSliceCount = slices.count
        context.coordinator.lastPaletteBg = palette.uiBgCanvas
    }

    final class Coordinator: NSObject, UIPageViewControllerDataSource, UIPageViewControllerDelegate {
        var parent: PageCurlContainerView
        var lastContentHash: Int = 0
        var lastSliceCount: Int = 0
        var lastPaletteBg: UIColor = .clear

        init(_ parent: PageCurlContainerView) {
            self.parent = parent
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
                palette: parent.palette
            )
            vc.onManualEdit = parent.onManualEdit
            vc.onSendToAGY = parent.onSendToAGY
            vc.onTapZone = { [weak self, weak vc] zone in
                guard let self, let vc else { return }
                switch zone {
                case .center:
                    self.parent.onToggleOverlay()
                case .left:
                    if vc.pageIndex > 0 {
                        self.parent.currentPage = vc.pageIndex - 1
                    } else {
                        self.parent.onNeedPreviousChapter()
                    }
                case .right:
                    if vc.pageIndex + 1 < self.parent.slices.count {
                        self.parent.currentPage = vc.pageIndex + 1
                    } else {
                        self.parent.onNeedNextChapter()
                    }
                }
            }
            return vc
        }

        func pageViewController(_ pageViewController: UIPageViewController, viewControllerBefore viewController: UIViewController) -> UIViewController? {
            guard let vc = viewController as? NovelPageViewController else { return nil }
            if vc.pageIndex > 0 {
                return makeVC(for: vc.pageIndex - 1)
            }
            return nil
        }

        func pageViewController(_ pageViewController: UIPageViewController, viewControllerAfter viewController: UIViewController) -> UIViewController? {
            guard let vc = viewController as? NovelPageViewController else { return nil }
            if vc.pageIndex + 1 < parent.slices.count {
                return makeVC(for: vc.pageIndex + 1)
            }
            return nil
        }

        func pageViewController(_ pageViewController: UIPageViewController, didFinishAnimating finished: Bool, previousViewControllers: [UIViewController], transitionCompleted completed: Bool) {
            if completed, let currentVC = pageViewController.viewControllers?.first as? NovelPageViewController {
                parent.currentPage = currentVC.pageIndex
            }
        }
    }
}
