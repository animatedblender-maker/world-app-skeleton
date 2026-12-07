import QuartzCore
import SwiftUI
import UIKit

// MARK: - Platform-style Sparks pager (TikTok / IG / Shorts)
//
// SwiftUI ScrollView + GeometryReader reflows when fullScreenCover / status bar / safe
// area settles → “full screen → crops under notch → plays”.
//
// Other apps use UICollectionView with:
//   • contentInsetAdjustmentBehavior = .never
//   • itemSize = physical screen (locked)
//   • paging enabled
//   • video aspectFill edge-to-edge; chrome is overlay only

struct SparksUIKitPager: UIViewControllerRepresentable {
    @Environment(AppState.self) private var appState
    @Binding var posts: [CountryPost]
    @Binding var activeIndex: Int

    var bottomInset: CGFloat = 28
    var showsOpenPostAction = false
    var viewerCountryCode: String? = nil
    var isScrollEnabled: Bool = true
    var onNearEnd: (() -> Void)? = nil
    var onNearStart: (() -> Void)? = nil
    var onOpenComments: ((String) -> Void)? = nil
    var onLikeToggle: ((CountryPost) -> Void)? = nil
    var onOpenPost: ((CountryPost) -> Void)? = nil
    /// Swipe / grab right to close Sparks (YouTube / IG style).
    var onDismiss: (() -> Void)? = nil
    /// Feed→Sparks: seed the first page as mid-clip continue (one-shot).
    var continueFromFeedPostID: String? = nil

    func makeUIViewController(context: Context) -> SparksPagerViewController {
        let vc = SparksPagerViewController()
        vc.coordinator = context.coordinator
        context.coordinator.controller = vc
        context.coordinator.appState = appState
        vc.apply(
            posts: posts,
            activeIndex: activeIndex,
            bottomInset: bottomInset,
            showsOpenPostAction: showsOpenPostAction,
            viewerCountryCode: viewerCountryCode,
            isScrollEnabled: isScrollEnabled,
            appState: appState,
            continueFromFeedPostID: continueFromFeedPostID
        )
        return vc
    }

    func updateUIViewController(_ vc: SparksPagerViewController, context: Context) {
        context.coordinator.parent = self
        context.coordinator.appState = appState
        vc.coordinator = context.coordinator
        vc.apply(
            posts: posts,
            activeIndex: activeIndex,
            bottomInset: bottomInset,
            showsOpenPostAction: showsOpenPostAction,
            viewerCountryCode: viewerCountryCode,
            isScrollEnabled: isScrollEnabled,
            appState: appState,
            continueFromFeedPostID: continueFromFeedPostID
        )
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    final class Coordinator {
        var parent: SparksUIKitPager
        weak var controller: SparksPagerViewController?
        var appState: AppState?

        init(parent: SparksUIKitPager) {
            self.parent = parent
        }

        func setActiveIndex(_ index: Int) {
            guard parent.activeIndex != index else { return }
            // Hop off the UIKit scroll callback — assigning @Binding during view update
            // triggers "Modifying state during view update".
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                guard self.parent.activeIndex != index else { return }
                self.parent.activeIndex = index
            }
        }

        func nearEnd() { parent.onNearEnd?() }
        func nearStart() { parent.onNearStart?() }
        func openComments(_ id: String) { parent.onOpenComments?(id) }
        func likeToggle(_ post: CountryPost) { parent.onLikeToggle?(post) }
        func openPost(_ post: CountryPost) { parent.onOpenPost?(post) }
        func dismissSparks() { parent.onDismiss?() }
    }
}

// MARK: - UIKit controller

final class SparksPagerViewController: UIViewController, UICollectionViewDataSource, UICollectionViewDelegate, UICollectionViewDelegateFlowLayout, UIGestureRecognizerDelegate {
    weak var coordinator: SparksUIKitPager.Coordinator?

    private var posts: [CountryPost] = []
    private var activeIndex: Int = 0
    private var bottomInset: CGFloat = 28
    private var showsOpenPostAction = false
    private var viewerCountryCode: String?
    private var appState: AppState?
    private var focusGeneration: UInt = 1
    private var isApplyingScroll = false
    private var lastPostedIDs: [String] = []
    /// Queue mutations deferred while flinging — apply after settle (butter swipe).
    private var pendingFlingPosts: [CountryPost]?
    private var pendingFlingActiveIndex: Int?
    /// One-shot feed→Sparks continue id (cleared after first active configure).
    private var pendingContinueFromFeedPostID: String?
    /// Keep passing continue=true on reconfigure until the user swipes away.
    private var appliedContinueFromFeedPostID: String?
    /// Right-swipe dismiss (does not fight vertical paging).
    private var dismissPan: UIPanGestureRecognizer?

    private lazy var layout: UICollectionViewFlowLayout = {
        let l = UICollectionViewFlowLayout()
        l.scrollDirection = .vertical
        l.minimumLineSpacing = 0
        l.minimumInteritemSpacing = 0
        l.sectionInset = .zero
        return l
    }()

