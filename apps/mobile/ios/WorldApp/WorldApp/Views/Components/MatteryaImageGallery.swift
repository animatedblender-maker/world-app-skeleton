import SwiftUI

/// Matterya-styled multi-photo carousel for home feed image posts.
///
/// Feed Media Plane v2: **eager ±1 pages** stay mounted (TabView was destroying
/// neighbors → blank flash on every swipe). Every page loads `urgent`.
struct MatteryaImageGallery: View {
    let urls: [URL]
    var maxPixelSize: CGFloat = 540
    var onZoomingChanged: ((Bool) -> Void)? = nil
    var onTap: (() -> Void)? = nil
    var onTapPage: ((Int) -> Void)? = nil

    @State private var page = 0
    @State private var dragX: CGFloat = 0

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            ZStack(alignment: .bottom) {
                // Eager keep-set: previous / current / next always in the hierarchy.
                ZStack {
                    ForEach(eagerIndices, id: \.self) { index in
                        pageView(index: index, width: w)
                            .offset(x: CGFloat(index - page) * w + dragX)
                    }
                }
                .frame(width: w, height: geo.size.height)
                .clipped()
                .contentShape(Rectangle())
                // simultaneous so vertical Feed scroll still wins on mostly-vertical drags.
                .simultaneousGesture(pageDrag(width: w))
                .onAppear {
                    warmNeighbors(around: page)
                }
                .onChange(of: page) { _, newPage in
                    warmNeighbors(around: newPage)
                }

                if urls.count > 1 {
                    HStack(spacing: 6) {
                        ForEach(0..<urls.count, id: \.self) { index in
                            Circle()
                                .fill(index == page ? Theme.ink : Theme.ink.opacity(0.28))
                                .frame(width: index == page ? 7 : 5, height: index == page ? 7 : 5)
                                .animation(.easeOut(duration: 0.18), value: page)
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(.ultraThinMaterial, in: Capsule())
                    .overlay(Capsule().stroke(Theme.border.opacity(0.6), lineWidth: 0.5))
                    .padding(.bottom, 10)

                    Text("\(page + 1)/\(urls.count)")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(Theme.surface)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Theme.ink.opacity(0.55), in: Capsule())
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                        .padding(10)
                        .allowsHitTesting(false)
                }
            }
        }
    }

    /// Always mount current ±1 so swipe lands on an already-decoded page.
    private var eagerIndices: [Int] {
        guard !urls.isEmpty else { return [] }
        var set = Set<Int>()
        for o in [-1, 0, 1] {
            let i = page + o
            if urls.indices.contains(i) { set.insert(i) }
        }
        // Also pin page 0 on first paint so lead image is never missing from keep-set.
        set.insert(0)
        return set.sorted()
    }

    @ViewBuilder
    private func pageView(index: Int, width: CGFloat) -> some View {
        FeedPinchZoomPhoto(
            url: urls[index],
            maxPixelSize: maxPixelSize,
            contentMode: .fit,
            placeholder: AnyView(gallerySkeleton),
            urgent: true,
            onZoomingChanged: { zooming in
                onZoomingChanged?(zooming)
            },
            onTap: {
                if let onTapPage {
                    onTapPage(index)
                } else {
                    onTap?()
                }
            }
        )
        .frame(width: width)
        .allowsHitTesting(index == page)
    }

    private func pageDrag(width: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 12)
            .onChanged { value in
                // Horizontal gallery owns the drag when clearly sideways.
                guard abs(value.translation.width) > abs(value.translation.height) else { return }
                dragX = value.translation.width
            }
            .onEnded { value in
                let predicted = value.predictedEndTranslation.width
                let delta = abs(predicted) > abs(value.translation.width)
                    ? predicted
                    : value.translation.width
                var next = page
                if delta < -width * 0.22, page < urls.count - 1 {
                    next = page + 1
                } else if delta > width * 0.22, page > 0 {
                    next = page - 1
                }
                withAnimation(.interpolatingSpring(stiffness: 280, damping: 32)) {
                    page = next
                    dragX = 0
                }
            }
    }

    private var gallerySkeleton: some View {
        Rectangle()
            .fill(Theme.canvasMuted)
            .overlay {
                ProgressView()
                    .tint(Theme.inkMuted)
                    .scaleEffect(0.85)
            }
            .overlay {
                Image(systemName: "photo.on.rectangle.angled")
                    .font(.system(size: 22, weight: .light))
                    .foregroundStyle(Theme.inkMuted.opacity(0.45))
                    .padding(.top, 36)
            }
    }

    private func warmNeighbors(around index: Int) {
        guard !urls.isEmpty else { return }
        var batch: [URL] = []
        for offset in [-1, 0, 1, 2] {
            let i = index + offset
            guard urls.indices.contains(i) else { continue }
            batch.append(urls[i])
        }
        ImageCache.shared.prefetchFeedURLs(
            batch,
            maxPixelSize: maxPixelSize,
            maxCount: 4,
            priority: .userInitiated
        )
    }
}
