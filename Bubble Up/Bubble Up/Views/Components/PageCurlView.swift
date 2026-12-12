import SwiftUI
import UIKit

/// Apple Books style page-turn container.
///
/// SwiftUI has no page-curl transition, so this wraps `UIPageViewController`
/// with `.pageCurl` and hosts each SwiftUI page in a `UIHostingController`.
/// Swiping/dragging curls the page and tapping near the left or right edge
/// turns it (the default page-curl gestures).
///
/// Hosted pages do not inherit custom environment values or objects from the
/// surrounding SwiftUI hierarchy (system traits such as color scheme and
/// Dynamic Type do flow through UIKit). Capture what a page needs in the
/// `content` closure instead of reading it from the environment.
struct PageCurlView<Page: View>: UIViewControllerRepresentable {
    let pageCount: Int
    @Binding var currentPage: Int
    let content: (Int) -> Page

    init(
        pageCount: Int,
        currentPage: Binding<Int>,
        @ViewBuilder content: @escaping (Int) -> Page
    ) {
        self.pageCount = pageCount
        self._currentPage = currentPage
        self.content = content
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIViewController(context: Context) -> PageCurlViewController {
        let controller = PageCurlViewController(
            transitionStyle: .pageCurl,
            navigationOrientation: .horizontal,
            options: nil
        )
        controller.view.backgroundColor = pageCurlBackgroundColor()
        controller.dataSource = context.coordinator
        controller.delegate = context.coordinator
        context.coordinator.showInitialPage(in: controller)
        return controller
    }

    func updateUIViewController(_ controller: PageCurlViewController, context: Context) {
        context.coordinator.parent = self
        context.coordinator.sync(controller)
    }

    // MARK: - Coordinator

    final class Coordinator: NSObject, UIPageViewControllerDataSource, UIPageViewControllerDelegate {
        var parent: PageCurlView

        /// Hosting controllers for the visible page and its direct neighbours.
        private var hosts: [Int: UIHostingController<PageCurlPageContainer<Page>>] = [:]
        /// Index of the page the page view controller is showing (or animating to).
        private var displayedIndex: Int?
        private var isTransitioning = false

        init(parent: PageCurlView) {
            self.parent = parent
            super.init()
        }

        func showInitialPage(in controller: UIPageViewController) {
            guard parent.pageCount > 0 else { return }
            let start = clamped(parent.currentPage)
            guard let pageHost = host(for: start) else { return }
            displayedIndex = start
            controller.setViewControllers([pageHost], direction: .forward, animated: false)
        }

        /// Pushes the latest SwiftUI content into the live pages and follows
        /// external changes of the `currentPage` binding. Existing hosting
        /// controllers are reused, so the reader's position is never reset.
        func sync(_ controller: UIPageViewController) {
            let count = parent.pageCount

            for (index, pageHost) in hosts where index < count {
                pageHost.rootView = rootView(for: index)
            }
            hosts = hosts.filter { $0.key < count }

            guard count > 0 else { return }

            let target = clamped(parent.currentPage)
            if target != parent.currentPage {
                // The binding points past the end (pages were removed). Writing
                // state during a view update is not allowed, so defer it.
                let binding = parent.$currentPage
                Task { @MainActor in
                    binding.wrappedValue = target
                }
            }

            guard !isTransitioning,
                  target != displayedIndex,
                  let pageHost = host(for: target) else { return }

            let direction: UIPageViewController.NavigationDirection =
                target >= (displayedIndex ?? 0) ? .forward : .reverse
            let animated = displayedIndex != nil
                && controller.view.window != nil
                && !UIAccessibility.isReduceMotionEnabled

            displayedIndex = target
            isTransitioning = animated
            controller.setViewControllers([pageHost], direction: direction, animated: animated) { [weak self] _ in
                self?.isTransitioning = false
                self?.pruneHosts()
            }
        }

        // MARK: Pages

        private func clamped(_ index: Int) -> Int {
            min(max(index, 0), max(parent.pageCount - 1, 0))
        }

        private func rootView(for index: Int) -> PageCurlPageContainer<Page> {
            PageCurlPageContainer(content: parent.content(index))
        }

        private func host(for index: Int) -> UIHostingController<PageCurlPageContainer<Page>>? {
            guard index >= 0, index < parent.pageCount else { return nil }
            if let existing = hosts[index] { return existing }

            let pageHost = UIHostingController(rootView: rootView(for: index))
            // Opaque backing so the reverse of a curling page never shows through.
            pageHost.view.backgroundColor = pageCurlBackgroundColor()
            pageHost.view.isOpaque = true
            hosts[index] = pageHost
            return pageHost
        }

        private func index(of viewController: UIViewController?) -> Int? {
            guard let viewController else { return nil }
            return hosts.first { $0.value === viewController }?.key
        }

        /// Keeps only the visible page and its neighbours alive.
        private func pruneHosts() {
            guard let displayedIndex else { return }
            hosts = hosts.filter { abs($0.key - displayedIndex) <= 1 }
        }

        // MARK: UIPageViewControllerDataSource

        func pageViewController(
            _ pageViewController: UIPageViewController,
            viewControllerBefore viewController: UIViewController
        ) -> UIViewController? {
            guard let current = index(of: viewController) else { return nil }
            return host(for: current - 1)
        }

        func pageViewController(
            _ pageViewController: UIPageViewController,
            viewControllerAfter viewController: UIViewController
        ) -> UIViewController? {
            guard let current = index(of: viewController) else { return nil }
            return host(for: current + 1)
        }

        // MARK: UIPageViewControllerDelegate

        func pageViewController(
            _ pageViewController: UIPageViewController,
            willTransitionTo pendingViewControllers: [UIViewController]
        ) {
            isTransitioning = true
        }

        func pageViewController(
            _ pageViewController: UIPageViewController,
            didFinishAnimating finished: Bool,
            previousViewControllers: [UIViewController],
            transitionCompleted completed: Bool
        ) {
            isTransitioning = false
            if let shown = index(of: pageViewController.viewControllers?.first) {
                displayedIndex = shown
                if parent.currentPage != shown {
                    parent.currentPage = shown
                }
            }
            pruneHosts()
        }
    }
}

// MARK: - Page Container

/// Gives every hosted page an opaque, full-size app background.
struct PageCurlPageContainer<Content: View>: View {
    let content: Content
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .background(Color.bubbleUpBackground(for: colorScheme))
    }
}