    private lazy var collectionView: UICollectionView = {
        let cv = UICollectionView(frame: .zero, collectionViewLayout: layout)
        cv.isPagingEnabled = true
        cv.showsVerticalScrollIndicator = false
        cv.showsHorizontalScrollIndicator = false
        cv.backgroundColor = .black
        cv.bounces = true
        cv.alwaysBounceVertical = true
        // THE TikTok/IG key: never inset for safe area / status bar / home indicator.
        cv.contentInsetAdjustmentBehavior = .never
        cv.insetsLayoutMarginsFromSafeArea = false
        cv.dataSource = self
        cv.delegate = self
        cv.register(SparksPageCell.self, forCellWithReuseIdentifier: SparksPageCell.reuseID)
        // Snappier than UIScrollView.fast (0.99) — pages lock sooner like IG Reels.
        cv.decelerationRate = UIScrollView.DecelerationRate(rawValue: 0.985)
        // Prefetch cells so configure + warm-pool claim happen before the page lands.
        cv.isPrefetchingEnabled = true
        cv.prefetchDataSource = self
        // Keep each page’s chrome inside the screen (dock was spilling L/R when false).
        cv.clipsToBounds = true
        // GPU compositing — opaque black avoids offscreen blends during 120 Hz flings.
        cv.isOpaque = true
        cv.layer.drawsAsynchronously = true
        return cv
    }()

    /// ProMotion / frame-timing sampler — independent of AV playback lifecycle.
    private let frameProfiler = SparksFrameProfiler()

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        view.insetsLayoutMarginsFromSafeArea = false
        // Draw under notch / home indicator from first layout pass.
        additionalSafeAreaInsets = .zero

        view.addSubview(collectionView)
        collectionView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            collectionView.topAnchor.constraint(equalTo: view.topAnchor),
            collectionView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            collectionView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            collectionView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])

        // Grab / swipe right → close Sparks (YouTube Shorts / IG Reels style).
        // Simultaneous with vertical paging; `gestureRecognizerShouldBegin` only
        // accepts clearly horizontal rightward pans so up/down paging stays snappy.
        let pan = UIPanGestureRecognizer(target: self, action: #selector(handleDismissPan(_:)))
        pan.delegate = self
        pan.cancelsTouchesInView = false
        pan.maximumNumberOfTouches = 1
        view.addGestureRecognizer(pan)
        dismissPan = pan
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        // Clear any leftover dismiss transform from a prior close (open “hallucination”).
        collectionView.transform = .identity
        view.backgroundColor = .black
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        collectionView.transform = .identity
        view.backgroundColor = .black
        frameProfiler.start(in: view.window?.screen ?? .main)
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        frameProfiler.stopAndReport()
        // Don't leave a half-dismiss transform for the next present.
        collectionView.layer.removeAllAnimations()
        collectionView.transform = .identity
        view.backgroundColor = .black
    }

    // MARK: - Swipe right to close

    @objc private func handleDismissPan(_ g: UIPanGestureRecognizer) {
        let t = g.translation(in: view)
        let v = g.velocity(in: view)
        let w = max(view.bounds.width, 1)

        switch g.state {
        case .changed:
            // Only drag right (closing).
            let x = max(0, t.x)
            let progress = min(1, x / w)
            collectionView.transform = CGAffineTransform(translationX: x, y: 0)
            view.backgroundColor = UIColor.black.withAlphaComponent(max(0.25, 1 - progress * 0.7))
        case .ended, .cancelled, .failed:
            let x = t.x
            // Snappy close — lower distance / velocity thresholds (IG/YT feel).
            let shouldClose = x > w * 0.12 || v.x > 550
            if shouldClose {
                // Kill audio immediately; dismiss cover without waiting for the slide to finish.
                // Hard silence — soft silenceAllBuffered restarts continuing decode into Chat.
                MediaPlaybackCoordinator.shared.silenceAllOffScreenAudio()
                SparkWarmPool.shared.hardSilenceAllBuffered()
                self.coordinator?.dismissSparks()
                UIView.animate(
                    withDuration: 0.12,
                    delay: 0,
                    options: [.curveEaseOut, .beginFromCurrentState, .allowUserInteraction]
                ) {
                    self.collectionView.transform = CGAffineTransform(translationX: w * 1.05, y: 0)
                    self.view.backgroundColor = UIColor.black.withAlphaComponent(0)
                } completion: { _ in
                    self.collectionView.transform = .identity
                    self.view.backgroundColor = .black
                }
            } else {
                UIView.animate(
                    withDuration: 0.16,
                    delay: 0,
                    usingSpringWithDamping: 0.92,
                    initialSpringVelocity: 0.6,
                    options: [.allowUserInteraction, .beginFromCurrentState]
                ) {
                    self.collectionView.transform = .identity
                    self.view.backgroundColor = .black
                }
            }
        default:
            break
        }
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard gestureRecognizer === dismissPan else { return true }
        // Don't steal when comments/share chrome disables scroll (parent sets isScrollEnabled false).
        guard collectionView.isScrollEnabled else { return false }

        // Never start dismiss from the bottom dock — timeline scrub + Like/Chat/Keep/Send
        // are horizontal and must not close Sparks.
        if let pan = dismissPan {
            let loc = pan.location(in: view)
            let h = view.bounds.height
            let dockZone = max(bottomInset + 220, h * 0.34)
            if loc.y >= h - dockZone {
                return false
            }
            // Top progress rail / status area — also leave alone.
            if loc.y < 72 {
                return false
            }
        }

        let v = dismissPan?.velocity(in: view) ?? .zero
        let t = dismissPan?.translation(in: view) ?? .zero
        // Prefer velocity at begin; fall back to small translation sample.
        let dx = abs(v.x) > 20 ? v.x : t.x
        let dy = abs(v.y) > 20 ? v.y : t.y
        // Must be clearly horizontal and rightward — and only on the film, not the dock.
        return dx > 0 && abs(dx) > abs(dy) * 1.25
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
    ) -> Bool {
        // Dismiss must not run beside dock/timeline pans (that closed Sparks mid-scrub).
        if gestureRecognizer === dismissPan { return false }
        return false
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let size = pageSize
        if layout.itemSize != size {
            layout.itemSize = size
            layout.invalidateLayout()
        }
        // Do not fight the user mid-swipe (was resetting offset → "can't scroll").
        guard !isApplyingScroll,
              !collectionView.isDragging,
              !collectionView.isDecelerating,
              !collectionView.isTracking,
              !posts.isEmpty,
              posts.indices.contains(activeIndex)
        else { return }
        let ip = IndexPath(item: activeIndex, section: 0)
        let visible = Set(collectionView.indexPathsForVisibleItems.map(\.item))
        if !visible.contains(activeIndex) {
            isApplyingScroll = true
            collectionView.scrollToItem(at: ip, at: .centeredVertically, animated: false)
            isApplyingScroll = false
        }
    }

    override func viewSafeAreaInsetsDidChange() {
        super.viewSafeAreaInsetsDidChange()
        // Ignore system safe area for paging — video stays edge-to-edge.
        additionalSafeAreaInsets = .zero
        collectionView.contentInset = .zero
        collectionView.scrollIndicatorInsets = .zero
    }

    /// Physical screen — same size for every cell, every layout pass.
    private var pageSize: CGSize {
        let bounds = view.bounds
        if bounds.width > 2, bounds.height > 2 { return bounds.size }
        if let scene = view.window?.windowScene {
            return scene.screen.bounds.size
        }
        return UIScreen.main.bounds.size
    }

    func apply(
        posts: [CountryPost],
        activeIndex: Int,
        bottomInset: CGFloat,
        showsOpenPostAction: Bool,
        viewerCountryCode: String?,
        isScrollEnabled: Bool,
        appState: AppState?,
        continueFromFeedPostID: String? = nil
    ) {
        self.bottomInset = bottomInset
        self.showsOpenPostAction = showsOpenPostAction
        self.viewerCountryCode = viewerCountryCode
        self.appState = appState
        // Only seed once per Sparks open — never re-arm continue after swipe / catalog expand.
        if let continueFromFeedPostID,
           pendingContinueFromFeedPostID == nil,
           appliedContinueFromFeedPostID == nil {
            pendingContinueFromFeedPostID = continueFromFeedPostID
        }
        collectionView.isScrollEnabled = isScrollEnabled

        let ids = posts.map(\.id)
        let dataChanged = ids != lastPostedIDs
        let indexChanged = activeIndex != self.activeIndex
        // Like / unlike / comment counts change without IDs changing — must repaint hearts.
        let engagementChanged = Self.engagementFingerprint(self.posts) != Self.engagementFingerprint(posts)

        // Keep posts array fresh for like counts even without full reload.
        var didPurePrepend = false
        var didPureAppend = false
        var didEndlessRotate = false
        if dataChanged {
            let oldIDs = lastPostedIDs
            let wouldPureAppend = !oldIDs.isEmpty
                && ids.count > oldIDs.count
                && Array(ids.prefix(oldIDs.count)) == oldIDs
            let wouldPurePrepend = !oldIDs.isEmpty
                && ids.count > oldIDs.count
                && Array(ids.suffix(oldIDs.count)) == oldIDs
            // Endless recycle: same IDs, far-behind moved to the tail (keep+moved).
            // reloadData remounted the focused cell and stopped the playing spark mid-clip.
            let endlessRotateDrop = Self.endlessRotateDropCount(from: oldIDs, to: ids)
            // Any collection mutation mid-drag/decelerate freezes the pager — defer.
            if ScrollBudget.isFlinging
                || collectionView.isDragging
                || collectionView.isDecelerating {
                pendingFlingPosts = posts
                pendingFlingActiveIndex = activeIndex
                return
            }
            self.posts = posts
            lastPostedIDs = ids
            // Pure append (catalog expand) — insert rows without remounting the head.
            // Full reload of the first pages was the “first few sparks glitch”.
            if wouldPureAppend {
                let paths = (oldIDs.count..<ids.count).map { IndexPath(item: $0, section: 0) }
                collectionView.performBatchUpdates {
                    collectionView.insertItems(at: paths)
                }
                didPureAppend = true
            } else if wouldPurePrepend {
                // Pure prepend (load earlier) — insert at front + pin content offset so
                // the focused spark never jumps (reloadData used to snap to entry/page 0).
                let insertCount = ids.count - oldIDs.count
                let paths = (0..<insertCount).map { IndexPath(item: $0, section: 0) }
                let pageH = max(pageSize.height, 1)
                let oldOffset = collectionView.contentOffset
                isApplyingScroll = true
                collectionView.performBatchUpdates {
                    collectionView.insertItems(at: paths)
                } completion: { [weak self] _ in
                    guard let self else { return }
                    self.collectionView.setContentOffset(
                        CGPoint(x: oldOffset.x, y: oldOffset.y + CGFloat(insertCount) * pageH),
                        animated: false
                    )
                    self.isApplyingScroll = false
                    self.refreshVisibleCells()
                }
                didPurePrepend = true
            } else if let drop = endlessRotateDrop, drop > 0 {
                let pageH = max(pageSize.height, 1)
                let oldOffset = collectionView.contentOffset
                let deletePaths = (0..<drop).map { IndexPath(item: $0, section: 0) }
                let insertStart = oldIDs.count - drop
                let insertPaths = (insertStart..<oldIDs.count).map { IndexPath(item: $0, section: 0) }
                isApplyingScroll = true
                collectionView.performBatchUpdates {
                    collectionView.deleteItems(at: deletePaths)
                    collectionView.insertItems(at: insertPaths)
                } completion: { [weak self] _ in
                    guard let self else { return }
                    self.collectionView.setContentOffset(
                        CGPoint(x: oldOffset.x, y: max(0, oldOffset.y - CGFloat(drop) * pageH)),
                        animated: false
                    )
                    self.isApplyingScroll = false
                    self.refreshVisibleCells()
                }
                didEndlessRotate = true
            } else {
                collectionView.reloadData()
            }
        } else if !posts.isEmpty {
            self.posts = posts
            // Same IDs — only engagement / metadata flipped (heart, counts).
            if engagementChanged {
                refreshVisibleCells()
            }
        }

        if indexChanged || dataChanged {
            let clamped = min(max(0, activeIndex), max(0, posts.count - 1))
            // Pure append / endless rotate never need scrollToItem (offset already correct).
            // Pure prepend already adjusted contentOffset — do not scrollToItem (that
            // fought the offset pin and snapped back to the entry spark).
            let needScroll: Bool
            if didPureAppend || didPurePrepend || didEndlessRotate {
                needScroll = false
            } else {
                needScroll = indexChanged || (dataChanged && lastPostedIDs.count <= 1)
            }
            self.activeIndex = clamped
            guard !posts.isEmpty else { return }
            // Only rebind visible cells when focus changes — not on every append.
            if indexChanged || didPurePrepend {
                refreshVisibleCells()
            }
            guard needScroll else { return }
            let ip = IndexPath(item: clamped, section: 0)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if self.collectionView.isDragging || self.collectionView.isDecelerating {
                    return
                }
                self.isApplyingScroll = true
                if self.collectionView.numberOfItems(inSection: 0) > clamped {
                    self.collectionView.scrollToItem(at: ip, at: .centeredVertically, animated: false)
                    self.refreshVisibleCells()
                }
                self.isApplyingScroll = false
            }
        }
    }

    /// Detect like/unlike / count-only updates so hearts repaint without reloadData.
    private static func engagementFingerprint(_ posts: [CountryPost]) -> String {
        posts.map {
            "\($0.id):\($0.likedByMe ? 1 : 0):\($0.likeCount):\($0.commentCount):\($0.savedByMe ? 1 : 0)"
        }.joined(separator: "|")
    }

    /// `new == old[drop...] + old[0..<drop]` — endless recycle without remounting focus.
    private static func endlessRotateDropCount(from oldIDs: [String], to newIDs: [String]) -> Int? {
        guard oldIDs.count == newIDs.count, oldIDs.count >= 8 else { return nil }
        let n = oldIDs.count
        // Try common drop sizes first (rotateQueueForEndless keepBehind path).
        let candidates = Array(stride(from: 4, through: min(n - 4, 64), by: 1))
        for drop in candidates {
            var rotated: [String] = []
            rotated.reserveCapacity(n)
            rotated.append(contentsOf: oldIDs[drop..<n])
            rotated.append(contentsOf: oldIDs[0..<drop])
            if rotated == newIDs { return drop }
        }
        return nil
    }

    /// Sticky continue flag for the feed-handoff post until focus leaves that page.
    private func continueFromFeedFlag(for postID: String, isActive: Bool) -> Bool {
        guard isActive else { return false }
        if let pending = pendingContinueFromFeedPostID, pending == postID {
            pendingContinueFromFeedPostID = nil
            appliedContinueFromFeedPostID = postID
            return true
        }
        return appliedContinueFromFeedPostID == postID
    }

    private func refreshVisibleCells() {
        // Only touch focus ±1 — full visible-cell SwiftUI rebuilds were hitching whip flings.
        let lo = max(0, activeIndex - 1)
        let hi = min(posts.count - 1, activeIndex + 1)
        guard lo <= hi else { return }
        for item in lo...hi {
            let ip = IndexPath(item: item, section: 0)
            guard let page = collectionView.cellForItem(at: ip) as? SparksPageCell,
                  posts.indices.contains(item)
            else { continue }
            let post = posts[item]
            let active = item == activeIndex
            page.configure(
                post: post,
                isActive: active,
                focusGeneration: active ? focusGeneration : 0,
                bottomInset: bottomInset,
                showsOpenPostAction: showsOpenPostAction,
                viewerCountryCode: viewerCountryCode,
                appState: appState,
                continueFromFeed: continueFromFeedFlag(for: post.id, isActive: active),
                onLikeToggle: { [weak self] in
                    guard let self, self.posts.indices.contains(item) else { return }
                    self.coordinator?.likeToggle(self.posts[item])
                },
                onOpenPost: { [weak self] in
                    guard let self, self.posts.indices.contains(item) else { return }
                    self.coordinator?.openPost(self.posts[item])
                },
                onOpenComments: { [weak self] in
                    guard let self, self.posts.indices.contains(item) else { return }
                    self.coordinator?.openComments(self.posts[item].id)
                }
            )
        }
    }

    // MARK: UICollectionView

    func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int {
        posts.count
    }

    func collectionView(
        _ collectionView: UICollectionView,
        cellForItemAt indexPath: IndexPath
    ) -> UICollectionViewCell {
        let cell = collectionView.dequeueReusableCell(
            withReuseIdentifier: SparksPageCell.reuseID,
            for: indexPath
        ) as! SparksPageCell
        guard posts.indices.contains(indexPath.item) else { return cell }
        let post = posts[indexPath.item]
        let active = indexPath.item == activeIndex
        let item = indexPath.item
        cell.configure(
            post: post,
            isActive: active,
            focusGeneration: active ? focusGeneration : 0,
            bottomInset: bottomInset,
            showsOpenPostAction: showsOpenPostAction,
            viewerCountryCode: viewerCountryCode,
            appState: appState,
            continueFromFeed: continueFromFeedFlag(for: post.id, isActive: active),
            onLikeToggle: { [weak self] in
                guard let self, self.posts.indices.contains(item) else { return }
                self.coordinator?.likeToggle(self.posts[item])
            },
            onOpenPost: { [weak self] in
                guard let self, self.posts.indices.contains(item) else { return }
                self.coordinator?.openPost(self.posts[item])
            },
            onOpenComments: { [weak self] in
                guard let self, self.posts.indices.contains(item) else { return }
                self.coordinator?.openComments(self.posts[item].id)
            }
        )
        return cell
    }

    func collectionView(
        _ collectionView: UICollectionView,
        layout collectionViewLayout: UICollectionViewLayout,
        sizeForItemAt indexPath: IndexPath
    ) -> CGSize {
        pageSize
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        // Clear fling gate FIRST — otherwise prepare still thinks we're flinging
        // and the next clips never deep-warm (every swipe felt cold).
        ScrollBudget.noteSettled()
        commitPageFromScroll()
        flushPendingFlingApply()
        // Force settled refill (bypasses coalesce) so ±1/±2 are decoding before next fling.
        SparkWarmPool.shared.preparePlayerWindow(
            posts: posts,
            around: activeIndex,
            policy: .settled
        )
        let idx = activeIndex
        // Early-commit skipped recordView while flinging — mark watched now that we settled.
        if posts.indices.contains(idx) {
            let post = posts[idx]
            DispatchQueue.main.async {
                Task { await PostsService.shared.recordView(post) }
            }
        }
        let nearTail = idx >= max(0, posts.count - 24)
        let nearHead = idx <= 2
        if nearTail || nearHead {
            DispatchQueue.main.async { [weak self] in
                if nearTail { self?.coordinator?.nearEnd() }
                if nearHead { self?.coordinator?.nearStart() }
            }
        }
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate {
            ScrollBudget.noteSettled()
            commitPageFromScroll()
            flushPendingFlingApply()
            SparkWarmPool.shared.preparePlayerWindow(
                posts: posts,
                around: activeIndex,
                policy: .settled
            )
            if activeIndex >= max(0, posts.count - 24) {
                DispatchQueue.main.async { [weak self] in
                    self?.coordinator?.nearEnd()
                }
            }
        }
    }

    /// Apply queue expands that were deferred mid-fling.
    private func flushPendingFlingApply() {
        guard let pending = pendingFlingPosts else { return }
        let idx = pendingFlingActiveIndex ?? activeIndex
        pendingFlingPosts = nil
        pendingFlingActiveIndex = nil
        apply(
            posts: pending,
            activeIndex: idx,
            bottomInset: bottomInset,
            showsOpenPostAction: showsOpenPostAction,
            viewerCountryCode: viewerCountryCode,
            isScrollEnabled: collectionView.isScrollEnabled,
            appState: appState,
            continueFromFeedPostID: nil
        )
    }

    func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
        commitPageFromScroll()
    }

    /// Critical: when a page leaves the viewport, force isActive=false so it cannot
    /// resume audio when comments overlay posts “resume after interrupt”.
    func collectionView(
        _ collectionView: UICollectionView,
        didEndDisplaying cell: UICollectionViewCell,
        forItemAt indexPath: IndexPath
    ) {
        guard let page = cell as? SparksPageCell else { return }
        // Never leave a non-focused cell “active” in the hosting tree.
        if indexPath.item != activeIndex {
            page.deactivateAudio()
        }
        // Cell is off-screen — safe to rewind parked buffer to t=0 for the next claim.
        // Doing this on commitPage while still visible flashed the watched spark’s first frame.
        if posts.indices.contains(indexPath.item) {
            SparkWarmPool.shared.rewindParkedForReuse(postID: posts[indexPath.item].id)
        } else if let id = page.lastDisplayedPostID {
            SparkWarmPool.shared.rewindParkedForReuse(postID: id)
        }
    }

    func collectionView(
        _ collectionView: UICollectionView,
        willDisplay cell: UICollectionViewCell,
        forItemAt indexPath: IndexPath
    ) {
        guard let page = cell as? SparksPageCell,
              posts.indices.contains(indexPath.item) else { return }
        let post = posts[indexPath.item]
        let active = indexPath.item == activeIndex
        page.configure(
            post: post,
            isActive: active,
            focusGeneration: active ? focusGeneration : 0,
            bottomInset: bottomInset,
            showsOpenPostAction: showsOpenPostAction,
            viewerCountryCode: viewerCountryCode,
            appState: appState,
            continueFromFeed: continueFromFeedFlag(for: post.id, isActive: active),
            onLikeToggle: { [weak self] in
                self?.coordinator?.likeToggle(post)
            },
            onOpenPost: { [weak self] in
                self?.coordinator?.openPost(post)
            },
            onOpenComments: { [weak self] in
                self?.coordinator?.openComments(post.id)
            }
        )
        // Always keep the next pages first-frame ready — mid-fling uses flingProtect
        // (deep next N); settled uses full ahead. Also deep-warm the cell about to show.
        SparkWarmPool.shared.preparePlayerWindow(
            posts: posts,
            around: activeIndex,
            policy: ScrollBudget.isFlinging ? .flingProtect : .settled
        )
        if !SparkWarmPool.shared.isReadyAtStart(postID: post.id),
           let url = post.playableVideoURL
            ?? MediaURLResolver.videoURL(for: post) {
            SparkWarmPool.shared.warmSingle(postID: post.id, url: url, deep: true)
        }
        // Queue catalog bulk early — endless scroll must never hit a hard wall.
        // Skip mid-fling so load-more + array mutation don't hitch the pager.
        if !ScrollBudget.isFlinging,
           indexPath.item >= max(0, posts.count - 24) {
            coordinator?.nearEnd()
        }
    }

    private func commitPageFromScroll() {
        guard !isApplyingScroll else { return }
        let h = max(pageSize.height, 1)
        let page = Int(round(collectionView.contentOffset.y / h))
        commitPage(page)
    }

    /// Focus handoff — warm next window first, then silence previous (snappier first frame).
    private func commitPage(_ page: Int) {
        let clamped = min(max(0, page), max(0, posts.count - 1))
        guard clamped != activeIndex else {
            refreshVisibleCells()
            return
        }
        let previousIndex = activeIndex
        // Mid-decelerate early-commit: willEndDragging already ran landing warm —
        // do not storm prepare again (that made whip swipes feel slower than before).
        // Settled commits still force landing so ±1/±2 decode before the next fling.
        if posts.indices.contains(clamped) {
            SparkWarmPool.shared.preparePlayerWindow(
                posts: posts,
                around: clamped,
                policy: ScrollBudget.isFlinging ? .flingProtect : .landing
            )
        }
        PerformanceTelemetry.mark("reel_swipe_start")
        // Deactivate outgoing cell immediately — do not wait for didEndDisplaying
        // (adjacent pages stay visible mid-swipe and can keep ghost audio).
        if previousIndex != clamped,
           let prev = collectionView.cellForItem(
               at: IndexPath(item: previousIndex, section: 0)
           ) as? SparksPageCell {
            prev.deactivateAudio()
        }
        MediaPlaybackCoordinator.shared.silenceForSparkPageChange()
        focusGeneration &+= 1
        // Leaving the feed-handoff page — later reconfigure must restart at t=0.
        if let applied = appliedContinueFromFeedPostID,
           !posts.indices.contains(clamped) || posts[clamped].id != applied {
            appliedContinueFromFeedPostID = nil
        }
        activeIndex = clamped
        coordinator?.setActiveIndex(clamped)
        refreshVisibleCells()

        // Catalog + discovery only when settled — never on mid-fling early-commit.
        guard !ScrollBudget.isFlinging else { return }
        let needsNearEnd = clamped >= max(0, posts.count - 24)
        let needsNearStart = clamped <= 2
        let watchedPost = posts.indices.contains(clamped) ? posts[clamped] : nil
        if needsNearEnd || needsNearStart || watchedPost != nil {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if needsNearEnd { self.coordinator?.nearEnd() }
                if needsNearStart { self.coordinator?.nearStart() }
                if let watchedPost {
                    Task { await PostsService.shared.recordView(watchedPost) }
                }
            }
        }
    }

    // MARK: Scroll budget — keep warm/prefetch off the main thread during fling

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        ScrollBudget.noteScrollActivity(dragging: true)
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        // Continuous drag / deceleration still counts as fling for warm gates.
        if scrollView.isDragging || scrollView.isDecelerating {
            ScrollBudget.noteScrollActivity(
                velocityY: scrollView.panGestureRecognizer.velocity(in: scrollView).y / 1000,
                dragging: scrollView.isDragging
            )
        }
    }

    // MARK: Early snap — commit focus as soon as the target page is known (zero-lag audio).

    func scrollViewWillEndDragging(
        _ scrollView: UIScrollView,
        withVelocity velocity: CGPoint,
        targetContentOffset: UnsafeMutablePointer<CGPoint>
    ) {
        ScrollBudget.noteScrollActivity(velocityY: velocity.y, dragging: false)
        let h = max(pageSize.height, 1)
        let targetPage = Int(round(targetContentOffset.pointee.y / h))
        // Predictive: warm the *destination* from velocity + target offset (not a timer).
        // Skip heavy early-commit on multi-page flicks — DidEndDecelerating commits once.
        if abs(velocity.y) > 0.35 || targetPage != activeIndex {
            if posts.indices.contains(targetPage) {
                SparkWarmPool.shared.preparePlayerWindow(
                    posts: posts,
                    around: targetPage,
                    policy: .landing
                )
                let dest = posts[targetPage]
                if !SparkWarmPool.shared.isReadyAtStart(postID: dest.id),
                   let url = dest.playableVideoURL ?? MediaURLResolver.videoURL(for: dest) {
                    SparkWarmPool.shared.warmSingle(postID: dest.id, url: url, deep: true)
                }
            }
            // ±1 always early-commits. ±2 on a moderate flick claims before settle
            // so page+2 is already decoding when the finger lands.
            let delta = abs(targetPage - activeIndex)
            if delta == 1 || (delta == 2 && abs(velocity.y) > 0.55) {
                commitPage(targetPage)
            }
        }
    }
}