// MARK: - Page View Controller

/// `UIPageViewController` whose page-turn pans win over the enclosing
/// navigation controller's swipe-back gestures. Without this, swiping back a
/// page can pop the whole screen. On the first page the page-turn pan does not
/// begin (there is no previous page), so swipe-back still works there.
final class PageCurlViewController: UIPageViewController {
    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        prioritizePageTurnsOverNavigationPop()
    }

    private func prioritizePageTurnsOverNavigationPop() {
        guard let navigationController else { return }
        let candidates: [UIGestureRecognizer?] = [
            navigationController.interactivePopGestureRecognizer,
            navigationController.interactiveContentPopGestureRecognizer
        ]
        let popRecognizers = candidates.compactMap { $0 }
        let pagePans = gestureRecognizers.filter { $0 is UIPanGestureRecognizer }

        for pop in popRecognizers {
            for pan in pagePans {
                pop.require(toFail: pan)
            }
        }
    }
}

// MARK: - Background

/// App background as a trait-resolving `UIColor`, so UIKit-owned surfaces
/// follow light/dark changes without a SwiftUI update pass.
private func pageCurlBackgroundColor() -> UIColor {
    let light = UIColor(BubbleUpTheme.background)
    let dark = UIColor(BubbleUpTheme.backgroundDark)
    return UIColor { traits in
        traits.userInterfaceStyle == .dark ? dark : light
    }
}