// MARK: - Prefetch (warm AV before cells appear)

extension SparksPagerViewController: UICollectionViewDataSourcePrefetching {
    func collectionView(_ collectionView: UICollectionView, prefetchItemsAt indexPaths: [IndexPath]) {
        // Mid-fling: still warm next 1–2 (flingProtect) — cold skip made whip swipes wait.
        let policy: SparkWarmPool.PreparePolicy = ScrollBudget.isFlinging ? .flingProtect : .settled
        SparkWarmPool.shared.preparePlayerWindow(posts: posts, around: activeIndex, policy: policy)
    }
}

// MARK: - Cell (hosts SwiftUI card edge-to-edge)

private final class SparksPageCell: UICollectionViewCell {
    static let reuseID = "SparksPageCell"

    private var host: UIHostingController<AnyView>?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        contentView.backgroundColor = .black
        // Must clip to the page frame — otherwise ignoresSafeArea overflow draws the
        // Like/Chat/Keep/Send dock stretched past the left/right screen edges.
        clipsToBounds = true
        contentView.clipsToBounds = true
        // No safe-area layout margins on the cell.
        contentView.insetsLayoutMarginsFromSafeArea = false
        insetsLayoutMarginsFromSafeArea = false
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(
        post: CountryPost,
        isActive: Bool,
        focusGeneration: UInt,
        bottomInset: CGFloat,
        showsOpenPostAction: Bool,
        viewerCountryCode: String?,
        appState: AppState?,
        continueFromFeed: Bool = false,
        onLikeToggle: @escaping () -> Void,
        onOpenPost: @escaping () -> Void,
        onOpenComments: @escaping () -> Void
    ) {
        // Activation is applied in place on `pageFocus` so swipe deactivate never remounts AV.
        pageFocus.isActive = isActive
        pageFocus.focusGeneration = focusGeneration
        // Identity excludes isActive/focusGeneration — those must not rebuild the card.
        let identitySig = "\(post.id)|\(Int(bottomInset))|\(showsOpenPostAction ? 1 : 0)|\(continueFromFeed ? 1 : 0)|\(post.likedByMe ? 1 : 0)|\(post.likeCount)|\(post.commentCount)"
        lastPost = post
        lastBottomInset = bottomInset
        lastShowsOpen = showsOpenPostAction
        lastViewer = viewerCountryCode
        lastAppState = appState
        lastContinueFromFeed = continueFromFeed
        lastLike = onLikeToggle
        lastOpen = onOpenPost
        lastComments = onOpenComments
        // Skip identical root rebuilds (SwiftUI thrash = blink + lost swipes).
        if identitySig == lastIdentitySignature, host != nil {
            return
        }
        lastIdentitySignature = identitySig

        var root: AnyView = AnyView(
            ReelsPagerCard(
                post: post,
                pageFocus: pageFocus,
                bottomInset: bottomInset,
                showsOpenPostAction: showsOpenPostAction,
                viewerCountryCode: viewerCountryCode,
                continueFromFeed: continueFromFeed,
                onLikeToggle: onLikeToggle,
                onOpenPost: onOpenPost,
                onOpenComments: onOpenComments
            )
            // Optimistic fill (vertical Sparks); card may switch to fit for wide clips only.
            .environment(\.sparksPlayerFillsFrame, true)
            // Fill the cell only — never `.ignoresSafeArea` here (that spilled the dock L/R).
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        )
        if let appState {
            root = AnyView(root.environment(appState))
        }

        if let host {
            host.rootView = root
            host.view.backgroundColor = .black
            host.view.clipsToBounds = true
            host.additionalSafeAreaInsets = .zero
            host.view.insetsLayoutMarginsFromSafeArea = false
        } else {
            let hc = UIHostingController(rootView: root)
            hc.view.backgroundColor = .black
            hc.view.clipsToBounds = true
            hc.view.insetsLayoutMarginsFromSafeArea = false
            hc.additionalSafeAreaInsets = .zero
            if #available(iOS 16.4, *) {
                // Draw under notch / home indicator — video fills the island area.
                hc.safeAreaRegions = []
            }
            contentView.addSubview(hc.view)
            hc.view.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                hc.view.topAnchor.constraint(equalTo: contentView.topAnchor),
                hc.view.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
                hc.view.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
                hc.view.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            ])
            host = hc
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        clipsToBounds = true
        contentView.clipsToBounds = true
        host?.view.clipsToBounds = true
        host?.view.frame = contentView.bounds
        host?.additionalSafeAreaInsets = .zero
    }

    /// Force isActive=false so off-screen pages cannot keep ghost audio.
    /// Updates focus **in place** — never remount VideoPlayerView (that sought to t=0
    /// while this cell was still sliding off and flashed the watched spark’s first frame).
    func deactivateAudio() {
        pageFocus.isActive = false
        pageFocus.focusGeneration = 0
    }

    /// Stable focus object for the hosted card — never replaced across configures.
    private let pageFocus = SparksPageFocus()
    private var lastPost: CountryPost?
    private var lastBottomInset: CGFloat = 28
    private var lastShowsOpen = false
    private var lastViewer: String?
    private var lastAppState: AppState?
    private var lastContinueFromFeed = false
    private var lastLike: (() -> Void)?
    private var lastOpen: (() -> Void)?
    private var lastComments: (() -> Void)?
    /// Identity only (post + chrome) — activation lives on `pageFocus`.
    private var lastIdentitySignature: String?

    /// Last configured post — used for off-screen rewind when index is already recycled.
    var lastDisplayedPostID: String? { lastPost?.id }

    override func prepareForReuse() {
        super.prepareForReuse()
        let id = lastPost?.id
        pageFocus.isActive = false
        pageFocus.focusGeneration = 0
        lastIdentitySignature = nil
        lastContinueFromFeed = false
        lastPost = nil
        // Do NOT wipe the hosting tree to Color.black — that flashed void during rapid
        // recycle. `configure` replaces rootView with the next card; park/rewind stays async.
        if let id {
            DispatchQueue.main.async {
                SparkWarmPool.shared.rewindParkedForReuse(postID: id)
            }
        }
    }
}

// MARK: - ProMotion frame profiler (scroll FPS ≠ AV decode)

/// Samples display-link frame timing while Sparks is visible. Reports p95 frame ms
/// and estimated FPS via PerformanceTelemetry — readiness/scroll driven, not timeouts.
@MainActor
private final class SparksFrameProfiler {
    private var link: CADisplayLink?
    private var lastTimestamp: CFTimeInterval = 0
    private var samples: [Double] = []
    private let maxSamples = 240

    func start(in screen: UIScreen) {
        stopAndReport(flush: false)
        let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
        if #available(iOS 15.0, *) {
            // Prefer native refresh (60 / 120 Hz) — gesture/render independent of AV.
            link.preferredFrameRateRange = CAFrameRateRange(
                minimum: 30,
                maximum: Float(screen.maximumFramesPerSecond),
                preferred: Float(screen.maximumFramesPerSecond)
            )
        } else {
            link.preferredFramesPerSecond = screen.maximumFramesPerSecond
        }
        link.add(to: .main, forMode: .common)
        self.link = link
        lastTimestamp = 0
        samples.removeAll(keepingCapacity: true)
    }

    func stopAndReport(flush: Bool = true) {
        link?.invalidate()
        link = nil
        guard flush, samples.count >= 12 else {
            samples.removeAll(keepingCapacity: true)
            return
        }
        let sorted = samples.sorted()
        let p95 = sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.95))]
        let avg = samples.reduce(0, +) / Double(samples.count)
        let fps = avg > 0.000_1 ? (1.0 / avg) : 0
        let p95Ms = Int((p95 * 1000).rounded())
        // Frame interval as durationMs — Grafana p50/p95 on sparks_scroll_frame_ms.
        PerformanceTelemetry.record(
            name: "sparks_scroll_frame_ms",
            surface: "sparks",
            durationMs: p95Ms,
            ok: p95 < 0.022,
            meta: [
                "avg_fps": String(format: "%.1f", fps),
                "n": "\(samples.count)",
            ]
        )
        PerformanceTelemetry.flushSoon(delaySec: 1.0)
        samples.removeAll(keepingCapacity: true)
    }

    @objc private func tick(_ link: CADisplayLink) {
        let t = link.timestamp
        if lastTimestamp > 0 {
            let dt = t - lastTimestamp
            if dt > 0, dt < 0.25 {
                samples.append(dt)
                if samples.count > maxSamples {
                    samples.removeFirst(samples.count - maxSamples)
                }
            }
        }
        lastTimestamp = t
    }
}

// MARK: - Environment: Sparks film — fill by default (portrait); card may fit landscape.

struct SparksPlayerFillsFrameKey: EnvironmentKey {
    static let defaultValue = true
}

extension EnvironmentValues {
    var sparksPlayerFillsFrame: Bool {
        get { self[SparksPlayerFillsFrameKey.self] }
        set { self[SparksPlayerFillsFrameKey.self] = newValue }
    }
}
